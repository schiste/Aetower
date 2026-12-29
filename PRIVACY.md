# Privacy

Aetower is designed for local-first performance observation.

## Data Aetower may observe

Depending on enabled features and macOS permissions, Aetower may observe:

- process names, identifiers, parent/child relationships, bundle paths, and
  command metadata
- CPU, memory, wakeups, disk, network, GPU-related, thermal, power, and
  friction signals
- local runtime history and diagnostics
- terminal/session metadata from Chau7 when the Chau7 integration is enabled
- browser tab metadata when a Chromium-compatible debug endpoint is configured
- container metadata when Docker socket access is configured
- local AI-client registration state for MCP discovery

## Data storage

Aetower stores runtime history, diagnostics, settings, and MCP cache data on
the local Mac. Developer Preview users should assume these files may contain
host and process metadata useful for troubleshooting.

## Network connections and sharing

Core monitoring runs locally. These features can connect to other devices or
services, sometimes in the background.

- **Updates.** Direct downloads configured with a Sparkle feed and public key
  enable automatic update checks. Checking for a new build contacts the
  release feed even when telemetry is off.
- **Fleet v2.** Fleet is off by default. Opening Fleet while enabled advertises
  this Mac over Bonjour. Its name and presence remain visible on the network.
  The TCP listener shares the current host and process snapshot over TLS with
  anyone who has the pairing code. File export privacy settings do not filter
  it. The code is stored in this Mac’s Keychain. Turning Fleet off stops sharing
  and retains the code. Forgetting it removes the local copy. The app remembers
  your choice, so turn Fleet off before moving to an untrusted network.
  Earlier builds shared snapshots in plaintext. Disable Fleet on all older
  Macs before upgrading. See [pairing and rotation](SECURITY.md#fleet-pairing).
- **Repository integrations.** GitHub and Cloudflare requests can include
  account, project, repository, branch or run identifiers and authentication
  tokens. OAuth sign-in also exchanges authorization details with the provider.
  A public OpenSSF Scorecard lookup sends the GitHub owner and repository
  name to `api.scorecard.dev`. A live scan can use the installed Scorecard
  command and its network access.
- **Binary reputation.** If enabled with a key, VirusTotal lookups send the
  executable's SHA-256 hash and your API key. They do not upload the file.
- **Configured endpoints.** Aetower queries the browser debugging endpoint
  you specify. When enabled, OTLP/HTTP telemetry sends metrics to the
  configured collector. Use endpoints you trust.
- **Exports.** JSON, support bundles, screenshots and logs may contain
  identifying details. Review them before sharing. Prefer the redacted
  privacy tier for support.

## Local MCP access

Aetower exposes a local MCP surface for supported AI agents. The app-owned live
server uses a Unix socket under the user's account. Agents with access to that
socket can query Aetower's local observation data.

Only register MCP access for tools you trust. Those tools can forward
responses to services they use, including remote model providers.

## Administrator access

Process actions require native confirmation. If you allow an elevated retry
and the ordinary action fails for lack of permission, macOS may ask for an
administrator's credentials. Review the action and target before approving.

## Optional Endpoint Security helper

The default Developer Preview build excludes the optional Endpoint Security
helper. If an enterprise build includes it, document that separately because it
changes the permission and data-access profile.

## Recommended public-preview defaults

- Keep Endpoint Security disabled.
- Keep automatic AI-client registration off unless the user opts in.
- Keep export privacy set to redacted or operator mode.
- Keep telemetry export disabled unless the user configures a collector.
- Keep heavy History and Timeline views in operator-safe mode.
