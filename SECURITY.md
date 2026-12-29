# Security

Aetower is a local macOS observability tool. It can surface sensitive process,
path, command, session, and host metadata, especially when the user enables
optional integrations.

## Supported channel

The current public channel is **Developer Preview**. Security fixes target the
latest Developer Preview build only unless a separate support agreement says
otherwise.

## Reporting a vulnerability

Do not publish vulnerability details publicly before coordination.

Preferred private channel:

- GitHub private vulnerability report:
  `https://github.com/schiste/Aetower/security/advisories/new`

If that channel is unavailable, contact the project maintainer privately before
opening a public issue. Public issues are acceptable only for non-sensitive
bugs that do not include host metadata, logs, credentials, private paths,
session names, process command lines, MCP output, or support-bundle excerpts.

Report:

- a concise description of the issue
- affected version and build number
- reproduction steps
- whether local data, exported data, MCP access, permissions, signing, or
  update delivery are involved
- any logs or support-bundle excerpts, redacted as needed

## Security boundaries

- Monitoring runs locally. Fleet is off by default. Use it only on a trusted network.
  Bonjour advertises the service publicly. Fleet v2 authenticates group membership
  and encrypts snapshots over TLS. See [Fleet pairing](#fleet-pairing).
- The local MCP socket must remain owner-only and local to the user account.
- MCP process actions require a server-issued, one-time preview token.
  Both MCP and in-app process actions require stable process identity
  revalidation and native macOS confirmation before execution. A client
  cannot grant approval by supplying a flag or target identity.
- If the user approves an elevated retry and the command encounters a
  permissions error, Aetower rechecks the target before invoking a bundled
  process helper when available. It can also request administrator access
  through `/usr/bin/osascript` for the approved command. This path is
  independent of Endpoint Security.
- The optional Endpoint Security helper is excluded from default Developer
  Preview builds.
- Sparkle updates must be Developer ID signed, notarized, and EdDSA-verified.

## Release requirements

Public artifacts must pass the local pre-push gate, package smoke, release
preflight, Gatekeeper verification, and Sparkle update verification from the
previous build.

## Fleet pairing

1. Turn Fleet off on every older Mac. Older versions accept plaintext requests.
   Upgrade all members before enabling Fleet v2. It uses `_aetower-v2._tcp`
   and cannot communicate with legacy clients.
2. Open Fleet on one Mac and choose **Create pairing code**. Transfer the
   generated 256-bit secret over a private authenticated channel. Avoid shared
   clipboards, screenshots and logs. The display closes after two minutes.
3. Enter that code on each other Mac and choose **Join Fleet**. Enable local
   Fleet separately on each Mac. Keep the view open for sharing.

TLS 1.2 with PSK and AES-128-GCM authenticates membership. Any code holder can
read snapshots and impersonate a peer. Bonjour names are unverified. This suite
lacks forward secrecy, so later key disclosure puts recorded traffic at risk.

To remove a member or replace a lost or exposed code, disable Fleet and select
**Forget pairing code** on each remaining Mac. Create a fresh code on one and
pair the others again. Local deletion cannot revoke other copies.
