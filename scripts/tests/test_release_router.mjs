// Offline Worker integration. Load the Wrangler module as ESM without a package.json.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";

const source = readFileSync(new URL("../../infra/release-router/src/worker.js", import.meta.url));
const { default: router } = await import("data:text/javascript;base64," + source.toString("base64"));
const url = "https://aetower.dev/releases/example.zip?v=1";
const bytes = new Uint8Array([0, 255, 13, 10, 128]);
const conditional = { Range: "bytes=1-2", "If-None-Match": '"old"', "If-Modified-Since": "fixture" };
const credentials = ["Authorization", "Proxy-Authorization", "Cookie", "X-Api-Key",
                     "CF-Access-Client-Secret", "CF-Access-Jwt-Assertion"];
const headers = new Headers({ ...conditional, Accept: "application/zip" });
for (const name of credentials) headers.set(name, "fixture");
const request = new Request(url, { headers });

let stored;
let upstream;
let originReads = 0;
globalThis.caches = {
  default: {
    async match(key) {
      assert.equal(key.headers.get("Range"), "bytes=1-2");
      if (stored) return new Response(stored.slice(1, 3), { status: 206 });
    },
    async put(key, response) {
      assert.equal(key.url, url);
      assert.deepEqual([...key.headers], []);
      stored = new Uint8Array(await response.arrayBuffer());
    },
  },
};
globalThis.fetch = async (target, options) => {
  originReads += 1;
  upstream = { target, ...options };
  return new Response(bytes);
};
const result = await router.fetch(request);
assert.equal(upstream.target, "https://aetower-releases.pages.dev/releases/example.zip?v=1");
assert.equal(upstream.method, "GET");
assert.equal(upstream.signal, request.signal);
assert.equal(upstream.headers.get("Accept"), "application/zip");
for (const name of [...credentials, ...Object.keys(conditional)]) {
  assert.equal(upstream.headers.has(name), false, "origin received " + name);
}
assert.deepEqual(stored, bytes);
assert.equal(result.status, 206);
assert.equal(result.headers.get("x-aetower-release-router"), "1");
assert.deepEqual(new Uint8Array(await result.arrayBuffer()), bytes.slice(1, 3));
assert.equal(originReads, 1, "cold range should fetch the full release once");

originReads = 0;
const warm = await router.fetch(request);
assert.equal(warm.status, 206);
assert.equal(warm.headers.get("x-aetower-release-router"), "1");
assert.deepEqual(new Uint8Array(await warm.arrayBuffer()), bytes.slice(1, 3));
assert.equal(originReads, 0, "warm range should use only cached bytes");

globalThis.fetch = async (target, options) => {
  upstream = { target, ...options };
  return new Response(null, { status: 404 });
};
const missing = await router.fetch(new Request(url, { method: "HEAD", headers }));
assert.equal(upstream.method, "HEAD");
assert.equal(upstream.headers.has("Cookie"), false);
assert.equal(missing.status, 404);
assert.equal(missing.headers.get("x-aetower-release-router"), "1");

// Pages owns the preconditions the Cache API ignores. Neither success nor
// failure should read or populate the shared entry.
for (const [name, value, status] of [
  ["If-Match", '"current"', 200],
  ["If-Match", '"old"', 412],
  ["If-Unmodified-Since", "Tue, 15 Nov 1994 12:45:26 GMT", 200],
  ["If-Unmodified-Since", "Mon, 14 Nov 1994 12:45:26 GMT", 412],
]) {
  const conditions = new Headers({ [name]: value, Accept: "application/zip" });
  for (const header of credentials) conditions.set(header, "fixture");
  let lookups = 0;
  let writes = 0;
  caches.default.match = async () => { lookups += 1; };
  caches.default.put = async () => { writes += 1; };
  globalThis.fetch = async (target, options) => {
    upstream = { target, ...options };
    return new Response(status === 200 ? bytes : null, { status });
  };
  const direct = await router.fetch(new Request(url, { headers: conditions }));
  assert.equal(lookups, 0, name + " reached the shared cache");
  assert.equal(writes, 0, name + " populated the shared cache");
  assert.equal(upstream.headers.get(name), value);
  for (const header of credentials) assert.equal(upstream.headers.has(header), false);
  assert.equal(direct.status, status);
  assert.equal(direct.headers.get("x-aetower-release-router"), "1");
  assert.deepEqual(new Uint8Array(await direct.arrayBuffer()), status === 200 ? bytes : new Uint8Array());
}

// Model a Cache API which slices any Range regardless of If-Range.
const current = '"current"';
const weak = 'W/"current"';
const date = "Tue, 15 Nov 1994 12:45:26 GMT";
for (const cold of [false, true]) {
  for (const [validator, etag, resume] of [
    [current, current, true],
    [current, '"CURRENT"', false],
    [current, undefined, false],
    [current, weak, false],
    [weak, weak, false],
    [date, date, false],
    ['"a", "b"', '"a", "b"', false],
    ["*", "*", false],
    ["", "", false],
  ]) {
    let ready = !cold;
    let partial;
    let origin;
    const responseHeaders = etag === undefined ? {} : { ETag: etag };
    globalThis.fetch = async () => {
      origin = new Response(bytes, { headers: responseHeaders });
      return origin;
    };
    caches.default.match = async (key) => {
      if (!ready) return;
      if (!key.headers.has("Range")) {
        assert.equal(key.headers.has("If-Range"), false);
        return new Response(bytes, { headers: responseHeaders });
      }
      partial = new Response(bytes.slice(1, 3), { status: 206, headers: responseHeaders });
      return partial;
    };
    caches.default.put = async (_key, copy) => {
      assert.deepEqual(new Uint8Array(await copy.arrayBuffer()), bytes);
      ready = true;
    };
    const resumed = await router.fetch(new Request(url, {
      headers: { Range: "bytes=1-2", "If-Range": validator },
    }));
    assert.equal(Boolean(origin), cold);
    assert.equal(resumed.status, resume ? 206 : 200);
    assert.equal(resumed.headers.get("x-aetower-release-router"), "1");
    assert.equal(partial.bodyUsed, !resume, "discard an unsafe partial response");
    if (cold) assert.equal(origin.bodyUsed, resume, "preserve the exact whole-body fallback");
    assert.deepEqual(new Uint8Array(await resumed.arrayBuffer()), resume ? bytes.slice(1, 3) : bytes);
  }
}

// Even if the whole-response retry returns another 206, discard it. A racing
// cache fill may then match If-Range yet disagree with the fresh origin bytes.
let filled = false;
const stale = [];
caches.default.match = async () => {
  const part = new Response(new Uint8Array([9, 9]), {
    status: 206, headers: { ETag: filled ? '"old"' : current },
  });
  stale.push(part);
  return part;
};
caches.default.put = async (_key, copy) => {
  await copy.arrayBuffer();
  filled = true;
};
globalThis.fetch = async () => new Response(bytes, { headers: { ETag: current } });
const raced = await router.fetch(new Request(url, {
  headers: { Range: "bytes=1-2", "If-Range": '"old"' },
}));
assert.equal(raced.status, 200);
assert.equal(stale.length, 3);
assert.ok(stale.every((part) => part.bodyUsed));
assert.deepEqual(new Uint8Array(await raced.arrayBuffer()), bytes);

// A revalidated hit bypasses the origin. Failed origin reads cannot populate the cache.
globalThis.fetch = async () => { throw new Error("offline fixture"); };
caches.default.match = async () => new Response(null, { status: 304 });
assert.equal((await router.fetch(request)).status, 304);
caches.default.match = async () => undefined;
const diagnostics = [];
console.error = (...args) => diagnostics.push(args);
const unavailable = await router.fetch(request);
assert.equal(unavailable.status, 502);
assert.equal(unavailable.headers.get("cache-control"), "no-store");
assert.equal(await unavailable.text(), "release origin unavailable\n");

assert.deepEqual(diagnostics.pop(), ["release_router_failed", { operation: "origin" }]);

// The cache is optional. Failed cache operations should preserve the original bytes.
const privateFailure = new Error("never log URL or credentials " + url);
globalThis.fetch = async () => new Response(bytes);
for (const failing of ["lookup", "store", "revalidate"]) {
  let matches = 0;
  let writes = 0;
  caches.default.match = async () => {
    matches += 1;
    if (failing === (matches === 1 ? "lookup" : "revalidate")) throw privateFailure;
  };
  caches.default.put = async (_key, value) => {
    writes += 1;
    await value.arrayBuffer();
    if (failing === "store") throw privateFailure;
  };
  const direct = await router.fetch(request);
  assert.equal(direct.status, 200);
  assert.equal(direct.headers.get("x-aetower-release-router"), "1");
  assert.deepEqual(new Uint8Array(await direct.arrayBuffer()), bytes);
  assert.deepEqual(diagnostics.splice(0), [["release_router_failed", { operation: failing }]]);
  assert.equal(matches, failing === "revalidate" ? 2 : 1);
  assert.equal(writes, failing === "lookup" ? 0 : 1);
}

// A cold conditional hit must retire the original full body, even for a 304.
for (const [name, value, status] of [
  ["Range", "bytes=1-2", 206],
  ["If-None-Match", '"current"', 304],
  ["If-Modified-Since", "fixture", 304],
  ["If-None-Match", '"old"', 200],
]) {
  const origin = new Response(bytes);
  globalThis.fetch = async () => origin;
  const body = status === 206 ? bytes.slice(1, 3) : status === 304 ? null : bytes;
  let written = false;
  caches.default.put = async (_key, copy) => {
    assert.deepEqual(new Uint8Array(await copy.arrayBuffer()), bytes);
    written = true;
  };
  caches.default.match = async () => {
    if (written) return new Response(body, { status });
  };
  const hit = await router.fetch(new Request(url, { headers: { [name]: value } }));
  assert.equal(hit.status, status);
  assert.equal(origin.bodyUsed, true, "unused origin was not cancelled");
  assert.deepEqual(new Uint8Array(await hit.arrayBuffer()), body ?? new Uint8Array());
}

// A rejected or no-op put can leave its branch entirely unread. Cancelling
// just that branch must not delay the response until the client consumes it.
caches.default.match = async () => undefined;
for (const reject of [true, false]) {
  let copy;
  let controller;
  globalThis.fetch = async () => new Response(new ReadableStream({
    start(stream) { controller = stream; },
  }));
  caches.default.put = async (_key, value) => {
    copy = value;
    if (reject) throw privateFailure;
  };
  const fallback = await router.fetch(request);
  assert.equal(copy.bodyUsed, true);
  controller.enqueue(bytes);
  controller.close();
  assert.deepEqual(new Uint8Array(await fallback.arrayBuffer()), bytes);
  assert.deepEqual(diagnostics.splice(0), reject ? [["release_router_failed", { operation: "store" }]] : []);
}

// An ordinary download begins before a slow cache write and never re-matches.
const pending = [];
const ctx = { waitUntil(task) { pending.push(task); } };
let resume;
const pause = new Promise((resolve) => { resume = resolve; });
let matches = 0;
globalThis.fetch = async () => new Response(bytes);
caches.default.match = async () => { matches += 1; };
caches.default.put = async (_key, copy) => {
  await pause;
  stored = new Uint8Array(await copy.arrayBuffer());
};
stored = undefined;
const download = await router.fetch(new Request(url), {}, ctx);
assert.equal(pending.length, 1);
assert.equal(matches, 1);
assert.deepEqual(new Uint8Array(await download.arrayBuffer()), bytes);
assert.equal(stored, undefined);
resume();
await Promise.all(pending.splice(0));
assert.deepEqual(stored, bytes);

// If the event cannot retain the write, finish it before returning the body.
stored = undefined;
const unscheduled = await router.fetch(new Request(url), {}, { waitUntil() { throw privateFailure; } });
assert.deepEqual(stored, bytes);
assert.deepEqual(new Uint8Array(await unscheduled.arrayBuffer()), bytes);
assert.deepEqual(diagnostics.splice(0), [["release_router_failed", { operation: "schedule" }]]);

// If the cache refuses a write and the client disconnects, both branches
// close. A rejection during cleanup must also be handled without leaking data.
let cancellations = 0;
globalThis.fetch = async () => new Response(new ReadableStream({
  cancel() { cancellations += 1; throw privateFailure; },
}));
caches.default.put = async () => { throw privateFailure; };
const disconnected = await router.fetch(new Request(url), {}, ctx);
await assert.rejects(disconnected.body.cancel(), privateFailure);
await Promise.all(pending.splice(0));
assert.equal(cancellations, 1);
assert.deepEqual(diagnostics.splice(0), [
  ["release_router_failed", { operation: "store" }],
  ["release_router_failed", { operation: "cancel" }],
]);

const abort = new AbortController();
const interrupted = new Request(url, { signal: abort.signal });
globalThis.fetch = async (_target, options) => {
  upstream = options;
  abort.abort(privateFailure);
  options.signal.throwIfAborted();
  return new Response(bytes);
};
assert.equal((await router.fetch(interrupted)).status, 502);
assert.equal(upstream.signal.aborted, true);
assert.deepEqual(diagnostics.splice(0), [["release_router_failed", { operation: "origin" }]]);
