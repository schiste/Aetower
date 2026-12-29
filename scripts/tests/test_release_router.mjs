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
const headers = new Headers({ ...conditional, Accept: "application/zip", "If-Match": '"current"' });
for (const name of credentials) headers.set(name, "fixture");
const request = new Request(url, { headers });

let stored;
let upstream;
globalThis.caches = {
  default: {
    async match(key) {
      assert.equal(key.headers.get("Range"), "bytes=1-2");
      if (stored) return new Response(bytes.slice(1, 3), { status: 206 });
    },
    async put(key, response) {
      assert.equal(key.url, url);
      assert.deepEqual([...key.headers], []);
      stored = new Uint8Array(await response.arrayBuffer());
    },
  },
};
globalThis.fetch = async (target, options) => {
  upstream = { target, ...options };
  return new Response(bytes);
};
const result = await router.fetch(request);
assert.equal(upstream.target, "https://aetower-releases.pages.dev/releases/example.zip?v=1");
assert.equal(upstream.method, "GET");
assert.equal(upstream.headers.get("Accept"), "application/zip");
assert.equal(upstream.headers.get("If-Match"), '"current"');
for (const name of [...credentials, ...Object.keys(conditional)]) {
  assert.equal(upstream.headers.has(name), false, "origin received " + name);
}
assert.deepEqual(stored, bytes);
assert.equal(result.status, 206);
assert.equal(result.headers.get("x-aetower-release-router"), "1");
assert.deepEqual(new Uint8Array(await result.arrayBuffer()), bytes.slice(1, 3));

globalThis.fetch = async (target, options) => {
  upstream = { target, ...options };
  return new Response(null, { status: 404 });
};
const missing = await router.fetch(new Request(url, { method: "HEAD", headers }));
assert.equal(upstream.method, "HEAD");
assert.equal(upstream.headers.has("Cookie"), false);
assert.equal(missing.status, 404);
assert.equal(missing.headers.get("x-aetower-release-router"), "1");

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
