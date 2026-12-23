#![allow(non_snake_case)]

pub fn rustBadge(req: &str, pid: i64) -> String {
    format!("rust-verified[{req}@php:{pid}]")
}
