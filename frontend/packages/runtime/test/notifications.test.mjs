// sleipnir.notifications shows desktop notifications (0.5.0 ticket 09, prompt §3/§25). It is a GENERATED
// capability namespace in the universal slice — show and isAvailable (both permission notifications.show).
// All validation, icon materialisation, tag/replace bookkeeping and the D-Bus call live in the Odin
// runtime; the frontend only forwards the typed request and receives the stable id, so these tests cover
// command mapping, the show result, the availability query, and structured-error propagation (including
// the honest NOTIFICATIONS_UNAVAILABLE) against a faked bridge.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { notifications } from "../dist/generated/sleipnir-runtime-api.js";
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

test("show maps to sleipnir:notifications:show and returns the stable id", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ id: "1" })));

  const res = await notifications.show({ title: "Build done", body: "all green" });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:notifications:show");
  assert.deepEqual(sent.payload, { title: "Build done", body: "all green" });
  assert.deepEqual(res, { id: "1" });
});

test("show forwards the optional icon / tag / silent fields", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ id: "2" })));

  await notifications.show({ title: "Progress", icon: "/icons/alert.png", tag: "job", silent: true });

  const sent = JSON.parse(bridge.lastRequest());
  assert.deepEqual(sent.payload, { title: "Progress", icon: "/icons/alert.png", tag: "job", silent: true });
});

test("isAvailable maps to sleipnir:notifications:is-available and reports availability", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ available: true })));

  const res = await notifications.isAvailable();

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:notifications:is-available");
  assert.deepEqual(res, { available: true });
});

test("a missing title surfaces INVALID_NOTIFICATION", async () => {
  withBridge(() => Promise.reject(fail("INVALID_NOTIFICATION", "a notification needs a non-empty title")));

  await assert.rejects(notifications.show({ title: "" }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "INVALID_NOTIFICATION");
    return true;
  });
});

test("an unsupported icon surfaces INVALID_NOTIFICATION_ICON", async () => {
  withBridge(() => Promise.reject(fail("INVALID_NOTIFICATION_ICON", "the notification icon format is not supported")));

  await assert.rejects(notifications.show({ title: "Hi", icon: "alert.txt" }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "INVALID_NOTIFICATION_ICON");
    return true;
  });
});

test("a daemon-less desktop surfaces the honest NOTIFICATIONS_UNAVAILABLE", async () => {
  withBridge(() => Promise.reject(fail("NOTIFICATIONS_UNAVAILABLE", "desktop notifications are not available on this system")));

  await assert.rejects(notifications.show({ title: "Hi" }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "NOTIFICATIONS_UNAVAILABLE");
    return true;
  });
});

test("a denied capability surfaces CAPABILITY_DENIED", async () => {
  withBridge(() => Promise.reject(fail("CAPABILITY_DENIED", "the \"notifications.show\" capability permission is not granted")));

  await assert.rejects(notifications.show({ title: "Hi" }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "CAPABILITY_DENIED");
    return true;
  });
});
