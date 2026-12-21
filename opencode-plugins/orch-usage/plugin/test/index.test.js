// @ts-check
import assert from "node:assert/strict";
import { test } from "node:test";
import plugin, { parseAllowanceArguments, parseReviewArguments } from "../index.js";
import { FAKE_BIN, SECRET, withFake } from "./helpers.js";

test("/allowance arguments: a number is the days, any other word the provider", () => {
  assert.deepEqual(parseAllowanceArguments(""), {});
  assert.deepEqual(parseAllowanceArguments("openai 14"), { provider: "openai", days: 14 });
  assert.deepEqual(parseAllowanceArguments("7"), { days: 7 });
});

test("/usage-review arguments", () => {
  assert.deepEqual(parseReviewArguments(""), { day: "today" });
  assert.deepEqual(parseReviewArguments("Yesterday"), { day: "yesterday" });
  assert.deepEqual(parseReviewArguments("2025-12-17"), { day: "2025-12-17" });
  assert.deepEqual(parseReviewArguments("7 days"), { days: 7 });
  assert.deepEqual(parseReviewArguments("30d"), { days: 30 });
  assert.deepEqual(parseReviewArguments("3"), { days: 3 });
});

/** A fake plugin context that records what the plugin registers and posts. */
function fakeContext() {
  /** @type {any} */
  const seen = { prompts: [], commands: {}, hooks: [], events: [] };
  const ctx = {
    integration: {
      list: async () => ({
        data: [{ id: "openai", connections: [{ id: "c1", type: "credential", method: "oauth", label: "work" }] }],
      }),
      connection: {
        active: async () => undefined,
        resolve: async () => ({ type: "oauth", access: SECRET }),
      },
    },
    rpc: {
      register: async (/** @type {any} */ definition, /** @type {any} */ handlers) => {
        seen.definition = definition;
        seen.handlers = handlers;
        return { events: { emit: async (/** @type {string} */ name, /** @type {any} */ data) => void seen.events.push({ name, data }) } };
      },
    },
    command: {
      transform: async (/** @type {any} */ fn) => fn({ add: (/** @type {any} */ c) => (seen.commands[c.name] = c) }),
    },
    event: {
      subscribe: (/** @type {any} */ options) =>
        (async function* () {
          seen.subscribed = options;
          await new Promise((resolve) => options.signal.addEventListener("abort", resolve));
        })(),
    },
    session: {
      wait: async () => {},
      prompt: async (/** @type {any} */ input) => void seen.prompts.push(input),
      hook: async (/** @type {string} */ name) => void seen.hooks.push(name),
    },
  };
  return { ctx: /** @type {any} */ (ctx), seen };
}

test("setup registers the RPC, the slash commands and the report hooks; samples and emits changed", async () => {
  await withFake({ ORCH_USAGE_BIN: FAKE_BIN, ORCH_USAGE_INTERVAL_MS: "3600000" }, async (calls) => {
    const { ctx, seen } = fakeContext();
    const cleanup = await plugin.setup(ctx);
    assert.equal(seen.definition.id, "orchengine.usage");
    assert.deepEqual(Object.keys(seen.commands).sort(), ["allowance", "quota", "usage-review"]);
    assert.deepEqual(seen.hooks.sort(), ["compaction", "context", "generate", "title"]);

    // setup started the first (unforced) sample; a manual refresh is forced, so it runs once
    // more after it with freshly resolved logins, never concurrently.
    const state = await seen.handlers.refresh({});
    assert.equal(calls().filter((call) => call.args[0] === "quota").length, 2, "startup sample, then the forced one");
    assert.equal(state.snapshot.providers[0].id, "openai");
    assert.ok(seen.events.some((/** @type {any} */ e) => e.name === "changed"));
    assert.equal((await seen.handlers.snapshot({})).error, null);
    assert.equal((await seen.handlers.allowance({ days: 7 })).report.pools.length, 1);
    assert.equal((await seen.handlers.review({ days: 7 })).report.totals.sessions, 3);
    assert.equal((await seen.handlers.review(undefined)).error, null);

    assert.deepEqual(seen.subscribed.types, ["credential.updated", "credential.switched"]);
    assert.ok(calls().some((call) => call.args.join(" ") === "integrations --json"), "asks the binary which logins it wants");

    // The logins went to the binary on stdin.
    const quotaCall = calls().find((call) => call.args[0] === "quota");
    assert.ok(quotaCall?.stdin.includes(SECRET));

    await seen.commands.quota.execute({ sessionID: "ses_1", prompt: { text: "" } });
    await seen.commands.allowance.execute({ sessionID: "ses_1", prompt: { text: "openai 3" } });
    await seen.commands["usage-review"].execute({ sessionID: "ses_1", prompt: { text: "7 days" } });
    assert.equal(seen.prompts.length, 3);
    assert.equal(seen.prompts[2].text, "[orch-usage report]\n# AI usage review\n\nreview markdown\n[End of orch-usage report]");
    assert.equal(seen.prompts[2].resume, false);
    assert.ok(seen.prompts[2].metadata.orchUsage);
    assert.ok(calls().some((call) => call.args.join(" ") === "review report --no-save --days 7"));
    assert.match(seen.prompts[0].text, /^\[orch-usage report\]\nquota text report\n\[End of orch-usage report\]$/);
    assert.equal(seen.prompts[0].resume, false);
    assert.ok(seen.prompts[0].metadata.orchUsage);
    assert.ok(calls().some((call) => call.args.join(" ") === "allowance --provider openai --days 3"));
    assert.ok(!JSON.stringify(seen.prompts).includes(SECRET));

    await /** @type {() => Promise<void>} */ (cleanup)();
  });
});

test("a failing slash command posts a short error, not a rejection", async () => {
  await withFake({ ORCH_USAGE_BIN: FAKE_BIN, ORCH_USAGE_INTERVAL_MS: "3600000", FAKE_MODE: "fail", FAKE_ECHO_SECRET: SECRET }, async () => {
    const { ctx, seen } = fakeContext();
    const cleanup = await plugin.setup(ctx);
    await seen.commands.quota.execute({ sessionID: "ses_1", prompt: { text: "" } });
    assert.match(seen.prompts[0].text, /Couldn't read the quota: orch-usage quota exited with code 3/);
    assert.ok(!seen.prompts[0].text.includes(SECRET));
    await /** @type {() => Promise<void>} */ (cleanup)();
  });
});
