use ruzstd::frame_decoder::{BlockDecodingStrategy, FrameDecoder};
use ruzstd::io::Read;
use alloc::vec::Vec;

pub fn decompress(mut input: &[u8], output: &mut [u8]) -> Result<(), ()> {
    let mut decoder = FrameDecoder::new();
    decoder.init(&mut input).map_err(|_| ())?;
    
    let mut output_offset = 0;
    while !input.is_empty() {
        decoder.decode_blocks(&mut input, BlockDecodingStrategy::UptoBlocks(1)).map_err(|_| ())?;
        
        while decoder.can_collect() > 0 {
            if output_offset >= output.len() {
                return Err(());
            }
            let bytes_written = decoder.read(&mut output[output_offset..]).map_err(|_| ())?;
            if bytes_written == 0 {
                break;
            }
            output_offset += bytes_written;
        }
        
        if decoder.is_finished() {
            break;
        }
    }
    
    if output_offset != output.len() {
        return Err(());
    }
    Ok(())
}

#[cfg(target_family = "wasm")]
pub fn decompress_zstd_vec(mut input: &[u8]) -> Result<Vec<u8>, ()> {
    let mut out = Vec::new();
    let mut scratch = [0u8; 65536];
    while !input.is_empty() {
        let mut decoder = FrameDecoder::new();
        decoder.init(&mut input).map_err(|_| ())?;
        while !decoder.is_finished() {
            decoder
                .decode_blocks(&mut input, BlockDecodingStrategy::UptoBlocks(1))
                .map_err(|_| ())?;
            while decoder.can_collect() > 0 {
                let n = decoder.read(&mut scratch).map_err(|_| ())?;
                if n == 0 {
                    break;
                }
                out.extend_from_slice(&scratch[..n]);
            }
            if input.is_empty() && !decoder.is_finished() {
                break;
            }
        }
        while decoder.can_collect() > 0 {
            let n = decoder.read(&mut scratch).map_err(|_| ())?;
            if n == 0 {
                break;
            }
            out.extend_from_slice(&scratch[..n]);
        }
    }
    Ok(out)
}

#[cfg(target_family = "wasm")]
pub fn decompress_xz_vec(input: &[u8]) -> Result<Vec<u8>, ()> {
    use lzma_rust2::XzReader;
    let mut reader = XzReader::new(input, true);
    let mut out = Vec::new();
    let mut scratch = [0u8; 65536];
    loop {
        let n = lzma_rust2::Read::read(&mut reader, &mut scratch).map_err(|_| ())?;
        if n == 0 {
            break;
        }
        out.extend_from_slice(&scratch[..n]);
    }
    Ok(out)
}
