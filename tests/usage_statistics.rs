//! The program itself, with its usage statistics turned off in the
//! environment: it opens no connection for them, and it never has a crash
//! report to send. None of its requests leaves this computer: every one goes
//! to a proxy that writes down the host asked for and refuses.
//!
//! Linux only: there the saved state is files below the home given.
#![cfg(target_os = "linux")]

use std::collections::BTreeSet;
use std::io::{BufRead, BufReader, Write};
use std::net::TcpListener;
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const USAGE_STATISTICS_HOST: &str = "api-eu.mixpanel.com";

/// A proxy that refuses every connection and keeps the names of the hosts.
fn proxy() -> (String, Arc<Mutex<BTreeSet<String>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").expect("a local port");
    let address = format!("http://{}", listener.local_addr().unwrap());
    let hosts = Arc::new(Mutex::new(BTreeSet::new()));
    let seen = hosts.clone();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
            let mut line = String::new();
            let _ = BufReader::new(&stream).read_line(&mut line);
            // CONNECT host:port HTTP/1.1
            if let Some(host) = line.strip_prefix("CONNECT ") {
                let host = host.split([':', ' ']).next().unwrap_or_default();
                seen.lock().unwrap().insert(host.to_string());
            }
            let _ = stream.write_all(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n");
        }
    });
    (address, hosts)
}

/// The hosts the program asks for while it is open. Its interactive mode waits
/// for a line, so it lives as long as it takes: until `enough`, or `longest`.
/// A short command can end before its usage statistics leave.
fn hosts_of(
    environment: &[(&str, &str)],
    longest: Duration,
    enough: impl Fn(&BTreeSet<String>) -> bool,
) -> BTreeSet<String> {
    let home = std::env::temp_dir().join(format!("edamame-cli-usage-{}", std::process::id()));
    std::fs::create_dir_all(&home).expect("a directory of its own");
    let (proxy, hosts) = proxy();
    let mut child = Command::new(env!("CARGO_BIN_EXE_edamame_cli"))
        .arg("interactive")
        .env_clear()
        .env("PATH", std::env::var_os("PATH").unwrap_or_default())
        .env("HOME", &home)
        .env("XDG_CONFIG_HOME", home.join("config"))
        .env("XDG_DATA_HOME", home.join("data"))
        .env("XDG_STATE_HOME", home.join("state"))
        .env("HTTPS_PROXY", &proxy)
        .env("https_proxy", &proxy)
        .envs(environment.iter().copied())
        .current_dir(&home)
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("the program starts");
    let until = Instant::now() + longest;
    while Instant::now() < until && !enough(&hosts.lock().unwrap()) {
        std::thread::sleep(Duration::from_millis(50));
    }
    let mut stdin = child.stdin.take().expect("its input");
    stdin.write_all(b"exit\n").expect("the program still reads");
    let status = child.wait().expect("the program ends");
    let _ = std::fs::remove_dir_all(&home);
    assert_eq!(status.code(), Some(0));
    let hosts = hosts.lock().unwrap();
    hosts.clone()
}

#[test]
fn the_program_sends_no_usage_statistics_when_its_environment_turns_them_off() {
    let sent = |hosts: &BTreeSet<String>| hosts.contains(USAGE_STATISTICS_HOST);
    let start = Instant::now();
    let plain = hosts_of(&[], Duration::from_secs(60), sent);
    assert!(sent(&plain), "{plain:?}");
    // Open for longer than the first run needed to send its own.
    let longer = start.elapsed() * 2 + Duration::from_secs(3);
    let off = hosts_of(&[("EDAMAME_USAGE_STATISTICS", "off")], longer, sent);
    assert!(!sent(&off), "{off:?}");
    for hosts in [plain, off] {
        assert!(
            !hosts.iter().any(|host| host.contains("sentry")),
            "{hosts:?}"
        );
    }
}
