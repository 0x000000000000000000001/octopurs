#![allow(non_snake_case)]

pub struct PngInfo {
    pub validMagic: bool,
    pub width: i64,
    pub height: i64,
    pub bitDepth: i64,
    pub chunkCount: i64,
}

fn decode_hex(s: &str) -> Vec<u8> {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len() / 2);
    let nib = |c: u8| match c {
        b'0'..=b'9' => c - b'0',
        b'a'..=b'f' => c - b'a' + 10,
        b'A'..=b'F' => c - b'A' + 10,
        _ => 0,
    };
    let mut i = 0;
    while i + 1 < b.len() {
        out.push((nib(b[i]) << 4) | nib(b[i + 1]));
        i += 2;
    }
    out
}

pub fn rustInspectPngHexImpl(pngHex: &str) -> PngInfo {
    let data = decode_hex(pngHex);
    const MAGIC: [u8; 8] = [0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a];
    if data.len() < 33 || data[0..8] != MAGIC {
        return PngInfo {
            validMagic: false,
            width: 0,
            height: 0,
            bitDepth: 0,
            chunkCount: 0,
        };
    }
    let width = u32::from_be_bytes([data[16], data[17], data[18], data[19]]) as i64;
    let height = u32::from_be_bytes([data[20], data[21], data[22], data[23]]) as i64;
    let bit_depth = data[24] as i64;

    let mut pos = 8usize;
    let mut chunks = 0i64;
    while pos + 12 <= data.len() {
        let len = u32::from_be_bytes([data[pos], data[pos + 1], data[pos + 2], data[pos + 3]]) as usize;
        chunks += 1;
        pos = pos.saturating_add(12 + len);
    }

    PngInfo {
        validMagic: true,
        width,
        height,
        bitDepth: bit_depth,
        chunkCount: chunks,
    }
}
