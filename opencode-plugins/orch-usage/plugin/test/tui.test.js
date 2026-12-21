// @ts-check
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { meter, modelOptions, poolOptions, quotaOptions, REVIEW_RANGES, reviewOptions } from "../tui-view.js";

const fixture = (/** @type {string} */ name) =>
  JSON.parse(readFileSync(fileURLToPath(new URL(`./fixtures/${name}`, import.meta.url)), "utf8"));

test("quota options draw label, value_text, detail_text and a meter per row, grouped by provider", () => {
  const options = quotaOptions({ snapshot: fixture("snapshot.json"), error: null, refreshing: false });
  const five = options.find((option) => option.value === "openai.five_hour");
  assert.equal(five?.title, "Plus 5h");
  assert.equal(five?.footer, "42% left");
  assert.equal(five?.description, "▰▰▰▰▱▱▱▱▱▱  resets in 3h 0m");
  assert.equal(five?.category, "OpenAI");
  const failed = options.find((option) => option.value === "anthropic:error");
  assert.equal(failed?.description, "login expired, sign in again in OpenCode");
  assert.equal(options.at(-1)?.value, "orch-usage:refresh");
});

test("a failed refresh is shown first, even with no snapshot", () => {
  const options = quotaOptions({ snapshot: null, error: "timed out", refreshing: false });
  assert.equal(options[0]?.description, "timed out");
});

test("meter clamps and ignores a missing percent", () => {
  assert.equal(meter(null), "");
  assert.equal(meter(-5), "▱▱▱▱▱▱▱▱▱▱");
  assert.equal(meter(250), "▰▰▰▰▰▰▰▰▰▰");
});

test("allowance pools and models are drawn without observation details", () => {
  const { pools } = fixture("allowance.json");
  const [pool] = poolOptions(pools);
  assert.deepEqual(pool, {
    title: "OpenAI Plus",
    value: "openai:cred_1",
    description: "Plus · $20/mo · ≈8.3× list · $31.60 this month",
    footer: "≈8.3× list ($166/mo cap)",
  });
  const models = modelOptions(pools[0]);
  assert.equal(models[0]?.footer, "0.12x");
  assert.equal("description" in (models[1] ?? {}), false);
});

test("review options draw the server's texts: quota, at a glance, top sessions, models, outcomes, ranges", () => {
  const options = reviewOptions(fixture("review.json"));
  const by = (/** @type {string} */ value) => options.find((option) => option.value === value);
  assert.equal(by("quota:openai.weekly")?.title, "Plus Weekly · Work", "the login is shown when the report names one");
  assert.match(by("note:0")?.title ?? "", /^⚠ Labels could not be read/);
  assert.equal(by("quota:openai.weekly")?.footer, "18% left ⚠");
  assert.equal(by("quota:openai.weekly")?.description, "resets Dec 19, 15:04");
  assert.deepEqual(by("totals"), {
    title: "3 sessions (+1 subagents)",
    value: "totals",
    description: "active 1.5h · inactive 1h",
    footer: "$12.50",
    category: "At a glance",
  });
  assert.equal(by("tokens")?.title, "13.04M input · 3075K output · 454.8M cache read");
  assert.equal(by("categories")?.title, "Understanding 66% · Writing 2% · Fix+verify 2% · Planning 12% · Other 18%");
  assert.equal(by("session:ses_a")?.description, "1.1h · 3 redundant reads");
  assert.equal(by("session:ses_b")?.footer, "$3.40 · useful");
  assert.equal(by("session:ses_free"), undefined, "sessions without value are not top sessions");
  assert.equal(by("model:openai/gpt-5#high")?.footer, "$12.50");
  assert.equal(by("label:useful")?.description, "1 sessions");
  assert.equal(by("label:unlabeled")?.description, "1 sessions");
  assert.equal(by("experiment:0")?.title, "Try range reads before full-file reads");
  assert.deepEqual(options.filter((option) => option.category === "Range").map((option) => option.value), REVIEW_RANGES.map((range) => range.value));
});
