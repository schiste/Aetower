from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def check_transport(service, tls):
    if re.search(r"NW(?:Listener|Connection)\([^)]*using:\s*\.tcp", service):
        raise AssertionError("plaintext Fleet transport")
    if ('"_aetower-v2._tcp"' not in service or "FleetKey.load()" not in service
            or service.count("key.parameters()") != 2):
        raise AssertionError("pair before advertising or polling")
    for action in ("self.requestSnapshot(", "state.exportSnapshotJSON()"):
        scope = service.split(action, 1)
        if len(scope) != 2 or "FleetKey.authenticated(connection)" not in scope[0].rsplit("private func ", 1)[-1]:
            raise AssertionError("verify TLS membership before transfer")
    for token in ("sec_protocol_options_add_pre_shared_key", "sec_protocol_metadata_get_negotiated_tls_ciphersuite",
                  "SecRandomCopyBytes", "KeychainHelper.checkedValue", "0x00A8"):
        if token not in tls:
            raise AssertionError("missing Fleet protection " + token)
    if "UserDefaults" in tls or "set_verify_block" in tls:
        raise AssertionError("unsafe key storage or trust override")


class FleetTLS(unittest.TestCase):
    def test_loopback_preflight(self):
        workflow = (UI.parents[2] / ".github/workflows/quality.yml").read_text()
        self.assertIn("FleetTransportTests.swift", workflow.partition("Install dependency policy tool")[0])
        probe = (UI.parents[1] / "Tests/AetowerUITests/FleetTransportTests.swift").read_text()
        for token in ("listener.stateUpdateHandler", "case .ready:", "ContinuousClock", "FleetKey.authenticated("):
            self.assertIn(token, probe)

    def test_transport(self):
        service = (UI / "FleetService.swift").read_text()
        tls = (UI / "FleetKey.swift").read_text()
        check_transport(service, tls)
        with self.assertRaisesRegex(AssertionError, "plaintext"):
            check_transport(service + "NWConnection(to: host, using: .tcp)", tls)
        with self.assertRaisesRegex(AssertionError, "membership"):
            check_transport(service.replace("FleetKey.authenticated(connection)", "true"), tls)
