// @ts-check
/**
 * Gathers OpenCode's logins for the binary. Logins are read through OpenCode's integration API
 * (`ctx.integration`), never from its database, so OpenCode refreshes an expiring OAuth token
 * itself: refresh tokens rotate, and a refresh made outside OpenCode could log the user out.
 * The binary only ever receives what `resolve()` returned.
 */

/**
 * The integration ids to read when the binary cannot say (`orch-usage integrations --json`
 * failed or is not built yet). The binary owns the real list, because which logins matter is
 * provider knowledge; see `integrations.js`.
 * `src/integration_ids_test.zig` keeps it equal to `providers.integration_ids`.
 * TODO(#167): delete this list once every shipped binary answers `integrations --json`.
 */
export const FALLBACK_INTEGRATION_IDS = [
  "openai",
  "codex",
  "chatgpt",
  "anthropic",
  "claude-code",
  "claude-agent",
  "google",
  "google-agy",
  "opencode-agy-auth",
  "google-agy-auth",
  "opencode-go",
  "opencode",
];

/** @typedef {import("@opencode/plugin").Plugin.Context["integration"]} Integration */
/** @typedef {Pick<Integration, "list" | "connection">} CredentialIntegration */
/** @typedef {import("./types.js").Credential} Credential */

/** A login that failed to resolve is not tried again for this long. */
const FAILED_RETRY_MS = 60_000;
/** A resolved login is reused for at most this long, whatever its expiry says. */
const MAX_AGE_MS = 30 * 60_000;
/** A resolved OAuth login is resolved again this long before its `expires`. */
const EXPIRY_MARGIN_MS = 5 * 60_000;

/** @param {unknown} error */
function errorText(error) {
  return error instanceof Error ? error.message : String(error);
}

/**
 * Builds the reader. `read()` answers every credential connection of the wanted integration
 * ids, resolved (and, when due, refreshed) by OpenCode, in the shape of `Credential` in
 * types.zig. `Credential.id` is OpenCode's connection id, which is the `credential.id` row id
 * (a `Credential.ID`, `cred_…`) that sessions record as `credentialID` on their messages.
 *
 * Resolving can make OpenCode refresh a token and costs a round trip, so a resolved login is
 * kept until its `expires` minus a margin (and for at most 30 minutes). `read({ force: true })`
 * and `invalidate()` (a login changed) resolve again.
 * @param {CredentialIntegration} integration
 * @param {{
 *   integrationIds?: () => Promise<readonly string[]> | readonly string[],
 *   now?: () => number,
 * }} [options] `integrationIds`: which integrations to read; the binary's answer, see
 *   `integrations.js`. Default: the fallback list.
 */
export function createCredentialReader(integration, options = {}) {
  const wantedIds = options.integrationIds ?? (() => FALLBACK_INTEGRATION_IDS);
  const now = options.now ?? Date.now;
  /** @type {Map<string, { at: number, error: string }>} */
  const failures = new Map();
  /** @type {Map<string, { at: number, value: Record<string, unknown> }>} */
  const resolved = new Map();

  /**
   * The connections of each wanted id: all of them for ids `list()` shows, the active one for
   * any other id. `active` is the connection `active()` reports for the id.
   * @param {readonly string[]} integrationIds
   */
  async function connections(integrationIds) {
    /** @type {Map<string, readonly any[]> | undefined} */
    let listed;
    try {
      const { data } = await integration.list();
      listed = new Map(data.map((info) => [info.id, info.connections]));
    } catch {
      // One malformed login anywhere makes list() fail; each id's active login still reads.
    }
    /** @type {Array<{ integrationId: string, connection: any, active: boolean }>} */
    const slots = [];
    for (const integrationId of integrationIds) {
      /** @type {any} */
      let active;
      try {
        active = await integration.connection.active(integrationId);
      } catch {
        active = undefined;
      }
      const known = listed?.get(integrationId);
      const all = known ?? (active ? [active] : []);
      for (const connection of all) {
        if (connection.type !== "credential") continue;
        slots.push({
          integrationId,
          connection,
          active: active?.type === "credential" && active.id === connection.id,
        });
      }
    }
    return slots;
  }

  /**
   * @param {string} id
   * @returns {Record<string, unknown> | undefined} The cached login, if still good.
   */
  function cached(id) {
    const entry = resolved.get(id);
    if (!entry) return undefined;
    const at = now();
    if (at - entry.at >= MAX_AGE_MS) return undefined;
    const expires = entry.value.expires;
    if (typeof expires === "number" && Number.isFinite(expires) && at >= expires - EXPIRY_MARGIN_MS) {
      return undefined;
    }
    return entry.value;
  }

  /**
   * @param {{ force?: boolean }} [readOptions]
   * @returns {Promise<Credential[]>}
   */
  async function read(readOptions = {}) {
    const slots = await connections(await wantedIds());
    const live = new Set(slots.map((slot) => String(slot.connection.id)));
    for (const id of resolved.keys()) if (!live.has(id)) resolved.delete(id);
    return Promise.all(
      slots.map(async ({ integrationId, connection, active }) => {
        const id = String(connection.id);
        const base = {
          id,
          integration_id: integrationId,
          label: String(connection.label ?? ""),
          active,
        };
        const keep = readOptions.force ? undefined : cached(id);
        if (keep) return { ...base, value: keep };
        const failure = failures.get(id);
        if (failure && now() - failure.at < FAILED_RETRY_MS && !readOptions.force) {
          return { ...base, value: failedValue(connection, failure.error) };
        }
        try {
          const login = await integration.connection.resolve(connection);
          if (login === undefined) throw new Error("resolve_empty: OpenCode returned no login");
          failures.delete(id);
          const value = flatten(login);
          resolved.set(id, { at: now(), value });
          return { ...base, value };
        } catch (error) {
          const text = errorText(error);
          failures.set(id, { at: now(), error: text });
          resolved.delete(id);
          return { ...base, value: failedValue(connection, text) };
        }
      }),
    );
  }

  /** Forgets every resolved login and failure: a login was added, changed or switched. */
  function invalidate() {
    resolved.clear();
    failures.clear();
  }

  return { read, invalidate };
}

/**
 * The value the providers read: metadata fields on top (kept under `metadata` too), a `key`
 * login's type spelled `api`.
 * @param {any} login
 * @returns {Record<string, unknown>}
 */
function flatten(login) {
  /** @type {Record<string, unknown>} */
  const flat = { ...login.metadata, ...login };
  if (flat.type === "key") flat.type = "api";
  return flat;
}

/**
 * A login OpenCode could not return: its type and why, no secrets.
 * @param {any} connection
 * @param {string} error
 * @returns {Record<string, unknown>}
 */
function failedValue(connection, error) {
  return {
    type: connection.method === "key" ? "api" : String(connection.method),
    resolve_error: error,
  };
}
