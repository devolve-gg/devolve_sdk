//! HTTP request encoders for room workers. Include this module in a guest
//! with the serde_json dependency (the alloc feature suffices for no_std).
extern crate alloc;
use alloc::{string::ToString, vec::Vec};
use serde_json::json;

/// Return bytes for the HTTP_REQUEST step output. Keep the bytes alive
/// until the next host call, as for any other guest output buffer.
pub fn get(id: u32, url: &str) -> Vec<u8> {
    json!({"id": id, "method": "GET", "url": url})
        .to_string()
        .into_bytes()
}

pub fn post(id: u32, url: &str, json_body: &str) -> Vec<u8> {
    with_body(id, "POST", url, json_body)
}

pub fn put(id: u32, url: &str, json_body: &str) -> Vec<u8> {
    with_body(id, "PUT", url, json_body)
}

fn with_body(id: u32, method: &str, url: &str, body: &str) -> Vec<u8> {
    json!({"id": id, "method": method, "url": url, "body": body})
        .to_string()
        .into_bytes()
}
