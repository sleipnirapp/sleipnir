// sleipnir.deepLinks receives deep links (0.5.0 ticket 13, prompt §7/§25). getInitial is a GENERATED
// capability (permission deepLinks.read) that the SDK unwraps from the { link? } envelope to
// `DeepLink | null`; onOpen is a hand-written subscription over the reserved sleipnir:deep-links:opened
// event. All parsing, scheme validation and emission live in the Odin runtime; the frontend only forwards
// the getInitial request, unwraps the launch link, and dispatches later links to onOpen handlers. These
// tests cover the command mapping, the null/present unwrap, structured-error propagation, and that onOpen
// receives events routed through the SDK's event receiver.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { deepLinks } from "../dist/deeplinks.js";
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

test("getInitial maps to sleipnir:deep-links:get-initial and unwraps a present link", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ link: { url: "myapp://open/42", scheme: "myapp" } })));

  const link = await deepLinks.getInitial();

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:deep-links:get-initial");
  assert.deepEqual(link, { url: "myapp://open/42", scheme: "myapp" });
});

test("getInitial resolves to null when the app was launched without a deep link", async () => {
  withBridge(() => Promise.resolve(ok({})));

  const link = await deepLinks.getInitial();
  assert.equal(link, null);
});

test("getInitial without the grant surfaces CAPABILITY_DENIED", async () => {
  withBridge(() => Promise.reject(fail("CAPABILITY_DENIED", "the \"deepLinks.read\" capability permission is not granted")));

  await assert.rejects(deepLinks.getInitial(), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "CAPABILITY_DENIED");
    return true;
  });
});

test("onOpen receives later links routed through the event channel and unsubscribes", () => {
  const seen = [];
  const off = deepLinks.onOpen((link) => seen.push(link));

  // Simulate the runtime broadcasting a received deep link over the __sleipnir_receive channel.
  const message = { protocol: 1, type: "event", event: "sleipnir:deep-links:opened", payload: { url: "myapp://later", scheme: "myapp" } };
  globalThis.__sleipnir_receive(message);
  assert.deepEqual(seen, [{ url: "myapp://later", scheme: "myapp" }]);

  // After unsubscribing, no further links are delivered.
  off();
  globalThis.__sleipnir_receive({ ...message, payload: { url: "myapp://ignored", scheme: "myapp" } });
  assert.equal(seen.length, 1);
});
