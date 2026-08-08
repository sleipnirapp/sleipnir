import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { runtimeInfo, getCapability, listCapabilities } from "../dist/runtime.js";
import { isSleipnir } from "../dist/bridge.js";
import { SleipnirError } from "../dist/errors.js";

function withBridge(impl) {
  let last = "";
  globalThis.__sleipnir_invoke = (json) => {
    last = json;
    return impl(json);
  };
  return { lastRequest: () => last };
}

afterEach(() => {
  delete globalThis.__sleipnir_invoke;
});

test("isSleipnir reflects the presence of the native bridge", () => {
  assert.equal(isSleipnir(), false);
  withBridge(() => Promise.resolve());
  assert.equal(isSleipnir(), true);
});

test("runtimeInfo invokes the reserved handshake command and returns its facts", async () => {
  const facts = {
    protocolVersion: 1,
    runtimeVersion: "0.1.0",
    mode: "embedded",
    platform: "linux",
  };
  const bridge = withBridge(() =>
    Promise.resolve({ protocol: 1, id: "x", type: "response", ok: true, payload: facts }),
  );

  const info = await runtimeInfo();
  assert.deepEqual(info, facts);
  assert.equal(JSON.parse(bridge.lastRequest()).command, "sleipnir:runtime:info");
});

test("getCapability invokes the reserved command with the name and returns the CapabilityInfo", async () => {
  const info = {
    name: "notifications.show",
    available: false,
    enabled: true,
    platform: "linux",
    status: "unavailable",
    reason: "the \"notifications.show\" capability backend is not available on this system",
  };
  const bridge = withBridge(() =>
    Promise.resolve({ protocol: 1, id: "x", type: "response", ok: true, payload: info }),
  );

  const result = await getCapability("notifications.show");
  assert.deepEqual(result, info);
  const req = JSON.parse(bridge.lastRequest());
  assert.equal(req.command, "sleipnir:runtime:get-capability");
  assert.deepEqual(req.payload, { name: "notifications.show" });
});

test("getCapability rejects an unknown capability as UNKNOWN_CAPABILITY", async () => {
  withBridge(() =>
    Promise.reject({
      protocol: 1,
      id: "x",
      type: "response",
      ok: false,
      error: { code: "UNKNOWN_CAPABILITY", message: 'no capability named "nope.missing"' },
    }),
  );

  await assert.rejects(getCapability("nope.missing"), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "UNKNOWN_CAPABILITY");
    return true;
  });
});

test("listCapabilities invokes the reserved command and returns the array", async () => {
  const infos = [
    { name: "dialog.openFile", available: true, enabled: true, platform: "linux", status: "available", reason: "" },
    { name: "tray.get", available: false, enabled: false, platform: "linux", status: "permission-denied", reason: "the \"tray.read\" capability permission is not granted" },
  ];
  const bridge = withBridge(() =>
    Promise.resolve({ protocol: 1, id: "x", type: "response", ok: true, payload: infos }),
  );

  const result = await listCapabilities();
  assert.deepEqual(result, infos);
  assert.equal(JSON.parse(bridge.lastRequest()).command, "sleipnir:runtime:list-capabilities");
});

test("an incompatible runtime surfaces as a PROTOCOL_ERROR", async () => {
  withBridge(() =>
    Promise.reject({
      protocol: 1,
      id: "x",
      type: "response",
      ok: false,
      error: { code: "PROTOCOL_ERROR", message: "this runtime speaks protocol 2" },
    }),
  );

  await assert.rejects(runtimeInfo(), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "PROTOCOL_ERROR");
    return true;
  });
});
