//! Exercise the real CLI parser, reachability probe, framing and tool dispatch.
//! Each invocation owns a short, private socket, independent of the app.
use super::*;

use serde_json::json;
use std::{
    fs,
    io::{BufRead, BufReader, Read, Write},
    os::unix::{
        fs::DirBuilderExt,
        net::{UnixListener, UnixStream},
    },
    path::PathBuf,
    sync::atomic::{AtomicUsize, Ordering},
    time::Instant,
};

struct Socket(PathBuf);

impl Socket {
    fn new() -> Self {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let nonce = NEXT.fetch_add(1, Ordering::Relaxed);
        let name = format!("ac{:x}-{nonce:x}", std::process::id());
        let dir = std::env::temp_dir().join(&name);
        // Long macOS runner paths may not fit in sockaddr_un.sun_path.
        #[cfg(target_os = "macos")]
        let dir = if dir.join("s").as_os_str().len() >= 104 {
            PathBuf::from("/private/tmp").join(name)
        } else {
            dir
        };
        fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
        Self(dir.join("s"))
    }

    fn parse(&self, args: &[&str]) -> Cli {
        let cli = Cli::try_parse_from(
            ["aetower", "--socket", self.0.to_str().unwrap()]
                .into_iter()
                .chain(args.iter().copied()),
        )
        .unwrap();
        assert_eq!(cli.socket.as_ref(), Some(&self.0));
        cli
    }
}

impl Drop for Socket {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
        let _ = fs::remove_dir(self.0.parent().unwrap());
    }
}

struct Exchange {
    method: &'static str,
    params: Value,
    response: Value,
}

fn tool(name: &str, arguments: Value, result: Value) -> Exchange {
    Exchange {
        method: "tools/call",
        params: json!({"name": name, "arguments": arguments}),
        response: json!({"result": result}),
    }
}

fn read(name: &str, payload: Value) -> Exchange {
    tool(name, json!({}), json!({"structuredContent": payload}))
}

fn failure(name: &str) -> Exchange {
    tool(
        name,
        json!({}),
        json!({"isError": true, "content": [{"type":"text", "text":"unavailable"}]}),
    )
}

// A reachability probe connects and immediately hangs up. Darwin rejects
// SO_RCVTIMEO on that closed peer. Wait for data or EOF without consuming
// the start of the actual request or blocking indefinitely on an idle peer.
fn request_reader(
    stream: &UnixStream,
    deadline: Instant,
) -> io::Result<Option<BufReader<&UnixStream>>> {
    stream.set_nonblocking(true)?;
    let mut input = BufReader::new(stream);
    loop {
        match input.fill_buf() {
            Ok([]) => return Ok(None),
            Ok(_) => break,
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
                ) =>
            {
                if Instant::now() >= deadline {
                    return Err(io::ErrorKind::TimedOut.into());
                }
                thread::sleep(Duration::from_millis(1));
            }
            Err(error) => return Err(error),
        }
    }
    stream.set_nonblocking(false)?;
    let timeout = Some(Duration::from_secs(2));
    stream.set_read_timeout(timeout)?;
    stream.set_write_timeout(timeout)?;
    Ok(Some(input))
}

#[test]
fn disconnected_probe_and_idle_peer_are_distinct() {
    let (server, peer) = UnixStream::pair().unwrap();
    drop(peer);
    assert!(request_reader(&server, Instant::now()).unwrap().is_none());

    let (server, _peer) = UnixStream::pair().unwrap();
    let error = request_reader(&server, Instant::now()).unwrap_err();
    assert_eq!(error.kind(), io::ErrorKind::TimedOut);
}

#[test]
fn request_probe_preserves_buffered_frame_bytes() {
    let (server, mut peer) = UnixStream::pair().unwrap();
    let frame = b"Content-Length: 2\r\n\r\n{}";
    peer.write_all(frame).unwrap();
    let mut reader = request_reader(&server, Instant::now() + Duration::from_secs(2))
        .unwrap()
        .unwrap();
    let mut actual = vec![0; frame.len()];
    reader.read_exact(&mut actual).unwrap();
    assert_eq!(actual, frame);
}

fn dispatch(args: &[&str], exchanges: &[Exchange]) -> i32 {
    let socket = Socket::new();
    let cli = socket.parse(args);
    let listener = UnixListener::bind(&socket.0).unwrap();
    listener.set_nonblocking(true).unwrap();
    let client = thread::spawn(move || run(cli));
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut pending = exchanges.iter();
    while !client.is_finished() {
        assert!(Instant::now() < deadline, "timed out dispatching {args:?}");
        let mut stream = match listener.accept() {
            Ok((stream, _)) => stream,
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(1));
                continue;
            }
            Err(error) => panic!("accept {args:?}: {error}"),
        };
        let Some(mut input) = request_reader(&stream, deadline).unwrap() else {
            continue;
        };
        let mut header = String::new();
        input.read_line(&mut header).unwrap();
        let exchange = pending.next().expect("unexpected MCP request");
        let length: usize = header
            .trim()
            .strip_prefix("Content-Length: ")
            .unwrap()
            .parse()
            .unwrap();
        assert!(length < 16 * 1024);
        header.clear();
        input.read_line(&mut header).unwrap();
        assert_eq!(header, "\r\n");
        let mut body = vec![0; length];
        input.read_exact(&mut body).unwrap();
        let request: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(
            request,
            json!({
                "jsonrpc": "2.0", "id": 1, "method": exchange.method, "params": exchange.params
            }),
            "{args:?}"
        );

        let mut response = exchange.response.clone();
        response["jsonrpc"] = json!("2.0");
        response["id"] = request["id"].clone();
        let body = serde_json::to_vec(&response).unwrap();
        write!(stream, "Content-Length: {}\r\n\r\n", body.len()).unwrap();
        stream.write_all(&body).unwrap();
    }
    let status = client.join().expect("CLI dispatch panicked");
    assert_eq!(pending.len(), 0, "missing MCP request for {args:?}");
    status
}

#[test]
fn top_sends_requested_count_within_the_published_bounds() {
    for (args, count) in [
        (&["top"][..], 10),
        (&["top", "--limit", "2", "--json"], 2),
        (&["top", "--limit", "0"], 1),
        (&["top", "--limit", "70"], 50),
    ] {
        let response = tool(
            "aetower_host_summary",
            json!({"top_entities": count}),
            json!({"structuredContent":{"top_entities":[]}}),
        );
        assert_eq!(dispatch(args, &[response]), exit::OK);
    }
}

#[test]
fn read_verbs_keep_repo_limits_local() {
    for (args, name, payload) in [
        (
            &["findings"][..],
            "aetower_top_findings",
            json!({"findings":[{"title":"pressure"}]}),
        ),
        (
            &["host"],
            "aetower_host_summary",
            json!({"host":{"cpu_percent":17.5}}),
        ),
        (
            &["repos", "--limit", "1"],
            "aetower_repository_inventory",
            json!({"repository_inventory":[{"repo_name":"work"}]}),
        ),
    ] {
        assert_eq!(dispatch(args, &[read(name, payload)]), exit::OK);
    }
    assert_eq!(
        dispatch(
            &["host", "--json"],
            &[read("aetower_host_summary", json!({"sequence":8}))]
        ),
        exit::OK
    );
}

#[test]
fn storage_requests_distinguish_cached_reads_from_background_refresh() {
    for (args, refresh, mode) in [
        (&["storage"][..], false, "fast_changed_only"),
        (&["storage", "--refresh"], true, "fast_changed_only"),
        (
            &[
                "--json",
                "storage",
                "--refresh",
                "--refresh-mode",
                "forensic_verified",
            ],
            true,
            "forensic_verified",
        ),
    ] {
        let call = tool(
            "aetower_storage_situation",
            json!({"refresh":refresh,"refresh_mode":mode}),
            json!({"structuredContent":{"summary":{"item_count":7}}}),
        );
        assert_eq!(dispatch(args, &[call]), exit::OK);
    }
}

#[test]
fn call_preserves_json_types_and_splits_only_the_first_equals_sign() {
    let args = [
        "call",
        "fixture",
        "--arg",
        "count=3",
        "--arg",
        "enabled=true",
        "--arg",
        "tags=[1,2]",
        "--arg",
        r#"filter={"key":"α"}"#,
        "--arg",
        "path=a=b",
        "--arg",
        "missing=null",
        "--arg",
        "empty=",
    ];
    let expected = json!({"count":3, "enabled":true, "tags":[1,2], "filter":{"key":"α"},
        "path":"a=b", "missing":null, "empty":""});
    let call = tool("fixture", expected, json!({"structuredContent":[1,2]}));
    assert_eq!(dispatch(&args, &[call]), exit::OK);
    assert_eq!(
        dispatch(
            &["--json", "call", "fixture"],
            &[read("fixture", json!({"ok":true}))]
        ),
        exit::OK
    );
    assert_eq!(
        dispatch(&["call", "fixture", "--arg", "invalid"], &[]),
        exit::LOCAL
    );
}

#[test]
fn tools_uses_the_list_method_and_reports_protocol_errors() {
    let list = |response| Exchange {
        method: "tools/list",
        params: json!({}),
        response,
    };
    let result = json!({"result":{"tools":[{"name":"fixture","description":"Example"}]}});
    for args in [&["tools"][..], &["--json", "tools"]] {
        assert_eq!(dispatch(args, &[list(result.clone())]), exit::OK);
    }
    let error = json!({"error":{"code":-32601,"message":"unknown method"}});
    assert_eq!(dispatch(&["tools"], &[list(error)]), exit::TOOL_ERROR);
}

#[test]
fn alert_gate_uses_structured_severity_once_even_with_watch() {
    let name = "aetower_host_alerts";
    let warning = json!({"alerts":[{"severity":"Warning"}]});
    let response = tool(
        name,
        json!({}),
        json!({
            "content":[{"type":"text","text":"{\"alerts\":[]}"}],
            "structuredContent":warning
        }),
    );
    assert_eq!(
        dispatch(
            &["alerts", "--fail-on-warn", "--watch", "0", "--json"],
            &[response]
        ),
        exit::ALERT
    );
    assert_eq!(dispatch(&["alerts"], &[read(name, warning)]), exit::OK);
    let info = read(name, json!({"alerts":[{"severity":"info"}]}));
    assert_eq!(dispatch(&["alerts", "--fail-on-warn"], &[info]), exit::OK);
}

#[test]
fn doctor_checks_host_then_distinguishes_incidents_from_persistence_failure() {
    let host = || read("aetower_host_summary", json!({"sequence":19}));
    let diagnostics = |error| {
        read(
            "aetower_diagnostics_overview",
            json!({"error_count":30,"persistence_error":error}),
        )
    };
    assert_eq!(
        dispatch(&["doctor"], &[host(), diagnostics(Value::Null)]),
        exit::OK
    );
    assert_eq!(
        dispatch(
            &["doctor", "--json"],
            &[host(), diagnostics(json!("disk full"))]
        ),
        exit::TOOL_ERROR
    );
}

#[test]
fn doctor_diagnostics_failure_preserves_failure_status() {
    for args in [&["doctor"][..], &["doctor", "--json"]] {
        let host = read("aetower_host_summary", json!({"sequence":19}));
        assert_eq!(
            dispatch(args, &[host, failure("aetower_diagnostics_overview")]),
            exit::TOOL_ERROR
        );
    }
}

#[test]
fn tool_failures_exit_before_follow_up_requests() {
    for (args, name) in [
        (&["findings"][..], "aetower_top_findings"),
        (&["alerts", "--fail-on-warn"], "aetower_host_alerts"),
        (&["call", "fixture"], "fixture"),
        (&["doctor"], "aetower_host_summary"),
    ] {
        assert_eq!(dispatch(args, &[failure(name)]), exit::TOOL_ERROR);
    }
}

#[test]
fn absent_socket_has_a_distinct_exit_for_every_fetch_path() {
    let socket = Socket::new();
    for args in [
        &["top"][..],
        &["alerts", "--fail-on-warn"],
        &["call", "fixture"],
        &["tools"],
        &["doctor"],
    ] {
        assert_eq!(run(socket.parse(args)), exit::UNREACHABLE);
    }
}
