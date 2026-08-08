// sleipnir.clipboard exposes four GENERATED capability methods in the universal slice: readText /
// writeText (0.3.0) and hasText / clear (0.5.0 ticket 16). hasText reports text presence WITHOUT
// reading the contents and resolves to { hasText }; clear replaces the clipboard with empty text and
// resolves to void. All GTK access lives in the Odin runtime; the frontend only forwards the typed
// request, so these tests cover command mapping, the hasText boolean, the void resolutions, and
// structured-error propagation (CAPABILITY_DENIED) against a faked bridge.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { clipboard } from "../dist/generated/sleipnir-runtime-api.js";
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

test("readText maps to sleipnir:clipboard:read-text and returns the text", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ text: "hello" })));

  const result = await clipboard.readText();

  assert.equal(JSON.parse(bridge.lastRequest()).command, "sleipnir:clipboard:read-text");
  assert.equal(result.text, "hello");
});

test("writeText maps to sleipnir:clipboard:write-text and forwards the request", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await clipboard.writeText({ text: "copied" });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:clipboard:write-text");
  assert.deepEqual(sent.payload, { text: "copied" });
});

test("hasText maps to sleipnir:clipboard:has-text and returns { hasText: true }", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ hasText: true })));

  const result = await clipboard.hasText();

  assert.equal(JSON.parse(bridge.lastRequest()).command, "sleipnir:clipboard:has-text");
  assert.equal(result.hasText, true);
});

test("hasText resolves { hasText: false } for an empty clipboard — not an error", async () => {
  withBridge(() => Promise.resolve(ok({ hasText: false })));

  const result = await clipboard.hasText();
  assert.equal(result.hasText, false);
});

test("clear maps to sleipnir:clipboard:clear and resolves (void)", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await assert.doesNotReject(clipboard.clear());
  assert.equal(JSON.parse(bridge.lastRequest()).command, "sleipnir:clipboard:clear");
});

test("a denied clipboard capability surfaces CAPABILITY_DENIED", async () => {
  withBridge(() => Promise.reject(fail("CAPABILITY_DENIED", 'the "clipboard.readText" capability permission is not granted')));

  await assert.rejects(
    clipboard.hasText(),
    (err) => {
      assert.ok(err instanceof SleipnirError);
      assert.equal(err.code, "CAPABILITY_DENIED");
      return true;
    },
  );
});
