// sleipnir.dialog.message / confirm are the richer dialogs (0.5.0 ticket 15, prompt §10). They are
// GENERATED capability methods in the universal slice alongside the 0.3.0 openFile/openDirectory/
// saveFile: message (permission dialog.message) resolves to void, confirm (permission dialog.confirm)
// resolves to { confirmed }. All presentation, level parsing, owner resolution and cancel handling
// live in the Odin runtime; the frontend only forwards the typed request, so these tests cover
// command mapping, the confirm boolean, the void resolution, and structured-error propagation
// (INVALID_DIALOG_OPTIONS / CAPABILITY_DENIED) against a faked bridge.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { dialog } from "../dist/generated/sleipnir-runtime-api.js";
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

test("message maps to sleipnir:dialog:message and forwards the request", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({})));

  await dialog.message({ title: "Done", message: "42 notes imported.", level: "info", windowId: "" });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:dialog:message");
  assert.deepEqual(sent.payload, { title: "Done", message: "42 notes imported.", level: "info", windowId: "" });
});

test("message resolves (void) on success without throwing", async () => {
  withBridge(() => Promise.resolve(ok({})));
  await assert.doesNotReject(dialog.message({ title: "Hi", message: "Body", level: "warning", windowId: "" }));
});

test("confirm maps to sleipnir:dialog:confirm and returns confirmed=true", async () => {
  const bridge = withBridge(() => Promise.resolve(ok({ confirmed: true })));

  const result = await dialog.confirm({
    title: "Delete", message: "Cannot be undone.", confirmLabel: "Delete", cancelLabel: "Keep", windowId: "",
  });

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:dialog:confirm");
  assert.deepEqual(sent.payload, {
    title: "Delete", message: "Cannot be undone.", confirmLabel: "Delete", cancelLabel: "Keep", windowId: "",
  });
  assert.equal(result.confirmed, true);
});

test("confirm cancellation resolves to { confirmed: false } — not an error", async () => {
  withBridge(() => Promise.resolve(ok({ confirmed: false })));

  const result = await dialog.confirm({ title: "Quit", message: "Sure?", confirmLabel: "", cancelLabel: "", windowId: "" });
  assert.equal(result.confirmed, false);
});

test("an unknown owner window surfaces INVALID_DIALOG_OPTIONS", async () => {
  withBridge(() => Promise.reject(fail("INVALID_DIALOG_OPTIONS", "the owning windowId names no registered window")));

  await assert.rejects(
    dialog.message({ title: "", message: "Body", level: "info", windowId: "ghost" }),
    (err) => {
      assert.ok(err instanceof SleipnirError);
      assert.equal(err.code, "INVALID_DIALOG_OPTIONS");
      return true;
    },
  );
});

test("a denied capability surfaces CAPABILITY_DENIED", async () => {
  withBridge(() => Promise.reject(fail("CAPABILITY_DENIED", 'the "dialog.confirm" capability permission is not granted')));

  await assert.rejects(
    dialog.confirm({ title: "", message: "Body", confirmLabel: "", cancelLabel: "", windowId: "" }),
    (err) => {
      assert.ok(err instanceof SleipnirError);
      assert.equal(err.code, "CAPABILITY_DENIED");
      return true;
    },
  );
});
