// sleipnir.shortcuts registers application-scoped global keyboard shortcuts (0.5.0 ticket 10, prompt
// §4/§25). It is a GENERATED capability namespace in the universal slice — register/unregister
// (permission shortcuts.manage) and list (shortcuts.read). All normalisation, conflict detection and
// the portal bind live in the Odin runtime; the frontend only forwards the typed request and receives
// the EFFECTIVE trigger, so these tests cover command mapping, register/list results, the void
// unregister, and structured-error propagation (including the honest SHORTCUT_UNAVAILABLE) against a
// faked bridge.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { shortcuts } from "../dist/generated/sleipnir-runtime-api.js";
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

test("register maps to sleipnir:shortcuts:register and forwards id + accelerator", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ id: "toggle", accelerator: "Ctrl+Shift+SPACE" })));

  const info = await shortcuts.register({ id: "toggle", accelerator: "Ctrl+Shift+Space" });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:shortcuts:register");
  assert.deepEqual(sent.payload, { id: "toggle", accelerator: "Ctrl+Shift+Space" });
  // The response carries the EFFECTIVE trigger the compositor bound, which may differ from the request.
  assert.deepEqual(info, { id: "toggle", accelerator: "Ctrl+Shift+SPACE" });
});

test("unregister maps to sleipnir:shortcuts:unregister and resolves void", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await assert.doesNotReject(shortcuts.unregister({ id: "toggle" }));
  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:shortcuts:unregister");
  assert.deepEqual(sent.payload, { id: "toggle" });
});

test("list maps to sleipnir:shortcuts:list and returns the registered shortcuts", async () => {
  withBridge(() => Promise.resolve(ok({ shortcuts: [{ id: "toggle", accelerator: "Super+Shift+SPACE" }] })));

  const res = await shortcuts.list();
  assert.deepEqual(res.shortcuts, [{ id: "toggle", accelerator: "Super+Shift+SPACE" }]);
});

test("a conflicting accelerator surfaces SHORTCUT_CONFLICT", async () => {
  withBridge(() => Promise.reject(fail("SHORTCUT_CONFLICT", "the accelerator is already registered by another shortcut")));

  await assert.rejects(shortcuts.register({ id: "b", accelerator: "Ctrl+Shift+Space" }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "SHORTCUT_CONFLICT");
    return true;
  });
});

test("a malformed accelerator surfaces INVALID_ACCELERATOR", async () => {
  withBridge(() => Promise.reject(fail("INVALID_ACCELERATOR", "the accelerator is empty, malformed, or names no key")));

  await assert.rejects(shortcuts.register({ id: "bad", accelerator: "Ctrl+" }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "INVALID_ACCELERATOR");
    return true;
  });
});

test("an unbindable shortcut surfaces the honest SHORTCUT_UNAVAILABLE", async () => {
  withBridge(() => Promise.reject(fail("SHORTCUT_UNAVAILABLE", "global shortcuts are not available on this system")));

  await assert.rejects(shortcuts.register({ id: "toggle", accelerator: "Ctrl+Shift+Space" }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "SHORTCUT_UNAVAILABLE");
    return true;
  });
});

test("a denied capability surfaces CAPABILITY_DENIED", async () => {
  withBridge(() => Promise.reject(fail("CAPABILITY_DENIED", "the \"shortcuts.manage\" capability permission is not granted")));

  await assert.rejects(shortcuts.register({ id: "toggle", accelerator: "Ctrl+Shift+Space" }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "CAPABILITY_DENIED");
    return true;
  });
});
