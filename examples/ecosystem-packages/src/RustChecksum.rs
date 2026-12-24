#![allow(non_snake_case)]

pub fn crc32Hex(input: &str) -> String {
    format!("0x{:08x}", crc32fast::hash(input.as_bytes()))
}
