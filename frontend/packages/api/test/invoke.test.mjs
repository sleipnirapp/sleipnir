// SDK unit tests run against the compiled ESM output in ../dist. The package
// ships as ESM with declarations; testing the built artefact keeps the runner
// dependency-free (Node's built-in test runner, no transpiler) and doubles as a
// smoke test of the build.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { invoke, pendingTimerCount } from "../dist/invoke.js";
import { SleipnirError } from "../dist/errors.js";

// Install a fake native bridge and capture the last request the SDK sent.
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

function fail(code, message, details) {
  return { protocol: 1, id: "x", type: "response", ok: false, error: { code, message, details } };
}

afterEach(() => {
  delete globalThis.__sleipnir_invoke;
  assert.equal(pendingTimerCount(), 0, "no timeout timer should outlive a call");
});

test("resolves with the response payload and sends a well-formed request", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ message: "hi Ada" })));

  const result = await invoke("greet", { name: "Ada" });
  assert.deepEqual(result, { message: "hi Ada" });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.protocol, 1);
  assert.equal(sent.type, "invoke");
  assert.equal(sent.command, "greet");
  assert.deepEqual(sent.payload, { name: "Ada" });
  assert.equal(typeof sent.id, "string");
  assert.ok(sent.id.length > 0, "every request carries a non-empty id");
});

test("rejects a command error with a typed SleipnirError (kind command)", async () => {
  withBridge(() => Promise.reject(fail("NOTE_NOT_FOUND", "no such note", { id: 7 })));

  await assert.rejects(invoke("getNote", { id: 7 }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "NOTE_NOT_FOUND");
    assert.equal(err.message, "no such note");
    assert.equal(err.kind, "command");
    assert.deepEqual(err.details, { id: 7 });
    return true;
  });
});

test("classifies reserved runtime codes into their kinds", async () => {
  const cases = [
    ["UNKNOWN_COMMAND", "unknown-command"],
    ["INVALID_REQUEST", "invalid-request"],
    ["INVALID_MESSAGE", "bridge"],
    ["PROTOCOL_MISMATCH", "bridge"],
    ["INTERNAL_ERROR", "runtime"],
  ];
  for (const [code, kind] of cases) {
    withBridge(() => Promise.reject(fail(code, code)));
    await assert.rejects(invoke("x"), (err) => {
      assert.ok(err instanceof SleipnirError);
      assert.equal(err.kind, kind, `${code} -> ${kind}`);
      return true;
    });
  }
});

test("an ok=false response arriving on the resolve path is still an error", async () => {
  withBridge(() => Promise.resolve(fail("BOOM", "handled on resolve")));
  await assert.rejects(invoke("x"), (err) => err instanceof SleipnirError && err.code === "BOOM");
});

test("a missing native bridge rejects with a bridge error", async () => {
  delete globalThis.__sleipnir_invoke;
  await assert.rejects(invoke("x"), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.kind, "bridge");
    assert.equal(err.code, "BRIDGE_UNAVAILABLE");
    return true;
  });
});

test("times out when the response does not arrive, and clears its timer", async () => {
  withBridge(() => new Promise(() => {})); // never settles
  await assert.rejects(invoke("slow", undefined, { timeout: 20 }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.kind, "timeout");
    assert.equal(err.code, "TIMEOUT");
    return true;
  });
  // afterEach asserts pendingTimerCount() === 0 (timer cleared on timeout).
});

test("clears the timeout timer after a successful response", async () => {
  withBridge(() => Promise.resolve(ok({ done: true })));
  const result = await invoke("fast", undefined, { timeout: 1000 });
  assert.deepEqual(result, { done: true });
  // afterEach asserts the timer was cleared (not left pending for 1000ms).
});

test("clears the timeout timer after a failed response", async () => {
  withBridge(() => Promise.reject(fail("NOPE", "nope")));
  await assert.rejects(invoke("fast", undefined, { timeout: 1000 }));
  // afterEach asserts the timer was cleared.
});

test("a non-positive timeout waits indefinitely (no timer registered)", async () => {
  withBridge(() => Promise.resolve(ok(42)));
  const result = await invoke("x", undefined, { timeout: 0 });
  assert.equal(result, 42);
  assert.equal(pendingTimerCount(), 0);
});
