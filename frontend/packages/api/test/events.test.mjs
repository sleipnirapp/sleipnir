import assert from "node:assert/strict";
import { afterEach, test } from "node:test";

import { listen, listenerCount, once, receive } from "../dist/events.js";

function event(name, payload) {
  return { protocol: 1, type: "event", event: name, payload };
}

afterEach(() => {
  assert.equal(listenerCount(), 0, "every test must leave the registry empty");
});

test("delivers an event payload to a listener", () => {
  const seen = [];
  const off = listen("tick", (p) => seen.push(p));

  receive(event("tick", { count: 1 }));
  receive(event("tick", { count: 2 }));

  assert.deepEqual(seen, [{ count: 1 }, { count: 2 }]);
  off();
});

test("delivers to multiple listeners on the same event", () => {
  const a = [];
  const b = [];
  const offA = listen("tick", (p) => a.push(p));
  const offB = listen("tick", (p) => b.push(p));

  receive(event("tick", 7));

  assert.deepEqual(a, [7]);
  assert.deepEqual(b, [7]);
  offA();
  offB();
});

test("unsubscribing stops delivery and clears the event key", () => {
  const seen = [];
  const off = listen("tick", (p) => seen.push(p));
  assert.equal(listenerCount("tick"), 1);

  off();
  assert.equal(listenerCount("tick"), 0, "empty event set is removed, not left behind");
  receive(event("tick", 1));
  assert.deepEqual(seen, []);

  off(); // idempotent: a second unsubscribe is a no-op
});

test("once fires a single time then unsubscribes itself", () => {
  const seen = [];
  once("boot", (p) => seen.push(p));

  receive(event("boot", "a"));
  receive(event("boot", "b"));

  assert.deepEqual(seen, ["a"]);
  assert.equal(listenerCount("boot"), 0);
});

test("once can be cancelled before it ever fires", () => {
  const seen = [];
  const off = once("boot", (p) => seen.push(p));
  off();

  receive(event("boot", "a"));
  assert.deepEqual(seen, []);
  assert.equal(listenerCount("boot"), 0);
});

test("a listener unsubscribing mid-dispatch does not disturb the others", () => {
  const order = [];
  const offA = listen("tick", () => {
    order.push("a");
    offA(); // remove self during dispatch
  });
  const offB = listen("tick", () => order.push("b"));

  receive(event("tick", null));
  assert.deepEqual(order, ["a", "b"]);
  offB();
});

test("events with no listeners are tolerated", () => {
  assert.doesNotThrow(() => receive(event("nobody-home", 1)));
});

test("accepts the JSON string form of a message", () => {
  const seen = [];
  const off = listen("tick", (p) => seen.push(p));
  receive(JSON.stringify(event("tick", { ok: true })));
  assert.deepEqual(seen, [{ ok: true }]);
  off();
});

test("malformed input is dropped, not thrown", () => {
  const original = console.error;
  console.error = () => {};
  try {
    assert.doesNotThrow(() => receive("{ not json"));
  } finally {
    console.error = original;
  }
});

test("non-event messages are ignored", () => {
  const seen = [];
  const off = listen("tick", (p) => seen.push(p));
  receive({ type: "response", event: "tick", payload: 1 });
  assert.deepEqual(seen, []);
  off();
});
