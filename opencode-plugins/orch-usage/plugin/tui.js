// @ts-check
/**
 * OpenCode TUI part of orch-usage: three dialogs (quota, allowance, usage review) that draw what the server plugin's RPC returns
 * (`label`, `value_text`, `detail_text`, `percent_remaining`; allowance pools and models). No
 * quota logic and no JSX: only OpenCode's dialog API. Reach them from the command palette
 * ("Quota limits", "Allowance multipliers", "Usage review"); the `/quota`, `/allowance` and `/usage-review` slash commands come
 * from the server plugin and post the same data as text.
 */
import { Plugin } from "@opencode/plugin/tui";
import { UsageRpc } from "./rpc.js";
import { modelOptions, poolOptions, quotaOptions, REFRESH, REVIEW_RANGES, reviewOptions } from "./tui-view.js";

const CALL_TIMEOUT_MS = 90_000;

export default Plugin.define({
  id: "orchengine.usage.tui",
  setup(api) {
    /** Each call names the TUI's folder and gives up after a while. */
    const callOptions = () => {
      const signal = AbortSignal.timeout(CALL_TIMEOUT_MS);
      return api.location ? { location: api.location, signal } : { signal };
    };
    const rpc = () =>
      /** @type {import("./rpc.js").UsageRpcClient} */ (
        /** @type {unknown} */ (api.client.rpc(UsageRpc))
      );

    /** @param {unknown} error */
    const fail = (error) => {
      const message =
        typeof error === "object" && error !== null && "message" in error
          ? String(error.message)
          : String(error);
      api.ui.toast.show({ variant: "error", title: "Quota", message });
    };

    async function openQuota() {
      let state = await rpc().snapshot({}, callOptions());
      if (!state.snapshot && !state.error) state = await rpc().refresh({}, callOptions());
      for (;;) {
        const choice = await api.ui.dialog.select({
          title: "Quota limits",
          options: quotaOptions(state),
        });
        if (choice !== REFRESH) return;
        state = await rpc().refresh({}, callOptions());
      }
    }

    async function openAllowance() {
      const { report, error } = await rpc().allowance({}, callOptions());
      if (!report) {
        await api.ui.dialog.alert({ title: "Allowance", message: error ?? "No allowance data." });
        return;
      }
      if (report.pools.length === 0) {
        await api.ui.dialog.alert({
          title: "Allowance",
          message: "No allowance data yet: it needs a few quota samples.",
        });
        return;
      }
      for (;;) {
        const poolId = await api.ui.dialog.select({
          title: "Allowance multipliers",
          options: poolOptions(report.pools),
        });
        const pool = report.pools.find((candidate) => candidate.id === poolId);
        if (!pool) return;
        await api.ui.dialog.select({ title: pool.label, options: modelOptions(pool) });
      }
    }

    async function openReview() {
      let input = REVIEW_RANGES[0].input;
      for (;;) {
        const { report, error } = await rpc().review(input, callOptions());
        if (!report) {
          await api.ui.dialog.alert({ title: "Usage review", message: error ?? "No review data." });
          return;
        }
        const choice = await api.ui.dialog.select({
          title: `Usage review: ${report.day} (${report.timezone})`,
          options: reviewOptions(report),
        });
        const range = REVIEW_RANGES.find((candidate) => candidate.value === choice);
        if (!range) return;
        input = range.input;
      }
    }

    api.keymap.layer(() => ({
      mode: "global",
      commands: [
        {
          id: "orch-usage.quota",
          title: "Quota limits",
          group: "Usage",
          palette: true,
          run: () => openQuota().catch(fail),
        },
        {
          id: "orch-usage.allowance",
          title: "Allowance multipliers",
          group: "Usage",
          palette: true,
          run: () => openAllowance().catch(fail),
        },
        {
          id: "orch-usage.review",
          title: "Usage review",
          group: "Usage",
          palette: true,
          run: () => openReview().catch(fail),
        },
      ],
    }));
  },
});
