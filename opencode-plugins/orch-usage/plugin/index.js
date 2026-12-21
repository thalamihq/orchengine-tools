// @ts-check
/**
 * OpenCode V2 server plugin for orch-usage. It spawns the `orch-usage` Zig binary and forwards
 * its JSON: a cached quota snapshot, a refresh, the allowance report, and `/quota` and
 * `/allowance` slash commands that post the binary's text into the session. All quota logic
 * lives in the binary; this file only transports.
 *
 * Logins are read here through OpenCode's integration API (so OpenCode refreshes them) and
 * passed to the binary on stdin. They are never logged.
 */
import { Plugin } from "@opencode/plugin";
import { scrub } from "./binary.js";
import { createCredentialReader } from "./credentials.js";
import { createIntegrationIdSource } from "./integrations.js";
import {
  containsReport,
  formatReportMessage,
  REPORT_METADATA_KEY,
  withoutReports,
} from "./report-message.js";
import { UsageRpc } from "./rpc.js";
import { createUsageService, intervalFromEnv } from "./service.js";

/** @param {unknown} error */
function messageOf(error) {
  return error instanceof Error ? error.message : String(error);
}

/**
 * The `/allowance` arguments: a number is the day count, any other word the provider id.
 * @param {string} text
 * @returns {import("./types.js").AllowanceInput}
 */
export function parseAllowanceArguments(text) {
  /** @type {import("./types.js").AllowanceInput} */
  const input = {};
  for (const word of text.split(/\s+/).filter(Boolean)) {
    if (/^\d+$/.test(word)) input.days = Number(word);
    else input.provider = word;
  }
  return input;
}

/**
 * The `/usage-review` arguments: `today`, `yesterday`, `YYYY-MM-DD`, `N days` (or `N`, `Nd`).
 * @param {string} text
 * @returns {import("./types.js").ReviewInput}
 */
export function parseReviewArguments(text) {
  const word = text.trim().toLowerCase();
  if (word === "") return { day: "today" };
  const count = /^(\d+)\s*(d|days?)?$/.exec(word);
  return count ? { days: Number(count[1]) } : { day: word };
}

export default Plugin.define({
  id: "orchengine.usage.server",
  async setup(ctx) {
    const log = (/** @type {string} */ message) => console.warn(`[orch-usage] ${message}`);
    // Which logins to read is the binary's call (`orch-usage integrations --json`).
    const credentials = createCredentialReader(ctx.integration, {
      integrationIds: createIntegrationIdSource({ log }),
    });
    /** @type {Awaited<ReturnType<typeof ctx.rpc.register<typeof UsageRpc>>> | undefined} */
    let registration;
    const service = createUsageService({
      readCredentials: (readOptions) => credentials.read(readOptions),
      intervalMs: intervalFromEnv(),
      log,
      emit: async (state) => {
        await registration?.events.emit("changed", state);
      },
    });

    // Awaited so the plugin is active only once the RPC is registered: OpenCode waits for
    // activation before it routes an RPC call.
    registration = await ctx.rpc.register(UsageRpc, {
      snapshot: async () => service.snapshot(),
      // A manual refresh joins the timer's run when one is in flight.
      refresh: async () => service.refresh({ force: true }),
      allowance: async (input) => service.allowance(input ?? {}),
      review: async (input) => service.review(input ?? {}),
    });

    /**
     * Posts a report as the user's message without starting a model turn. It waits until the
     * session is idle; "steer" delivers it together with the user's next message.
     * @param {string} sessionID
     * @param {string} command
     * @param {string} report
     */
    const postReport = async (sessionID, command, report) => {
      await ctx.session.wait({ sessionID });
      await ctx.session.prompt({
        sessionID,
        text: formatReportMessage(report),
        metadata: { [REPORT_METADATA_KEY]: { command, at: Date.now() } },
        delivery: "steer",
        resume: false,
      });
    };

    await ctx.command.transform((editor) => {
      editor.add({
        name: "quota",
        description: "Your quota limits for every provider, checked now.",
        async execute(invocation) {
          let report;
          try {
            report = (await service.text("quota")) || "No quota rows.";
          } catch (error) {
            report = `Couldn't read the quota: ${scrub(messageOf(error))}`;
          }
          await postReport(invocation.sessionID, "quota", report);
        },
      });
      editor.add({
        name: "allowance",
        description:
          "Subscription allowance per model. Optional: a provider id and a number of days.",
        async execute(invocation) {
          let report;
          try {
            const input = parseAllowanceArguments(invocation.prompt.text);
            report = (await service.text("allowance", input)) || "No allowance data yet.";
          } catch (error) {
            report = `Couldn't read the allowance: ${scrub(messageOf(error))}`;
          }
          await postReport(invocation.sessionID, "allowance", report);
        },
      });
      editor.add({
        name: "usage-review",
        description: "AI usage review: today (default), yesterday, YYYY-MM-DD or N days.",
        async execute(invocation) {
          let report;
          try {
            const input = parseReviewArguments(invocation.prompt.text);
            report = (await service.text("review", input)) || "No usage in that range.";
          } catch (error) {
            report = `Couldn't build the usage review: ${scrub(messageOf(error))}`;
          }
          await postReport(invocation.sessionID, "usage-review", report);
        },
      });
    });

    // Keep reports out of every model request built from session history.
    for (const hook of /** @type {const} */ (["context", "compaction", "generate"])) {
      await ctx.session.hook(hook, (event) => {
        event.messages = withoutReports(event.messages);
      });
    }
    // With nothing but a report to title from, skip the title request.
    await ctx.session.hook("title", (event) => {
      if (!event.messages.some((message) => message.content.some(isReportPart))) return;
      event.messages = withoutReports(event.messages);
      const textLeft = event.messages.some((message) =>
        message.content.some((part) => part.type === "text" && part.text.trim() !== ""),
      );
      if (!textLeft) event.result = "";
    });

    // A login added, changed or switched in OpenCode drops the resolved logins, so the next
    // sample resolves them again. OpenCode before 2.2 ignores `types`, so check each event.
    const credentialEvents = new AbortController();
    void (async () => {
      for await (const event of ctx.event.subscribe({
        types: ["credential.updated", "credential.switched"],
        signal: credentialEvents.signal,
      })) {
        if (event.type === "credential.updated" || event.type === "credential.switched") {
          credentials.invalidate();
        }
      }
    })().catch((error) => {
      if (!credentialEvents.signal.aborted) {
        log(`credential event subscription stopped: ${scrub(messageOf(error))}`);
      }
    });

    service.start();
    return async () => {
      credentialEvents.abort();
      await service.stop();
    };
  },
});

/** @param {{ type: string, text?: string | null }} part */
function isReportPart(part) {
  return part.type === "text" && typeof part.text === "string" && containsReport(part.text);
}
