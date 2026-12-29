//! JSON-RPC / Unix-socket transport for the Aetower MCP server.
//!
//! Owns the bits that move bytes between Aetower and an MCP client:
//!
//! * The Unix-socket listener and its connection handler
//! * The stdio-to-socket proxy used by the helper binary
//! * Content-Length and JSON-line message framing
//! * The shared runtime-stats counters exposed via the `LocalMcpServerHandle`
//!
//! The actual tool dispatch lives in the parent module (`AetowerMcpServer`);
//! this module exposes only what dispatch needs to talk over the wire.

use std::{
    fs,
    io::{BufReader, Read, Write},
    net::Shutdown,
    os::fd::AsRawFd,
    os::unix::{
        fs::{FileTypeExt, PermissionsExt},
        net::{UnixListener, UnixStream},
    },
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

use serde_json::{Value, json};

use crate::{AetowerMcpDataSource, AetowerMcpServer, ProcessActionApprovalStore};

pub(crate) const SOCKET_DIR_MODE: u32 = 0o700;
pub(crate) const SOCKET_FILE_MODE: u32 = 0o600;
const PROXY_POLL_TIMEOUT: Duration = Duration::from_millis(250);

#[cfg(target_os = "macos")]
mod proxy_events;

struct ProxyWaiter {
    #[cfg(target_os = "macos")]
    events: Option<proxy_events::Readiness>,
}

impl ProxyWaiter {
    fn new(stdin_fd: i32, socket_fd: i32, parent_pid: libc::pid_t) -> Self {
        #[cfg(target_os = "macos")]
        {
            // Unsupported descriptors or parent watches keep the existing
            // bounded polling path rather than making the proxy unavailable.
            Self {
                events: proxy_events::Readiness::new(stdin_fd, socket_fd, parent_pid).ok(),
            }
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = (stdin_fd, socket_fd, parent_pid);
            Self {}
        }
    }

    fn wait(
        &mut self,
        fds: &mut [libc::pollfd; 2],
        stdin_open: bool,
        idle_remaining: Duration,
    ) -> std::io::Result<Option<i32>> {
        #[cfg(target_os = "macos")]
        if let Some(events) = self.events.as_mut() {
            return events.wait(fds, stdin_open, idle_remaining);
        }
        #[cfg(not(target_os = "macos"))]
        let _ = (stdin_open, idle_remaining);
        let result = unsafe {
            libc::poll(
                fds.as_mut_ptr(),
                fds.len() as libc::nfds_t,
                PROXY_POLL_TIMEOUT.as_millis() as i32,
            )
        };
        if result < 0 {
            Err(std::io::Error::last_os_error())
        } else {
            Ok(Some(result))
        }
    }
}
const MAX_MCP_CLIENTS: usize = 64;
const MAX_MCP_HEADER_BYTES: usize = 16 * 1024;
const MAX_MCP_BODY_BYTES: usize = 1024 * 1024;
const MAX_MCP_JSON_LINE_BYTES: usize = 1024 * 1024;
const MCP_PARTIAL_FRAME_TIMEOUT: Duration = Duration::from_secs(5);
// Exit a helper that has seen no MCP traffic in either direction for this
// long. Real interactive use (Claude Code, Codex, Chau7) keeps a steady cadence
// well under 5 min, so this fires only on abandoned helpers — clients that
// connected, then crashed or were force-killed without propagating exit. Without
// this, abandoned helpers wait for `parent_exited` to fire, which only detects
// the original parent termination, missing intermediate detached states.
const PROXY_IDLE_TIMEOUT: Duration = Duration::from_secs(300);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum MessageFraming {
    ContentLength,
    JsonLine,
}

#[derive(Debug)]
pub(crate) enum ReadMessageOutcome {
    Message(Value),
    EndOfStream,
    Timeout { partial: bool },
}

pub struct LocalMcpServerHandle {
    running: Arc<AtomicBool>,
    join_handle: Option<thread::JoinHandle<()>>,
    client_threads: Arc<Mutex<Vec<thread::JoinHandle<()>>>>,
    socket_path: PathBuf,
    stats: Arc<McpRuntimeStats>,
    operator_actions_enabled: bool,
}

impl LocalMcpServerHandle {
    pub fn socket_path(&self) -> &Path {
        &self.socket_path
    }

    pub fn stats(&self) -> (u64, u64, u64) {
        self.stats.snapshot()
    }

    pub fn operator_actions_enabled(&self) -> bool {
        self.operator_actions_enabled
    }
}

impl Drop for LocalMcpServerHandle {
    fn drop(&mut self) {
        self.running.store(false, Ordering::SeqCst);
        let _ = UnixStream::connect(&self.socket_path);
        if let Some(join_handle) = self.join_handle.take() {
            let _ = join_handle.join();
        }
        if let Ok(mut client_threads) = self.client_threads.lock() {
            for join_handle in client_threads.drain(..) {
                let _ = join_handle.join();
            }
        }
        let _ = fs::remove_file(&self.socket_path);
    }
}

#[derive(Default)]
pub(crate) struct McpRuntimeStats {
    pub(crate) total_connections: AtomicU64,
    pub(crate) active_clients: AtomicUsize,
    pub(crate) total_requests: AtomicU64,
}

impl McpRuntimeStats {
    pub(crate) fn snapshot(&self) -> (u64, u64, u64) {
        (
            self.total_connections.load(Ordering::Relaxed),
            self.active_clients.load(Ordering::Relaxed) as u64,
            self.total_requests.load(Ordering::Relaxed),
        )
    }
}

pub(crate) fn publish_mcp_runtime_stats(
    data_source: &Arc<dyn AetowerMcpDataSource>,
    stats: &McpRuntimeStats,
) {
    let (total_connections, active_client_count, total_requests) = stats.snapshot();
    data_source.record_mcp_runtime_observation(
        total_connections,
        active_client_count,
        total_requests,
    );
}

pub fn is_socket_listener_reachable(socket_path: impl AsRef<Path>) -> bool {
    UnixStream::connect(socket_path.as_ref()).is_ok()
}

pub fn default_socket_path() -> PathBuf {
    if let Some(override_path) = crate::config::socket_override() {
        return override_path;
    }
    let base = dirs::home_dir().unwrap_or_else(std::env::temp_dir);
    base.join(".aetower").join("mcp.sock")
}

pub fn start_local_socket_server(
    data_source: Arc<dyn AetowerMcpDataSource>,
    socket_path: impl AsRef<Path>,
    operator_actions_enabled: bool,
) -> Result<LocalMcpServerHandle, String> {
    let socket_path = socket_path.as_ref().to_path_buf();
    if let Some(parent) = socket_path.parent() {
        fs::create_dir_all(parent).map_err(|error| {
            format!("create MCP socket directory {}: {error}", parent.display())
        })?;
        fs::set_permissions(parent, fs::Permissions::from_mode(SOCKET_DIR_MODE)).map_err(
            |error| {
                format!(
                    "set MCP socket directory permissions {}: {error}",
                    parent.display()
                )
            },
        )?;
    }
    if let Ok(metadata) = fs::symlink_metadata(&socket_path) {
        if !metadata.file_type().is_socket() {
            return Err(format!(
                "refusing to replace non-socket MCP path {}",
                socket_path.display()
            ));
        }
        fs::remove_file(&socket_path).map_err(|error| {
            format!("remove stale MCP socket {}: {error}", socket_path.display())
        })?;
    }

    let listener = UnixListener::bind(&socket_path)
        .map_err(|error| format!("bind MCP socket {}: {error}", socket_path.display()))?;
    fs::set_permissions(&socket_path, fs::Permissions::from_mode(SOCKET_FILE_MODE)).map_err(
        |error| {
            format!(
                "set MCP socket permissions {}: {error}",
                socket_path.display()
            )
        },
    )?;
    let running = Arc::new(AtomicBool::new(true));
    let stats = Arc::new(McpRuntimeStats::default());
    let approval_store = Arc::new(ProcessActionApprovalStore::default());
    let thread_running = Arc::clone(&running);
    let thread_socket_path = socket_path.clone();
    let client_threads: Arc<Mutex<Vec<thread::JoinHandle<()>>>> = Arc::new(Mutex::new(Vec::new()));
    let thread_client_threads = Arc::clone(&client_threads);
    let thread_stats = Arc::clone(&stats);
    let thread_approval_store = Arc::clone(&approval_store);
    let join_handle = thread::spawn(move || {
        while thread_running.load(Ordering::SeqCst) {
            match listener.accept() {
                Ok((stream, _)) => {
                    if !thread_running.load(Ordering::SeqCst) {
                        break;
                    }
                    if !try_reserve_client_slot(&thread_stats) {
                        eprintln!(
                            "aetower-mcp socket: refusing client because the {}-client limit is reached",
                            MAX_MCP_CLIENTS
                        );
                        drop(stream);
                        continue;
                    }
                    let source = Arc::clone(&data_source);
                    let connection_running = Arc::clone(&thread_running);
                    let connection_operator_actions_enabled = operator_actions_enabled;
                    thread_stats
                        .total_connections
                        .fetch_add(1, Ordering::Relaxed);
                    publish_mcp_runtime_stats(&source, &thread_stats);
                    let stats = Arc::clone(&thread_stats);
                    let approval_store = Arc::clone(&thread_approval_store);
                    let join_handle = thread::spawn(move || {
                        if let Err(err) = handle_connection(
                            stream,
                            Arc::clone(&source),
                            connection_running,
                            Arc::clone(&stats),
                            connection_operator_actions_enabled,
                            approval_store,
                        ) {
                            // Surface per-connection failures — handle_connection
                            // returns Ok on clean peer close, so reaching here
                            // means a real transport/framing fault the operator
                            // should see instead of the server reporting healthy
                            // while silently dropping every request.
                            eprintln!("aetower-mcp socket: handle_connection: {err}");
                        }
                        stats.active_clients.fetch_sub(1, Ordering::Relaxed);
                        publish_mcp_runtime_stats(&source, &stats);
                    });
                    if let Ok(mut handles) = thread_client_threads.lock() {
                        reap_finished_client_threads(&mut handles);
                        handles.push(join_handle);
                    }
                }
                Err(_) => break,
            }
        }
        if let Ok(mut handles) = thread_client_threads.lock() {
            reap_finished_client_threads(&mut handles);
        }
        let _ = fs::remove_file(thread_socket_path);
    });

    Ok(LocalMcpServerHandle {
        running,
        join_handle: Some(join_handle),
        client_threads,
        socket_path,
        stats,
        operator_actions_enabled,
    })
}

fn try_reserve_client_slot(stats: &McpRuntimeStats) -> bool {
    let mut current = stats.active_clients.load(Ordering::Relaxed);
    loop {
        if current >= MAX_MCP_CLIENTS {
            return false;
        }
        match stats.active_clients.compare_exchange_weak(
            current,
            current + 1,
            Ordering::AcqRel,
            Ordering::Relaxed,
        ) {
            Ok(_) => return true,
            Err(observed) => current = observed,
        }
    }
}

fn reap_finished_client_threads(handles: &mut Vec<thread::JoinHandle<()>>) {
    let mut remaining = Vec::with_capacity(handles.len());
    for handle in handles.drain(..) {
        if handle.is_finished() {
            let _ = handle.join();
        } else {
            remaining.push(handle);
        }
    }
    *handles = remaining;
}

pub fn proxy_stdio_to_socket(socket_path: impl AsRef<Path>) -> Result<(), String> {
    proxy_stdio_to_socket_polling(socket_path)
}

/// How long a one-shot CLI request waits for the app to answer before giving
/// up. Reports are computed on the app's request thread and a cold storage
/// scan can take a few seconds, so this is generous; a hung app still fails
/// rather than blocking the shell forever.
const CLIENT_REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
const CLIENT_REQUEST_ID: u64 = 1;

/// Send one JSON-RPC request to a running Aetower's socket and return the
/// top-level `result` value. This is the shared client core for the `aetower`
/// CLI and any other in-shell consumer: it connects, writes a Content-Length
/// framed request, reads exactly one framed response with [`read_message`], and
/// surfaces a protocol-level `error` (e.g. unknown method) as `Err`.
///
/// The socket is owned by the running app; if nothing is listening the connect
/// fails here. Callers that want a friendly "app not running" message should
/// gate on [`is_socket_listener_reachable`] first.
fn request_once(
    socket_path: impl AsRef<Path>,
    method: &str,
    params: Value,
) -> Result<Value, String> {
    let socket_path = socket_path.as_ref();
    let mut stream = UnixStream::connect(socket_path)
        .map_err(|error| format!("connect MCP socket {}: {error}", socket_path.display()))?;
    stream
        .set_read_timeout(Some(CLIENT_REQUEST_TIMEOUT))
        .map_err(|error| format!("set MCP socket read timeout: {error}"))?;

    let request = json!({
        "jsonrpc": "2.0",
        "id": CLIENT_REQUEST_ID,
        "method": method,
        "params": params,
    });
    let body =
        serde_json::to_vec(&request).map_err(|error| format!("serialize MCP request: {error}"))?;
    write!(stream, "Content-Length: {}\r\n\r\n", body.len())
        .and_then(|()| stream.write_all(&body))
        .and_then(|()| stream.flush())
        .map_err(|error| format!("write MCP request: {error}"))?;

    let mut framing = None;
    let response = match read_message(&mut stream, &mut framing)? {
        ReadMessageOutcome::Message(message) => message,
        ReadMessageOutcome::EndOfStream => {
            return Err("MCP socket closed before responding".into());
        }
        ReadMessageOutcome::Timeout { .. } => {
            return Err("MCP socket timed out before responding".into());
        }
    };

    decode_response(response)
}

fn decode_response(mut response: Value) -> Result<Value, String> {
    if response.get("jsonrpc").and_then(Value::as_str) != Some("2.0")
        || response.get("id").and_then(Value::as_u64) != Some(CLIENT_REQUEST_ID)
    {
        return Err("MCP response does not match the request".into());
    }
    match (response.get("result"), response.get("error")) {
        (Some(_), None) => Ok(response["result"].take()),
        (None, Some(error)) => Err(error
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("unknown MCP error")
            .to_owned()),
        (Some(_), Some(_)) => Err("MCP response contains both result and error".into()),
        (None, None) => Err("MCP response missing result".into()),
    }
}

/// Call a single MCP tool on a running Aetower and return its payload as JSON.
///
/// Prefers the tool result's `structuredContent` (always the full data) over
/// `content[0].text`, which the server truncates to a short summary string for
/// payloads over its inline-text budget. A tool-level failure (`isError`) is
/// returned as `Err` carrying the tool's message.
pub fn call_tool(
    socket_path: impl AsRef<Path>,
    name: &str,
    arguments: Value,
) -> Result<Value, String> {
    let result = request_once(
        socket_path,
        "tools/call",
        json!({ "name": name, "arguments": arguments }),
    )?;

    decode_tool_result(result)
}

fn decode_tool_result(result: Value) -> Result<Value, String> {
    // Older and current servers return invalid-parameter errors inside result.
    if result.get("code").and_then(Value::as_i64) == Some(-32602)
        && result.get("content").is_none()
        && result.get("structuredContent").is_none()
    {
        return Err(result
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("invalid tool arguments")
            .to_owned());
    }
    let failed = match result.get("isError") {
        None => false,
        Some(Value::Bool(value)) => *value,
        Some(_) => return Err("MCP isError must be a boolean".into()),
    };
    if failed {
        let message = result
            .pointer("/content/0/text")
            .and_then(Value::as_str)
            .unwrap_or("tool reported an error");
        return Err(message.to_string());
    }

    if let Some(structured) = result.get("structuredContent") {
        return Ok(structured.clone());
    }
    if let Some(text) = result.pointer("/content/0/text").and_then(Value::as_str) {
        return Ok(
            serde_json::from_str::<Value>(text).unwrap_or_else(|_| Value::String(text.into()))
        );
    }
    Ok(result)
}

/// List the tools a running Aetower exposes. Returns the `tools/list` result
/// object (`{ "tools": [ … ] }`) verbatim so callers can read names,
/// descriptions, and input schemas.
pub fn list_tools(socket_path: impl AsRef<Path>) -> Result<Value, String> {
    request_once(socket_path, "tools/list", json!({}))
}

#[cfg(test)]
pub(crate) fn proxy_streams_to_socket<R, W>(
    mut input: R,
    output: W,
    socket_path: impl AsRef<Path>,
) -> Result<(), String>
where
    R: Read + Send + 'static,
    W: Write + Send + 'static,
{
    let socket_path = socket_path.as_ref();
    let stream = UnixStream::connect(socket_path)
        .map_err(|error| format!("connect MCP socket {}: {error}", socket_path.display()))?;
    let mut reader_stream = stream
        .try_clone()
        .map_err(|error| format!("clone socket stream: {error}"))?;
    let mut writer_stream = stream;

    let stdin_thread = thread::spawn(move || -> Result<(), String> {
        match std::io::copy(&mut input, &mut writer_stream) {
            Ok(_) => {}
            Err(ref err) if is_graceful_peer_close(err) => {}
            Err(err) => return Err(format!("copy stdin to MCP socket: {err}")),
        }
        // Signal to the peer that the client is done sending, but keep the
        // read half open so the stdout thread can drain any in-flight response.
        match writer_stream.shutdown(Shutdown::Write) {
            Ok(()) => Ok(()),
            Err(ref err) if is_graceful_peer_close(err) => Ok(()),
            Err(err) => Err(format!("shutdown MCP socket write-half: {err}")),
        }
    });

    let stdout_thread = thread::spawn(move || -> Result<(), String> {
        let mut output = output;
        let mut buffer = [0u8; 8192];
        loop {
            let bytes_read = match reader_stream.read(&mut buffer) {
                Ok(count) => count,
                Err(ref err) if is_graceful_peer_close(err) => 0,
                Err(err) => return Err(format!("read MCP socket: {err}")),
            };
            if bytes_read == 0 {
                break;
            }
            if let Err(err) = output.write_all(&buffer[..bytes_read]) {
                if is_graceful_peer_close(&err) {
                    break;
                }
                return Err(format!("write MCP socket to stdout: {err}"));
            }
            if let Err(err) = output.flush() {
                if is_graceful_peer_close(&err) {
                    break;
                }
                return Err(format!("flush stdout: {err}"));
            }
        }
        Ok(())
    });

    stdin_thread
        .join()
        .map_err(|_| "stdin proxy thread panicked".to_string())??;
    stdout_thread
        .join()
        .map_err(|_| "stdout proxy thread panicked".to_string())??;
    Ok(())
}

fn proxy_stdio_to_socket_polling(socket_path: impl AsRef<Path>) -> Result<(), String> {
    let socket_path = socket_path.as_ref();
    let mut stream = UnixStream::connect(socket_path)
        .map_err(|error| format!("connect MCP socket {}: {error}", socket_path.display()))?;
    stream
        .set_nonblocking(true)
        .map_err(|error| format!("set MCP socket nonblocking: {error}"))?;

    let stdin = std::io::stdin();
    let mut input = stdin.lock();
    let stdout = std::io::stdout();
    let mut output = stdout.lock();

    let stdin_fd = input.as_raw_fd();
    let socket_fd = stream.as_raw_fd();
    let original_parent_pid = current_parent_pid();
    let mut waiter = ProxyWaiter::new(stdin_fd, socket_fd, original_parent_pid);
    let mut stdin_open = true;
    let mut write_half_open = true;
    let mut stdin_buffer = [0u8; 8192];
    let mut socket_buffer = [0u8; 8192];
    let mut last_activity = std::time::Instant::now();

    loop {
        if parent_exited(original_parent_pid) {
            break;
        }
        if last_activity.elapsed() >= PROXY_IDLE_TIMEOUT {
            // Helper has been idle for too long; exit cleanly so abandoned
            // helpers don't accumulate until the engine's stale-helper report
            // (15 min orphan + age) surfaces them.
            break;
        }

        let mut fds = [
            libc::pollfd {
                fd: stdin_fd,
                events: if stdin_open { libc::POLLIN } else { 0 },
                revents: 0,
            },
            libc::pollfd {
                fd: socket_fd,
                events: libc::POLLIN | libc::POLLHUP | libc::POLLERR,
                revents: 0,
            },
        ];

        let poll_result = match waiter.wait(
            &mut fds,
            stdin_open,
            PROXY_IDLE_TIMEOUT.saturating_sub(last_activity.elapsed()),
        ) {
            Ok(Some(result)) => result,
            Ok(None) => break, // The watched parent exited.
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(format!("poll MCP proxy fds: {error}")),
        };
        if poll_result == 0 {
            continue;
        }

        if stdin_open && (fds[0].revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0) {
            match input.read(&mut stdin_buffer) {
                Ok(0) => {
                    stdin_open = false;
                    if write_half_open {
                        match stream.shutdown(Shutdown::Write) {
                            Ok(()) => {
                                write_half_open = false;
                            }
                            Err(ref err) if is_graceful_peer_close(err) => {
                                write_half_open = false;
                            }
                            Err(err) => {
                                return Err(format!("shutdown MCP socket write-half: {err}"));
                            }
                        }
                    }
                }
                Ok(bytes_read) => {
                    last_activity = std::time::Instant::now();
                    let mut written = 0;
                    while written < bytes_read {
                        match stream.write(&stdin_buffer[written..bytes_read]) {
                            Ok(0) => break,
                            Ok(count) => written += count,
                            Err(ref err)
                                if err.kind() == std::io::ErrorKind::WouldBlock
                                    || err.kind() == std::io::ErrorKind::Interrupted =>
                            {
                                thread::sleep(Duration::from_millis(10));
                            }
                            Err(ref err) if is_graceful_peer_close(err) => return Ok(()),
                            Err(err) => {
                                return Err(format!("write stdin payload to MCP socket: {err}"));
                            }
                        }
                    }
                }
                Err(ref err)
                    if err.kind() == std::io::ErrorKind::WouldBlock
                        || err.kind() == std::io::ErrorKind::Interrupted => {}
                Err(err) => return Err(format!("read stdin for MCP proxy: {err}")),
            }
        }

        if fds[1].revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0 {
            loop {
                match stream.read(&mut socket_buffer) {
                    Ok(0) => return Ok(()),
                    Ok(bytes_read) => {
                        last_activity = std::time::Instant::now();
                        output
                            .write_all(&socket_buffer[..bytes_read])
                            .map_err(|err| format!("write MCP socket to stdout: {err}"))?;
                        output
                            .flush()
                            .map_err(|err| format!("flush stdout: {err}"))?;
                    }
                    Err(ref err)
                        if err.kind() == std::io::ErrorKind::WouldBlock
                            || err.kind() == std::io::ErrorKind::Interrupted =>
                    {
                        break;
                    }
                    Err(ref err) if is_graceful_peer_close(err) => return Ok(()),
                    Err(err) => return Err(format!("read MCP socket: {err}")),
                }
            }
        }
    }

    Ok(())
}

fn current_parent_pid() -> libc::pid_t {
    unsafe { libc::getppid() }
}

fn parent_exited(original_parent_pid: libc::pid_t) -> bool {
    let current = current_parent_pid();
    current <= 1 || current != original_parent_pid
}

pub(crate) fn is_graceful_peer_close(error: &std::io::Error) -> bool {
    matches!(
        error.kind(),
        std::io::ErrorKind::BrokenPipe
            | std::io::ErrorKind::ConnectionReset
            | std::io::ErrorKind::UnexpectedEof
    )
}

pub(crate) struct McpSocketConnection {
    reader: BufReader<UnixStream>,
}

impl McpSocketConnection {
    pub(crate) fn new(stream: UnixStream) -> Self {
        Self {
            reader: BufReader::new(stream),
        }
    }

    /// Arm the per-read timeout the serve loop relies on to periodically wake and
    /// re-check the shutdown flag. Returns `Ok(false)` when the peer has already
    /// hung up and there is nothing to serve.
    ///
    /// On macOS, `SO_RCVTIMEO` is rejected with `EINVAL` once the remote end of
    /// an `AF_UNIX` stream has closed. That happens routinely for connect-then-
    /// close peers — the accept-loop wakeup in `Drop`, `is_socket_listener_reachable`
    /// probes, or a client that disconnects immediately — so a failure here is
    /// usually a benign closed connection, not a transport fault. We confirm the
    /// peer is gone with a non-blocking peek rather than trusting the errno, and
    /// only surface a real error if the socket is somehow still connected.
    pub(crate) fn arm_read_timeout(&self) -> Result<bool, String> {
        match self
            .reader
            .get_ref()
            .set_read_timeout(Some(MCP_PARTIAL_FRAME_TIMEOUT))
        {
            Ok(()) => Ok(true),
            Err(_) if self.peer_hung_up() => Ok(false),
            Err(error) => Err(format!("set MCP socket read timeout: {error}")),
        }
    }

    /// True if the peer has closed the connection (a non-blocking peek sees EOF).
    /// `MSG_DONTWAIT` keeps this from blocking regardless of the socket's mode, so
    /// a live but idle socket returns `EAGAIN` (not hung up) instead of stalling.
    fn peer_hung_up(&self) -> bool {
        let fd = self.reader.get_ref().as_raw_fd();
        let mut byte = 0u8;
        let peeked = unsafe {
            libc::recv(
                fd,
                &mut byte as *mut _ as *mut libc::c_void,
                1,
                libc::MSG_PEEK | libc::MSG_DONTWAIT,
            )
        };
        peeked == 0
    }

    pub(crate) fn read_message(
        &mut self,
        framing: &mut Option<MessageFraming>,
    ) -> Result<ReadMessageOutcome, String> {
        read_message(&mut self.reader, framing)
    }

    pub(crate) fn write_message(
        &mut self,
        message: &Value,
        framing: MessageFraming,
    ) -> Result<(), String> {
        write_message(self.reader.get_mut(), message, framing)
    }

    pub(crate) fn shutdown(&mut self) {
        let _ = self.reader.get_mut().shutdown(Shutdown::Both);
    }
}

impl Drop for McpSocketConnection {
    fn drop(&mut self) {
        self.shutdown();
    }
}

pub(crate) fn handle_connection(
    stream: UnixStream,
    data_source: Arc<dyn AetowerMcpDataSource>,
    running: Arc<AtomicBool>,
    stats: Arc<McpRuntimeStats>,
    operator_actions_enabled: bool,
    approval_store: Arc<ProcessActionApprovalStore>,
) -> Result<(), String> {
    let mut connection = McpSocketConnection::new(stream);
    if !connection.arm_read_timeout()? {
        // Peer connected then closed before we could serve it (a reachability
        // probe or the accept-loop wakeup). Nothing to do; close cleanly.
        return Ok(());
    }
    let server = AetowerMcpServer::new_with_stats_and_approval_store(
        data_source,
        Some(stats),
        operator_actions_enabled,
        approval_store,
    );
    let mut framing = None;
    let mut last_activity = Instant::now();

    loop {
        match connection.read_message(&mut framing)? {
            ReadMessageOutcome::Message(message) => {
                last_activity = Instant::now();
                let response = server.handle_message(message);
                if let Some(response) = response {
                    connection.write_message(
                        &response,
                        framing.unwrap_or(MessageFraming::ContentLength),
                    )?;
                }
            }
            ReadMessageOutcome::EndOfStream => break,
            ReadMessageOutcome::Timeout { partial: true } => {
                return Err(format!(
                    "partial MCP frame exceeded {:?} without completing",
                    MCP_PARTIAL_FRAME_TIMEOUT
                ));
            }
            ReadMessageOutcome::Timeout { partial: false }
                if running.load(Ordering::SeqCst)
                    && last_activity.elapsed() < PROXY_IDLE_TIMEOUT =>
            {
                continue;
            }
            ReadMessageOutcome::Timeout { partial: false } => break,
        }
    }
    connection.shutdown();
    Ok(())
}

pub(crate) fn jsonrpc_error(code: i64, message: impl Into<String>) -> Value {
    json!({
        "code": code,
        "message": message.into(),
    })
}

pub(crate) fn read_message(
    reader: &mut impl Read,
    framing: &mut Option<MessageFraming>,
) -> Result<ReadMessageOutcome, String> {
    if matches!(framing, Some(MessageFraming::JsonLine)) {
        return read_json_line_message(reader);
    }

    let mut headers = Vec::new();
    let mut byte = [0u8; 1];
    let mut recent = Vec::new();

    loop {
        match reader.read(&mut byte) {
            Ok(0) => {
                if headers.is_empty() {
                    return Ok(ReadMessageOutcome::EndOfStream);
                }
                let trimmed = trim_ascii_whitespace(&headers);
                if is_json_line_candidate(trimmed) {
                    *framing = Some(MessageFraming::JsonLine);
                    return parse_json_line(trimmed);
                }
                return Err("unexpected EOF while reading headers".into());
            }
            Ok(_) => {
                if headers.len() >= MAX_MCP_HEADER_BYTES {
                    return Err(format!(
                        "MCP headers exceed the {}-byte limit",
                        MAX_MCP_HEADER_BYTES
                    ));
                }
                headers.push(byte[0]);
                let trimmed = trim_ascii_whitespace(&headers);
                if is_json_line_candidate(trimmed) && byte[0] == b'\n' {
                    *framing = Some(MessageFraming::JsonLine);
                    return parse_json_line(trimmed);
                }
                recent.push(byte[0]);
                if recent.len() > 4 {
                    recent.remove(0);
                }
                if recent.ends_with(b"\r\n\r\n") || recent.ends_with(b"\n\n") {
                    break;
                }
            }
            Err(error)
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                return Ok(ReadMessageOutcome::Timeout {
                    partial: !headers.is_empty(),
                });
            }
            Err(error) => return Err(format!("read header: {error}")),
        }
    }

    let header_text =
        String::from_utf8(headers).map_err(|error| format!("header utf8: {error}"))?;
    let content_length = header_text
        .lines()
        .find_map(|line| {
            let (name, value) = line.split_once(':')?;
            name.eq_ignore_ascii_case("content-length")
                .then(|| value.trim().parse::<usize>().ok())
                .flatten()
        })
        .ok_or_else(|| "missing Content-Length".to_string())?;
    if content_length > MAX_MCP_BODY_BYTES {
        return Err(format!(
            "MCP body exceeds the {}-byte limit",
            MAX_MCP_BODY_BYTES
        ));
    }

    let mut body = vec![0u8; content_length];
    let mut offset = 0;
    while offset < content_length {
        match reader.read(&mut body[offset..]) {
            Ok(0) => return Err("unexpected EOF while reading body".into()),
            Ok(read) => offset += read,
            Err(error)
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                return Ok(ReadMessageOutcome::Timeout { partial: true });
            }
            Err(error) => return Err(format!("read body: {error}")),
        }
    }
    let value = serde_json::from_slice(&body).map_err(|error| format!("parse json: {error}"))?;
    *framing = Some(MessageFraming::ContentLength);
    Ok(ReadMessageOutcome::Message(value))
}

fn read_json_line_message(reader: &mut impl Read) -> Result<ReadMessageOutcome, String> {
    let mut buffer = Vec::new();
    let mut byte = [0u8; 1];

    loop {
        match reader.read(&mut byte) {
            Ok(0) => {
                if buffer.is_empty() {
                    return Ok(ReadMessageOutcome::EndOfStream);
                }
                return parse_json_line(trim_ascii_whitespace(&buffer));
            }
            Ok(_) => {
                if buffer.len() >= MAX_MCP_JSON_LINE_BYTES {
                    return Err(format!(
                        "MCP JSON line exceeds the {}-byte limit",
                        MAX_MCP_JSON_LINE_BYTES
                    ));
                }
                buffer.push(byte[0]);
                if byte[0] == b'\n' {
                    return parse_json_line(trim_ascii_whitespace(&buffer));
                }
            }
            Err(error)
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                return Ok(ReadMessageOutcome::Timeout {
                    partial: !buffer.is_empty(),
                });
            }
            Err(error) => return Err(format!("read json line: {error}")),
        }
    }
}

fn is_json_line_candidate(bytes: &[u8]) -> bool {
    matches!(bytes.first(), Some(b'{') | Some(b'['))
}

fn trim_ascii_whitespace(bytes: &[u8]) -> &[u8] {
    let start = bytes
        .iter()
        .position(|byte| !byte.is_ascii_whitespace())
        .unwrap_or(bytes.len());
    let end = bytes
        .iter()
        .rposition(|byte| !byte.is_ascii_whitespace())
        .map(|index| index + 1)
        .unwrap_or(start);
    &bytes[start..end]
}

fn parse_json_line(bytes: &[u8]) -> Result<ReadMessageOutcome, String> {
    if bytes.is_empty() {
        return Ok(ReadMessageOutcome::Timeout { partial: false });
    }
    let value =
        serde_json::from_slice(bytes).map_err(|error| format!("parse json line: {error}"))?;
    Ok(ReadMessageOutcome::Message(value))
}

pub(crate) fn write_message(
    writer: &mut impl Write,
    message: &Value,
    framing: MessageFraming,
) -> Result<(), String> {
    let body =
        serde_json::to_vec(message).map_err(|error| format!("serialize response: {error}"))?;
    match framing {
        MessageFraming::ContentLength => {
            write!(writer, "Content-Length: {}\r\n\r\n", body.len())
                .map_err(|error| format!("write header: {error}"))?;
            writer
                .write_all(&body)
                .map_err(|error| format!("write body: {error}"))?;
        }
        MessageFraming::JsonLine => {
            writer
                .write_all(&body)
                .map_err(|error| format!("write json line: {error}"))?;
            writer
                .write_all(b"\n")
                .map_err(|error| format!("write json line terminator: {error}"))?;
        }
    }
    writer.flush().map_err(|error| format!("flush: {error}"))
}

#[cfg(test)]
mod client_response_tests {
    use super::*;

    #[test]
    fn checks_response_identity_and_exclusive_outcomes() {
        for invalid in [
            json!({"jsonrpc": "1.0", "id": 1, "result": {}}),
            json!({"jsonrpc": "2.0", "id": 2, "result": {}}),
            json!({"jsonrpc": "2.0", "id": "1", "result": {}}),
            json!({"jsonrpc": "2.0", "id": 1, "result": {}, "error": {}}),
            json!({"jsonrpc": "2.0", "id": 1}),
        ] {
            assert!(decode_response(invalid).is_err());
        }
        let response = json!({"jsonrpc": "2.0", "id": 1, "result": {"tools": []}});
        assert_eq!(decode_response(response), Ok(json!({"tools": []})));
        let error = json!({"jsonrpc": "2.0", "id": 1, "error": jsonrpc_error(-32601, "missing")});
        assert_eq!(decode_response(error), Err("missing".to_owned()));
    }

    #[test]
    fn handles_tool_errors_without_misclassifying_structured_data() {
        assert_eq!(
            decode_tool_result(jsonrpc_error(-32602, "invalid")),
            Err("invalid".to_owned())
        );
        assert!(decode_tool_result(json!({"isError": "false"})).is_err());
        let failure = json!({"isError": true, "content": [{"text": "failed"}]});
        assert_eq!(decode_tool_result(failure), Err("failed".to_owned()));
        let data = json!({"code": -32602, "message": "field in a report"});
        let success =
            json!({"isError": false, "structuredContent": data, "content": [{"text": "summary"}]});
        assert_eq!(decode_tool_result(success), Ok(data));
        for (text, value) in [("42", json!(42)), ("legacy", json!("legacy"))] {
            assert_eq!(
                decode_tool_result(json!({"content": [{"text": text}]})),
                Ok(value)
            );
        }
    }
}
