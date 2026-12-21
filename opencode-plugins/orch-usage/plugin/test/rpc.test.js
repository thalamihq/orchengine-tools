// @ts-check
import assert from "node:assert/strict";
import { test } from "node:test";
import { USAGE_RPC_ID, UsageRpc } from "../rpc.js";

/** @param {{ "~standard": { validate: (value: unknown) => any } }} schema @param {unknown} value */
const validate = (schema, value) => schema["~standard"].validate(value);

test("the RPC id and methods are the ones the UIs call", () => {
  assert.equal(USAGE_RPC_ID, "orchengine.usage");
  assert.deepEqual(Object.keys(UsageRpc.methods).sort(), ["allowance", "refresh", "review", "snapshot"]);
  assert.deepEqual(Object.keys(UsageRpc.events), ["changed"]);
});

test("a call without input is an empty object, null is refused", () => {
  assert.deepEqual(validate(UsageRpc.methods.snapshot.input, undefined), { value: {} });
  assert.deepEqual(validate(UsageRpc.methods.allowance.input, undefined), { value: {} });
  assert.ok(validate(UsageRpc.methods.snapshot.input, null).issues);
});

test("allowance input checks its fields", () => {
  assert.ok(!validate(UsageRpc.methods.allowance.input, { provider: "openai", days: 7 }).issues);
  assert.ok(validate(UsageRpc.methods.allowance.input, { days: "7" }).issues);
  assert.ok(validate(UsageRpc.methods.allowance.input, { provider: 3 }).issues);
});

test("outputs and the changed event need a state", () => {
  const state = { snapshot: null, error: null, refreshing: false };
  assert.ok(!validate(UsageRpc.methods.snapshot.output, state).issues);
  assert.ok(!validate(UsageRpc.events.changed.schema, state).issues);
  assert.ok(validate(UsageRpc.methods.refresh.output, { snapshot: 3, error: null, refreshing: false }).issues);
  assert.ok(!validate(UsageRpc.methods.allowance.output, { report: null, error: "x" }).issues);
  assert.ok(validate(UsageRpc.methods.allowance.output, { report: 1, error: null }).issues);
});

test("review input and output are checked", () => {
  assert.deepEqual(validate(UsageRpc.methods.review.input, undefined), { value: {} });
  assert.ok(!validate(UsageRpc.methods.review.input, { day: "today" }).issues);
  assert.ok(validate(UsageRpc.methods.review.input, { days: "7" }).issues);
  assert.ok(!validate(UsageRpc.methods.review.output, { report: null, error: "x" }).issues);
  assert.ok(validate(UsageRpc.methods.review.output, { report: 3, error: null }).issues);
});
