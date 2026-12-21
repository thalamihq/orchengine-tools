// Usage for Rune: side panel, composer pill, titlebar pill, usage window and an Allowance view
// over the orch-usage server plugin.
//
// Everything shown comes from the server plugin's RPC `orchengine.usage` (`Server.RpcAsync`):
// `snapshot` (the last quota snapshot, instantly), `refresh` (a fresh provider check) and
// `allowance` (per-model subscription multipliers), plus its `changed` event. The orch-usage
// binary does all the work and prints display-ready text (`value_text`, `detail_text`, `note`);
// this file only lays it out. There is no process spawning and no quota logic here.
const plugin = require("@opencode/plugin");
const ui = require("@opencode/ui");

/**
 * @typedef {{ id: string, provider_id: string, account?: string | null, credential_id?: string | null,
 *   pool?: string, plan?: string, label: string, window?: string | null, percent_remaining?: number | null,
 *   resets_at_ms?: number | null, value_text: string, detail_text?: string, stale?: boolean }} Row
 * @typedef {{ id: string, name: string, ok: boolean, error_text?: string | null, rows: Row[] }} ProviderResult
 * @typedef {{ version: number, generated_at_ms: number, providers: ProviderResult[] }} Snapshot
 * @typedef {{ snapshot: Snapshot | null, error: string | null, refreshing: boolean }} UsageState
 * @typedef {{ provider_id: string, model_id: string, multiplier?: number | null, relative?: number | null,
 *   samples: number, confidence: string, api_usd: number, cap_multiplier?: number | null, cap_usd_month?: number | null,
 *   range?: number | null, clean_multiplier?: number | null, value_text: string }} ModelMultiplier
 * @typedef {{ id: string, label: string, plan_usd_month?: number | null, baseline_model?: string | null,
 *   models: ModelMultiplier[], unattributed_share: number, cap_multiplier?: number | null, cap_usd_month?: number | null,
 *   cap_text?: string, spend_month_usd?: number, spend_month_text?: string,
 *   unattributed_text?: string, summary_text?: string, note: string }} AllowancePool
 * @typedef {{ version: number, generated_at_ms: number, month?: string, month_label?: string,
 *   month_spend_usd?: number, month_spend_text?: string, sample_count?: number, pools: AllowancePool[] }} AllowanceReport
 * @typedef {{ report: AllowanceReport | null, error: string | null }} AllowanceState
 * @typedef {{ provider_id: string, row_id: string, label: string, account?: string, percent_remaining: number,
 *   value_text: string, detail_text?: string, low?: boolean }} ReviewQuotaLine
 * @typedef {{ session_id: string, title: string, is_subagent: boolean, list_usd: number, active_text: string,
 *   list_text: string, flags: string[], outcome?: string | null }} ReviewSession
 * @typedef {{ version: number, day: string, timezone: string, generated_at_ms: number, quota: ReviewQuotaLine[],
 *   totals: { sessions: number, subagent_sessions: number, active_text: string, idle_text: string, list_text: string, tokens_text: string, rates_text: string },
 *   categories_text: string,
 *   sessions: ReviewSession[], models: Array<{ key: string, list_text: string }>,
 *   label_summary: Array<{ outcome: string, sessions: number, list_text: string }>, unlabeled_sessions: number,
 *   experiments: string[], notes?: string[] }} ReviewReport
 * @typedef {{ report: ReviewReport | null, error: string | null }} ReviewState
 */

const RPC_ID = "orchengine.usage";
const CHANGED_EVENT = "rpc." + RPC_ID + ".changed";
// Automatic loads at most once a minute. Manual presses always load (single-flight). This also
// breaks the loop where a failed load re-renders, the render asks for a load, and so on.
const AUTO_MIN_MS = 60000;
const SNAPSHOT_TIMEOUT_S = 30;
const REFRESH_TIMEOUT_S = 120;
const ALLOWANCE_TIMEOUT_S = 60;
const REVIEW_TIMEOUT_S = 60;
const TOP_SESSIONS = 5;
const TOP_MODELS = 3;
// The review's day picker: the RPC input of each range.
const REVIEW_RANGES = [
    { key: "today", title: "Today", input: { day: "today" } },
    { key: "yesterday", title: "Yesterday", input: { day: "yesterday" } },
    { key: "7", title: "7 days", input: { days: 7 } },
];

module.exports = plugin.defineWindow((ctx) => {
    const Layout = ctx.GetService("Layout");
    const Server = ctx.GetService("Server");
    const changed = ctx.CreateSignal();

    // Optional surfaces: older hosts and the fixture harness may lack them, and every use below
    // is guarded so their absence only removes a feature.
    /** @param {string} name */
    function safeService(name) {
        try {
            const svc = ctx.GetService(/** @type {any} */ (name));
            return svc && typeof svc === "object" ? svc : null;
        } catch (e) { return null; }
    }
    const Sessions = /** @type {any} */ (safeService("Sessions"));
    const Windows = /** @type {any} */ (safeService("Windows"));
    const Models = /** @type {any} */ (safeService("Models"));

    /** @type {UsageState | null} */
    let state = null;
    /** @type {AllowanceState | null} */
    let allowance = null;
    let mode = "limits"; // "limits" | "allowance" | "review"
    let reviewRange = "today";
    /** @type {Record<string, ReviewState & { atMs: number }>} */
    const reviews = {};
    let reviewFetching = false;
    let fetching = false;
    let allowanceFetching = false;
    let lastAttemptMs = 0;
    let allowanceAtMs = 0;
    /** @type {string | null} */
    let rpcError = null;
    let knownDirectory = "";

    function panelVersion() {
        return changed.Version() + ":" + mode + ":" + reviewRange;
    }

    /** @param {unknown} v */
    function isFiniteNumber(v) { return typeof v === "number" && Number.isFinite(v); }

    /** @param {unknown} d */
    function noteDirectory(d) {
        if (typeof d === "string" && d) knownDirectory = d;
    }

    // ---- the RPC envelope ------------------------------------------------------------
    // The server answers POST /api/rpc/<id>/<method> with { output: <method output> }. Hosts may
    // hand RpcAsync callers that body or the unwrapped output, so unwrap, then validate.

    /** @param {any} resp */
    function payloadOf(resp) {
        if (!resp) return null;
        let json = resp.json;
        if ((json === undefined || json === null) && typeof resp.text === "string" && resp.text) {
            try { json = JSON.parse(resp.text); } catch (e) { json = null; }
        }
        if (json && typeof json === "object" && json.output && typeof json.output === "object") return json.output;
        return json && typeof json === "object" ? json : null;
    }

    /** @param {any} p @returns {UsageState | null} */
    function asState(p) {
        if (!p || typeof p !== "object" || typeof p.refreshing !== "boolean") return null;
        const snapshot = p.snapshot && Array.isArray(p.snapshot.providers) ? p.snapshot : null;
        return { snapshot: snapshot, error: typeof p.error === "string" ? p.error : null, refreshing: p.refreshing };
    }

    /** @param {any} p @returns {AllowanceState | null} */
    function asAllowance(p) {
        if (!p || typeof p !== "object" || !("report" in p)) return null;
        const report = p.report && Array.isArray(p.report.pools) ? p.report : null;
        return { report: report, error: typeof p.error === "string" ? p.error : null };
    }

    /** @param {any} resp @param {string} method */
    function rpcErrorReason(resp, method) {
        let msg = "";
        const j = resp && resp.json;
        if (j && typeof j === "object") {
            msg = j.message || j.error || "";
            if (j.type && msg) msg = j.type + ": " + msg;
            else if (j.type) msg = j.type;
        }
        if (!msg && resp) msg = resp.error || "";
        if (!msg && resp && typeof resp.text === "string" && resp.text) msg = resp.text.slice(0, 160);
        if (!msg && resp) msg = "status " + resp.status;
        return "Usage server plugin " + method + " unavailable" + (msg ? ": " + msg : "");
    }

    /** @param {any} err */
    function errorText(err) {
        if (!err) return "unknown error";
        const m = err.message || err.type || String(err);
        return typeof m === "string" && m ? m.slice(0, 160) : "unknown error";
    }

    /**
     * @param {string} method
     * @param {any} input
     * @param {number} timeoutS
     * @returns {Promise<any>} The unwrapped output; rejects with a short reason.
     */
    function call(method, input, timeoutS) {
        /** @type {any} */
        const opts = { timeout: timeoutS };
        if (knownDirectory) opts.directory = knownDirectory;
        let pending;
        try {
            pending = Server.RpcAsync(RPC_ID, method, input, opts);
        } catch (e) {
            pending = Promise.reject(e);
        }
        return Promise.resolve(pending).then(
            (resp) => {
                if (resp && resp.ok) {
                    const out = payloadOf(resp);
                    if (out) return out;
                }
                throw new Error(rpcErrorReason(resp, method));
            },
            (err) => { throw new Error("Usage server plugin " + method + " failed: " + errorText(err)); }
        );
    }

    // ---- loading ----------------------------------------------------------------------

    /** @param {UsageState} next */
    function acceptState(next) {
        state = next;
        rpcError = null;
        publishGoUsage();
    }

    /** @param {string} reason "auto" | "manual" */
    function load(reason) {
        const manual = reason === "manual";
        const now = Date.now();
        if (fetching) return;
        if (!manual && lastAttemptMs && now - lastAttemptMs < AUTO_MIN_MS) return;
        fetching = true;
        lastAttemptMs = now;
        changed.Fire();
        call(manual ? "refresh" : "snapshot", {}, manual ? REFRESH_TIMEOUT_S : SNAPSHOT_TIMEOUT_S)
            .then((out) => {
                const next = asState(out);
                if (!next) throw new Error("Usage server plugin sent an unexpected answer");
                acceptState(next);
            })
            .catch((err) => { rpcError = errorText(err); })
            .then(() => { fetching = false; changed.Fire(); });
    }

    /** @param {boolean} manual */
    function loadAllowance(manual) {
        const now = Date.now();
        if (allowanceFetching) return;
        if (!manual && allowanceAtMs && now - allowanceAtMs < AUTO_MIN_MS) return;
        allowanceFetching = true;
        allowanceAtMs = now;
        changed.Fire();
        call("allowance", manual ? { sync: true } : {}, ALLOWANCE_TIMEOUT_S)
            .then((out) => {
                const next = asAllowance(out);
                if (!next) throw new Error("Usage server plugin sent an unexpected answer");
                allowance = next;
            })
            .catch((err) => { allowance = { report: allowance ? allowance.report : null, error: errorText(err) }; })
            .then(() => { allowanceFetching = false; changed.Fire(); });
    }

    /** @param {boolean} manual */
    function loadReview(manual) {
        const key = reviewRange;
        const range = REVIEW_RANGES.find((r) => r.key === key) || REVIEW_RANGES[0];
        const have = reviews[key];
        const now = Date.now();
        if (reviewFetching) return;
        if (!manual && have && now - have.atMs < AUTO_MIN_MS) return;
        reviewFetching = true;
        changed.Fire();
        call("review", range.input, REVIEW_TIMEOUT_S)
            .then((out) => {
                if (!out || typeof out !== "object" || !("report" in out)) throw new Error("Usage server plugin sent an unexpected answer");
                reviews[key] = {
                    report: out.report && Array.isArray(out.report.sessions) ? out.report : null,
                    error: typeof out.error === "string" ? out.error : null,
                    atMs: Date.now(),
                };
            })
            .catch((err) => {
                reviews[key] = { report: have ? have.report : null, error: errorText(err), atMs: Date.now() };
            })
            .then(() => { reviewFetching = false; changed.Fire(); });
    }

    // ---- views of the server's rows ---------------------------------------------------
    // Rows already carry their text. Only these derive anything: the lowest percent row (for
    // the pills) and the age of the snapshot.

    /** @returns {Array<{ provider: ProviderResult, row: Row }>} Percent rows, lowest first. */
    function percentRows() {
        const out = [];
        const providers = state && state.snapshot ? state.snapshot.providers : [];
        for (const provider of providers) {
            for (const row of provider.rows || []) {
                if (isFiniteNumber(row.percent_remaining)) out.push({ provider: provider, row: row });
            }
        }
        out.sort((a, b) => a.row.percent_remaining - b.row.percent_remaining);
        return out;
    }

    /** @param {number} ms */
    function agoText(ms) {
        const mins = Math.floor((Date.now() - ms) / 60000);
        if (mins < 1) return "just now";
        if (mins < 60) return mins + " min ago";
        if (mins < 1440) return Math.floor(mins / 60) + " h ago";
        return Math.floor(mins / 1440) + " d ago";
    }

    /** @param {number} pct */
    function shownPct(pct) { return Math.max(0, Math.min(100, Math.round(pct))); }

    // Only the alarming end gets a tone, matching the app pill's low-quota signalling.
    /** @param {number} pct */
    function toneForPct(pct) {
        if (pct < 10) return "danger";
        if (pct < 25) return "warning";
        return undefined;
    }

    /** @param {Row} row @param {boolean} withAccount */
    function rowTitle(row, withAccount) {
        return withAccount && row.account ? row.account + " · " + row.label : row.label;
    }

    /** The lowest row of the session's provider when the host says which one, else the lowest. */
    /** @param {string | undefined} sessionId */
    function pickRow(sessionId) {
        const rows = percentRows();
        if (!rows.length) return null;
        if (Sessions && typeof Sessions.Get === "function" && typeof sessionId === "string" && sessionId) {
            let session = null;
            try { session = Sessions.Get(sessionId); } catch (e) { session = null; }
            const pid = session && session.providerId;
            if (typeof pid === "string" && pid) {
                const own = rows.filter((r) => r.provider.id === pid || r.row.provider_id === pid);
                if (own.length) return own[0];
            }
        }
        return rows[0];
    }

    // OpenCode Go's meter in the model picker header: the opencode-go rows, as the host wants them.
    function publishGoUsage() {
        if (!Models || typeof Models.SetGoUsage !== "function") return;
        try {
            const rows = percentRows().filter((r) => r.provider.id === "opencode-go").map((r) => r.row);
            /** @param {string} window */
            const windowOf = (window) => {
                const row = rows.find((r) => r.window === window);
                if (!row) return null;
                return {
                    percent: 100 - row.percent_remaining,
                    limited: row.percent_remaining <= 0,
                    resetsAt: isFiniteNumber(row.resets_at_ms) ? row.resets_at_ms : 0,
                };
            };
            const rolling = windowOf("five_hour");
            const weekly = windowOf("weekly");
            const monthly = windowOf("monthly");
            Models.SetGoUsage(rolling && weekly && monthly ? { rolling: rolling, weekly: weekly, monthly: monthly } : null);
        } catch (e) { /* a host without the meter keeps the panel and pills */ }
    }

    // ---- panel ------------------------------------------------------------------------

    /** @param {any} view */
    function limitsKids(view) {
        const kids = [];
        const snapshot = state && state.snapshot;
        if (!snapshot) {
            kids.push(ui.text(
                fetching ? "Loading quota snapshot…" : ("No quota snapshot yet." + (rpcError ? " " + rpcError : " Use Refresh below.")),
                { size: 12 }
            ));
            if (state && state.error) kids.push(ui.text(state.error, { color: "status-danger", size: 12 }));
            return kids;
        }
        kids.push(ui.text("Updated " + agoText(snapshot.generated_at_ms), { color: "text-weak", size: 12 }));
        if (fetching || (state && state.refreshing)) kids.push(ui.text("Refreshing from providers…", { color: "text-weak", size: 12 }));
        const failure = rpcError || (state && state.error);
        if (failure) kids.push(ui.text(failure, { color: "status-danger", size: 12 }));
        if (!snapshot.providers.length) kids.push(ui.text("No providers with a login yet.", { size: 12 }));

        snapshot.providers.forEach((p) => {
            const groupKids = [];
            const rows = p.rows || [];
            const accounts = [];
            rows.forEach((r) => { if (r.account && accounts.indexOf(r.account) < 0) accounts.push(r.account); });
            const header = p.name + (accounts.length === 1 ? " (" + accounts[0] + ")" : "");
            groupKids.push(ui.text(header, { size: 13, weight: "semibold" }));
            if (!p.ok) {
                groupKids.push(ui.text(p.name + ": " + (p.error_text || "error"), { color: "status-danger", size: 12 }));
            }
            rows.forEach((r) => {
                const rowKids = [];
                const pct = r.percent_remaining;
                if (isFiniteNumber(pct) && typeof ui.progressCircle === "function") {
                    rowKids.push(ui.progressCircle({
                        percentage: shownPct(pct),
                        appearance: "compact",
                        size: 14,
                        progress: pct < 25 ? "status-danger" : "status-success",
                    }));
                }
                rowKids.push(ui.text(rowTitle(r, accounts.length > 1), { size: 12 }));
                if (isFiniteNumber(pct)) {
                    /** @type {any} */
                    const mp = { value: shownPct(pct), text: r.value_text, size: 12, weight: "semibold" };
                    if (pct < 25) mp.color = "status-danger";
                    rowKids.push(ui.metric(mp));
                } else {
                    rowKids.push(ui.text(r.value_text || "—", { size: 12, weight: "semibold" }));
                }
                if (r.detail_text) rowKids.push(ui.text(r.detail_text, { color: "text-weak", size: 12 }));
                groupKids.push(ui.row({ gap: 8, w: "full" }, rowKids));
            });
            kids.push(ui.col({ gap: 4, w: "full" }, groupKids));
        });
        return kids;
    }

    /** @param {string} text */
    function detail(text) {
        return ui.text(text, { size: 12, color: "text-base", opacity: 0.82, w: "full", wrap: true });
    }

    /** @param {string} title @param {string} value @param {string} [subtitle] @param {boolean} [low] */
    function item(title, value, subtitle, low) {
        const line = ui.row({ gap: 12, w: "full" }, [
            ui.text(title, { size: 13, grow: 1, minW: 0, truncate: true, help: title }),
            ui.text(value, { size: 13, weight: "semibold", tabular: true, shrink: false,
                color: low ? "status-danger" : "text-strong" }),
        ]);
        return ui.col({ w: "full", gap: 3 }, subtitle ? [line, detail(subtitle)] : [line]);
    }

    /** @param {string} title @param {UiNode[]} rows */
    function section(title, rows) {
        return ui.col({ gap: 10, pad: 13, radius: 10, w: "full", fill: "surface-1", shrink: false }, [
            ui.text(title, { size: 14, weight: "semibold", color: "text-strong", w: "full", wrap: true }),
            ...rows,
        ]);
    }

    /** @param {string} value */
    function shortValue(value) {
        return value.replace(/ list \([^)]*\)/, "").replace(/ list$/, "");
    }

    /** @param {AllowancePool} pool */
    function poolHasSpend(pool) {
        return isFiniteNumber(pool.spend_month_usd) && pool.spend_month_usd > 0;
    }

    /** @param {AllowanceReport} report @param {boolean} preview */
    function monthSpendCard(report, preview) {
        const label = report.month_label || "This month";
        const value = report.month_spend_text || "$0.00";
        return ui.row({
            w: "full", px: preview ? 10 : 13, py: preview ? 7 : 10, gap: 8,
            fill: "surface-1", radius: preview ? 8 : 10, shrink: false,
        }, [
            ui.text(label, { size: preview ? 12 : 13, color: "text-base", opacity: 0.82, grow: 1, minW: 0, truncate: true }),
            ui.text(value, { size: preview ? 15 : 18, weight: "semibold", tabular: true, shrink: false, color: "text-strong" }),
        ]);
    }

    /** @param {AllowanceReport} report */
    function allowancePreview(report) {
        const cards = [];
        if (report.month_spend_text) cards.push(monthSpendCard(report, true));
        const active = report.pools.filter((pool) => pool.models.length || poolHasSpend(pool))
            .slice().sort((a, b) => Number(!!b.models.length) - Number(!!a.models.length) || (b.spend_month_usd || 0) - (a.spend_month_usd || 0));
        if (!active.length) {
            cards.push(detail("No allowance data yet."));
            return cards;
        }
        active.forEach((pool) => {
            const overall = pool.cap_text ? shortValue(pool.cap_text) : (pool.spend_month_text || "");
            const head = ui.row({ w: "full", gap: 8 }, [
                ui.text(pool.label, { size: 13, weight: "semibold", color: "text-strong", grow: 1, minW: 0, truncate: true, help: pool.label }),
                overall ? ui.text(overall, { size: 12, weight: "semibold", tabular: true, shrink: false, color: "text-strong" }) : ui.text("", { size: 12 }),
            ]);
            const rows = [head];
            if (pool.cap_text && poolHasSpend(pool)) {
                rows.push(ui.text(pool.spend_month_text + " this month", { size: 11, color: "text-weak", w: "full", truncate: true }));
            }
            pool.models.forEach((model) => {
                const value = shortValue(model.value_text);
                rows.push(ui.row({ w: "full", gap: 8, help: model.model_id + " · " + model.value_text }, [
                    ui.text(model.model_id, { size: 12, grow: 1, minW: 0, truncate: true }),
                    ui.text(value, { size: 12, weight: "semibold", tabular: true, maxW: 132, truncate: true }),
                ]));
            });
            cards.push(ui.col({ w: "full", px: 10, py: 7, gap: 4, fill: "surface-1", radius: 8, shrink: false }, rows));
        });
        return cards;
    }

    /** @param {any} view @param {boolean} narrow */
    function allowanceKids(view, narrow, preview = false) {
        const kids = [];
        if (!allowance) {
            kids.push(ui.text(allowanceFetching ? "Loading allowance…" : "No allowance data loaded yet.", { size: 12 }));
            return kids;
        }
        if (allowanceFetching) kids.push(ui.text("Loading allowance…", { color: "text-weak", size: 12 }));
        if (allowance.error) kids.push(ui.text(allowance.error, { color: "status-danger", size: 12, w: "full", wrap: true }));
        const report = allowance.report;
        if (!report) return kids;
        if (preview) return kids.concat(allowancePreview(report));
        if (report.month_spend_text) kids.push(monthSpendCard(report, false));
        if (!report.pools.length) {
            kids.push(detail("No allowance data yet."));
            return kids;
        }
        const pools = report.pools.slice().sort((a, b) =>
            Number(!!b.models.length) - Number(!!a.models.length) || (b.spend_month_usd || 0) - (a.spend_month_usd || 0));
        pools.forEach((pool) => {
            const groupKids = [];
            const headerValue = pool.cap_text || (pool.spend_month_text ? pool.spend_month_text + " this month" : "");
            const headerRow = ui.row({ gap: 12, w: "full" }, [
                ui.text(pool.label, { size: 14, weight: "semibold", color: "text-strong", grow: 1, minW: 0, truncate: true, help: pool.label }),
                headerValue ? ui.text(headerValue, { size: 13, weight: "semibold", tabular: true, shrink: false, color: "text-strong" }) : ui.text("", { size: 12 }),
            ]);
            groupKids.push(headerRow);
            const subParts = [];
            if (pool.plan_usd_month) subParts.push("$" + (Number.isInteger(pool.plan_usd_month) ? pool.plan_usd_month : pool.plan_usd_month.toFixed(2)) + "/mo");
            if (pool.cap_text && pool.spend_month_text) subParts.push(pool.spend_month_text + " this month");
            if (subParts.length) groupKids.push(detail(subParts.join(" · ")));
            (pool.models || []).forEach((m) => {
                groupKids.push(narrow || m.value_text.length > 36
                    ? ui.col({ w: "full", gap: 2 }, [
                        ui.text(m.model_id, { size: 13, w: "full", wrap: true }),
                        ui.text(m.value_text, { size: 13, weight: "semibold", w: "full", wrap: true }),
                    ])
                    : item(m.model_id, m.value_text));
            });
            kids.push(ui.col({ gap: 7, pad: 13, radius: 10, w: "full", fill: "surface-1", shrink: false }, groupKids));
        });
        return kids;
    }

    /** @param {any} view */
    function reviewKids(view, preview = false) {
        const kids = [];
        const picker = REVIEW_RANGES.map((r) => ui.button({
            text: r.title, variant: r.key === reviewRange ? "neutral" : "ghost", pressed: r.key === reviewRange,
            size: "small",
            onPress: view.Handler(() => { reviewRange = r.key; changed.Fire(); }),
        }));
        kids.push(ui.row({ gap: 4, w: "full", wrap: true }, picker));
        const have = reviews[reviewRange];
        if (!have) {
            kids.push(ui.text(reviewFetching ? "Building the review…" : "No review loaded yet.", { size: 12 }));
            return kids;
        }
        if (reviewFetching) kids.push(ui.text("Building the review…", { color: "text-weak", size: 12 }));
        if (have.error) kids.push(ui.text(have.error, { color: "status-danger", size: 12, w: "full", wrap: true }));
        const report = have.report;
        if (!report) return kids;
        kids.push(detail(report.day + " (" + report.timezone + ")"));
        (report.notes || []).forEach((n) => kids.push(ui.text("⚠ " + n, { color: "status-warning", size: 12, w: "full", wrap: true })));
        const t = report.totals;
        /** @param {string} label @param {string} value */
        const stat = (label, value) => ui.col({ gap: 4, grow: 1 }, [
            ui.text(label, { size: 12, color: "text-base", opacity: 0.82 }),
            ui.text(value, { size: 19, weight: "semibold", tabular: true }),
        ]);
        const overview = [ui.row({ w: "full", gap: 12, wrap: true }, [
            stat("List price", t.list_text), stat("Active", t.active_text), stat("Sessions", String(t.sessions)),
        ]), detail("Inactive " + t.idle_text + " · Subagents " + t.subagent_sessions)];
        if (t.tokens_text) overview.push(detail(t.tokens_text));
        if (!preview && report.categories_text) overview.push(detail(report.categories_text));
        kids.push(ui.col({ w: "full", gap: 9, pad: 13, radius: 10, fill: "surface-1", shrink: false }, overview));
        if (report.models.length) {
            kids.push(section("Models", report.models.slice(0, TOP_MODELS).map((m) => item(m.key, m.list_text))));
        }
        if (preview) return kids;
        const top = report.sessions.filter((x) => x.list_usd > 0).slice(0, TOP_SESSIONS);
        if (top.length) {
            kids.push(section("Top sessions", top.map((x) => item(x.title, x.list_text,
                [x.active_text].concat(x.flags, x.outcome ? [x.outcome] : []).join(" · ")))));
        }
        if (report.label_summary.length || report.unlabeled_sessions > 0) {
            const group = [];
            report.label_summary.forEach((l) => {
                group.push(item(l.outcome + " (" + l.sessions + ")", l.list_text));
            });
            if (report.unlabeled_sessions > 0) group.push(detail("Unlabeled sessions: " + report.unlabeled_sessions));
            kids.push(section("Outcomes", group));
        }
        if (report.experiments.length) {
            kids.push(section("Experiments", report.experiments.map(detail)));
        }
        if (report.quota.length) {
            kids.push(section("Quota", report.quota.map((q) => item(q.account ? q.label + " · " + q.account : q.label,
                q.value_text + (q.low ? " ⚠" : ""), q.detail_text, q.low))));
        }
        return kids;
    }

    /** @param {any} view @param {any} props */
    function buildPanel(view, props, surface = "panel") {
        if (mode === "allowance") loadAllowance(false);
        else if (mode === "review") loadReview(false);
        else load("auto");
        const preview = surface === "menu";
        const narrow = preview || props.width < 500;
        const actions = [];
        /** @param {string} text @param {string} target @param {string} help */
        const tab = (text, target, help) => ui.button({
            text: text, pressed: mode === target, variant: mode === target ? "neutral" : "ghost",
            help: help,
            size: "small",
            onPress: view.Handler(() => { mode = target; changed.Fire(); }),
        });
        const header = [
            tab("Quota", "limits", "Quota left by provider"),
            tab("Allowance", "allowance", "Subscription allowance and monthly spend"),
            tab("Review", "review", "Usage review: today, yesterday or 7 days"),
        ];
        const body = mode === "allowance" ? allowanceKids(view, narrow, preview) : mode === "review" ? reviewKids(view, preview) : limitsKids(view);

        const busy = mode === "allowance" ? allowanceFetching : mode === "review" ? reviewFetching : fetching;
        actions.push(ui.button({
            text: busy ? "Working…" : (mode === "allowance" ? "Reload allowance" : mode === "review" ? "Reload review" : "Refresh from providers"),
            help: mode === "allowance"
                ? "Updates stored samples and refreshes allowance"
                : mode === "review"
                    ? "Builds the review again from OpenCode's history"
                    : "Asks every provider for fresh quota now",
            size: "small",
            disabled: busy,
            loading: busy,
            onPress: view.Handler(() => {
                if (mode === "allowance") loadAllowance(true);
                else if (mode === "review") loadReview(true);
                else load("manual");
            }),
        }));
        if (surface !== "window" && typeof ctx.AddWindow === "function" && Windows && typeof Windows.Open === "function") {
            actions.push(ui.button({
                text: "Open usage window",
                help: "Opens the usage window for this folder and session",
                size: "small",
                onPress: view.Handler(() => { try { Windows.Open("usage"); } catch (e) { /* host without aux windows */ } }),
            }));
        }
        const pad = narrow ? 10 : 16;
        return ui.col({ w: "full", h: preview ? (mode === "allowance" ? 380 : 440) : "full", clip: preview, pad, gap: preview ? 7 : 10, fill: "bg-base" }, [
            ui.row({ gap: 4, w: "full", wrap: true, shrink: false }, header),
            ui.col({ key: mode + reviewRange, w: "full", grow: 1, minH: 0, scrollY: true, gap: preview ? 6 : 10 }, body),
            ui.row({ gap: 6, w: "full", wrap: true, shrink: false }, actions),
        ]);
    }

    ctx.AddPanel({
        id: "main",
        title: "Usage",
        description: "Quota left and subscription allowance (orch-usage server plugin)",
        render: (view, props) => {
            noteDirectory(props && props.directory);
            return view.Memo("panel", panelVersion() + ":" + (props.width < 500), () => buildPanel(view, props));
        },
    });

    ctx.AddComposerPill({
        id: "lowest",
        show: (props) => {
            noteDirectory(props && props.directory);
            const pick = pickRow(props && props.sessionId);
            if (!pick) { load("auto"); return null; }
            const { provider, row } = pick;
            const detail = row.detail_text ? " · " + row.detail_text : "";
            /** @type {any} */
            const pill = {
                label: "Quota " + row.value_text,
                title: provider.name + " " + rowTitle(row, true) + detail,
                icon: "status",
            };
            const tone = toneForPct(row.percent_remaining);
            if (tone) pill.tone = tone;
            return pill;
        },
        renderMenu: (view, props) => {
            noteDirectory(props && props.directory);
            return view.Memo("pill-menu", panelVersion(), () => buildPanel(view, props, "menu"));
        },
    });

    // The first two providers by their lowest row, then "+N": the collapsed-sidebar summary.
    // A click toggles the side panel.
    if (typeof ctx.AddTitlebarItem === "function") {
        ctx.AddTitlebarItem({
            id: "quota",
            show: () => {
                const rows = percentRows();
                if (!rows.length) {
                    load("auto");
                    return fetching ? { label: "Quota…", icon: "status", busy: true } : null;
                }
                const parts = [];
                const seen = [];
                rows.forEach((r) => {
                    if (seen.indexOf(r.provider.id) >= 0) return;
                    seen.push(r.provider.id);
                    if (parts.length < 2) parts.push(r.provider.name + " " + shownPct(r.row.percent_remaining) + "%");
                });
                const more = seen.length - parts.length;
                const lowest = rows[0];
                return {
                    label: parts.join(" · ") + (more > 0 ? " +" + more : ""),
                    title: "Quota — lowest: " + lowest.provider.name + " " + rowTitle(lowest.row, true) + " " + lowest.row.value_text,
                    icon: "status",
                    busy: !!fetching,
                };
            },
            run: () => Layout.TogglePanel("main"),
        });
    }

    // The same content in its own window, opened from the panel's button.
    if (typeof ctx.AddWindow === "function") {
        ctx.AddWindow({
            id: "usage",
            title: "Usage",
            width: 640,
            height: 720,
            render: (view, props) => {
                noteDirectory(/** @type {any} */ (props).directory);
                return view.Memo("usage-window", panelVersion() + ":" + (props.width < 500), () => buildPanel(view, props, "window"));
            },
        });
    }

    // Not `quota`: the server plugin's /quota already posts the text report in this slash list.
    ctx.AddCommand({
        id: "toggle",
        title: "Usage: Toggle panel",
        slash: { name: "quota-panel" },
        run: () => Layout.TogglePanel("main"),
    });
    ctx.AddCommand({
        id: "allowance",
        title: "Usage: Show allowance",
        slash: { name: "allowance-panel" },
        run: () => {
            mode = "allowance";
            changed.Fire();
            Layout.TogglePanel("main");
        },
    });
    ctx.AddCommand({
        id: "review",
        title: "Usage: Show review",
        slash: { name: "review-panel" },
        run: () => {
            mode = "review";
            changed.Fire();
            Layout.TogglePanel("main");
        },
    });
    ctx.AddCommand({
        id: "refresh",
        title: "Usage: Refresh from providers",
        run: () => load("manual"),
    });

    Server.OnEvent("session.execution.succeeded").Connect(() => load("auto"));

    // Pushed snapshots: the server plugin emits `changed` after every refresh (its own timer
    // included), so the panel follows background samples without polling.
    try {
        Server.OnEvent(CHANGED_EVENT).Connect((event) => {
            if (event && typeof event.directory === "string" && event.directory && knownDirectory && event.directory !== knownDirectory) return;
            const next = asState(event && event.data);
            if (!next) return;
            acceptState(next);
            changed.Fire();
        });
    } catch (e) { /* older hosts without RPC events: snapshot/refresh still work */ }

    // Redraw once a minute so the "Updated … ago" text stays honest. Render-only: never loads.
    const tickTimer = setInterval(() => { changed.Fire(); }, 60000);
    try {
        if (ctx.Disposing && typeof ctx.Disposing.Connect === "function") {
            ctx.Disposing.Connect(() => { try { clearInterval(tickTimer); } catch (e) {} });
        }
    } catch (e) {}

    load("auto");
});
