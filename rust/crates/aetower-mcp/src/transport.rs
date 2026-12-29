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
    os::fd::{AsRawFd, FromRawFd},
    os::unix::{
        fs::{FileTypeExt, MetadataExt, PermissionsExt},
        net::{UnixListener, UnixStream},
    },
    path::{Path, PathBuf},
    sync::{
        Arc, Weak,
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
        // SAFETY: poll may modify the two initialized descriptors exclusively
        // borrowed for this call. The count is exactly the array length.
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
    wake: Option<UnixStream>,
    join_handle: Option<thread::JoinHandle<()>>,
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
        // EOF wakes poll even when the public socket has been moved or unlinked.
        drop(self.wake.take());
        if let Some(join_handle) = self.join_handle.take() {
            let _ = join_handle.join();
        }
    }
}

struct BoundSocketPath {
    path: PathBuf,
    device: u64,
    inode: u64,
}

impl BoundSocketPath {
    fn new(path: &Path, metadata: &fs::Metadata) -> Self {
        Self {
            path: path.to_owned(),
            device: metadata.dev(),
            inode: metadata.ino(),
        }
    }

    fn is_current(&self) -> bool {
        fs::symlink_metadata(&self.path).is_ok_and(|entry| {
            entry.file_type().is_socket() && entry.dev() == self.device && entry.ino() == self.inode
        })
    }
}

impl Drop for BoundSocketPath {
    fn drop(&mut self) {
        if self.is_current() {
            let _ = fs::remove_file(&self.path);
        }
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
    probe_listener(socket_path.as_ref()).is_ok()
}

// Server startup holds the FFI slot lock. A blocking connect to a full accept
// queue would prevent stop from acquiring the same lock.
fn probe_listener(path: &Path) -> std::io::Result<()> {
    let bytes = path.as_os_str().as_encoded_bytes();
    // SAFETY: sockaddr_un contains only integer fields. Zeroing also supplies
    // the trailing NUL for the checked pathname.
    let mut address: libc::sockaddr_un = unsafe { std::mem::zeroed() };
    if bytes.is_empty() || bytes.len() >= address.sun_path.len() || bytes.contains(&0) {
        return Err(std::io::ErrorKind::InvalidInput.into());
    }
    address.sun_family = libc::AF_UNIX as _;
    for (out, byte) in address.sun_path.iter_mut().zip(bytes) {
        *out = *byte as libc::c_char;
    }
    let size = std::mem::size_of_val(&address) as libc::socklen_t;
    #[cfg(target_os = "macos")]
    {
        address.sun_len = size as u8;
    }
    // SAFETY: No pointers are passed. A nonnegative return transfers a
    // fresh Unix stream descriptor, checked before ownership is assumed.
    let fd = unsafe { libc::socket(libc::AF_UNIX, libc::SOCK_STREAM, 0) };
    if fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: the successful socket call returns a fresh, owned stream.
    let stream = unsafe { UnixStream::from_raw_fd(fd) };
    // SAFETY: stream owns the live descriptor. F_SETFD consumes one int flag.
    if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } < 0 {
        return Err(std::io::Error::last_os_error());
    }
    stream.set_nonblocking(true)?;
    // SAFETY: the complete initialized address and stream live across connect.
    if unsafe { libc::connect(fd, std::ptr::from_ref(&address).cast(), size) } < 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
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
        // A live or busy socket belongs to another listener. Only a refused
        // connection establishes staleness, and identity is checked again on drop.
        if !matches!(probe_listener(&socket_path), Err(e) if e.kind() == std::io::ErrorKind::ConnectionRefused)
        {
            return Err(format!("MCP socket is in use: {}", socket_path.display()));
        }
        drop(BoundSocketPath::new(&socket_path, &metadata));
    }

    let listener = UnixListener::bind(&socket_path)
        .map_err(|error| format!("bind MCP socket {}: {error}", socket_path.display()))?;
    let metadata = fs::symlink_metadata(&socket_path)
        .map_err(|error| format!("inspect bound MCP socket: {error}"))?;
    if !metadata.file_type().is_socket() {
        return Err("MCP socket was replaced during startup".to_owned());
    }
    let bound = BoundSocketPath::new(&socket_path, &metadata);
    fs::set_permissions(&socket_path, fs::Permissions::from_mode(SOCKET_FILE_MODE)).map_err(
        |error| {
            format!(
                "set MCP socket permissions {}: {error}",
                socket_path.display()
            )
        },
    )?;
    listener
        .set_nonblocking(true)
        .map_err(|error| format!("set MCP listener nonblocking: {error}"))?;
    let (wake, stop) =
        UnixStream::pair().map_err(|error| format!("create MCP shutdown socket: {error}"))?;
    let running = Arc::new(AtomicBool::new(true));
    let stats = Arc::new(McpRuntimeStats::default());
    let thread_running = Arc::clone(&running);
    let thread_stats = Arc::clone(&stats);
    let join_handle = thread::Builder::new()
        .spawn(move || {
            let _bound = bound;
            let approval_store = Arc::new(ProcessActionApprovalStore::default());
            // Start lazily on the first connection. Keep a lease through client
            // shutdown so a disconnected client cannot cancel another scan.
            #[cfg(not(test))]
            let mut _storage_worker = None;
            let mut clients = ClientThreads::default();
            while thread_running.load(Ordering::SeqCst) {
                let stream = match accept_until_stopped(&listener, &stop) {
                    Ok(Some(stream)) if thread_running.load(Ordering::SeqCst) => stream,
                    Ok(_) => break,
                    Err(error) => {
                        eprintln!("aetower-mcp socket: accept: {error}");
                        break;
                    }
                };
                let Some(slot) = ClientSlot::reserve(&thread_stats, &data_source) else {
                    eprintln!("aetower-mcp socket: {MAX_MCP_CLIENTS}-client limit reached");
                    continue;
                };
                #[cfg(not(test))]
                {
                    // Acquire before replacing, also retrying a failed spawn.
                    _storage_worker =
                        Some(crate::reports::storage::start_storage_background_services());
                }
                let peer = Arc::new(stream);
                let shutdown_peer = Arc::downgrade(&peer);
                let running = Arc::clone(&thread_running);
                let approvals = Arc::clone(&approval_store);
                let worker = thread::Builder::new().spawn(move || {
                    if let Err(err) = handle_connection(
                        &peer,
                        Arc::clone(&slot.source),
                        running,
                        Arc::clone(&slot.stats),
                        operator_actions_enabled,
                        approvals,
                    ) {
                        eprintln!("aetower-mcp socket: handle_connection: {err}");
                    }
                });
                match worker {
                    Ok(handle) => clients.track(shutdown_peer, handle),
                    Err(error) => eprintln!("aetower-mcp socket: spawn client: {error}"),
                }
            }
        })
        .map_err(|error| format!("spawn MCP listener: {error}"))?;

    Ok(LocalMcpServerHandle {
        running,
        wake: Some(wake),
        join_handle: Some(join_handle),
        socket_path,
        stats,
        operator_actions_enabled,
    })
}

fn accept_until_stopped(
    listener: &UnixListener,
    stop: &UnixStream,
) -> std::io::Result<Option<UnixStream>> {
    let mut fds = [listener.as_raw_fd(), stop.as_raw_fd()].map(|fd| libc::pollfd {
        fd,
        events: libc::POLLIN,
        revents: 0,
    });
    loop {
        // SAFETY: both descriptors and this two-element array live across poll.
        if unsafe { libc::poll(fds.as_mut_ptr(), fds.len() as libc::nfds_t, -1) } < 0 {
            let error = std::io::Error::last_os_error();
            if error.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return Err(error);
        }
        if fds[1].revents != 0 || fds[0].revents & libc::POLLIN == 0 {
            return Ok(None);
        }
        match listener.accept() {
            Ok((stream, _)) => {
                // BSD may propagate the listener's nonblocking flag to peers.
                stream.set_nonblocking(false)?;
                return Ok(Some(stream));
            }
            Err(error)
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::Interrupted
                ) =>
            {
                continue;
            }
            Err(error) => return Err(error),
        }
    }
}

// Only the accept thread owns the registry. A weak reference lets the worker
// close its descriptor immediately on exit, even if nobody else connects.
#[derive(Default)]
struct ClientThreads(Vec<(Weak<UnixStream>, thread::JoinHandle<()>)>);

impl ClientThreads {
    fn track(&mut self, peer: Weak<UnixStream>, handle: thread::JoinHandle<()>) {
        for (_, handle) in self.0.extract_if(.., |(_, handle)| handle.is_finished()) {
            let _ = handle.join();
        }
        self.0.push((peer, handle));
    }
}

impl Drop for ClientThreads {
    fn drop(&mut self) {
        for (peer, _) in &self.0 {
            if let Some(stream) = peer.upgrade() {
                let _ = stream.shutdown(Shutdown::Both);
            }
        }
        for (_, handle) in self.0.drain(..) {
            let _ = handle.join();
        }
    }
}

struct ClientSlot {
    stats: Arc<McpRuntimeStats>,
    source: Arc<dyn AetowerMcpDataSource>,
}

impl ClientSlot {
    fn reserve(
        stats: &Arc<McpRuntimeStats>,
        source: &Arc<dyn AetowerMcpDataSource>,
    ) -> Option<Self> {
        stats
            .active_clients
            .fetch_update(Ordering::AcqRel, Ordering::Relaxed, |count| {
                (count < MAX_MCP_CLIENTS).then_some(count + 1)
            })
            .ok()?;
        let slot = Self {
            stats: Arc::clone(stats),
            source: Arc::clone(source),
        };
        stats.total_connections.fetch_add(1, Ordering::Relaxed);
        publish_mcp_runtime_stats(source, stats);
        Some(slot)
    }
}

impl Drop for ClientSlot {
    fn drop(&mut self) {
        self.stats.active_clients.fetch_sub(1, Ordering::Relaxed);
        if !thread::panicking() {
            publish_mcp_runtime_stats(&self.source, &self.stats);
        }
    }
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
    stream
        .set_write_timeout(Some(CLIENT_REQUEST_TIMEOUT))
        .map_err(|error| format!("set MCP socket write timeout: {error}"))?;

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
    // SAFETY: getppid takes no arguments or buffers and needs no shared state.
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

pub(crate) struct McpSocketConnection<'a> {
    reader: BufReader<&'a UnixStream>,
}

impl<'a> McpSocketConnection<'a> {
    pub(crate) fn new(stream: &'a UnixStream) -> Self {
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
    /// close peers such as `is_socket_listener_reachable` probes, so a failure here is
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
        // SAFETY: The reader retains the socket and recv can write at most
        // one byte into this exclusive local byte for the duration of the peek.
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

impl Drop for McpSocketConnection<'_> {
    fn drop(&mut self) {
        self.shutdown();
    }
}

pub(crate) fn handle_connection(
    stream: &UnixStream,
    data_source: Arc<dyn AetowerMcpDataSource>,
    running: Arc<AtomicBool>,
    stats: Arc<McpRuntimeStats>,
    operator_actions_enabled: bool,
    approval_store: Arc<ProcessActionApprovalStore>,
) -> Result<(), String> {
    let mut connection = McpSocketConnection::new(stream);
    if !connection.arm_read_timeout()? {
        // A reachability probe may have already disconnected.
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

    while running.load(Ordering::SeqCst) {
        match connection.read_message(&mut framing)? {
            _ if !running.load(Ordering::SeqCst) => break,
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
                if last_activity.elapsed() < PROXY_IDLE_TIMEOUT =>
            {
                continue;
            }
            ReadMessageOutcome::Timeout { partial: false } => break,
        }
    }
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
mod shutdown_tests {
    use super::*;
    use crate::tests::FakeSource;

    const DEADLINE: Duration = Duration::from_secs(2);

    fn start(name: &str) -> (PathBuf, LocalMcpServerHandle) {
        let dir = std::env::temp_dir().join(format!("mcp-{name}-{}", std::process::id()));
        let path = dir.join("s");
        let server = start_local_socket_server(Arc::new(FakeSource), &path, false).unwrap();
        (path, server)
    }

    fn stop(server: LocalMcpServerHandle) {
        let stats = Arc::clone(&server.stats);
        let (done, receiver) = std::sync::mpsc::channel();
        let shutdown = thread::spawn(move || {
            drop(server);
            let _ = done.send(());
        });
        receiver
            .recv_timeout(DEADLINE)
            .expect("server teardown stalled");
        shutdown.join().unwrap();
        assert_eq!(stats.snapshot().1, 0);
    }

    #[test]
    fn stop_after_unlink_or_rebind_preserves_replacement() {
        for rebind in [false, true] {
            let (path, server) = start(if rebind { "rebind" } else { "unlink" });
            // A successful round trip ensures the accept loop has started.
            request_once(&path, "ping", json!({})).unwrap();
            fs::remove_file(&path).unwrap();
            let replacement = rebind.then(|| UnixListener::bind(&path).unwrap());
            stop(server);
            if let Some(listener) = replacement {
                listener.set_nonblocking(true).unwrap();
                assert_eq!(
                    listener.accept().unwrap_err().kind(),
                    std::io::ErrorKind::WouldBlock
                );
                assert!(path.exists());
                fs::remove_file(&path).unwrap();
            }
            fs::remove_dir(path.parent().unwrap()).unwrap();
        }
    }

    #[test]
    fn stop_interrupts_unread_response_and_partial_request() {
        let (path, server) = start("blocked");
        let mut reader = UnixStream::connect(&path).unwrap();
        reader.write_all(b"Content-Length: 42\r\n").unwrap();
        let mut writer = UnixStream::connect(&path).unwrap();
        writer.set_write_timeout(Some(DEADLINE)).unwrap();
        let request = json!({"jsonrpc": "2.0", "id": "x".repeat(900_000), "method": "ping"});
        write_message(&mut writer, &request, MessageFraming::ContentLength).unwrap();
        // Read only the first byte, leaving the server blocked on the large reply.
        writer.set_read_timeout(Some(DEADLINE)).unwrap();
        writer.read_exact(&mut [0]).unwrap();
        assert_eq!(server.stats(), (2, 2, 1));
        stop(server);
        assert!(!path.exists());
        fs::remove_dir(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn shutdown_skips_even_buffered_notifications() {
        let (mut client, stream) = UnixStream::pair().unwrap();
        client
            .write_all(b"{\"method\":\"notifications/initialized\"}\n")
            .unwrap();
        client.shutdown(Shutdown::Write).unwrap();
        let stats = Arc::new(McpRuntimeStats::default());
        handle_connection(
            &stream,
            Arc::new(FakeSource),
            Arc::new(AtomicBool::new(false)),
            Arc::clone(&stats),
            false,
            Arc::new(ProcessActionApprovalStore::default()),
        )
        .unwrap();
        assert_eq!(stats.snapshot().2, 0);
    }

    #[test]
    fn client_slot_is_released_on_unwind_and_unstarted_worker_drop() {
        let stats = Arc::new(McpRuntimeStats::default());
        let source: Arc<dyn AetowerMcpDataSource> = Arc::new(FakeSource);
        let slot = ClientSlot::reserve(&stats, &source).unwrap();
        let worker = move || drop(slot);
        assert_eq!(stats.snapshot().1, 1);
        drop(worker);
        assert_eq!(stats.snapshot().1, 0);
        let slot = ClientSlot::reserve(&stats, &source).unwrap();
        let worker = thread::spawn(move || {
            let _slot = slot;
            panic!("simulated handler panic");
        });
        assert!(worker.join().is_err());
        assert_eq!(stats.snapshot().1, 0);
    }

    #[test]
    fn startup_reclaims_stale_socket_but_keeps_live_listener() {
        let (path, server) = start("stale");
        let other = start_local_socket_server(Arc::new(FakeSource), &path, false);
        assert!(other.is_err());
        request_once(&path, "ping", json!({})).unwrap();
        stop(server);
        drop(UnixListener::bind(&path).unwrap());
        let recovered = start_local_socket_server(Arc::new(FakeSource), &path, false).unwrap();
        stop(recovered);
        fs::remove_dir(path.parent().unwrap()).unwrap();
    }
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
