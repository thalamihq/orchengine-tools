// @ts-check
/**
 * Which OpenCode integrations the binary wants logins for. The list is provider knowledge, so
 * it lives in the binary: `orch-usage integrations --json` prints
 * `{"integration_ids": ["openai", ...]}`, and only those logins are resolved and sent.
 */
import { runBinary, scrub } from "./binary.js";
import { FALLBACK_INTEGRATION_IDS } from "./credentials.js";

const TIMEOUT_MS = 10_000;

/**
 * @param {string} stdout
 * @returns {string[]}
 */
export function parseIntegrationIds(stdout) {
  const value = JSON.parse(stdout);
  const ids = value?.integration_ids;
  if (!Array.isArray(ids) || !ids.every((id) => typeof id === "string" && id !== "")) {
    throw new Error("orch-usage integrations printed an unexpected answer");
  }
  return ids;
}

/**
 * The id source for `createCredentialReader`. It asks the binary until one answer succeeds and
 * keeps that answer; while the binary cannot answer, it gives the fallback list (and warns once).
 * @param {{ bin?: string, log?: (message: string) => void }} [options]
 * @returns {() => Promise<readonly string[]>}
 */
export function createIntegrationIdSource(options = {}) {
  /** @type {string[] | undefined} */
  let ids;
  let warned = false;
  return async () => {
    if (ids) return ids;
    try {
      ids = parseIntegrationIds(
        await runBinary({ bin: options.bin, args: ["integrations", "--json"], timeoutMs: TIMEOUT_MS }),
      );
      return ids;
    } catch (error) {
      if (!warned) {
        warned = true;
        options.log?.(
          `integrations unavailable, using the built-in list: ${scrub(error instanceof Error ? error.message : String(error))}`,
        );
      }
      return FALLBACK_INTEGRATION_IDS;
    }
  };
}
