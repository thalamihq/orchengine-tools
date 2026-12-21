// @ts-check
/**
 * JSDoc mirror of `../src/types.zig`: the JSON `orch-usage --json` prints (snake_case) and the
 * RPC shapes built from it. A change in types.zig is made here too; nothing else in this plugin
 * reads a field of these values except to draw it.
 */

/** @typedef {"five_hour" | "daily" | "weekly" | "monthly" | "other"} Window */
/** @typedef {"low" | "medium" | "high"} Confidence */

/**
 * One quota line, display-ready.
 * @typedef {object} Row
 * @property {string} id `<provider_id>.<key>`
 * @property {string} provider_id
 * @property {string | null} [account]
 * @property {string | null} [credential_id]
 * @property {string} [pool] Quota pool inside the provider (`gemini`, `claude_gpt`, ...), "" for the whole quota.
 * @property {string} [plan] Subscription plan behind the row, lower-case (`plus`, `max_5x`, ...), "" when unknown.
 * @property {string} label
 * @property {Window | null} [window]
 * @property {number | null} [percent_remaining] Percent left, 0..100 (may be below 0).
 * @property {number | null} [resets_at_ms]
 * @property {string} value_text
 * @property {string} [detail_text]
 * @property {boolean} [stale] Last good value served during a provider cooldown (detail_text says so).
 */

/**
 * @typedef {object} ProviderResult
 * @property {string} id
 * @property {string} name
 * @property {boolean} ok
 * @property {string | null} [error_text]
 * @property {Row[]} rows
 */

/**
 * Answer of `orch-usage quota --json`.
 * @typedef {object} Snapshot
 * @property {number} version
 * @property {number} generated_at_ms
 * @property {ProviderResult[]} providers
 */

/**
 * @typedef {object} ModelMultiplier
 * @property {string} provider_id
 * @property {string} model_id
 * @property {number | null} [multiplier]
 * @property {number | null} [relative]
 * @property {number} samples
 * @property {Confidence} confidence
 * @property {number} api_usd
 * @property {number | null} [cap_multiplier] List-price dollars the plan buys per plan dollar (`1 / multiplier`).
 * @property {number | null} [cap_usd_month] List-price dollars of this model the plan allows per month.
 * @property {number | null} [range] Half-width of the 68% interval around `multiplier`, as a fraction of it.
 * @property {number | null} [clean_multiplier] `multiplier` from intervals this model dominated alone.
 * @property {string} value_text
 */

/**
 * @typedef {object} AllowancePool
 * @property {string} id
 * @property {string} label
 * @property {number | null} [plan_usd_month]
 * @property {string | null} [baseline_model]
 * @property {ModelMultiplier[]} models
 * @property {number} unattributed_share 0..1, for sorting and meters only
 * @property {number | null} [cap_multiplier] Blended list-price dollars per plan dollar for the pool's own model mix.
 * @property {number | null} [cap_usd_month] Blended list-price dollars the plan allows per month.
 * @property {string} [cap_text] Ready to show overall result, e.g. "≈42× list ($4.2k/mo cap)".
 * @property {number} [spend_month_usd] Calendar month-to-date API list-price spend for this pool.
 * @property {string} [spend_month_text] Ready to show, e.g. "$48.20".
 * @property {string} [unattributed_text] Ready to show, "" when none.
 * @property {string} [summary_text] Ready to show, for example "Plus · $20/mo · ≈14× list".
 * @property {string} note
 */

/**
 * Answer of `orch-usage allowance --json`.
 * @typedef {object} AllowanceReport
 * @property {number} version
 * @property {number} generated_at_ms
 * @property {string} [month] Local calendar month key, e.g. "2026-12".
 * @property {string} [month_label] Ready to show, e.g. "December spend".
 * @property {number} [month_spend_usd] Total calendar month-to-date API list-price spend across all sources.
 * @property {string} [month_spend_text] Ready to show, e.g. "$123.45".
 * @property {number} [sample_count] Stored interval samples used to fit this report.
 * @property {AllowancePool[]} pools
 */

/**
 * One OpenCode login handed to the binary on stdin (`Credential` in types.zig).
 * `value` is OpenCode's resolved login (OAuth tokens, API key, ...), passed through untouched.
 * A login OpenCode could not resolve has `value: { type, resolve_error }` and no secrets.
 * @typedef {object} Credential
 * @property {string} id
 * @property {string} integration_id
 * @property {string} label
 * @property {boolean} active
 * @property {Record<string, unknown>} value
 */

/**
 * What `snapshot` and `refresh` answer, and the data of the `changed` event.
 * `snapshot` is the last good one (null before the first success); `error` is why the last
 * refresh failed (null when it succeeded), short and free of secrets.
 * @typedef {object} UsageState
 * @property {Snapshot | null} snapshot
 * @property {string | null} error
 * @property {boolean} refreshing
 */

/**
 * @typedef {object} AllowanceInput
 * @property {string} [provider]
 * @property {number} [days]
 * @property {boolean} [sync]
 */

/**
 * @typedef {object} AllowanceOutput
 * @property {AllowanceReport | null} report
 * @property {string | null} error
 */

/**
 * One stored quota reading in the review (`QuotaLine` in review_types.zig).
 * @typedef {object} ReviewQuotaLine
 * @property {string} provider_id
 * @property {string} row_id
 * @property {string} label
 * @property {string} [account] Which login, when the provider has more than one; "" otherwise.
 * @property {number} percent_remaining
 * @property {string} value_text
 * @property {string} [detail_text]
 * @property {boolean} [low]
 */

/**
 * @typedef {object} ReviewSession
 * @property {string} session_id
 * @property {string} title
 * @property {boolean} is_subagent
 * @property {number} list_usd Only for ordering; the report lists sessions highest first.
 * @property {string} active_text
 * @property {string} list_text
 * @property {string[]} flags
 * @property {string | null} [outcome]
 */

/**
 * @typedef {object} ReviewModel
 * @property {string} key
 * @property {string} list_text
 */

/**
 * @typedef {object} ReviewLabelSummary
 * @property {string} outcome
 * @property {number} sessions
 * @property {string} list_text
 */

/**
 * `ReviewReport` of review_types.zig, only the fields the UIs draw.
 * @typedef {object} ReviewReport
 * @property {number} version
 * @property {string} day `YYYY-MM-DD` or `last N days`.
 * @property {string} timezone
 * @property {number} generated_at_ms
 * @property {ReviewQuotaLine[]} quota
 * @property {{ sessions: number, subagent_sessions: number, active_text: string, idle_text: string, list_text: string, tokens_text: string, rates_text: string }} totals
 * @property {string} categories_text Activity split of list value; "" when nothing was attributed.
 * @property {ReviewSession[]} sessions
 * @property {ReviewModel[]} models
 * @property {ReviewLabelSummary[]} label_summary
 * @property {number} unlabeled_sessions
 * @property {Array<{ id: string, text: string }>} done
 * @property {string[]} experiments
 * @property {string[]} [notes] Things to tell the reader, such as a state file that could not be read.
 */

/**
 * The range of a review: a day (`today`, `yesterday`, `YYYY-MM-DD`) or the last N days.
 * Neither means today.
 * @typedef {object} ReviewInput
 * @property {string} [day]
 * @property {number} [days]
 */

/**
 * @typedef {object} ReviewOutput
 * @property {ReviewReport | null} report
 * @property {string | null} error
 */

export {};
