#!/usr/bin/env node
// A stand-in for the orch-usage binary: prints fixture JSON that matches types.zig.
// FAKE_MODE: ok (default) | fail | hang | badjson | slow. FAKE_LOG: file that gets one JSON
// line per call: { args, stdin }.
import { appendFileSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const args = process.argv.slice(2);
let stdin = "";
if (args.includes("--credentials-stdin")) {
  for await (const chunk of process.stdin) stdin += chunk;
}
if (process.env.FAKE_LOG) {
  appendFileSync(process.env.FAKE_LOG, `${JSON.stringify({ args, stdin })}\n`);
}
const command = args[0];
if (command === "integrations" && process.env.FAKE_INTEGRATIONS !== "none") {
  process.stdout.write('{"integration_ids":["openai","opencode-go"]}\n');
  process.exit(0);
}
const mode = process.env.FAKE_MODE ?? "ok";
if (mode === "fail") {
  // Echo the stdin secret on purpose: the plugin must scrub it from the error it shows.
  process.stderr.write(`boom: provider rejected ${process.env.FAKE_ECHO_SECRET ?? ""}\nsecond line\n`);
  process.exit(3);
}
if (mode === "hang") await new Promise(() => setInterval(() => {}, 1000));
if (mode === "slow") await new Promise((resolve) => setTimeout(resolve, 300));
if (mode === "badjson") {
  process.stdout.write("not json\n");
  process.exit(0);
}
if (command === "quota" || command === "allowance") {
  const file = join(here, command === "quota" ? "snapshot.json" : "allowance.json");
  if (args.includes("--json")) process.stdout.write(`${JSON.stringify(JSON.parse(readFileSync(file, "utf8")))}\n`);
  else process.stdout.write(`${command} text report\n`);
  process.exit(0);
}
if (command === "review") {
  if (args.includes("--json")) {
    process.stdout.write(`${JSON.stringify(JSON.parse(readFileSync(join(here, "review.json"), "utf8")))}\n`);
  } else process.stdout.write("# AI usage review\n\nreview markdown\n");
  process.exit(0);
}
process.stderr.write(`unknown command ${command}\n`);
process.exit(2);
