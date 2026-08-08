// sleipnir.shell.openExternal opens a validated external URL through the OS handler (0.5.0 ticket
// 07, prompt §6/§25). It is a GENERATED capability namespace in the universal slice — the single
// method openExternal (permission shell.openExternal), resolving to void. All URL validation and
// the scheme allowlist live in the Odin runtime; the frontend only forwards the typed request, so
// these tests cover command mapping, the void resolution, and structured-error propagation against
// a faked bridge.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { shell } from "../dist/generated/sleipnir-runtime-api.js";
import { SleipnirError } from "../dist/errors.js";

function withBridge(impl) {
  let last = "";
  globalThis.__sleipnir_invoke = (json) => {
    last = json;
    return impl(json);
  };
  return { lastRequest: () => last };
}

function ok(payload) {
  return { protocol: 1, id: "x", type: "response", ok: true, payload };
}

function fail(code, message) {
  return { protocol: 1, id: "x", type: "response", ok: false, error: { code, message } };
}

afterEach(() => {
  delete globalThis.__sleipnir_invoke;
});

test("openExternal maps to sleipnir:shell:open-external and forwards the url", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await shell.openExternal({ url: "https://example.com" });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:shell:open-external");
  assert.deepEqual(sent.payload, { url: "https://example.com" });
});

test("openExternal resolves (void) on success without throwing", async () => {
  withBridge(() => Promise.resolve(ok({})));

  // A void capability resolves with the empty wire payload; the point is that a granted, valid
  // call settles successfully rather than rejecting.
  await assert.doesNotReject(shell.openExternal({ url: "mailto:person@example.com" }));
});

test("a denied scheme surfaces URL_SCHEME_DENIED", async () => {
  withBridge(() => Promise.reject(fail("URL_SCHEME_DENIED", "the URL scheme is not in the allowed set")));

  await assert.rejects(shell.openExternal({ url: "ftp://example.com" }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "URL_SCHEME_DENIED");
    return true;
  });
});

test("a malformed URL surfaces INVALID_URL", async () => {
  withBridge(() => Promise.reject(fail("INVALID_URL", "the URL has no scheme")));

  await assert.rejects(shell.openExternal({ url: "not a url" }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "INVALID_URL");
    return true;
  });
});

test("a denied capability surfaces CAPABILITY_DENIED", async () => {
  withBridge(() => Promise.reject(fail("CAPABILITY_DENIED", "the \"shell.openExternal\" capability permission is not granted")));

  await assert.rejects(shell.openExternal({ url: "https://example.com" }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "CAPABILITY_DENIED");
    return true;
  });
});
