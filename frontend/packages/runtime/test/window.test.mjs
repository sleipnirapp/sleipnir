// window.current() identifies the window the frontend runs in (0.4.0 ticket 07, prompt §7/§10).
// It maps to the reserved runtime command sleipnir:window:current; the runtime answers from the
// per-window RPC bridge, so the SDK just forwards the call and returns { id }.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { window as sleipnirWindow } from "../dist/window.js";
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

test("current() maps to the reserved sleipnir:window:current command", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ id: "settings" })));

  const result = await sleipnirWindow.current();
  assert.deepEqual(result, { id: "settings" });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:window:current");
  assert.equal(sent.type, "invoke");
  assert.ok(sent.id.length > 0, "every request carries a non-empty id");
});

test("current() surfaces a structured error when the runtime has no originating window", async () => {
  withBridge(() => Promise.reject(fail("WINDOW_NOT_FOUND", "this invocation has no originating window")));

  await assert.rejects(sleipnirWindow.current(), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "WINDOW_NOT_FOUND");
    return true;
  });
});

const WINDOW_INFO = {
  id: "settings",
  title: "Settings",
  status: "visible",
  visible: true,
  minimized: false,
  participatesInLifetime: true,
  route: "/settings",
};

test("create() maps to sleipnir:window:create and forwards the options", async () => {
  const bridge = withBridge(() => Promise.resolve(ok(WINDOW_INFO)));

  const info = await sleipnirWindow.create({ id: "settings", title: "Settings", route: "/settings" });
  assert.deepEqual(info, WINDOW_INFO);

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:window:create");
  assert.deepEqual(sent.payload, { id: "settings", title: "Settings", route: "/settings" });
});

test("get() sends { id } to sleipnir:window:get and parses the metadata", async () => {
  const bridge = withBridge(() => Promise.resolve(ok(WINDOW_INFO)));

  const info = await sleipnirWindow.get({ id: "settings" });
  assert.equal(info.id, "settings");

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:window:get");
  assert.deepEqual(sent.payload, { id: "settings" });
});

test("list() unwraps the { windows } response to an array", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ windows: [WINDOW_INFO] })));

  const windows = await sleipnirWindow.list();
  assert.deepEqual(windows, [WINDOW_INFO]);

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:window:list");
});

test("list() tolerates a missing windows field", async () => {
  withBridge(() => Promise.resolve(ok({})));
  assert.deepEqual(await sleipnirWindow.list(), []);
});

for (const [method, command] of [
  ["show", "sleipnir:window:show"],
  ["hide", "sleipnir:window:hide"],
  ["focus", "sleipnir:window:focus"],
  ["close", "sleipnir:window:close"],
  ["destroy", "sleipnir:window:destroy"],
]) {
  test(`${method}() maps to ${command} with { id }`, async () => {
    const bridge = withBridge(() => Promise.resolve(ok({})));

    await sleipnirWindow[method]({ id: "main" });

    const sent = JSON.parse(bridge.lastRequest());
    assert.equal(sent.command, command);
    assert.deepEqual(sent.payload, { id: "main" });
  });
}

test("a denied window command surfaces CAPABILITY_DENIED", async () => {
  withBridge(() => Promise.reject(fail("CAPABILITY_DENIED", "the \"window.create\" capability permission is not granted")));

  await assert.rejects(sleipnirWindow.create({ id: "x", title: "X" }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "CAPABILITY_DENIED");
    return true;
  });
});

test("destroy() then operating on a destroyed window surfaces WINDOW_NOT_FOUND", async () => {
  withBridge(() => Promise.reject(fail("WINDOW_NOT_FOUND", "no window with this id is registered")));

  await assert.rejects(sleipnirWindow.focus({ id: "settings" }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "WINDOW_NOT_FOUND");
    return true;
  });
});

// --- richer window controls (0.5.0 ticket 14) --------------------------------

// The id-only controls (minimize / maximize / restore) map to their commands with { id }, exactly
// like show/hide/focus above — they are generated capability wrappers re-exported through window.ts.
for (const [method, command] of [
  ["minimize", "sleipnir:window:minimize"],
  ["maximize", "sleipnir:window:maximize"],
  ["restore", "sleipnir:window:restore"],
]) {
  test(`${method}() maps to ${command} with { id }`, async () => {
    const bridge = withBridge(() => Promise.resolve(ok({})));

    await sleipnirWindow[method]({ id: "main" });

    const sent = JSON.parse(bridge.lastRequest());
    assert.equal(sent.command, command);
    assert.deepEqual(sent.payload, { id: "main" });
  });
}

test("setTitle() forwards { id, title } to sleipnir:window:set-title", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await sleipnirWindow.setTitle({ id: "main", title: "Renamed" });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:window:set-title");
  assert.deepEqual(sent.payload, { id: "main", title: "Renamed" });
});

test("setSize() forwards { id, width, height } to sleipnir:window:set-size", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await sleipnirWindow.setSize({ id: "main", width: 1024, height: 768 });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:window:set-size");
  assert.deepEqual(sent.payload, { id: "main", width: 1024, height: 768 });
});

test("getSize() maps to sleipnir:window:get-size and parses { width, height }", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ width: 1280, height: 720 })));

  const size = await sleipnirWindow.getSize({ id: "main" });
  assert.deepEqual(size, { width: 1280, height: 720 });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:window:get-size");
  assert.deepEqual(sent.payload, { id: "main" });
});

test("setResizable() forwards { id, resizable } to sleipnir:window:set-resizable", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await sleipnirWindow.setResizable({ id: "main", resizable: false });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:window:set-resizable");
  assert.deepEqual(sent.payload, { id: "main", resizable: false });
});

// The Wayland-restricted controls exist on the typed surface but surface WINDOW_OPERATION_UNAVAILABLE
// rather than faking success — the runtime is honest about what the compositor does not let a client
// drive (prompt §9). The SDK forwards the call; the honesty lives in the runtime op.
for (const [method, command, payload] of [
  ["getPosition", "sleipnir:window:get-position", { id: "main" }],
  ["setPosition", "sleipnir:window:set-position", { id: "main", x: 10, y: 20 }],
  ["setAlwaysOnTop", "sleipnir:window:set-always-on-top", { id: "main", alwaysOnTop: true }],
]) {
  test(`${method}() surfaces WINDOW_OPERATION_UNAVAILABLE on this platform`, async () => {
    const bridge = withBridge(() =>
      Promise.reject(fail("WINDOW_OPERATION_UNAVAILABLE", "not available on this platform")),
    );

    await assert.rejects(sleipnirWindow[method](payload), (err) => {
      assert.ok(err instanceof SleipnirError);
      assert.equal(err.code, "WINDOW_OPERATION_UNAVAILABLE");
      return true;
    });

    const sent = JSON.parse(bridge.lastRequest());
    assert.equal(sent.command, command);
    assert.deepEqual(sent.payload, payload);
  });
}
