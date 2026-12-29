#!/bin/sh
# Deploy the website (and only the website) to the aetower-dev Pages project.
#
# Release payload paths (/releases/*, /homebrew/*, /third-party-notices.md)
# are served by the aetower-release-router Worker in front of this project,
# so a website deploy can never take the appcast or installers down. The
# post-deploy tripwire verifies exactly that.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SITE_OUTPUT="${AETOWER_CLOUDFLARE_SITE_DIR:-$ROOT/dist/cloudflare-site}"
SITE_PROJECT="${AETOWER_CLOUDFLARE_PROJECT:-aetower-dev}"
BRANCH="${AETOWER_CLOUDFLARE_BRANCH:-master}"
PUBLIC_BASE_URL="${AETOWER_PUBLIC_BASE_URL:-https://aetower.dev}"
PYTHON_BIN="${PYTHON_BIN:-python3}"

sh "$ROOT/scripts/prepare-cloudflare-site.sh"

printf 'validating public claims before website deploy\n'
"$PYTHON_BIN" "$ROOT/scripts/validate-public-claims.py" --published

# Run from the repo root so wrangler discovers the website config.
(
    cd "$ROOT"
    npx wrangler@4 pages deploy "$SITE_OUTPUT" \
        --project-name "$SITE_PROJECT" \
        --branch "$BRANCH" \
        --commit-dirty=true
)

printf 'smoke-checking %s\n' "$PUBLIC_BASE_URL"
exec "$PYTHON_BIN" "$ROOT/scripts/check-deployed-website.py" "$PUBLIC_BASE_URL" "$SITE_PROJECT"
