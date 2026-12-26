use boa_engine::{
    Context, JsArgs, JsNativeError, JsObject, JsResult, JsValue, NativeFunction, js_string,
    object::{
        ObjectInitializer,
        builtins::{JsArray, JsUint8Array},
    },
};
use std::cell::{Cell, RefCell};
use std::collections::HashMap;

use crate::event_loop;

#[link(wasm_import_module = "env")]
unsafe extern "C" {
    fn net_lookup(
        overlapped: *mut std::abi::Overlapped,
        host_ptr: *const u8,
        host_len: u32,
        out_ptr: *mut u8,
        out_len: u32,
    );
}

const NET_OPEN_FLAG_CONNECT: u32 = 1 << 0;
const NET_OPEN_FLAG_IPV6: u32 = 1 << 1;

std::thread_local! {
    static SOCKETS: RefCell<HashMap<u32, u64>> = RefCell::new(HashMap::new());
    static PENDING_OVS: RefCell<HashMap<u32, Vec<*mut std::abi::Overlapped>>> = RefCell::new(HashMap::new());
    static NEXT_SOCK_ID: Cell<u32> = Cell::new(1);
}

fn register_ov(id: u32, ov: *mut std::abi::Overlapped) {
    PENDING_OVS.with(|m| {
        m.borrow_mut().entry(id).or_default().push(ov);
    });
}

fn unregister_ov(id: u32, ov: *mut std::abi::Overlapped) {
    PENDING_OVS.with(|m| {
        if let Some(list) = m.borrow_mut().get_mut(&id) {
            list.retain(|&p| p != ov);
        }
    });
}

fn alloc_sock(handle: u64) -> u32 {
    let id = NEXT_SOCK_ID.with(|n| {
        let cur = n.get();
        n.set(cur.wrapping_add(1).max(1));
        cur
    });
    SOCKETS.with(|m| m.borrow_mut().insert(id, handle));
    id
}

fn lookup_sock(id: u32) -> Option<u64> {
    SOCKETS.with(|m| m.borrow().get(&id).copied())
}

fn remove_sock(id: u32) -> Option<u64> {
    SOCKETS.with(|m| m.borrow_mut().remove(&id))
}

pub(crate) fn take_sock(id: u32) -> Option<u64> {
    if let Some(ovs) = PENDING_OVS.with(|m| m.borrow_mut().remove(&id)) {
        for ov in ovs {
            if !ov.is_null() {
                unsafe {
                    std::abi::imports::cancel(ov);
                }
            }
        }
    }
    remove_sock(id)
}

fn extract_bytes(val: &JsValue, ctx: &mut Context) -> JsResult<Vec<u8>> {
    if let Some(obj) = val.as_object() {
        if let Ok(arr) = JsUint8Array::from_object(obj.clone()) {
            let len = arr.length(ctx)?;
            let mut out = Vec::with_capacity(len);
            for i in 0..len {
                out.push(arr.get(i, ctx)?.to_u32(ctx)? as u8);
            }
            return Ok(out);
        }
    }
    Ok(val.to_string(ctx)?.to_std_string_escaped().into_bytes())
}

pub(crate) async fn resolve_host_addrs(host: &str) -> Result<Vec<String>, String> {
    let host_len = host.len();
    let out_cap = 4096usize;
    let mut buf = vec![0u8; host_len + out_cap];
    buf[..host_len].copy_from_slice(host.as_bytes());
    let (err, res_ext, _, out) =
        std::rt::wasm::OverlappedBufferFuture::new(buf, move |ov, ptr, _cap| unsafe {
            net_lookup(ov, ptr, host_len as u32, ptr.add(host_len), out_cap as u32);
        })
        .await;
    if err != 0 {
        return Err(format!("ENOTFOUND: getaddrinfo {host} (errno {err})"));
    }
    let total = (res_ext as usize).min(out_cap);
    if total < 8 {
        return Err(format!("ENOTFOUND: getaddrinfo {host} (short reply)"));
    }
    // Wire format: [totalSize u32 LE][count u32 LE][families u8*N][raw IP bytes...]
    let data = &out[host_len..host_len + total];
    let count = u32::from_le_bytes([data[4], data[5], data[6], data[7]]) as usize;
    if count == 0 || 8 + count > data.len() {
        return Err(format!("ENOTFOUND: getaddrinfo {host} (no addresses)"));
    }
    let families = &data[8..8 + count];
    let mut off = 8 + count;
    let mut addrs = Vec::with_capacity(count);
    for &fam in families {
        if fam == 4 {
            if off + 4 > data.len() {
                break;
            }
            let ip = core::net::Ipv4Addr::new(data[off], data[off + 1], data[off + 2], data[off + 3]);
            addrs.push(ip.to_string());
            off += 4;
        } else if fam == 6 {
            if off + 16 > data.len() {
                break;
            }
            let mut octets = [0u8; 16];
            octets.copy_from_slice(&data[off..off + 16]);
            addrs.push(core::net::Ipv6Addr::from(octets).to_string());
            off += 16;
        } else {
            break;
        }
    }
    if addrs.is_empty() {
        return Err(format!("ENOTFOUND: getaddrinfo {host} (no supported addresses)"));
    }
    Ok(addrs)
}

fn net_lookup_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let host = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    event_loop::spawn_promise(
        ctx,
        async move { resolve_host_addrs(&host).await },
        |addrs, ctx| {
            let arr = JsArray::from_iter(
                addrs.into_iter().map(|a| JsValue::from(js_string!(a))),
                ctx,
            );
            Ok(arr.into())
        },
        |msg, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn net_connect_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let host = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let port = args.get_or_undefined(1).to_u32(ctx)? as u16;
    event_loop::spawn_promise(
        ctx,
        async move {
            let trimmed = host.trim();
            let (target_ip, is_v6) = if trimmed.parse::<core::net::Ipv4Addr>().is_ok() {
                (trimmed.to_string(), false)
            } else if trimmed.parse::<core::net::Ipv6Addr>().is_ok() {
                (trimmed.to_string(), true)
            } else {
                let addrs = resolve_host_addrs(trimmed).await?;
                if let Some(ip) = addrs.iter().find(|a| a.parse::<core::net::Ipv4Addr>().is_ok()) {
                    (ip.clone(), false)
                } else if let Some(ip) = addrs.iter().find(|a| a.parse::<core::net::Ipv6Addr>().is_ok()) {
                    (ip.clone(), true)
                } else {
                    (trimmed.to_string(), trimmed.contains(':'))
                }
            };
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
            if err != 0 {
                return Err(format!("ECONNREFUSED: connect {host}:{port} (errno {err})"));
            }
            Ok(alloc_sock(handle))
        },
        |id, _| Ok(JsValue::from(id)),
        |msg, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn net_listen_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let host = args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped();
    let port = args.get_or_undefined(1).to_u32(ctx)? as u16;
    event_loop::spawn_promise(
        ctx,
        async move {
            let flags = if host.contains(':') { NET_OPEN_FLAG_IPV6 } else { 0 };
            let bytes = host.as_bytes().to_vec();
            let len = bytes.len() as u32;
            let (err, handle, _, _) =
                std::rt::wasm::OverlappedBufferFuture::new(bytes, move |ov, ptr, _cap| unsafe {
                    std::abi::imports::net_open(ov, ptr, len, port, flags);
                })
                .await;
            if err != 0 {
                return Err(format!("EADDRINUSE: listen {host}:{port} (errno {err})"));
            }
            Ok(alloc_sock(handle))
        },
        |id, _| Ok(JsValue::from(id)),
        |msg, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn net_accept_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let id = args.get_or_undefined(0).to_u32(ctx)?;
    let Some(handle) = lookup_sock(id) else {
        return Err(JsNativeError::error().with_message("EBADF: closed server socket").into());
    };
    event_loop::spawn_promise(
        ctx,
        async move {
            let ov_slot = std::rc::Rc::new(Cell::new(core::ptr::null_mut()));
            let ov_slot_c = ov_slot.clone();
            let (err, client_handle, _) = std::rt::wasm::OverlappedFuture::new(move |ov| unsafe {
                ov_slot_c.set(ov);
                register_ov(id, ov);
                std::abi::imports::net_accept(ov, handle);
            })
            .await;
            unregister_ov(id, ov_slot.get());
            if err != 0 {
                return Err(format!("accept failed (errno {err})"));
            }
            Ok(alloc_sock(client_handle))
        },
        |cid, _| Ok(JsValue::from(cid)),
        |msg, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn net_read_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let id = args.get_or_undefined(0).to_u32(ctx)?;
    let max_len = args
        .get(1)
        .and_then(|v| v.to_u32(ctx).ok())
        .unwrap_or(16384)
        .min(1024 * 1024) as usize;
    let Some(handle) = lookup_sock(id) else {
        return Err(JsNativeError::error().with_message("EBADF: closed socket").into());
    };
    event_loop::spawn_promise(
        ctx,
        async move {
            let buf = vec![0u8; max_len];
            let ov_slot = std::rc::Rc::new(Cell::new(core::ptr::null_mut()));
            let ov_slot_c = ov_slot.clone();
            let (err, res_ext, _, mut out) =
                std::rt::wasm::OverlappedBufferFuture::new(buf, move |ov, ptr, cap| unsafe {
                    ov_slot_c.set(ov);
                    register_ov(id, ov);
                    std::abi::imports::read(ov, handle, ptr, cap as u32);
                })
                .await;
            unregister_ov(id, ov_slot.get());
            if err != 0 {
                return Err(format!("socket read failed (errno {err})"));
            }
            out.truncate((res_ext as usize).min(max_len));
            Ok(out)
        },
        |bytes, ctx| Ok(JsUint8Array::from_iter(bytes, ctx)?.into()),
        |msg, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn net_write_async(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let id = args.get_or_undefined(0).to_u32(ctx)?;
    let data = extract_bytes(args.get_or_undefined(1), ctx)?;
    let Some(handle) = lookup_sock(id) else {
        return Err(JsNativeError::error().with_message("EBADF: closed socket").into());
    };
    event_loop::spawn_promise(
        ctx,
        async move {
            let len = data.len() as u32;
            let (err, res_ext, _, _) =
                std::rt::wasm::OverlappedBufferFuture::new(data, move |ov, ptr, _cap| unsafe {
                    std::abi::imports::write(ov, handle, ptr, len);
                })
                .await;
            if err != 0 {
                return Err(format!("socket write failed (errno {err})"));
            }
            Ok(res_ext as usize)
        },
        |n, _| Ok(JsValue::from(n as f64)),
        |msg, _| JsNativeError::error().with_message(msg).into(),
    )
}

fn net_close(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let id = args.get_or_undefined(0).to_u32(ctx)?;
    if let Some(ovs) = PENDING_OVS.with(|m| m.borrow_mut().remove(&id)) {
        for ov in ovs {
            if !ov.is_null() {
                unsafe {
                    std::abi::imports::cancel(ov);
                }
            }
        }
    }
    if let Some(handle) = remove_sock(id) {
        unsafe {
            std::abi::imports::handle_close(handle);
        }
    }
    Ok(JsValue::undefined())
}

pub fn build_net_object(ctx: &mut Context) -> JsObject {
    ObjectInitializer::new(ctx)
        .function(NativeFunction::from_fn_ptr(net_lookup_async), js_string!("lookup"), 1)
        .function(NativeFunction::from_fn_ptr(net_connect_async), js_string!("connect"), 2)
        .function(NativeFunction::from_fn_ptr(net_listen_async), js_string!("listen"), 2)
        .function(NativeFunction::from_fn_ptr(net_accept_async), js_string!("accept"), 1)
        .function(NativeFunction::from_fn_ptr(net_read_async), js_string!("read"), 2)
        .function(NativeFunction::from_fn_ptr(net_write_async), js_string!("write"), 2)
        .function(NativeFunction::from_fn_ptr(net_close), js_string!("close"), 1)
        .build()
}
