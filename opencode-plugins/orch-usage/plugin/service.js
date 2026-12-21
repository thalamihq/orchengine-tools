// @ts-check
/**
 * The usage service: runs the binary, keeps the last good snapshot, samples on a timer and
 * announces each result. It holds no quota logic; it forwards and caches what the binary
 * prints. Plain functions over injected capabilities, so tests drive it without OpenCode.
 */
import { runBinary, scrub, secretStrings } from "./binary.js";

/** @typedef {import("./types.js").Snapshot} Snapshot */
/** @typedef {import("./types.js").UsageState} UsageState */
/** @typedef {import("./types.js").AllowanceInput} AllowanceInput */
/** @typedef {import("./types.js").AllowanceOutput} AllowanceOutput */
/** @typedef {import("./types.js").ReviewInput} ReviewInput */
/** @typedef {import("./types.js").ReviewOutput} ReviewOutput */
/** @typedef {import("./types.js").Credential} Credential */

/**
 * Ten minutes: dense enough to give the allowance estimator short intervals, sparse enough for
 * Anthropic's quota endpoint, which rate-limits faster polling. The binary also enforces a
 * per-provider minimum spacing, so a shorter `ORCH_USAGE_INTERVAL_MS` cannot hammer it.
 */
export const DEFAULT_INTERVAL_MS = 10 * 60_000;
export const DEFAULT_QUOTA_TIMEOUT_MS = 60_000;
export const DEFAULT_ALLOWANCE_TIMEOUT_MS = 30_000;
export const DEFAULT_REVIEW_TIMEOUT_MS = 30_000;
const MIN_INTERVAL_MS = 1_000;

/**
 * The sampling interval: `ORCH_USAGE_INTERVAL_MS` when it is a number of at least one second.
 * @param {Record<string, string | undefined>} [env]
 */
export function intervalFromEnv(env = process.env) {
  const value = Number(env.ORCH_USAGE_INTERVAL_MS);
  return Number.isFinite(value) && value >= MIN_INTERVAL_MS ? Math.floor(value) : DEFAULT_INTERVAL_MS;
}

/** @param {unknown} error */
function messageOf(error) {
  return error instanceof Error ? error.message : String(error);
}

/**
 * @param {string} stdout
 * @returns {Snapshot}
 */
function parseSnapshot(stdout) {
  const value = parseJson(stdout, "quota");
  if (!value || !Array.isArray(value.providers) || typeof value.generated_at_ms !== "number") {
    throw new Error("orch-usage quota printed an unexpected answer");
  }
  return value;
}

/**
 * @param {string} stdout
 * @returns {import("./types.js").AllowanceReport}
 */
function parseAllowance(stdout) {
  const value = parseJson(stdout, "allowance");
  if (!value || !Array.isArray(value.pools)) {
    throw new Error("orch-usage allowance printed an unexpected answer");
  }
  return value;
}

/**
 * @param {string} stdout
 * @param {string} command
 */
function parseJson(stdout, command) {
  try {
    return JSON.parse(stdout);
  } catch {
    throw new Error(`orch-usage ${command} printed invalid JSON`);
  }
}

/**
 * The binary arguments of an allowance call. Only a plain id and a sane day count pass, since
 * they come from the RPC or from text a user typed after a slash command.
 * @param {AllowanceInput} input
 * @returns {string[]}
 */
export function allowanceArgs(input) {
  /** @type {string[]} */
  const args = [];
  if (input.provider !== undefined) {
    if (!/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/.test(input.provider)) throw new Error("provider is not a valid id");
    args.push("--provider", input.provider);
  }
  if (input.days !== undefined) {
    if (!Number.isInteger(input.days) || input.days < 1 || input.days > 3650) {
      throw new Error("days must be a whole number from 1 to 3650");
    }
    args.push("--days", String(input.days));
  }
  if (input.sync === true) args.push("--sync");
  return args;
}

/**
 * The binary arguments of a review report. Only `today`, `yesterday`, a calendar date or a day
 * count pass: they come from the RPC or from text a user typed after a slash command.
 * @param {ReviewInput} input
 * @returns {string[]}
 */
export function reviewArgs(input) {
  if (input.day !== undefined && input.days !== undefined) throw new Error("give a day or a number of days, not both");
  if (input.days !== undefined) {
    if (!Number.isInteger(input.days) || input.days < 1 || input.days > 365) {
      throw new Error("days must be a whole number from 1 to 365");
    }
    return ["--days", String(input.days)];
  }
  const day = input.day ?? "today";
  const date = /^(\d{4})-(\d{2})-(\d{2})$/.exec(day);
  const valid =
    day === "today" ||
    day === "yesterday" ||
    (date !== null && Number(date[2]) >= 1 && Number(date[2]) <= 12 && Number(date[3]) >= 1 && Number(date[3]) <= 31);
  if (!valid) throw new Error("day must be today, yesterday or YYYY-MM-DD");
  return ["--day", day];
}

/**
 * @typedef {object} ServiceOptions
 * @property {(options: { force: boolean }) => Promise<Credential[]>} readCredentials OpenCode's
 *   resolved logins; `force` skips the reader's cache (a manual refresh).
 * @property {(state: UsageState) => void | Promise<void>} [emit] Called after each refresh.
 * @property {(message: string) => void} [log] Warnings; never receives credentials.
 * @property {string} [bin] Binary path; default `locateBinary()`.
 * @property {number} [intervalMs]
 * @property {number} [quotaTimeoutMs]
 * @property {number} [allowanceTimeoutMs]
 * @property {number} [reviewTimeoutMs]
 */

/** @param {ServiceOptions} options */
export function createUsageService(options) {
  const intervalMs = options.intervalMs ?? DEFAULT_INTERVAL_MS;
  const quotaTimeoutMs = options.quotaTimeoutMs ?? DEFAULT_QUOTA_TIMEOUT_MS;
  const allowanceTimeoutMs = options.allowanceTimeoutMs ?? DEFAULT_ALLOWANCE_TIMEOUT_MS;
  const reviewTimeoutMs = options.reviewTimeoutMs ?? DEFAULT_REVIEW_TIMEOUT_MS;
  const log = options.log ?? (() => {});

  /** @type {Snapshot | null} */
  let snapshot = null;
  /** @type {string | null} */
  let error = null;
  /** @type {Promise<UsageState> | undefined} */
  let inFlight;
  /** Whether the running pass resolves logins afresh. */
  let inFlightForced = false;
  /** @type {Promise<UsageState> | undefined} A forced pass queued behind an unforced one. */
  let queuedForced;
  /** @type {ReturnType<typeof setInterval> | undefined} */
  let timer;

  /** @returns {UsageState} */
  const state = () => ({ snapshot, error, refreshing: inFlight !== undefined });

  /**
   * Runs `quota` with the logins on stdin.
   * @param {string[]} args
   * @param {boolean} force Resolve the logins again instead of reusing resolved ones.
   */
  async function runQuota(args, force) {
    /** @type {Credential[]} */
    let credentials;
    try {
      credentials = await options.readCredentials({ force });
    } catch (cause) {
      throw new Error(`could not read OpenCode logins: ${scrub(messageOf(cause))}`);
    }
    return runBinary({
      bin: options.bin,
      args: ["quota", ...args, "--credentials-stdin"],
      stdin: JSON.stringify({ credentials }),
      timeoutMs: quotaTimeoutMs,
      secrets: secretStrings(credentials.map((credential) => credential.value)),
    });
  }

  /** @param {boolean} force */
  async function refreshOnce(force) {
    try {
      const stdout = await runQuota(["--record", "--json"], force);
      snapshot = parseSnapshot(stdout);
      error = null;
    } catch (cause) {
      // The last good snapshot stays; the UIs show the error next to it.
      error = scrub(messageOf(cause));
      log(`refresh failed: ${error}`);
    }
  }

  /**
   * Runs one refresh. A call while one is running (the timer's or another caller's) joins it
   * and gets its result, so two runs never `--record` at once. `force`: resolve the logins
   * again, as a manual refresh does.
   * @param {{ force?: boolean }} [refreshOptions]
   * @returns {Promise<UsageState>}
   */
  function refresh(refreshOptions = {}) {
    const force = refreshOptions.force === true;
    if (inFlight && force && !inFlightForced) {
      // A forced refresh (new logins) must not reuse the running pass's resolved logins: queue
      // one forced pass after it. Further forced callers join that queued pass.
      if (!queuedForced) {
        queuedForced = inFlight.then(/** @returns {Promise<UsageState>} */ () => {
          queuedForced = undefined;
          return refresh({ force: true });
        });
      }
      return queuedForced;
    }
    if (!inFlight) {
      inFlightForced = force;
      const run = refreshOnce(force).then(async () => {
        inFlight = undefined;
        const result = state();
        try {
          await options.emit?.(result);
        } catch (cause) {
          log(`changed event failed: ${scrub(messageOf(cause))}`);
        }
        return result;
      });
      inFlight = run;
    }
    return inFlight;
  }

  /**
   * @param {AllowanceInput} input
   * @returns {Promise<AllowanceOutput>}
   */
  async function allowance(input) {
    try {
      const stdout = await runBinary({
        bin: options.bin,
        args: ["allowance", "--json", ...allowanceArgs(input)],
        timeoutMs: allowanceTimeoutMs,
      });
      return { report: parseAllowance(stdout), error: null };
    } catch (cause) {
      return { report: null, error: scrub(messageOf(cause)) };
    }
  }

  /**
   * The usage review as JSON (no history snapshot is saved).
   * @param {ReviewInput} input
   * @returns {Promise<ReviewOutput>}
   */
  async function review(input) {
    try {
      const stdout = await runBinary({
        bin: options.bin,
        args: ["review", "report", "--json", "--no-save", ...reviewArgs(input)],
        timeoutMs: reviewTimeoutMs,
      });
      const report = parseJson(stdout, "review");
      if (!report || typeof report.day !== "string" || !Array.isArray(report.sessions)) {
        throw new Error("orch-usage review printed an unexpected answer");
      }
      return { report, error: null };
    } catch (cause) {
      return { report: null, error: scrub(messageOf(cause)) };
    }
  }

  /**
   * The binary's plain-text report, for the slash commands (the review's is Markdown).
   * Rejects with a short error.
   * @param {"quota" | "allowance" | "review"} command
   * @param {AllowanceInput | ReviewInput} [input]
   */
  async function text(command, input = {}) {
    if (command === "review") {
      return (
        await runBinary({
          bin: options.bin,
          args: ["review", "report", "--no-save", ...reviewArgs(/** @type {ReviewInput} */ (input))],
          timeoutMs: reviewTimeoutMs,
        })
      ).trimEnd();
    }
    // A live fetch moves the binary's minimum fetch spacing forward: the next timed sample inside
    // it is served stale (and never recorded), so this one must record what it read.
    if (command === "quota") return (await runQuota(["--record"], true)).trimEnd();
    return (
      await runBinary({
        bin: options.bin,
        args: ["allowance", ...allowanceArgs(/** @type {AllowanceInput} */ (input))],
        timeoutMs: allowanceTimeoutMs,
      })
    ).trimEnd();
  }

  /** Starts sampling: one refresh now, then one per interval. Does not wait for the first. */
  function start() {
    if (timer) return;
    void refresh();
    timer = setInterval(() => void refresh(), intervalMs);
    timer.unref?.();
  }

  /** Stops sampling and waits for a running refresh. */
  async function stop() {
    if (timer) clearInterval(timer);
    timer = undefined;
    await inFlight;
  }

  return { snapshot: state, refresh, allowance, review, text, start, stop };
}
