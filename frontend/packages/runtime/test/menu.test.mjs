// sleipnir.menu.* sets native menus from the frontend (0.4.0 tickets 10 + 12, prompt §13/§14/§25).
// It is a GENERATED capability namespace in the universal slice: setApplication / setWindow /
// setItemEnabled / setItemChecked / setItemLabel each map to a reserved menu.manage command. A menu
// is DATA — activations arrive as the sleipnir:menu:activated event, not a callback. Tested against a
// faked bridge for command mapping, serialization and structured errors.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { menu } from "../dist/generated/sleipnir-runtime-api.js";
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

const ITEMS = [
  { id: "file", label: "File", kind: "submenu", enabled: true, checked: false, accelerator: "", children: [
    { id: "open", label: "Open", kind: "action", enabled: true, checked: false, accelerator: "Ctrl+O", children: [] },
  ] },
];

test("setApplication({ items }) maps to sleipnir:menu:set-application", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await menu.setApplication({ items: ITEMS });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:menu:set-application");
  assert.deepEqual(sent.payload, { items: ITEMS });
});

test("setWindow({ windowId, items }) maps to sleipnir:menu:set-window", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await menu.setWindow({ windowId: "settings", items: ITEMS });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:menu:set-window");
  assert.deepEqual(sent.payload, { windowId: "settings", items: ITEMS });
});

test("setItemEnabled / setItemChecked forward { itemId, value }", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await menu.setItemEnabled({ itemId: "open", value: false });
  let sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:menu:set-item-enabled");
  assert.deepEqual(sent.payload, { itemId: "open", value: false });

  await menu.setItemChecked({ itemId: "wrap", value: true });
  sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:menu:set-item-checked");
  assert.deepEqual(sent.payload, { itemId: "wrap", value: true });
});

test("setItemLabel forwards { itemId, label }", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await menu.setItemLabel({ itemId: "open", label: "Open…" });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:menu:set-item-label");
  assert.deepEqual(sent.payload, { itemId: "open", label: "Open…" });
});

test("a malformed menu surfaces a structured INVALID_MENU error", async () => {
  withBridge(() => Promise.reject(fail("INVALID_MENU", "menu item has an empty id")));

  await assert.rejects(menu.setApplication({ items: [] }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "INVALID_MENU");
    return true;
  });
});

test("a denied menu command surfaces CAPABILITY_DENIED", async () => {
  withBridge(() => Promise.reject(fail("CAPABILITY_DENIED", "the \"menu.manage\" capability permission is not granted")));

  await assert.rejects(menu.setApplication({ items: ITEMS }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "CAPABILITY_DENIED");
    return true;
  });
});
