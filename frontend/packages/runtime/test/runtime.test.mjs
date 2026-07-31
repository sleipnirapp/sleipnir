import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { runtimeInfo } from "../dist/runtime.js";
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
