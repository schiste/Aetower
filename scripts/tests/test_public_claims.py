"""Offline release checks against synthetic plist, appcast and privacy fixtures."""
from pathlib import Path
import plistlib
import runpy
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
CLAIMS = runpy.run_path(str(ROOT / "scripts/validate-public-claims.py"))
FEED = "https://example.org/releases/appcast.xml"


def appcast(archive="Aetower.zip", length="42"):
    return (
        f'<rss xmlns:sparkle="{CLAIMS["SPARKLE_NS"]}"><channel><item>'
        '<sparkle:shortVersionString>1.0</sparkle:shortVersionString>'
        '<sparkle:version>12</sparkle:version><sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>'
        f'<enclosure length="{length}" url="{archive}" sparkle:edSignature="fixture"/>'
        '</item></channel></rss>'
    ).encode()


class PublicClaimsTests(unittest.TestCase):
    def test_plist_types(self):
        with tempfile.TemporaryDirectory() as root:
            path = Path(root) / "Contents/Info.plist"
            path.parent.mkdir()
            path.write_bytes(plistlib.dumps({"CFBundleVersion": "12", "SUFeedURL": FEED}))
            self.assertEqual(CLAIMS["app_metadata"](Path(root))["build"], "12")
            for value in (False, 42, [], {}, b"12"):
                with self.subTest(value=value), self.assertRaises(ValueError):
                    path.write_bytes(plistlib.dumps({"CFBundleVersion": value}))
                    CLAIMS["app_metadata"](Path(root))

    def test_invalid_archive_sizes(self):
        for value in ("", "no", "0", "-1", "1.5"):
            with self.subTest(length=value), self.assertRaises(ValueError):
                CLAIMS["parse_appcast"](appcast("https://example.org/file.zip", value))

    def test_local_query_preserves_filename_and_size_check(self):
        with tempfile.TemporaryDirectory() as root:
            dist = Path(root)
            app = dist / "Aetower.app"
            cli = app / "Contents/Helpers/aetower"
            cli.parent.mkdir(parents=True)
            cli.touch(mode=0o755)
            (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
                "CFBundleShortVersionString": "1.0", "CFBundleVersion": "12", "SUFeedURL": FEED,
            }))
            xml = dist / "appcast.xml"
            xml.write_bytes(appcast("Aetower.zip?channel=beta"))
            for archive in ("Aetower-source.tar.gz", "Aetower-1.0-12-source.tar.gz"):
                (dist / archive).touch()
                (dist / (archive + ".sha256")).touch()
            ctx = CLAIMS["ReleaseContext"](dist, app, xml, dist, dist, "https://example.org",
                                           FEED, "1.0", "12", None)
            for size in (42, 43):
                (dist / "Aetower.zip").write_bytes(bytes(size))
                validator = CLAIMS["ClaimsValidator"]()
                CLAIMS["check_local_release_artifacts"](validator, ctx, True)
                self.assertEqual(bool(validator.failures), size != 42)

    def test_published_enclosures(self):
        unused = Path("unused")
        ctx = CLAIMS["ReleaseContext"](unused, unused, unused, unused, unused,
                                       "https://example.org", FEED, "1.0", "12", None)
        check = CLAIMS["check_published_release_assets"]
        for archive, expected in [
            ("Aetower.zip", "https://example.org/releases/Aetower.zip"),
            ("https://cdn.example.org/file.zip?version=1", "https://cdn.example.org/file.zip?version=1"),
            ("https://fixture@example.org/file.zip", None),
            ("https://example.org/file.zip?token=fixture", None),
            ("file:///file.zip", None),
        ]:
            validator = CLAIMS["ClaimsValidator"]()
            checked = []
            with self.subTest(archive=archive), patch.dict(
                check.__globals__, fetch_url=lambda url, timeout: appcast(archive),
                check_url_reachable=lambda validator, name, url, timeout: checked.append(url),
            ):
                check(validator, ctx, 1)
                if expected is None:
                    self.assertTrue(validator.failures)
                    self.assertFalse(checked)
                    self.assertNotIn("fixture", str(validator.results))
                else:
                    self.assertFalse(validator.failures)
                    self.assertEqual(checked[0], expected)

    def test_privacy_claim_requires_redacted_fallback(self):
        check = CLAIMS["check_outbound_defaults"]
        settings = """
        self.exportPrivacyTier = Self.persistedExportPrivacyTier(defaults: defaults)
        if let stored = defaults.object(forKey: exportPrivacyTierKey) {
            guard let raw = stored as? String else { return .redacted }
            return ExportPrivacyTier(rawValue: raw) ?? .redacted
        }
        let legacySensitive = defaults.object(forKey: includeSensitiveExportsKey) as? Bool ?? false
        return legacySensitive ? .full : .redacted
        self.githubOAuthClientID = defaults.string(forKey: Self.githubOAuthClientIDKey) ?? ""
        self.cloudflareOAuthClientID = defaults.string(forKey: Self.cloudflareOAuthClientIDKey) ?? ""
        """
        for name in ("telemetryEnabled", "binaryReputationEnabled", "autoRegisterLocalMcpClientsEnabled",
                     "fleetEnabled", "storageScheduledScansEnabled", "privilegedHelperEnabled"):
            settings += f"\nself.{name} = defaults.object(forKey: Self.{name}Key) as? Bool ?? false"
        for source, failed in [
            (settings, False),
            (settings.replace("Bool ?? false\n        return legacy", "Bool ?? true\n        return legacy"), True),
            (settings.replace("else { return .redacted }", "else { return .full }"), True),
            (settings.replace("rawValue: raw) ?? .redacted", "rawValue: raw) ?? .full"), True),
            (settings.replace("legacySensitive ? .full : .redacted", ".full"), True),
        ]:
            validator = CLAIMS["ClaimsValidator"]()
            with patch.dict(check.__globals__, read_text=lambda path: source):
                check(validator)
            self.assertEqual(bool(validator.failures), failed)
