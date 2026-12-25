#![allow(non_snake_case)]

pub fn makeOverflowBytes(n: i64, seed: i64) -> Vec<u8> {
    let len = n.max(0) as usize;
    let mut out = Vec::with_capacity(len);
    for i in 0..len {
        out.push(((i as i64 + seed) & 0xff) as u8);
    }
    out
}
