// sleipnir.application.{getInfo,exit} control the application lifecycle from the frontend (0.4.0
// tickets 08 + 12, prompt §19/§25). Both are GENERATED capability wrappers in the universal slice:
// getInfo maps to sleipnir:application:get-info; exit maps to sleipnir:application:exit and forwards
// the requested exit code. Both are capability-gated at the runtime; here the SDK is tested against a
// faked bridge, so these assert the command mapping, serialization, response parsing and errors.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { application } from "../dist/generated/sleipnir-runtime-api.js";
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

const APP_INFO = {
  name: "Notes",
  version: "0.3.0-alpha",
  status: "running",
  lifetime: "exit-on-last-window-close",
  startup: "visible",
};

test("getInfo() maps to sleipnir:application:get-info and parses the response", async () => {
  const bridge = withBridge(() => Promise.resolve(ok(APP_INFO)));

  const info = await application.getInfo();
  assert.deepEqual(info, APP_INFO);

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:application:get-info");
});

test("exit({ code }) maps to sleipnir:application:exit and forwards the code", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ status: "stopping", reason: "explicit-request", alreadyStopping: false })));

  const result = await application.exit({ code: 2 });
  assert.equal(result.status, "stopping");
  assert.equal(result.alreadyStopping, false);

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:application:exit");
  assert.deepEqual(sent.payload, { code: 2 });
});

test("a second exit resolves as an idempotent already-stopping result", async () => {
  withBridge(() => Promise.resolve(ok({ status: "stopping", reason: "explicit-request", alreadyStopping: true })));

  const result = await application.exit({ code: 0 });
  assert.equal(result.alreadyStopping, true);
});

test("exit() before the app is running surfaces APPLICATION_NOT_RUNNING", async () => {
  withBridge(() => Promise.reject(fail("APPLICATION_NOT_RUNNING", "the application is not running")));

  await assert.rejects(application.exit({ code: 0 }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "APPLICATION_NOT_RUNNING");
    return true;
  });
});

test("a denied application command surfaces CAPABILITY_DENIED", async () => {
  withBridge(() => Promise.reject(fail("CAPABILITY_DENIED", "the \"application.read\" capability permission is not granted")));

  await assert.rejects(application.getInfo(), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "CAPABILITY_DENIED");
    return true;
  });
});
