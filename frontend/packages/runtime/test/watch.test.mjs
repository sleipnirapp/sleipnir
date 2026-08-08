// sleipnir.fs.watch.* controls filesystem watchers (0.5.0 ticket 12, prompt §8). It is a GENERATED,
// NESTED capability namespace in the universal slice — start / get / list / stop under fs.watch. All
// authorization, the watcher registry and the inotify reader live in the Odin runtime; the frontend only
// forwards the typed request and receives the watcher facts, so these tests cover command mapping (the
// nested fs.watch.* → sleipnir:fs:watch:* names), the void stop, and structured-error propagation
// (WATCH_PATH_NOT_ALLOWED, CAPABILITY_DENIED) against a faked bridge.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { fs } from "../dist/generated/sleipnir-runtime-api.js";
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

test("start maps to sleipnir:fs:watch:start and returns the watcher", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ id: "watch-0", path: "/tmp/project", recursive: true })));

  const res = await fs.watch.start({ path: "/tmp/project", recursive: true, events: ["created", "removed"] });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:fs:watch:start");
  assert.deepEqual(sent.payload, { path: "/tmp/project", recursive: true, events: ["created", "removed"] });
  assert.deepEqual(res, { id: "watch-0", path: "/tmp/project", recursive: true });
});

test("get maps to sleipnir:fs:watch:get", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ id: "watch-0", path: "/tmp/project", recursive: false })));

  const res = await fs.watch.get({ id: "watch-0" });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:fs:watch:get");
  assert.deepEqual(sent.payload, { id: "watch-0" });
  assert.equal(res.id, "watch-0");
});

test("list maps to sleipnir:fs:watch:list and needs no argument", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ watchers: [{ id: "watch-0", path: "/tmp/a", recursive: true }] })));

  const res = await fs.watch.list();

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:fs:watch:list");
  assert.equal(res.watchers.length, 1);
});

test("stop maps to sleipnir:fs:watch:stop and resolves void", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await fs.watch.stop({ id: "watch-0" });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:fs:watch:stop");
  assert.deepEqual(sent.payload, { id: "watch-0" });
});

test("an out-of-scope path surfaces WATCH_PATH_NOT_ALLOWED", async () => {
  withBridge(() => Promise.reject(fail("WATCH_PATH_NOT_ALLOWED", "the watch path is not within any authorized filesystem.watch scope")));

  await assert.rejects(fs.watch.start({ path: "/etc", recursive: false, events: [] }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "WATCH_PATH_NOT_ALLOWED");
    return true;
  });
});

test("a denied capability surfaces CAPABILITY_DENIED", async () => {
  withBridge(() => Promise.reject(fail("CAPABILITY_DENIED", "the \"filesystem.watch\" capability permission is not granted")));

  await assert.rejects(fs.watch.start({ path: "/tmp/a", recursive: false, events: [] }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "CAPABILITY_DENIED");
    return true;
  });
});
