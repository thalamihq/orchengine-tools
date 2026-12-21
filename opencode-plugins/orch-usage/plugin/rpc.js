// @ts-check
/**
 * The plugin RPC between the orch-usage server plugin and its clients (the TUI part here and
 * the Rune plugin). The server registers it in `setup`; clients call it by this definition.
 * This file imports nothing at run time, so loading it loads no OpenCode package.
 *
 * Methods (all inputs may be omitted):
 * - `snapshot`  -> `UsageState`: the last snapshot, instantly.
 * - `refresh`   -> `UsageState`: runs `orch-usage quota --record --json`, then answers.
 * - `allowance` `{ provider?, days? }` -> `{ report, error }`: `orch-usage allowance --json`.
 * - `review`    `{ day?, days? }` -> `{ report, error }`: `orch-usage review report --json --no-save`.
 * Event `changed` carries a `UsageState` after every refresh.
 */

/** @typedef {import("@opencode/plugin").Rpc.PortableDefinition} PortableDefinition */
/** @typedef {import("./types.js").UsageState} UsageState */
/** @typedef {import("./types.js").AllowanceInput} AllowanceInput */
/** @typedef {import("./types.js").AllowanceOutput} AllowanceOutput */
/** @typedef {import("./types.js").ReviewInput} ReviewInput */
/** @typedef {import("./types.js").ReviewOutput} ReviewOutput */

/**
 * What a client's `client.rpc(UsageRpc)` answers, typed: the schemas carry no TypeScript types
 * through OpenCode's generic client, so clients cast to this.
 * @typedef {object} UsageRpcClient
 * @property {(input: {}, options: CallOptions) => Promise<UsageState>} snapshot
 * @property {(input: {}, options: CallOptions) => Promise<UsageState>} refresh
 * @property {(input: AllowanceInput, options: CallOptions) => Promise<AllowanceOutput>} allowance
 * @property {(input: ReviewInput, options: CallOptions) => Promise<ReviewOutput>} review
 * @property {{ on(name: "changed", handler: (event: { location?: { directory: string }, data: UsageState }) => void, options?: { signal?: AbortSignal }): () => void }} events
 */

/** @typedef {{ location?: { directory: string }, signal: AbortSignal }} CallOptions */

export const USAGE_RPC_ID = "orchengine.usage";

/** @typedef {{ "~standard": { types?: { input: any, output: any } } }} Typed */

/**
 * A Standard Schema that runs `check` and passes the value through unchanged. The type
 * parameter only tells TypeScript what the schema carries.
 * @template T
 * @param {(value: unknown) => string | null} check Answers an issue text, or null when valid.
 * @param {{ emptyInput?: boolean }} [options] `emptyInput`: undefined counts as `{}`, because
 *   OpenCode asks the plugin with undefined when the caller passed no input.
 * @returns {import("@standard-schema/spec").StandardSchemaV1<unknown, T>}
 */
function schema(check, options = {}) {
  return {
    "~standard": {
      version: 1,
      vendor: "orch-usage",
      validate: (value) => {
        const input = options.emptyInput && value === undefined ? {} : value;
        const issue = check(input);
        return issue ? { issues: [{ message: issue }] } : { value: /** @type {T} */ (input) };
      },
    },
  };
}

/** @param {unknown} value @returns {value is Record<string, unknown>} */
function isRecord(value) {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/** @param {unknown} value */
function checkState(value) {
  if (!isRecord(value)) return "output must be an object";
  if (value.snapshot !== null && !isRecord(value.snapshot)) return "snapshot must be an object or null";
  if (value.error !== null && typeof value.error !== "string") return "error must be text or null";
  return typeof value.refreshing === "boolean" ? null : "refreshing must be a boolean";
}

/** @param {unknown} value */
function checkEmptyObject(value) {
  return isRecord(value) ? null : "input must be an object";
}

/** @param {unknown} value */
function checkAllowanceInput(value) {
  if (!isRecord(value)) return "input must be an object";
  if (value.provider !== undefined && typeof value.provider !== "string") {
    return "provider must be a string";
  }
  if (value.days !== undefined && (typeof value.days !== "number" || !Number.isInteger(value.days))) {
    return "days must be a whole number";
  }
  if (value.sync !== undefined && typeof value.sync !== "boolean") {
    return "sync must be a boolean";
  }
  return null;
}

/** @param {unknown} value */
function checkReviewInput(value) {
  if (!isRecord(value)) return "input must be an object";
  if (value.day !== undefined && typeof value.day !== "string") return "day must be a string";
  if (value.days !== undefined && (typeof value.days !== "number" || !Number.isInteger(value.days))) {
    return "days must be a whole number";
  }
  return null;
}

/** @param {unknown} value */
function checkReviewOutput(value) {
  if (!isRecord(value)) return "output must be an object";
  if (value.report !== null && !isRecord(value.report)) return "report must be an object or null";
  return value.error === null || typeof value.error === "string" ? null : "error must be text or null";
}

/** @param {unknown} value */
function checkAllowanceOutput(value) {
  if (!isRecord(value)) return "output must be an object";
  if (value.report !== null && !isRecord(value.report)) return "report must be an object or null";
  return value.error === null || typeof value.error === "string" ? null : "error must be text or null";
}

/** @satisfies {PortableDefinition} */
export const UsageRpc = {
  id: USAGE_RPC_ID,
  events: {
    changed: { schema: schema(checkState) },
  },
  methods: {
    snapshot: {
      input: schema(checkEmptyObject, { emptyInput: true }),
      output: schema(checkState),
    },
    refresh: {
      input: schema(checkEmptyObject, { emptyInput: true }),
      output: schema(checkState),
    },
    allowance: {
      input: schema(checkAllowanceInput, { emptyInput: true }),
      output: schema(checkAllowanceOutput),
    },
    review: {
      input: schema(checkReviewInput, { emptyInput: true }),
      output: schema(checkReviewOutput),
    },
  },
};
