// @ts-check
/**
 * Pure drawing helpers of the TUI part: they turn RPC results into dialog options. They import
 * nothing from OpenCode, so tests load them without a TUI runtime.
 */

/** @typedef {import("./types.js").UsageState} UsageState */
/** @typedef {import("./types.js").AllowancePool} AllowancePool */

const METER_CELLS = 10;
export const REFRESH = "orch-usage:refresh";

/**
 * A ten-cell bar for a percent left, "" when there is none.
 * @param {number | null | undefined} percent
 */
export function meter(percent) {
  if (typeof percent !== "number" || !Number.isFinite(percent)) return "";
  const filled = Math.round((Math.min(100, Math.max(0, percent)) / 100) * METER_CELLS);
  return "▰".repeat(filled) + "▱".repeat(METER_CELLS - filled);
}

/**
 * The quota dialog's options, one per row, grouped by provider.
 * @param {UsageState} state
 */
export function quotaOptions(state) {
  /** @type {Array<{ title: string, value: string, description?: string, footer?: string, category?: string }>} */
  const options = [];
  if (state.error) {
    options.push({
      title: "Last refresh failed",
      value: "orch-usage:error",
      description: state.error,
      category: "Status",
    });
  }
  for (const provider of state.snapshot?.providers ?? []) {
    if (!provider.ok) {
      options.push({
        title: provider.name,
        value: `${provider.id}:error`,
        description: provider.error_text ?? "failed",
        category: provider.name,
      });
    }
    for (const row of provider.rows) {
      const title = row.account ? `${row.account} ${row.label}` : row.label;
      const description = [meter(row.percent_remaining), row.detail_text]
        .filter((part) => part)
        .join("  ");
      options.push({
        title,
        value: row.id,
        description: description || undefined,
        footer: row.value_text,
        category: provider.name,
      });
    }
  }
  options.push({ title: "Refresh now", value: REFRESH, category: "Actions" });
  return options;
}

/**
 * The allowance dialog's options, one per pool.
 * @param {AllowancePool[]} pools
 */
export function poolOptions(pools) {
  return pools.map((pool) => ({
    title: pool.label,
    value: pool.id,
    description:
      [pool.summary_text, pool.spend_month_text ? `${pool.spend_month_text} this month` : ""]
        .filter((part) => part)
        .join(" · ") || undefined,
    footer: pool.cap_text || pool.spend_month_text || `${pool.models.length} model${pool.models.length === 1 ? "" : "s"}`,
  }));
}

/**
 * The model options of one pool.
 * @param {AllowancePool} pool
 */
export function modelOptions(pool) {
  return pool.models.map((model) => ({
    title: model.model_id,
    value: `${model.provider_id}/${model.model_id}`,
    footer: model.value_text,
    category: model.provider_id,
  }));
}


/** The review's ranges, as RPC inputs. */
export const REVIEW_RANGES = [
  { value: "range:today", title: "Today", input: { day: "today" } },
  { value: "range:yesterday", title: "Yesterday", input: { day: "yesterday" } },
  { value: "range:7", title: "Last 7 days", input: { days: 7 } },
];

const TOP_SESSIONS = 5;
const TOP_MODELS = 3;

/**
 * The review dialog's options: the server's texts, grouped. Sessions come in the report's order
 * (highest list value first); only sessions with value are listed.
 * @param {import("./types.js").ReviewReport} report
 */
export function reviewOptions(report) {
  /** @type {Array<{ title: string, value: string, description?: string, footer?: string, category?: string }>} */
  const options = [];
  for (const line of report.quota) {
    options.push({
      title: line.account ? `${line.label} · ${line.account}` : line.label,
      value: `quota:${line.row_id}`,
      description: line.detail_text || undefined,
      footer: line.low ? `${line.value_text} ⚠` : line.value_text,
      category: "Quota",
    });
  }
  for (const [index, item] of (report.notes ?? []).entries()) {
    options.push({ title: `⚠ ${item}`, value: `note:${index}`, category: "Notes" });
  }
  const totals = report.totals;
  options.push({
    title: `${totals.sessions} sessions${totals.subagent_sessions > 0 ? ` (+${totals.subagent_sessions} subagents)` : ""}`,
    value: "totals",
    description: `active ${totals.active_text} · inactive ${totals.idle_text}`,
    footer: totals.list_text,
    category: "At a glance",
  });
  if (totals.tokens_text) options.push({ title: totals.tokens_text, value: "tokens", description: "tokens", category: "At a glance" });
  if (report.categories_text) options.push({ title: report.categories_text, value: "categories", description: "share of list value", category: "At a glance" });
  for (const session of report.sessions.filter((one) => one.list_usd > 0).slice(0, TOP_SESSIONS)) {
    options.push({
      title: session.title,
      value: `session:${session.session_id}`,
      description: [session.active_text, ...session.flags].join(" · "),
      footer: session.outcome ? `${session.list_text} · ${session.outcome}` : session.list_text,
      category: "Top sessions",
    });
  }
  for (const model of report.models.slice(0, TOP_MODELS)) {
    options.push({ title: model.key, value: `model:${model.key}`, footer: model.list_text, category: "Models" });
  }
  for (const label of report.label_summary) {
    options.push({
      title: label.outcome,
      value: `label:${label.outcome}`,
      description: `${label.sessions} sessions`,
      footer: label.list_text,
      category: "Outcomes",
    });
  }
  if (report.unlabeled_sessions > 0) {
    options.push({
      title: "unlabeled",
      value: "label:unlabeled",
      description: `${report.unlabeled_sessions} sessions`,
      category: "Outcomes",
    });
  }
  for (const [index, item] of report.experiments.entries()) {
    options.push({ title: item, value: `experiment:${index}`, category: "Experiments" });
  }
  for (const range of REVIEW_RANGES) {
    options.push({ title: range.title, value: range.value, category: "Range" });
  }
  return options;
}
