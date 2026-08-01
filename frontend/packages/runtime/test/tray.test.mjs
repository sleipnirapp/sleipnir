// sleipnir.tray.* inspects and mutates the application's system tray from the frontend (0.4.0
// tickets 11 + 12, prompt §17/§25). It is a GENERATED capability namespace in the universal slice:
// get (tray.read) plus setTooltip / setIcon / setVisible / setMenu / destroy (tray.manage). The tray
// is created by the runtime from static config — there is no tray.create. Tested against a faked
// bridge for command mapping, serialization and structured errors.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { tray } from "../dist/generated/sleipnir-runtime-api.js";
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

const TRAY_INFO = { id: "main", tooltip: "Sleipnir", visible: true, available: true };

test("get() maps to sleipnir:tray:get and parses the tray facts", async () => {
  const bridge = withBridge(() => Promise.resolve(ok(TRAY_INFO)));

  const info = await tray.get();
  assert.deepEqual(info, TRAY_INFO);

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:tray:get");
});

test("get() reports available: false where no StatusNotifier host runs", async () => {
  withBridge(() => Promise.resolve(ok({ id: "main", tooltip: "", visible: true, available: false })));

  const info = await tray.get();
  assert.equal(info.available, false);
});

test("setTooltip / setIcon / setVisible forward their typed payloads", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await tray.setTooltip({ tooltip: "3 unread" });
  let sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:tray:set-tooltip");
  assert.deepEqual(sent.payload, { tooltip: "3 unread" });

  await tray.setIcon({ asset: "/icons/tray.png" });
  sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:tray:set-icon");
  assert.deepEqual(sent.payload, { asset: "/icons/tray.png" });

  await tray.setVisible({ visible: false });
  sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:tray:set-visible");
  assert.deepEqual(sent.payload, { visible: false });
});

test("setMenu({ items }) maps to sleipnir:tray:set-menu", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  const items = [{ id: "quit", label: "Quit", kind: "action", enabled: true, checked: false, accelerator: "", children: [] }];
  await tray.setMenu({ items });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:tray:set-menu");
  assert.deepEqual(sent.payload, { items });
});

test("destroy() maps to sleipnir:tray:destroy", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await tray.destroy();

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:tray:destroy");
});

test("a tray mutation with no tray surfaces TRAY_NOT_FOUND", async () => {
  withBridge(() => Promise.reject(fail("TRAY_NOT_FOUND", "the application has no tray")));

  await assert.rejects(tray.setTooltip({ tooltip: "x" }), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "TRAY_NOT_FOUND");
    return true;
  });
});
