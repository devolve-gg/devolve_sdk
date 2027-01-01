#![cfg(target_os = "linux")]

#[path = "../src/sandbox.rs"]
mod sandbox;

use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use std::{
    io::{Read, Write},
    os::unix::net::UnixStream,
    process::{Command, Stdio},
};

#[test]
fn native_access_is_denied() {
    // Never apply a process-wide filter to the parent test runner.
    if std::env::var_os("DEVOLVE_TEST_FILTER_CHILD").is_none() {
        let output = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "native_access_is_denied", "--nocapture"])
            .env("DEVOLVE_TEST_FILTER_CHILD", "1")
            .output()
            .unwrap();
        assert!(output.status.success(), "{output:?}");
        assert!(String::from_utf8_lossy(&output.stdout).contains("verified restrictions"));
        return;
    }
    let inherited = std::fs::File::open("/proc/self/status").unwrap();
    // Give away ownership before the sandbox closes the descriptor.
    let fd = std::os::fd::IntoRawFd::into_raw_fd(inherited);
    sandbox::install().unwrap();
    // SAFETY: read into a live byte. The closed fd must be invalid.
    let mut byte = 0u8;
    assert_eq!(
        unsafe { libc::read(fd, (&mut byte as *mut u8).cast(), 1) },
        -1
    );
    assert_eq!(
        std::io::Error::last_os_error().raw_os_error(),
        Some(libc::EBADF)
    );
    for error in [
        std::fs::File::open("/proc/self/status").unwrap_err(),
        std::net::UdpSocket::bind("127.0.0.1:0").unwrap_err(),
        std::net::TcpListener::bind("[::1]:0").unwrap_err(),
        UnixStream::pair().unwrap_err(),
        Command::new("/bin/true").spawn().unwrap_err(),
    ] {
        assert_eq!(error.raw_os_error(), Some(libc::EPERM));
    }
    println!("verified restrictions");
}

#[test]
fn restricted_host_compiles_and_runs_a_real_http_step() {
    let mut child = Command::new(env!("CARGO_BIN_EXE_devolve-wasm-host"))
        .env_clear()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = child.stdout.take().unwrap();
    let mut exchange = |kind: u8, bytes: &[u8]| {
        input
            .write_all(&(bytes.len() as u32).to_le_bytes())
            .unwrap();
        input.write_all(&[kind]).unwrap();
        input.write_all(bytes).unwrap();
        let mut header = [0; 5];
        output.read_exact(&mut header).unwrap();
        let mut reply = vec![0; u32::from_le_bytes(header[..4].try_into().unwrap()) as usize];
        output.read_exact(&mut reply).unwrap();
        reply
    };
    let sandbox: Value = serde_json::from_slice(&exchange(1, br#"{"type":"sandbox"}"#)).unwrap();
    assert_eq!(sandbox["value"], sandbox::PROFILE);
    let request = json!({
        "type": "open-instance", "instance": 1,
        "module": STANDARD.encode(include_bytes!("../../test/fixtures/http.wasm")),
        "http": [["GET", "https://api.example.org/"]]
    });
    let reply: Value =
        serde_json::from_slice(&exchange(1, request.to_string().as_bytes())).unwrap();
    assert_eq!(reply["type"], "result", "{reply}");
    let mut step = [0; 24];
    step[0] = 1;
    step[16] = 1;
    step[17] = 1;
    let result = exchange(2, &step);
    assert_eq!(result[1], 0, "{result:?}");
    assert_eq!(result[0], 32);
    let call: Value = serde_json::from_slice(&result[36..]).unwrap();
    assert_eq!(call, json!({"id": 7, "rule": 0, "body": null}));
    drop(input);
    assert!(child.wait().unwrap().success());
}
