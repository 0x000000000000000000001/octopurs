#![allow(non_snake_case)]

pub fn fnv1a32(data: &[u8]) -> i64 {
    let mut h: u32 = 0x811c_9dc5;
    for &b in data {
        h ^= b as u32;
        h = h.wrapping_mul(0x0100_0193);
    }
    (h & 0x7fff_ffff) as i64
}

pub fn xorChecksum(mask: i64, data: &[u8]) -> i64 {
    let m = (mask & 0xff) as u8;
    data.iter().fold(0i64, |acc, &b| (acc + ((b ^ m) as i64)) & 0x7fff_ffff)
}
