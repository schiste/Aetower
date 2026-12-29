// Proxies aetower.dev release paths to the aetower-releases Pages project.
//
// Pure passthrough for bodies: bytes are streamed exactly as Pages serves
// them (Sparkle EdDSA signatures are over exact bytes; never transform).
//
// Range and conditional handling: the *.pages.dev origin ignores Range
// headers (200 + full body) and Workers subrequests to it bypass the edge
// fetch-cache, so this worker fronts the origin with the Cache API instead.
// caches.default.match() natively serves 206 for ranged requests and 304 for
// If-None-Match/If-Modified-Since from a stored full response — restoring
// the behavior the zone cache provided before the site/payload split
// (Sparkle download resume relies on 206). Entries expire per the payload's
// Cache-Control (immutable for versioned artifacts, 120 s for aliases), and
// only 200s are ever stored, so errors are never cached.
//
// Note: the Cache API is a no-op on the workers.dev preview host — there,
// every request takes the direct-fetch fallback path, which is still a
// correct (rangeless) proxy. 206/304 behavior is only observable on the
// aetower.dev routes.
const ORIGIN = "https://aetower-releases.pages.dev";
const PUBLIC_HEADERS = [
  "accept", "accept-encoding", "accept-language", "cache-control", "origin", "pragma",
  "if-match", "if-unmodified-since", "if-range", "user-agent",
];

export default {
  async fetch(request, _env, ctx) {
    const url = new URL(request.url);
    const originUrl = ORIGIN + url.pathname + url.search;
    // The Cache API does not enforce these origin preconditions.
    const originOnly = request.headers.has("if-match") || request.headers.has("if-unmodified-since");
    let cache = request.method === "GET" && !originOnly ? caches.default : null;
    if (cache) {
      try {
        const cached = await matchRelease(cache, request, ctx);
        if (cached) return withMarker(cached);
      } catch {
        reportFailure("lookup");
        cache = null;
      }
    }

    // Public files need no visitor credentials at the separate Pages origin.
    // Leave Range, If-None-Match and If-Modified-Since to cache.match.
    const originHeaders = new Headers();
    for (const name of PUBLIC_HEADERS) {
      const value = request.headers.get(name);
      if (value !== null) originHeaders.set(name, value);
    }

    let response;
    try {
      response = await fetch(originUrl, {
        method: request.method,
        headers: originHeaders,
        signal: request.signal,
        redirect: "follow", // absorb Pages-internal redirects; never leak a pages.dev Location
      });
    } catch {
      reportFailure("origin");
      return new Response("release origin unavailable\n", {
        status: 502,
        headers: { "cache-control": "no-store" },
      });
    }

    if (cache && response.status === 200) {
      const conditional = ["range", "if-none-match", "if-modified-since"]
        .some((name) => request.headers.has(name));
      const write = store(cache, request.url, response, ctx);
      if (!conditional && keepAlive(ctx, write)) return withMarker(response);

      // Only cold range and conditional requests need the stored response.
      // Preserve the exact origin bytes until a successful re-match, since
      // a second fetch of a mutable release alias could serve a different file.
      if (await write && conditional) {
        try {
          const stored = await matchRelease(cache, request, ctx, response);
          if (stored) {
            const hit = withMarker(stored);
            discard(response, ctx);
            return hit;
          }
        } catch {
          reportFailure("revalidate");
        }
      }
    }

    return withMarker(response);
  },
};

async function matchRelease(cache, request, ctx, origin) {
  const hit = await cache.match(request);
  if (hit?.status !== 206) return hit;

  // Cache.match can slice a different release at a mutable alias. Only a
  // single strong entity-tag can prove that a resume uses the same bytes.
  const validator = request.headers.get("if-range");
  const strongMatch = validator !== null &&
    /^"[\x21\x23-\x7e\x80-\xff]*"$/.test(validator) &&
    hit.headers.get("etag") === validator &&
    (!origin || origin.headers.get("etag") === validator);
  const ranged = request.headers.has("range");
  if (ranged && (validator === null || strongMatch)) return hit;

  discard(hit, ctx);
  if (origin || !ranged) return; // A cold miss still owns the original body.

  // A warm mismatch can restart from the full cached copy. Keep independent
  // If-None-Match and If-Modified-Since checks intact on the second lookup.
  const headers = new Headers(request.headers);
  headers.delete("range");
  headers.delete("if-range");
  const full = await cache.match(new Request(request.url, { headers }));
  if (full?.status !== 206) return full;
  discard(full, ctx);
}

async function store(cache, url, response, ctx) {
  let copy;
  try {
    copy = response.clone();
    // Store the full release under the public URL without request headers.
    await cache.put(new Request(url), copy);
    return true;
  } catch {
    reportFailure("store");
    return false;
  } finally {
    // Cache API failures and preview-host no-ops may leave a readable branch.
    discard(copy, ctx);
  }
}

function discard(response, ctx) {
  const body = response?.body;
  if (!body || body.locked) return;
  // A single tee cancellation can stay pending until its sibling finishes.
  // The client must be able to receive that sibling immediately.
  const cancellation = Promise.resolve()
    .then(() => body.cancel())
    .catch(() => reportFailure("cancel"));
  keepAlive(ctx, cancellation);
}

function keepAlive(ctx, task) {
  if (typeof ctx?.waitUntil !== "function") return false;
  try {
    ctx.waitUntil(task);
    return true;
  } catch {
    reportFailure("schedule");
    return false;
  }
}

function withMarker(response) {
  // fetch()/cache.match() responses have immutable headers; re-wrap (the
  // body still streams) to add the marker the deploy verification checks.
  const out = new Response(response.body, response);
  out.headers.set("x-aetower-release-router", "1");
  return out;
}

function reportFailure(operation) {
  // Platform exceptions may contain a private query string or headers.
  console.error("release_router_failed", { operation });
}
