// sleipnir.paths.getApplicationDirectories reads the app's logical directories through the OS
// runtime (0.5.0 ticket 08, prompt §11/§27). It is a GENERATED capability namespace in the universal
// slice — the single no-argument method getApplicationDirectories (permission paths.read), resolving
// to ApplicationDirectories { data, config, cache, resources }. All path resolution lives in the Odin
// runtime; the frontend only forwards the (empty) request and returns the result, so these tests
// cover command mapping, the result shape, and structured-error propagation against a faked bridge.
import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { paths } from "../dist/generated/sleipnir-runtime-api.js";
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

test("getApplicationDirectories maps to sleipnir:paths:get-application-directories with no payload", async () => {
  const dirs = {
    data: "/home/u/.local/share/com.example.app",
    config: "/home/u/.config/com.example.app",
    cache: "/home/u/.cache/com.example.app",
    resources: "/opt/app/resources",
  };
  const bridge = withBridge(() => Promise.resolve(ok(dirs)));

  const result = await paths.getApplicationDirectories();

  const sent = JSON.parse(bridge.lastRequest());
  assert.equal(sent.command, "sleipnir:paths:get-application-directories");
  // A no-argument capability forwards no payload field.
  assert.equal(sent.payload, undefined);
  assert.deepEqual(result, dirs);
});

test("the four logical directories are returned as-is", async () => {
  const dirs = {
    data: "/d",
    config: "/c",
    cache: "/ca",
    resources: "/r",
  };
  withBridge(() => Promise.resolve(ok(dirs)));

  const result = await paths.getApplicationDirectories();
  assert.equal(result.data, "/d");
  assert.equal(result.config, "/c");
  assert.equal(result.cache, "/ca");
  assert.equal(result.resources, "/r");
});

test("a denied capability surfaces CAPABILITY_DENIED", async () => {
  withBridge(() => Promise.reject(fail("CAPABILITY_DENIED", "the \"paths.read\" capability permission is not granted")));

  await assert.rejects(paths.getApplicationDirectories(), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "CAPABILITY_DENIED");
    return true;
  });
});

test("an unavailable root surfaces CAPABILITY_UNAVAILABLE", async () => {
  withBridge(() => Promise.reject(fail("CAPABILITY_UNAVAILABLE", "the application resources directory could not be resolved")));

  await assert.rejects(paths.getApplicationDirectories(), (err) => {
    assert.ok(err instanceof SleipnirError);
    assert.equal(err.code, "CAPABILITY_UNAVAILABLE");
    return true;
  });
});
