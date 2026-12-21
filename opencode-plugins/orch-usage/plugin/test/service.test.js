// @ts-check
import assert from "node:assert/strict";
import { test } from "node:test";
import { locateBinary } from "../binary.js";
import { createUsageService } from "../service.js";
import { CREDENTIALS, FAKE_BIN, SECRET, withFake } from "./helpers.js";

/** @param {Partial<import("../service.js").ServiceOptions>} [extra] */
function makeService(extra = {}) {
  /** @type {import("../types.js").UsageState[]} */
  const events = [];
  /** @type {string[]} */
  const logs = [];
  const service = createUsageService({
    bin: FAKE_BIN,
    readCredentials: async () => CREDENTIALS,
    emit: (state) => void events.push(state),
    log: (message) => void logs.push(message),
    ...extra,
  });
  return { service, events, logs };
}

test("snapshot is empty before the first refresh and does not spawn", async () => {
  await withFake({}, async (calls) => {
    const { service } = makeService();
    assert.deepEqual(service.snapshot(), { snapshot: null, error: null, refreshing: false });
    assert.equal(calls().length, 0);
  });
});

test("refresh runs quota --record --json with the logins on stdin, caches and emits changed", async () => {
  await withFake({}, async (calls) => {
    const { service, events } = makeService();
    const state = await service.refresh();
    assert.equal(state.error, null);
    assert.equal(state.snapshot?.providers[0]?.rows[0]?.value_text, "42% left");

    const [call] = calls();
    assert.deepEqual(call?.args, ["quota", "--record", "--json", "--credentials-stdin"]);
    assert.deepEqual(JSON.parse(call?.stdin ?? ""), { credentials: CREDENTIALS });

    assert.equal(events.length, 1);
    assert.equal(events[0]?.snapshot?.generated_at_ms, 1766000000000);

    // The cached snapshot answers instantly, without another process.
    assert.deepEqual(service.snapshot(), state);
    assert.equal(calls().length, 1);
  });
});

test("a refresh during a refresh joins it: one process, one event", async () => {
  await withFake({ FAKE_MODE: "slow" }, async (calls) => {
    const { service, events } = makeService();
    const first = service.refresh();
    assert.equal(service.snapshot().refreshing, true);
    const second = service.refresh();
    assert.equal(first, second);
    await first;
    assert.equal(calls().length, 1);
    assert.equal(events.length, 1);
    assert.equal(service.snapshot().refreshing, false);
  });
});

test("an unforced refresh while a run is in flight joins it and records once", async () => {
  await withFake({ FAKE_MODE: "slow" }, async (calls) => {
    /** @type {boolean[]} */
    const forced = [];
    const { service } = makeService({
      intervalMs: 60_000,
      readCredentials: async ({ force }) => {
        forced.push(force);
        return CREDENTIALS;
      },
    });
    service.start(); // the timer's first run
    await service.refresh();
    await service.stop();
    assert.equal(calls().length, 1);
    assert.deepEqual(forced, [false], "the joined run is the timer's");
  });
});

test("a forced refresh during an unforced run queues one forced run after it", async () => {
  await withFake({ FAKE_MODE: "slow" }, async (calls) => {
    /** @type {boolean[]} */
    const forced = [];
    const { service } = makeService({
      intervalMs: 60_000,
      readCredentials: async ({ force }) => {
        forced.push(force);
        return CREDENTIALS;
      },
    });
    service.start(); // the timer's first run, unforced
    const first = service.refresh({ force: true });
    const second = service.refresh({ force: true });
    assert.equal(first, second, "forced callers share the queued run");
    await first;
    await service.stop();
    assert.equal(calls().length, 2, "never two binaries at once, one extra forced pass");
    assert.deepEqual(forced, [false, true]);
  });
});

test("a manual refresh asks for fresh logins, the timer does not", async () => {
  await withFake({}, async () => {
    /** @type {boolean[]} */
    const forced = [];
    const { service } = makeService({
      readCredentials: async ({ force }) => {
        forced.push(force);
        return CREDENTIALS;
      },
    });
    await service.refresh();
    await service.refresh({ force: true });
    assert.deepEqual(forced, [false, true]);
  });
});

test("a failed refresh keeps the last good snapshot, shows a short error and never leaks a login", async () => {
  await withFake({}, async () => {
    const { service, events, logs } = makeService();
    await service.refresh();
    process.env.FAKE_MODE = "fail";
    process.env.FAKE_ECHO_SECRET = SECRET;
    const state = await service.refresh();
    assert.ok(state.snapshot, "last good snapshot is kept");
    assert.match(state.error ?? "", /orch-usage quota exited with code 3: boom: provider rejected/);
    assert.ok(!(state.error ?? "").includes("second line"), "only the first stderr line");
    assert.equal(events.length, 2);

    const everything = JSON.stringify({ state, events, logs });
    assert.ok(!everything.includes(SECRET), "access token must not appear");
    assert.ok(!everything.includes("refresh-token-abcdef"), "refresh token must not appear");
    assert.ok(logs.length > 0, "the failure is logged");
  });
});

test("a hung binary is killed at the timeout", async () => {
  await withFake({ FAKE_MODE: "hang" }, async () => {
    const { service } = makeService({ quotaTimeoutMs: 200 });
    const started = Date.now();
    const state = await service.refresh();
    assert.match(state.error ?? "", /orch-usage quota timed out/);
    assert.ok(Date.now() - started < 5000);
  });
});

test("a missing binary and invalid JSON become short errors", async () => {
  await withFake({}, async () => {
    const missing = makeService({ bin: "/nonexistent/orch-usage" });
    const a = await missing.service.refresh();
    assert.match(a.error ?? "", /binary not found at \/nonexistent\/orch-usage/);
  });
  await withFake({ FAKE_MODE: "badjson" }, async () => {
    const { service } = makeService();
    assert.match((await service.refresh()).error ?? "", /printed invalid JSON/);
  });
});

test("unreadable OpenCode logins fail the refresh without running the binary", async () => {
  await withFake({}, async (calls) => {
    const { service } = makeService({
      readCredentials: async () => {
        throw new Error("integration list failed");
      },
    });
    const state = await service.refresh();
    assert.match(state.error ?? "", /could not read OpenCode logins: integration list failed/);
    assert.equal(calls().length, 0);
  });
});

test("allowance runs allowance --json with provider, days and sync", async () => {
  await withFake({}, async (calls) => {
    const { service } = makeService();
    const out = await service.allowance({ provider: "openai", days: 7, sync: true });
    assert.equal(out.error, null);
    assert.equal(out.report?.pools[0]?.models[0]?.value_text, "0.12x");
    assert.deepEqual(calls()[0]?.args, ["allowance", "--json", "--provider", "openai", "--days", "7", "--sync"]);
    // Allowance needs no logins on stdin.
    assert.equal(calls()[0]?.stdin, "");
  });
});

test("allowance refuses bad arguments before spawning", async () => {
  await withFake({}, async (calls) => {
    const { service } = makeService();
    assert.match((await service.allowance({ provider: "--evil" })).error ?? "", /provider/);
    assert.match((await service.allowance({ days: 0 })).error ?? "", /days/);
    assert.equal(calls().length, 0);
  });
});

test("text reports run without --json; /quota records, as every live fetch must", async () => {
  await withFake({}, async (calls) => {
    const { service } = makeService();
    assert.equal(await service.text("quota"), "quota text report");
    assert.equal(await service.text("allowance", { days: 3 }), "allowance text report");
    const [quota, allowance] = calls();
    assert.deepEqual(quota?.args, ["quota", "--record", "--credentials-stdin"]);
    assert.deepEqual(allowance?.args, ["allowance", "--days", "3"]);
  });
});

test("start samples on the interval and stop ends it", async () => {
  await withFake({}, async (calls) => {
    const { service, events } = makeService({ intervalMs: 150 });
    service.start();
    await new Promise((resolve) => setTimeout(resolve, 900));
    await service.stop();
    const made = calls().length;
    assert.ok(made >= 2, `expected at least 2 samples, got ${made}`);
    assert.equal(events.length, made);
    await new Promise((resolve) => setTimeout(resolve, 400));
    assert.equal(calls().length, made, "no sample after stop");
  });
});

test("locateBinary prefers ORCH_USAGE_BIN, else zig-out next to the plugin", () => {
  assert.equal(locateBinary({ ORCH_USAGE_BIN: "/opt/orch-usage" }), "/opt/orch-usage");
  assert.match(locateBinary({}), /orch-usage\/zig-out\/bin\/orch-usage$/);
});

test("review runs review report --json --no-save with a day or a day count", async () => {
  await withFake({}, async (calls) => {
    const { service } = makeService();
    const today = await service.review({});
    assert.equal(today.error, null);
    assert.equal(today.report?.totals.list_text, "$12.50");
    await service.review({ day: "yesterday" });
    await service.review({ day: "2025-12-17" });
    await service.review({ days: 7 });
    assert.deepEqual(
      calls().map((call) => call.args.join(" ")),
      [
        "review report --json --no-save --day today",
        "review report --json --no-save --day yesterday",
        "review report --json --no-save --day 2025-12-17",
        "review report --json --no-save --days 7",
      ],
    );
    assert.ok(calls().every((call) => call.stdin === ""), "no logins for the review");
  });
});

test("review refuses bad arguments before spawning", async () => {
  await withFake({}, async (calls) => {
    const { service } = makeService();
    for (const input of [{ day: "--out" }, { day: "2025-13-01" }, { days: 0 }, { days: 1000 }, { day: "today", days: 3 }]) {
      const out = await service.review(input);
      assert.equal(out.report, null);
      assert.ok(out.error, JSON.stringify(input));
    }
    assert.equal(calls().length, 0);
  });
});

test("review failures and timeouts come back as short errors", async () => {
  await withFake({ FAKE_MODE: "fail" }, async () => {
    const { service } = makeService();
    assert.match((await service.review({})).error ?? "", /orch-usage review exited with code 3/);
  });
  await withFake({ FAKE_MODE: "hang" }, async () => {
    const { service } = makeService({ reviewTimeoutMs: 200 });
    assert.match((await service.review({})).error ?? "", /orch-usage review timed out/);
  });
  await withFake({ FAKE_MODE: "badjson" }, async () => {
    const { service } = makeService();
    assert.match((await service.review({})).error ?? "", /invalid JSON/);
  });
});

test("the review text is the Markdown report, without --json", async () => {
  await withFake({}, async (calls) => {
    const { service } = makeService();
    assert.equal(await service.text("review", { days: 7 }), "# AI usage review\n\nreview markdown");
    assert.deepEqual(calls()[0]?.args, ["review", "report", "--no-save", "--days", "7"]);
  });
});
