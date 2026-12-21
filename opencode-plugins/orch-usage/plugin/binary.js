// @ts-check
/**
 * Runs the `orch-usage` binary: locating it, spawning it per request with a timeout, and
 * turning a failure into a short error text. No quota logic lives here.
 *
 * Credentials travel on stdin only. They are never logged, and every error text is scrubbed of
 * any secret string that was sent, in case the child echoes one.
 */
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const PLUGIN_DIR = dirname(fileURLToPath(import.meta.url));
/** Where `zig build` puts the binary, relative to this plugin's directory. */
const DEFAULT_BINARY = resolve(PLUGIN_DIR, "../zig-out/bin/orch-usage");
const MAX_STDOUT_BYTES = 16 * 1024 * 1024;
const MAX_ERROR_CHARS = 300;

/**
 * `ORCH_USAGE_BIN` when set, else `../zig-out/bin/orch-usage` next to this plugin directory.
 * @param {Record<string, string | undefined>} [env]
 */
export function locateBinary(env = process.env) {
  const configured = env.ORCH_USAGE_BIN?.trim();
  return configured ? resolve(configured) : DEFAULT_BINARY;
}

/**
 * Every string inside `value` long enough to be a secret, so error texts can be scrubbed.
 * @param {unknown} value
 * @param {Set<string>} [into]
 * @returns {Set<string>}
 */
export function secretStrings(value, into = new Set()) {
  if (typeof value === "string") {
    if (value.length >= 6) into.add(value);
  } else if (Array.isArray(value)) {
    for (const item of value) secretStrings(item, into);
  } else if (value !== null && typeof value === "object") {
    for (const item of Object.values(value)) secretStrings(item, into);
  }
  return into;
}

/**
 * First line of `text`, secrets replaced, control characters dropped, cut to a short length.
 * @param {string} text
 * @param {Iterable<string>} [secrets]
 */
export function scrub(text, secrets = []) {
  let clean = text;
  for (const secret of secrets) clean = clean.split(secret).join("[redacted]");
  const line = clean
    .replace(/[\u0000-\u0008\u000b-\u001f\u007f]/g, "")
    .split("\n")
    .map((part) => part.trim())
    .find((part) => part !== "");
  const short = line ?? "";
  return short.length > MAX_ERROR_CHARS ? `${short.slice(0, MAX_ERROR_CHARS)}…` : short;
}

/**
 * @typedef {object} RunOptions
 * @property {string[]} args Arguments after the binary name, for example `["quota", "--json"]`.
 * @property {string} [stdin] Written to the child's stdin, then closed.
 * @property {number} timeoutMs Kills the child and fails after this long.
 * @property {string} [bin] Binary path; default `locateBinary()`.
 * @property {Iterable<string>} [secrets] Strings to scrub from error texts.
 */

/**
 * Runs the binary and answers its stdout. Rejects with an Error whose message is short and
 * safe to show: not found, timed out, failed to start, or exited non-zero with its first
 * stderr line.
 * @param {RunOptions} options
 * @returns {Promise<string>}
 */
export function runBinary(options) {
  const bin = options.bin ?? locateBinary();
  const command = options.args[0] ?? "";
  const secrets = [...(options.secrets ?? [])];
  return new Promise((resolvePromise, reject) => {
    if (!existsSync(bin)) {
      reject(
        new Error(
          `orch-usage binary not found at ${bin} (build it with zig build, or set ORCH_USAGE_BIN)`,
        ),
      );
      return;
    }
    const child = spawn(bin, options.args, { stdio: ["pipe", "pipe", "pipe"] });
    /** @type {Buffer[]} */
    const out = [];
    /** @type {Buffer[]} */
    const err = [];
    let outBytes = 0;
    let errBytes = 0;
    let settled = false;
    /** @param {Error | null} failure @param {string} [stdout] */
    const finish = (failure, stdout = "") => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (failure) reject(failure);
      else resolvePromise(stdout);
    };
    const timer = setTimeout(() => {
      child.kill("SIGKILL");
      finish(new Error(`orch-usage ${command} timed out after ${Math.round(options.timeoutMs / 1000)}s`));
    }, options.timeoutMs);

    child.stdout.on("data", (/** @type {Buffer} */ chunk) => {
      outBytes += chunk.length;
      if (outBytes > MAX_STDOUT_BYTES) {
        child.kill("SIGKILL");
        finish(new Error(`orch-usage ${command} printed too much output`));
        return;
      }
      out.push(chunk);
    });
    child.stderr.on("data", (/** @type {Buffer} */ chunk) => {
      if (errBytes < 8192) err.push(chunk);
      errBytes += chunk.length;
    });
    child.on("error", (error) => {
      finish(new Error(`orch-usage failed to start: ${scrub(error.message, secrets)}`));
    });
    child.on("close", (code, signal) => {
      if (settled) return;
      if (code === 0) {
        finish(null, Buffer.concat(out).toString("utf8"));
        return;
      }
      const reason = scrub(Buffer.concat(err).toString("utf8"), secrets);
      const how = signal ? `was killed by ${signal}` : `exited with code ${code}`;
      finish(new Error(`orch-usage ${command} ${how}${reason ? `: ${reason}` : ""}`));
    });
    // The child may exit without reading stdin (an EPIPE here is not the failure to report).
    child.stdin.on("error", () => {});
    child.stdin.end(options.stdin ?? "");
  });
}
