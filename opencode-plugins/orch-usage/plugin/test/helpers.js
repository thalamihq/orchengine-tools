// @ts-check
import { mkdtempSync, readFileSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
export const FAKE_BIN = join(here, "fixtures", "fake-orch-usage.mjs");
export const SECRET = "sk-test-SECRET-access-token-123456";

/** @type {import("../types.js").Credential[]} */
export const CREDENTIALS = [
  {
    id: "cred_1",
    integration_id: "openai",
    label: "work",
    active: true,
    value: { type: "oauth", access: SECRET, refresh: "refresh-token-abcdef", expires: 1766999999000 },
  },
];

/**
 * Runs `body` with FAKE_MODE and FAKE_LOG set for the child processes; answers `calls()` that
 * read the log.
 * @param {Record<string, string>} env
 * @param {(calls: () => Array<{ args: string[], stdin: string }>) => Promise<void>} body
 */
export async function withFake(env, body) {
  const log = join(mkdtempSync(join(tmpdir(), "orch-usage-test-")), "calls.log");
  const saved = { ...process.env };
  Object.assign(process.env, { FAKE_LOG: log }, env);
  try {
    await body(() =>
      existsSync(log)
        ? readFileSync(log, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line))
        : [],
    );
  } finally {
    for (const key of Object.keys(process.env)) if (!(key in saved)) delete process.env[key];
    Object.assign(process.env, saved);
  }
}
