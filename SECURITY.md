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

- Monitoring runs locally. Fleet is off by default. On a trusted network
  only, enabling Fleet allows reachable TCP clients to read the current host
  and process snapshot without authentication or encryption. Bonjour
  discovery does not restrict who can connect.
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
