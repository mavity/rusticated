use aes_gcm::{
    Aes128Gcm, Aes256Gcm, KeyInit,
    aead::{AeadInPlace, Nonce, Tag},
};
use boa_engine::{
    Context, JsArgs, JsNativeError, JsObject, JsResult, JsValue, NativeFunction, js_string,
    object::{
        ObjectInitializer,
        builtins::{JsArrayBuffer, JsUint8Array},
    },
};
use hmac::{Hmac, Mac};
use md5::Md5;
use sha1::Sha1;
use sha2::{Digest, Sha256, Sha384, Sha512};

pub(crate) fn extract_bytes(val: &JsValue, ctx: &mut Context) -> JsResult<Vec<u8>> {
    if let Some(obj) = val.as_object() {
        if let Ok(arr) = JsUint8Array::from_object(obj.clone()) {
            let offset = arr.byte_offset(ctx)?;
            let len = arr.byte_length(ctx)?;
            if let Ok(buf_val) = arr.buffer(ctx)
                && let Some(buf_obj) = buf_val.as_object()
                && let Ok(ab) = JsArrayBuffer::from_object(buf_obj.clone())
                && let Some(data) = ab.data()
                && let Some(slice) = data.get(offset..offset.saturating_add(len))
            {
                return Ok(slice.to_vec());
            }
            let mut out = Vec::with_capacity(len);
            for i in 0..len {
                out.push(arr.get(i, ctx)?.to_u32(ctx)? as u8);
            }
            return Ok(out);
        }
    }
    Ok(val.to_string(ctx)?.to_std_string_escaped().into_bytes())
}

fn utf8_decode(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let val = args.get_or_undefined(0);
    let ignore_bom = args.get(1).is_some_and(|v| v.to_boolean());
    if let Some(obj) = val.as_object() {
        if let Ok(arr) = JsUint8Array::from_object(obj.clone()) {
            let offset = arr.byte_offset(ctx)?;
            let len = arr.byte_length(ctx)?;
            if let Ok(buf_val) = arr.buffer(ctx)
                && let Some(buf_obj) = buf_val.as_object()
                && let Ok(ab) = JsArrayBuffer::from_object(buf_obj.clone())
                && let Some(data) = ab.data()
                && let Some(mut slice) = data.get(offset..offset.saturating_add(len))
            {
                if !ignore_bom && slice.starts_with(&[0xEF, 0xBB, 0xBF]) {
                    slice = &slice[3..];
                }
                let s = String::from_utf8_lossy(slice);
                return Ok(JsValue::from(js_string!(s.as_ref())));
            }
        }
    }
    let bytes = extract_bytes(val, ctx)?;
    let slice = if !ignore_bom && bytes.starts_with(&[0xEF, 0xBB, 0xBF]) {
        &bytes[3..]
    } else {
        &bytes[..]
    };
    let s = String::from_utf8_lossy(slice);
    Ok(JsValue::from(js_string!(s.as_ref())))
}

fn norm_alg(s: &str) -> String {
    s.to_ascii_lowercase().replace('-', "")
}

// ── Crypto ───────────────────────────────────────────────────────────────────

fn crypto_random_bytes(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let len = args.get_or_undefined(0).to_u32(ctx)? as usize;
    let mut buf = vec![0u8; len];
    if len > 0 {
        unsafe {
            std::abi::imports::get_random(buf.as_mut_ptr(), len as u32);
        }
    }
    Ok(JsUint8Array::from_iter(buf, ctx)?.into())
}

fn crypto_hash(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let alg = norm_alg(&args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped());
    let data = extract_bytes(args.get_or_undefined(1), ctx)?;
    let out: Vec<u8> = match alg.as_str() {
        "sha256" => Sha256::digest(&data).to_vec(),
        "sha384" => Sha384::digest(&data).to_vec(),
        "sha512" => Sha512::digest(&data).to_vec(),
        "sha1" => Sha1::digest(&data).to_vec(),
        "md5" => Md5::digest(&data).to_vec(),
        _ => {
            return Err(JsNativeError::error()
                .with_message(format!("Digest method not supported: {alg}"))
                .into());
        }
    };
    Ok(JsUint8Array::from_iter(out, ctx)?.into())
}

fn crypto_hmac(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let alg = norm_alg(&args.get_or_undefined(0).to_string(ctx)?.to_std_string_escaped());
    let key = extract_bytes(args.get_or_undefined(1), ctx)?;
    let data = extract_bytes(args.get_or_undefined(2), ctx)?;
    let out: Vec<u8> = match alg.as_str() {
        "sha256" => {
            let mut m = <Hmac<Sha256> as Mac>::new_from_slice(&key)
                .map_err(|e| JsNativeError::error().with_message(format!("hmac: {e}")))?;
            m.update(&data);
            m.finalize().into_bytes().to_vec()
        }
        "sha384" => {
            let mut m = <Hmac<Sha384> as Mac>::new_from_slice(&key)
                .map_err(|e| JsNativeError::error().with_message(format!("hmac: {e}")))?;
            m.update(&data);
            m.finalize().into_bytes().to_vec()
        }
        "sha512" => {
            let mut m = <Hmac<Sha512> as Mac>::new_from_slice(&key)
                .map_err(|e| JsNativeError::error().with_message(format!("hmac: {e}")))?;
            m.update(&data);
            m.finalize().into_bytes().to_vec()
        }
        "sha1" => {
            let mut m = <Hmac<Sha1> as Mac>::new_from_slice(&key)
                .map_err(|e| JsNativeError::error().with_message(format!("hmac: {e}")))?;
            m.update(&data);
            m.finalize().into_bytes().to_vec()
        }
        "md5" => {
            let mut m = <Hmac<Md5> as Mac>::new_from_slice(&key)
                .map_err(|e| JsNativeError::error().with_message(format!("hmac: {e}")))?;
            m.update(&data);
            m.finalize().into_bytes().to_vec()
        }
        _ => {
            return Err(JsNativeError::error()
                .with_message(format!("HMAC digest not supported: {alg}"))
                .into());
        }
    };
    Ok(JsUint8Array::from_iter(out, ctx)?.into())
}

fn crypto_pbkdf2(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let pass = extract_bytes(args.get_or_undefined(0), ctx)?;
    let salt = extract_bytes(args.get_or_undefined(1), ctx)?;
    let iters = args.get_or_undefined(2).to_u32(ctx)?;
    let keylen = args.get_or_undefined(3).to_u32(ctx)? as usize;
    let alg = norm_alg(&args.get_or_undefined(4).to_string(ctx)?.to_std_string_escaped());
    let mut out = vec![0u8; keylen];
    match alg.as_str() {
        "sha256" => pbkdf2::pbkdf2_hmac::<Sha256>(&pass, &salt, iters, &mut out),
        "sha384" => pbkdf2::pbkdf2_hmac::<Sha384>(&pass, &salt, iters, &mut out),
        "sha512" => pbkdf2::pbkdf2_hmac::<Sha512>(&pass, &salt, iters, &mut out),
        "sha1" => pbkdf2::pbkdf2_hmac::<Sha1>(&pass, &salt, iters, &mut out),
        _ => {
            return Err(JsNativeError::error()
                .with_message(format!("PBKDF2 digest not supported: {alg}"))
                .into());
        }
    }
    Ok(JsUint8Array::from_iter(out, ctx)?.into())
}

fn crypto_aes_gcm_encrypt(
    _this: &JsValue,
    args: &[JsValue],
    ctx: &mut Context,
) -> JsResult<JsValue> {
    let key = extract_bytes(args.get_or_undefined(0), ctx)?;
    let iv = extract_bytes(args.get_or_undefined(1), ctx)?;
    let mut buf = extract_bytes(args.get_or_undefined(2), ctx)?;
    let aad = if args.get(3).is_some_and(|v| !v.is_null_or_undefined()) {
        extract_bytes(args.get_or_undefined(3), ctx)?
    } else {
        Vec::new()
    };
    if iv.len() != 12 {
        return Err(JsNativeError::range()
            .with_message("AES-GCM IV must be 12 bytes")
            .into());
    }
    let nonce = Nonce::<Aes256Gcm>::from_slice(&iv);
    let tag: Vec<u8> = match key.len() {
        16 => {
            let cipher = Aes128Gcm::new_from_slice(&key)
                .map_err(|_| JsNativeError::error().with_message("invalid AES-128 key"))?;
            cipher
                .encrypt_in_place_detached(nonce, &aad, &mut buf)
                .map_err(|_| JsNativeError::error().with_message("AES-128-GCM encrypt failed"))?
                .to_vec()
        }
        32 => {
            let cipher = Aes256Gcm::new_from_slice(&key)
                .map_err(|_| JsNativeError::error().with_message("invalid AES-256 key"))?;
            cipher
                .encrypt_in_place_detached(nonce, &aad, &mut buf)
                .map_err(|_| JsNativeError::error().with_message("AES-256-GCM encrypt failed"))?
                .to_vec()
        }
        _ => {
            return Err(JsNativeError::range()
                .with_message("AES-GCM key must be 16 or 32 bytes")
                .into());
        }
    };
    buf.extend_from_slice(&tag);
    Ok(JsUint8Array::from_iter(buf, ctx)?.into())
}

fn crypto_aes_gcm_decrypt(
    _this: &JsValue,
    args: &[JsValue],
    ctx: &mut Context,
) -> JsResult<JsValue> {
    let key = extract_bytes(args.get_or_undefined(0), ctx)?;
    let iv = extract_bytes(args.get_or_undefined(1), ctx)?;
    let ct_and_tag = extract_bytes(args.get_or_undefined(2), ctx)?;
    let aad = if args.get(3).is_some_and(|v| !v.is_null_or_undefined()) {
        extract_bytes(args.get_or_undefined(3), ctx)?
    } else {
        Vec::new()
    };
    if iv.len() != 12 || ct_and_tag.len() < 16 {
        return Err(JsNativeError::error()
            .with_message("AES-GCM invalid IV or ciphertext")
            .into());
    }
    let split = ct_and_tag.len() - 16;
    let mut buf = ct_and_tag[..split].to_vec();
    let tag = Tag::<Aes256Gcm>::from_slice(&ct_and_tag[split..]);
    let nonce = Nonce::<Aes256Gcm>::from_slice(&iv);
    match key.len() {
        16 => {
            let cipher = Aes128Gcm::new_from_slice(&key)
                .map_err(|_| JsNativeError::error().with_message("invalid AES-128 key"))?;
            cipher
                .decrypt_in_place_detached(nonce, &aad, &mut buf, tag)
                .map_err(|_| JsNativeError::error().with_message("Unsupported state or unable to authenticate data"))?;
        }
        32 => {
            let cipher = Aes256Gcm::new_from_slice(&key)
                .map_err(|_| JsNativeError::error().with_message("invalid AES-256 key"))?;
            cipher
                .decrypt_in_place_detached(nonce, &aad, &mut buf, tag)
                .map_err(|_| JsNativeError::error().with_message("Unsupported state or unable to authenticate data"))?;
        }
        _ => {
            return Err(JsNativeError::range()
                .with_message("AES-GCM key must be 16 or 32 bytes")
                .into());
        }
    }
    Ok(JsUint8Array::from_iter(buf, ctx)?.into())
}

fn crypto_timing_safe_equal(
    _this: &JsValue,
    args: &[JsValue],
    ctx: &mut Context,
) -> JsResult<JsValue> {
    let a = extract_bytes(args.get_or_undefined(0), ctx)?;
    let b = extract_bytes(args.get_or_undefined(1), ctx)?;
    if a.len() != b.len() {
        return Err(JsNativeError::range()
            .with_message("Input buffers must have the same byte length")
            .into());
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    Ok(JsValue::from(diff == 0))
}

// ── Zlib / Gzip (pure-Rust miniz_oxide + IEEE CRC32) ─────────────────────────

fn crc32_ieee(data: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &b in data {
        crc ^= u32::from(b);
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    !crc
}

fn zlib_deflate_raw(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let data = extract_bytes(args.get_or_undefined(0), ctx)?;
    let out = miniz_oxide::deflate::compress_to_vec(&data, 6);
    Ok(JsUint8Array::from_iter(out, ctx)?.into())
}

fn zlib_inflate_raw(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let data = extract_bytes(args.get_or_undefined(0), ctx)?;
    let out = miniz_oxide::inflate::decompress_to_vec(&data)
        .map_err(|e| JsNativeError::error().with_message(format!("inflateRaw failed: {e:?}")))?;
    Ok(JsUint8Array::from_iter(out, ctx)?.into())
}

fn zlib_deflate(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let data = extract_bytes(args.get_or_undefined(0), ctx)?;
    let out = miniz_oxide::deflate::compress_to_vec_zlib(&data, 6);
    Ok(JsUint8Array::from_iter(out, ctx)?.into())
}

fn zlib_inflate(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let data = extract_bytes(args.get_or_undefined(0), ctx)?;
    let out = miniz_oxide::inflate::decompress_to_vec_zlib(&data)
        .map_err(|e| JsNativeError::error().with_message(format!("inflate failed: {e:?}")))?;
    Ok(JsUint8Array::from_iter(out, ctx)?.into())
}

fn zlib_gzip(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let data = extract_bytes(args.get_or_undefined(0), ctx)?;
    let compressed = miniz_oxide::deflate::compress_to_vec(&data, 6);
    let mut out = Vec::with_capacity(10 + compressed.len() + 8);
    out.extend_from_slice(&[0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xFF]);
    out.extend_from_slice(&compressed);
    out.extend_from_slice(&crc32_ieee(&data).to_le_bytes());
    out.extend_from_slice(&(data.len() as u32).to_le_bytes());
    Ok(JsUint8Array::from_iter(out, ctx)?.into())
}

fn zlib_gunzip(_this: &JsValue, args: &[JsValue], ctx: &mut Context) -> JsResult<JsValue> {
    let data = extract_bytes(args.get_or_undefined(0), ctx)?;
    if data.len() < 18 || data[0] != 0x1F || data[1] != 0x8B || data[2] != 0x08 {
        return Err(JsNativeError::error()
            .with_message("gunzip: incorrect header check")
            .into());
    }
    let flg = data[3];
    let mut pos = 10usize;
    if (flg & 0x04) != 0 {
        if pos + 2 > data.len() {
            return Err(JsNativeError::error().with_message("gunzip: truncated FEXTRA").into());
        }
        let xlen = u16::from_le_bytes([data[pos], data[pos + 1]]) as usize;
        pos += 2 + xlen;
    }
    if (flg & 0x08) != 0 {
        while pos < data.len() && data[pos] != 0 {
            pos += 1;
        }
        pos += 1;
    }
    if (flg & 0x10) != 0 {
        while pos < data.len() && data[pos] != 0 {
            pos += 1;
        }
        pos += 1;
    }
    if (flg & 0x02) != 0 {
        pos += 2;
    }
    if pos + 8 > data.len() {
        return Err(JsNativeError::error().with_message("gunzip: truncated payload").into());
    }
    let payload = &data[pos..data.len() - 8];
    let out = miniz_oxide::inflate::decompress_to_vec(payload)
        .map_err(|e| JsNativeError::error().with_message(format!("gunzip failed: {e:?}")))?;
    let expected_crc = u32::from_le_bytes([
        data[data.len() - 8],
        data[data.len() - 7],
        data[data.len() - 6],
        data[data.len() - 5],
    ]);
    if crc32_ieee(&out) != expected_crc {
        return Err(JsNativeError::error()
            .with_message("gunzip: incorrect data check (CRC32 mismatch)")
            .into());
    }
    Ok(JsUint8Array::from_iter(out, ctx)?.into())
}

pub fn build_crypto_and_zlib(ctx: &mut Context) -> (JsObject, JsObject) {
    let crypto_obj = ObjectInitializer::new(ctx)
        .function(NativeFunction::from_fn_ptr(crypto_random_bytes), js_string!("randomBytes"), 1)
        .function(NativeFunction::from_fn_ptr(crypto_hash), js_string!("hash"), 2)
        .function(NativeFunction::from_fn_ptr(crypto_hmac), js_string!("hmac"), 3)
        .function(NativeFunction::from_fn_ptr(crypto_pbkdf2), js_string!("pbkdf2"), 5)
        .function(NativeFunction::from_fn_ptr(crypto_aes_gcm_encrypt), js_string!("aesGcmEncrypt"), 4)
        .function(NativeFunction::from_fn_ptr(crypto_aes_gcm_decrypt), js_string!("aesGcmDecrypt"), 4)
        .function(NativeFunction::from_fn_ptr(crypto_timing_safe_equal), js_string!("timingSafeEqual"), 2)
        .build();

    let zlib_obj = ObjectInitializer::new(ctx)
        .function(NativeFunction::from_fn_ptr(zlib_deflate_raw), js_string!("deflateRaw"), 1)
        .function(NativeFunction::from_fn_ptr(zlib_inflate_raw), js_string!("inflateRaw"), 1)
        .function(NativeFunction::from_fn_ptr(zlib_deflate), js_string!("deflate"), 1)
        .function(NativeFunction::from_fn_ptr(zlib_inflate), js_string!("inflate"), 1)
        .function(NativeFunction::from_fn_ptr(zlib_gzip), js_string!("gzip"), 1)
        .function(NativeFunction::from_fn_ptr(zlib_gunzip), js_string!("gunzip"), 1)
        .function(NativeFunction::from_fn_ptr(utf8_decode), js_string!("utf8Decode"), 2)
        .build();

    (crypto_obj, zlib_obj)
}
