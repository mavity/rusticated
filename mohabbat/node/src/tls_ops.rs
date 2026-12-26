use boa_engine::{
    Context, JsArgs, JsNativeError, JsObject, JsResult, JsValue, NativeFunction, js_string,
    object::{ObjectInitializer, builtins::JsUint8Array},
};
use rustls::{
    ClientConfig, DigitallySignedStruct, Error as TlsError, SignatureScheme,
    client::{
        UnbufferedClientConnection,
        danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier},
    },
    crypto::{WebPkiSupportedAlgorithms, verify_tls12_signature, verify_tls13_signature},
    time_provider::TimeProvider,
    unbuffered::{ConnectionState, EncodeError, EncryptError, UnbufferedStatus},
};
use rustls_pki_types::{CertificateDer, ServerName, UnixTime};
use std::cell::{Cell, RefCell};
use std::collections::{HashMap, VecDeque};
use std::rc::Rc;
use std::sync::{Arc, Mutex};

use crate::{event_loop, net_ops};

fn rusticated_getrandom(buf: &mut [u8]) -> Result<(), getrandom::Error> {
    if !buf.is_empty() {
        unsafe {
            std::abi::imports::get_random(buf.as_mut_ptr(), buf.len() as u32);
        }
    }
    Ok(())
}

getrandom::register_custom_getrandom!(rusticated_getrandom);

#[link(wasm_import_module = "env")]
unsafe extern "C" {
    fn net_cert_verify(
        overlapped: *mut std::abi::Overlapped,
        name_ptr: *const u8,
        name_len: u32,
        chain_ptr: *const u8,
        chain_len: u32,
    );
}

const NET_OPEN_FLAG_CONNECT: u32 = 1 << 0;
const NET_OPEN_FLAG_IPV6: u32 = 1 << 1;

#[derive(Debug)]
struct RusticatedTimeProvider;

impl TimeProvider for RusticatedTimeProvider {
    fn current_time(&self) -> Option<UnixTime> {
        let ns = unsafe { std::abi::imports::get_time() };
        Some(UnixTime::since_unix_epoch(core::time::Duration::from_nanos(ns)))
    }
}

#[derive(Debug)]
struct CapturingCertVerifier {
    captured: Arc<Mutex<Option<Vec<Vec<u8>>>>>,
    verify_algs: WebPkiSupportedAlgorithms,
}

impl ServerCertVerifier for CapturingCertVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, TlsError> {
        let mut chain = Vec::with_capacity(1 + intermediates.len());
        chain.push(end_entity.as_ref().to_vec());
        for cert in intermediates {
            chain.push(cert.as_ref().to_vec());
        }
        *self.captured.lock() = Some(chain);
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        verify_tls12_signature(message, cert, dss, &self.verify_algs)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, TlsError> {
        verify_tls13_signature(message, cert, dss, &self.verify_algs)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.verify_algs.supported_schemes()
    }
}

struct TlsConn {
    handle: u64,
    conn: UnbufferedClientConnection,
    incoming: Vec<u8>,
    outgoing: Vec<u8>,
    plaintext: VecDeque<u8>,
    closed: bool,
}

std::thread_local! {
    static TLS_CONNS: RefCell<HashMap<u32, Rc<RefCell<TlsConn>>>> = RefCell::new(HashMap::new());
    static TLS_PENDING_OVS: RefCell<HashMap<u32, Vec<*mut std::abi::Overlapped>>> = RefCell::new(HashMap::new());
    static NEXT_TLS_ID: Cell<u32> = Cell::new(1);
}

fn register_tls_ov(id: u32, ov: *mut std::abi::Overlapped) {
    TLS_PENDING_OVS.with(|m| {
        m.borrow_mut().entry(id).or_default().push(ov);
    });
}

fn unregister_tls_ov(id: u32, ov: *mut std::abi::Overlapped) {
    TLS_PENDING_OVS.with(|m| {
        if let Some(list) = m.borrow_mut().get_mut(&id) {
            list.retain(|&p| p != ov);
        }
    });
}

fn alloc_tls(conn: TlsConn) -> u32 {
    let id = NEXT_TLS_ID.with(|n| {
        let cur = n.get();
        n.set(cur.wrapping_add(1).max(1));
        cur
    });
    TLS_CONNS.with(|m| m.borrow_mut().insert(id, Rc::new(RefCell::new(conn))));
    id
}

fn lookup_tls(id: u32) -> Option<Rc<RefCell<TlsConn>>> {
    TLS_CONNS.with(|m| m.borrow().get(&id).cloned())
}

fn remove_tls(id: u32) -> Option<Rc<RefCell<TlsConn>>> {
    TLS_CONNS.with(|m| m.borrow_mut().remove(&id))
}

fn extract_bytes(val: &JsValue, ctx: &mut Context) -> JsResult<Vec<u8>> {
    crate::crypto_zlib::extract_bytes(val, ctx)
}

async fn verify_cert_chain_host(name: &str, certs: &[Vec<u8>]) -> Result<bool, String> {
    if certs.is_empty() {
        return Err("TLS peer presented an empty certificate chain".to_string());
    }
    let count = certs.len() as u32;
    let header_len = 4 + 4 * certs.len();
    let ders_total: usize = certs.iter().map(|c| c.len()).sum();
    let name_bytes = name.as_bytes();
    let name_len = name_bytes.len();
    let chain_len = header_len + ders_total;

    let mut buf = vec![0u8; name_len + chain_len];
    buf[..name_len].copy_from_slice(name_bytes);
    let chain = &mut buf[name_len..];
    chain[0..4].copy_from_slice(&count.to_le_bytes());
    let mut off = header_len;
    for (i, der) in certs.iter().enumerate() {
        let len_u32 = der.len() as u32;
        chain[4 + 4 * i..8 + 4 * i].copy_from_slice(&len_u32.to_le_bytes());
        chain[off..off + der.len()].copy_from_slice(der);
        off += der.len();
    }

    let (err, res_ext, _, _) =
        std::rt::wasm::OverlappedBufferFuture::new(buf, move |ov, ptr, _cap| unsafe {
            net_cert_verify(ov, ptr, name_len as u32, ptr.add(name_len), chain_len as u32);
        })
        .await;
    if err != 0 {
        return Err(format!("net_cert_verify failed (errno {err})"));
    }
    Ok(res_ext == 1)
}

fn net_errno_name(err: u32) -> &'static str {
    match err {
        2 => "EACCES",
        6 => "EAGAIN",
        8 => "EBADF",
        11 => "ECANCELED",
        14 => "ECONNREFUSED",
        28 => "EINVAL",
        29 => "EIO",
        48 => "ENOMEM",
        52 => "ENOSYS",
        63 => "EPERM",
        64 => "EPIPE",
        73 => "ETIMEDOUT",
        _ => "ECONNFAILED",
    }
}

async fn resolve_host_ips(host: &str) -> Result<Vec<(String, bool)>, String> {
    let trimmed = host.trim();
    if trimmed.parse::<core::net::Ipv4Addr>().is_ok() {
        return Ok(vec![(trimmed.to_string(), false)]);
    }
    if trimmed.parse::<core::net::Ipv6Addr>().is_ok() {
        return Ok(vec![(trimmed.to_string(), true)]);
    }
    let addrs = net_ops::resolve_host_addrs(trimmed).await?;
    let mut out = Vec::new();
    for a in &addrs {
        if a.parse::<core::net::Ipv4Addr>().is_ok() {
            out.push((a.clone(), false));
        }
    }
    for a in &addrs {
        if a.parse::<core::net::Ipv6Addr>().is_ok() {
            out.push((a.clone(), true));
        }
    }
    if out.is_empty() {
        out.push((trimmed.to_string(), trimmed.contains(':')));
    }
    Ok(out)
}

async fn raw_connect(host: &str, port: u16) -> Result<u64, String> {
    let candidates = resolve_host_ips(host).await?;
    let mut last_err = 14u32;
    for (target_ip, is_v6) in candidates.into_iter().take(4) {
        let mut flags = NET_OPEN_FLAG_CONNECT;
        if is_v6 {
            flags |= NET_OPEN_FLAG_IPV6;
        }
        let bytes = target_ip.as_bytes().to_vec();
        let len = bytes.len() as u32;
        let (err, handle, _, _) =
            std::rt::wasm::OverlappedBufferFuture::new(bytes, move |ov, ptr, _cap| unsafe {
                std::abi::imports::net_open(ov, ptr, len, port, flags);
            })
            .await;
        if err == 0 {
            return Ok(handle);
        }
        last_err = err;
    }
    Err(format!(
        "{}: connect {host}:{port} (errno {last_err})",
        net_errno_name(last_err)
    ))
}

async fn raw_read_untracked(handle: u64, max_len: usize) -> Result<Vec<u8>, String> {
    let buf = vec![0u8; max_len];
    let (err, res_ext, _, mut out) =
        std::rt::wasm::OverlappedBufferFuture::new(buf, move |ov, ptr, cap| unsafe {
            std::abi::imports::read(ov, handle, ptr, cap as u32);
        })
        .await;
    if err != 0 {
        return Err(format!("TLS socket read failed (errno {err})"));
    }
    out.truncate((res_ext as usize).min(max_len));
    Ok(out)
}

async fn raw_read_tracked(id: u32, handle: u64, max_len: usize) -> Result<Vec<u8>, String> {
    let buf = vec![0u8; max_len];
    let ov_slot = Rc::new(Cell::new(core::ptr::null_mut()));
    let ov_slot_c = ov_slot.clone();
    let (err, res_ext, _, mut out) =
        std::rt::wasm::OverlappedBufferFuture::new(buf, move |ov, ptr, cap| unsafe {
            ov_slot_c.set(ov);
            register_tls_ov(id, ov);
            std::abi::imports::read(ov, handle, ptr, cap as u32);
        })
        .await;
    unregister_tls_ov(id, ov_slot.get());
    if err != 0 {
        return Err(format!("TLS socket read failed (errno {err})"));
    }
    out.truncate((res_ext as usize).min(max_len));
    Ok(out)
}

async fn raw_write_all(handle: u64, mut data: Vec<u8>) -> Result<(), String> {
    while !data.is_empty() {
        let len = data.len() as u32;
        let (err, res_ext, _, buf) =
            std::rt::wasm::OverlappedBufferFuture::new(data, move |ov, ptr, _cap| unsafe {
                std::abi::imports::write(ov, handle, ptr, len);
            })
            .await;
        if err != 0 {
            return Err(format!("TLS socket write failed (errno {err})"));
        }
        let written = (res_ext as usize).min(buf.len());
        if written == 0 {
            return Err("TLS socket write returned 0 bytes".to_string());
        }
        if written >= buf.len() {
            break;
        }
        data = buf[written..].to_vec();
    }
    Ok(())
}

fn encode_state_into(
    mut state: rustls::unbuffered::EncodeTlsData<'_, rustls::client::ClientConnectionData>,
    out: &mut Vec<u8>,
) -> Result<(), String> {
    let mut tmp = vec![0u8; 4096];
    loop {
        match state.encode(&mut tmp) {
            Ok(n) => {
                out.extend_from_slice(&tmp[..n]);
                return Ok(());
            }
            Err(EncodeError::InsufficientSize(e)) => {
                tmp.resize(e.required_size, 0);
            }
            Err(e) => return Err(format!("TLS encode error: {e:?}")),
        }
    }
}

async fn verify_if_captured(
    captured: &Arc<Mutex<Option<Vec<Vec<u8>>>>>,
    servername: &str,
    verified: &mut bool,
    handle: u64,
) -> Result<(), String> {
    if *verified {
        return Ok(());
    }
    let maybe_chain = captured.lock().take();
    if let Some(chain) = maybe_chain {
        match verify_cert_chain_host(servername, &chain).await {
            Ok(true) => {
                *verified = true;
                Ok(())
            }
            Ok(false) => {
                unsafe {
                    std::abi::imports::handle_close(handle);
                }
                Err(format!(
                    "UNABLE_TO_VERIFY_LEAF_SIGNATURE: TLS certificate verification failed for {servername}"
                ))
            }
            Err(e) => {
                unsafe {
                    std::abi::imports::handle_close(handle);
                }
                Err(e)
            }
        }
    } else {
        Ok(())
    }
}

async fn perform_tls_handshake(
    handle: u64,
    servername: String,
    reject_unauthorized: bool,
) -> Result<TlsConn, String> {
    let provider = Arc::new(rustls_rustcrypto::provider());
    let captured: Arc<Mutex<Option<Vec<Vec<u8>>>>> = Arc::new(Mutex::new(None));
    let verifier = Arc::new(CapturingCertVerifier {
        captured: captured.clone(),
        verify_algs: provider.signature_verification_algorithms,
    });

    let config = ClientConfig::builder_with_details(provider, Arc::new(RusticatedTimeProvider))
        .with_safe_default_protocol_versions()
        .map_err(|e| format!("TLS config error: {e}"))?
        .dangerous()
        .with_custom_certificate_verifier(verifier)
        .with_no_client_auth();

    let sni = ServerName::try_from(servername.clone())
        .map_err(|_| format!("Invalid TLS servername: {servername}"))?;
    let mut conn = UnbufferedClientConnection::new(Arc::new(config), sni)
        .map_err(|e| format!("TLS ClientConnection error: {e}"))?;

    let mut incoming: Vec<u8> = Vec::new();
    let mut outgoing: Vec<u8> = Vec::new();
    let mut plaintext: VecDeque<u8> = VecDeque::new();
    let mut verified = !reject_unauthorized;

    loop {
        let mut need_read = false;
        let mut need_transmit = false;
        let mut handshake_done = false;
        let discard;

        {
            let UnbufferedStatus {
                discard: d,
                state,
            } = conn.process_tls_records(&mut incoming);
            discard = d;

            match state {
                Ok(ConnectionState::EncodeTlsData(st)) => {
                    if let Err(e) = encode_state_into(st, &mut outgoing) {
                        unsafe {
                            std::abi::imports::handle_close(handle);
                        }
                        return Err(e);
                    }
                }
                Ok(ConnectionState::TransmitTlsData(st)) => {
                    need_transmit = true;
                    st.done();
                }
                Ok(ConnectionState::BlockedHandshake) => {
                    need_read = true;
                }
                Ok(ConnectionState::ReadTraffic(mut st)) => {
                    while let Some(res) = st.next_record() {
                        match res {
                            Ok(rec) => plaintext.extend(rec.payload),
                            Err(e) => {
                                unsafe {
                                    std::abi::imports::handle_close(handle);
                                }
                                return Err(format!("TLS record error: {e}"));
                            }
                        }
                    }
                }
                Ok(ConnectionState::WriteTraffic(_)) => {
                    handshake_done = true;
                }
                Ok(ConnectionState::Closed) => {
                    unsafe {
                        std::abi::imports::handle_close(handle);
                    }
                    return Err("ECONNRESET: TLS connection closed during handshake".to_string());
                }
                Ok(_) => {
                    need_read = true;
                }
                Err(e) => {
                    unsafe {
                        std::abi::imports::handle_close(handle);
                    }
                    return Err(format!("TLS handshake error: {e}"));
                }
            }
        }

        if discard > 0 {
            incoming.drain(..discard);
        }

        // Verify peer certificate chain asynchronously BEFORE transmitting client Finished / app data.
        verify_if_captured(&captured, &servername, &mut verified, handle).await?;

        if need_transmit && !outgoing.is_empty() {
            let to_send = core::mem::take(&mut outgoing);
            if let Err(e) = raw_write_all(handle, to_send).await {
                unsafe {
                    std::abi::imports::handle_close(handle);
                }
                return Err(e);
            }
        }

        if handshake_done {
            if !verified {
                unsafe {
                    std::abi::imports::handle_close(handle);
                }
                return Err(format!(
                    "UNABLE_TO_VERIFY_LEAF_SIGNATURE: TLS peer presented no certificate for {servername}"
                ));
            }
            if !outgoing.is_empty() {
                let to_send = core::mem::take(&mut outgoing);
                if let Err(e) = raw_write_all(handle, to_send).await {
                    unsafe {
                        std::abi::imports::handle_close(handle);
                    }
                    return Err(e);
                }
            }
            break;
        }

        if need_read {
            let chunk = match raw_read_untracked(handle, 16384).await {
                Ok(c) => c,
                Err(e) => {
                    unsafe {
                        std::abi::imports::handle_close(handle);
                    }
                    return Err(e);
                }
            };
            if chunk.is_empty() {
                unsafe {
                    std::abi::imports::handle_close(handle);
                }
                return Err("ECONNRESET: TLS handshake ended prematurely (EOF)".to_string());
            }
            incoming.extend_from_slice(&chunk);
        }
    }

    Ok(TlsConn {
        handle,
        conn,
        incoming,
        outgoing,
        plaintext,
        closed: false,
    })
}

fn tls_connect_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let host = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let port = args.get_or_undefined(1).to_u32(ctx)? as u16;
    let servername = if args.get_or_undefined(2).is_undefined() || args.get_or_undefined(2).is_null()
    {
        host.clone()
    } else {
        args.get_or_undefined(2).to_string(ctx)?.to_std_string_escaped()
    };
    let reject_unauthorized = if args.get_or_undefined(3).is_undefined() {
        true
    } else {
        args.get_or_undefined(3).to_boolean()
    };

    event_loop::spawn_promise(
        ctx,
        async move {
            let handle = raw_connect(&host, port).await?;
            let tls_conn = perform_tls_handshake(handle, servername, reject_unauthorized).await?;
            Ok(alloc_tls(tls_conn))
        },
        |id, _| Ok(JsValue::from(id)),
        |msg: String, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn tls_upgrade_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let sock_id = args.get_or_undefined(0).to_u32(ctx)?;
    let servername = args.get_or_undefined(1).to_string(ctx)?.to_std_string_escaped();
    let reject_unauthorized = if args.get_or_undefined(2).is_undefined() {
        true
    } else {
        args.get_or_undefined(2).to_boolean()
    };
    let Some(handle) = net_ops::take_sock(sock_id) else {
        return Err(JsNativeError::error()
            .with_message("EBADF: invalid or closed socket for TLS upgrade")
            .into());
    };

    event_loop::spawn_promise(
        ctx,
        async move {
            let tls_conn = perform_tls_handshake(handle, servername, reject_unauthorized).await?;
            Ok(alloc_tls(tls_conn))
        },
        |id, _| Ok(JsValue::from(id)),
        |msg: String, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn tls_read_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let id = args.get_or_undefined(0).to_u32(ctx)?;
    let max_len = args
        .get(1)
        .and_then(|v| v.to_u32(ctx).ok())
        .unwrap_or(16384)
        .min(1024 * 1024) as usize;
    let Some(entry) = lookup_tls(id) else {
        return Err(JsNativeError::error().with_message("EBADF: closed TLS socket").into());
    };

    event_loop::spawn_promise(
        ctx,
        async move {
            loop {
                let (handle, to_send, need_read) = {
                    let mut st = entry.borrow_mut();
                    if !st.plaintext.is_empty() {
                        let take = st.plaintext.len().min(max_len);
                        let out: Vec<u8> = st.plaintext.drain(..take).collect();
                        return Ok(out);
                    }
                    if st.closed {
                        return Ok(Vec::new());
                    }

                    let mut need_read = false;
                    let mut closed_now = false;
                    let discard;
                    let mut encode_err: Option<String> = None;

                    {
                        let TlsConn {
                            conn,
                            incoming,
                            outgoing,
                            plaintext,
                            ..
                        } = &mut *st;
                        let UnbufferedStatus { discard: d, state } =
                            conn.process_tls_records(incoming);
                        discard = d;
                        match state {
                            Ok(ConnectionState::ReadTraffic(mut rt)) => {
                                while let Some(res) = rt.next_record() {
                                    match res {
                                        Ok(rec) => plaintext.extend(rec.payload),
                                        Err(e) => {
                                            encode_err = Some(format!("TLS record error: {e}"));
                                            break;
                                        }
                                    }
                                }
                            }
                            Ok(ConnectionState::EncodeTlsData(enc)) => {
                                if let Err(e) = encode_state_into(enc, outgoing) {
                                    encode_err = Some(e);
                                }
                            }
                            Ok(ConnectionState::TransmitTlsData(tx)) => {
                                tx.done();
                            }
                            Ok(ConnectionState::Closed) => {
                                closed_now = true;
                            }
                            Ok(ConnectionState::WriteTraffic(_))
                            | Ok(ConnectionState::BlockedHandshake) => {
                                need_read = true;
                            }
                            Ok(_) => {
                                need_read = true;
                            }
                            Err(e) => {
                                encode_err = Some(format!("TLS read protocol error: {e}"));
                            }
                        }
                    }

                    if discard > 0 {
                        st.incoming.drain(..discard);
                    }
                    if let Some(e) = encode_err {
                        return Err(e);
                    }
                    if closed_now {
                        st.closed = true;
                    }
                    if !st.plaintext.is_empty() {
                        let take = st.plaintext.len().min(max_len);
                        let out: Vec<u8> = st.plaintext.drain(..take).collect();
                        return Ok(out);
                    }
                    if st.closed {
                        return Ok(Vec::new());
                    }
                    let send_buf = core::mem::take(&mut st.outgoing);
                    (st.handle, send_buf, need_read)
                };

                if !to_send.is_empty() {
                    raw_write_all(handle, to_send).await?;
                }
                if need_read {
                    let chunk = raw_read_tracked(id, handle, 16384).await?;
                    if chunk.is_empty() {
                        return Ok(Vec::new());
                    }
                    let mut st = entry.borrow_mut();
                    if st.closed {
                        return Ok(Vec::new());
                    }
                    st.incoming.extend_from_slice(&chunk);
                }
            }
        },
        |bytes, ctx| Ok(JsUint8Array::from_iter(bytes, ctx)?.into()),
        |msg: String, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn tls_write_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let id = args.get_or_undefined(0).to_u32(ctx)?;
    let data = extract_bytes(args.get_or_undefined(1), ctx)?;
    let Some(entry) = lookup_tls(id) else {
        return Err(JsNativeError::error().with_message("EBADF: closed TLS socket").into());
    };
    let nbytes = data.len();

    event_loop::spawn_promise(
        ctx,
        async move {
            let mut offset = 0usize;
            while offset < data.len() {
                let chunk_end = (offset + 16384).min(data.len());
                let slice = &data[offset..chunk_end];

                let (handle, to_send) = {
                    let mut st = entry.borrow_mut();
                    if st.closed {
                        return Err("EPIPE: closed TLS socket".to_string());
                    }

                    let mut encrypted = Vec::new();
                    let discard;
                    let mut err_out: Option<String> = None;

                    {
                        let TlsConn {
                            conn,
                            incoming,
                            outgoing,
                            plaintext,
                            ..
                        } = &mut *st;
                        let UnbufferedStatus { discard: d, state } =
                            conn.process_tls_records(incoming);
                        discard = d;
                        match state {
                            Ok(ConnectionState::WriteTraffic(mut wt)) => {
                                let mut buf = vec![0u8; slice.len() + 256];
                                loop {
                                    match wt.encrypt(slice, &mut buf) {
                                        Ok(n) => {
                                            encrypted.extend_from_slice(&buf[..n]);
                                            break;
                                        }
                                        Err(EncryptError::InsufficientSize(e)) => {
                                            buf.resize(e.required_size, 0);
                                        }
                                        Err(e) => {
                                            err_out = Some(format!("TLS encrypt error: {e:?}"));
                                            break;
                                        }
                                    }
                                }
                            }
                            Ok(ConnectionState::ReadTraffic(mut rt)) => {
                                while let Some(res) = rt.next_record() {
                                    match res {
                                        Ok(rec) => plaintext.extend(rec.payload),
                                        Err(e) => {
                                            err_out = Some(format!("TLS record error: {e}"));
                                            break;
                                        }
                                    }
                                }
                            }
                            Ok(ConnectionState::EncodeTlsData(enc)) => {
                                if let Err(e) = encode_state_into(enc, outgoing) {
                                    err_out = Some(e);
                                }
                            }
                            Ok(ConnectionState::TransmitTlsData(tx)) => {
                                tx.done();
                            }
                            Ok(ConnectionState::Closed) => {
                                err_out = Some("EPIPE: TLS connection closed".to_string());
                            }
                            Ok(_) => {
                                err_out = Some("TLS connection not ready for write".to_string());
                            }
                            Err(e) => {
                                err_out = Some(format!("TLS write protocol error: {e}"));
                            }
                        }
                    }

                    if discard > 0 {
                        st.incoming.drain(..discard);
                    }
                    if let Some(e) = err_out {
                        return Err(e);
                    }

                    let mut out = core::mem::take(&mut st.outgoing);
                    if !encrypted.is_empty() {
                        out.extend_from_slice(&encrypted);
                        offset = chunk_end;
                    }
                    (st.handle, out)
                };

                if !to_send.is_empty() {
                    raw_write_all(handle, to_send).await?;
                }
            }
            Ok(nbytes)
        },
        |n, _| Ok(JsValue::from(n as f64)),
        |msg: String, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn tls_close(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let id = args.get_or_undefined(0).to_u32(ctx)?;
    if let Some(ovs) = TLS_PENDING_OVS.with(|m| m.borrow_mut().remove(&id)) {
        for ov in ovs {
            if !ov.is_null() {
                unsafe {
                    std::abi::imports::cancel(ov);
                }
            }
        }
    }
    if let Some(entry) = remove_tls(id) {
        let mut st = entry.borrow_mut();
        if !st.closed {
            st.closed = true;
            unsafe {
                std::abi::imports::handle_close(st.handle);
            }
        }
    }
    Ok(JsValue::undefined())
}

pub fn build_tls_object(ctx: &mut Context) -> JsObject {
    ObjectInitializer::new(ctx)
        .function(NativeFunction::from_fn_ptr(tls_connect_async), js_string!("connect"), 4)
        .function(NativeFunction::from_fn_ptr(tls_upgrade_async), js_string!("upgrade"), 3)
        .function(NativeFunction::from_fn_ptr(tls_read_async), js_string!("read"), 2)
        .function(NativeFunction::from_fn_ptr(tls_write_async), js_string!("write"), 2)
        .function(NativeFunction::from_fn_ptr(tls_close), js_string!("close"), 1)
        .build()
}
