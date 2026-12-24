#![allow(non_snake_case)]

pub fn formatLine(orderId: &str, digest: &str, totalCents: i64) -> String {
    format!("[order] id={} hash={} total={}c", orderId, digest, totalCents)
}
