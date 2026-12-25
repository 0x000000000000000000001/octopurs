#![allow(non_snake_case)]

pub fn makePatternBytes(n: i64, seed: i64) -> Vec<u8> {
    if n <= 0 {
        return Vec::new();
    }
    let len = n as usize;
    let mut out = Vec::with_capacity(len);
    let mut st: u32 = (seed as u32) ^ 0x9e37_79b9;
    if st == 0 {
        st = 0x1234_5678;
    }
    for i in 0..len {
        st ^= st << 13;
        st ^= st >> 17;
        st ^= st << 5;
        out.push((st ^ (i as u32)) as u8);
    }
    out
}
