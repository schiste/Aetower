"""Keep MCP transport shutdown independent of public socket and peer activity."""

import re
import unittest
from pathlib import Path


CRATES = Path(__file__).resolve().parents[2] / "rust/crates"
TRANSPORT = CRATES / "aetower-mcp/src/transport.rs"
FFI = CRATES / "aetower-ffi/src/lib.rs"


def shutdown_issues(transport, ffi):
    def item(source, marker):
        body = source.partition(marker)[2]
        return body.partition("\n}")[0]

    teardown = item(transport, "impl Drop for LocalMcpServerHandle")
    if "self.wake.take()" not in teardown or "UnixStream::connect" in teardown or "fs::remove_file" in teardown:
        yield "wake the listener independently of the public path"
    cleanup = item(transport, "impl Drop for BoundSocketPath")
    identity = item(transport, "impl BoundSocketPath")
    if "is_current()" not in cleanup or not all(
        check in identity for check in ("symlink_metadata", "entry.dev()", "entry.ino()", "is_socket()")
    ):
        yield "unlink only the original socket identity"
    clients = item(transport, "impl Drop for ClientThreads")
    if not re.search(r"shutdown\(Shutdown::Both\).*?\.join\(", clients, re.S):
        yield "disconnect all clients before joining"
    slot = item(transport, "impl Drop for ClientSlot")
    if "active_clients.fetch_sub" not in slot:
        yield "release client slots on unwinding and spawn failure"
    handler = item(transport, "fn handle_connection(")
    if not re.search(r"while\s+running\.load\(", handler):
        yield "check shutdown even when the peer keeps sending"
    request = item(transport, "fn request_once(").partition("write!(")[0]
    if "set_write_timeout(Some(CLIENT_REQUEST_TIMEOUT))" not in request:
        yield "bound one-shot request writes"
    start = ffi.partition("fn start_local_mcp_server(")[2].partition("\n    }")[0]
    if len(re.findall(r"mcp_server\s*\.lock\(", start)) != 1 or not re.search(
        r"mcp_server\s*\.lock\(.*?slot\.take\(\).*?start_local_socket_server\(.*?\*slot\s*=\s*Some", start, re.S
    ):
        yield "serialize server replacement under one slot lock"


class McpShutdownTests(unittest.TestCase):
    def test_server_lifecycle(self):
        self.assertEqual(list(shutdown_issues(TRANSPORT.read_text(), FFI.read_text())), [])

    def test_synthetic_path_wakeup(self):
        bad = TRANSPORT.read_text().replace(
            "drop(self.wake.take());", "let _ = UnixStream::connect(&self.socket_path);"
        )
        self.assertIn(
            "wake the listener independently of the public path", shutdown_issues(bad, FFI.read_text())
        )
