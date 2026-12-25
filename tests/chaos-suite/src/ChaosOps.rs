#![allow(non_snake_case)]

use std::time::Duration;

pub fn getPid() -> i64 {
    std::process::id() as i64
}

pub fn sleepMs(ms: i64) {
    if ms > 0 {
        std::thread::sleep(Duration::from_millis(ms as u64));
    }
}

pub fn sleepUs(us: i64) {
    if us > 0 {
        std::thread::sleep(Duration::from_micros(us as u64));
    }
}
