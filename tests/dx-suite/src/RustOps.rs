#![allow(non_snake_case)]

pub fn xorAndChecksum(mask: i64, data: &[u8]) -> i64 {
    let m = (mask & 0xff) as u8;
    let mut acc: i64 = 0;
    for &b in data {
        acc = (acc + ((b ^ m) as i64)) & 0x7fff_ffff;
    }
    acc
}

pub fn reverseAndChecksum(data: &[u8]) -> i64 {
    let mut acc: i64 = 0;
    for (i, &b) in data.iter().rev().enumerate() {
        acc = (acc + ((b as i64) * ((i as i64 % 7) + 1))) & 0x7fff_ffff;
    }
    acc
}
