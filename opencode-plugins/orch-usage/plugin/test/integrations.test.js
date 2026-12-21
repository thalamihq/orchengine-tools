// @ts-check
import assert from "node:assert/strict";
import { test } from "node:test";
import { FALLBACK_INTEGRATION_IDS } from "../credentials.js";
import { createIntegrationIdSource, parseIntegrationIds } from "../integrations.js";
import { FAKE_BIN, withFake } from "./helpers.js";

test("the binary's integration ids are asked once and kept", async () => {
  await withFake({}, async (calls) => {
    const ids = createIntegrationIdSource({ bin: FAKE_BIN });
    assert.deepEqual(await ids(), ["openai", "opencode-go"]);
    assert.deepEqual(await ids(), ["openai", "opencode-go"]);
    assert.equal(calls().length, 1);
    assert.deepEqual(calls()[0]?.args, ["integrations", "--json"]);
  });
});

test("a binary that cannot answer gives the fallback list, warns once and is asked again", async () => {
  await withFake({ FAKE_INTEGRATIONS: "none" }, async (calls) => {
    /** @type {string[]} */
    const logs = [];
    const ids = createIntegrationIdSource({ bin: FAKE_BIN, log: (message) => void logs.push(message) });
    assert.deepEqual(await ids(), FALLBACK_INTEGRATION_IDS);
    assert.deepEqual(await ids(), FALLBACK_INTEGRATION_IDS);
    assert.equal(logs.length, 1);
    assert.match(logs[0] ?? "", /integrations unavailable/);
    assert.equal(calls().length, 2);
    process.env.FAKE_INTEGRATIONS = "";
    assert.deepEqual(await ids(), ["openai", "opencode-go"]);
  });
});

test("an unexpected answer is refused", () => {
  assert.throws(() => parseIntegrationIds('{"integration_ids":[1]}'), /unexpected/);
  assert.throws(() => parseIntegrationIds("{}"), /unexpected/);
});
