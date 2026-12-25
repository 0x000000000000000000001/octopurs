#![allow(non_snake_case)]

pub fn getPid() -> i64 {
    std::process::id() as i64
}
