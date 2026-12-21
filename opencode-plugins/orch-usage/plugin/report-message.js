// @ts-check
/**
 * Slash command reports are posted into the chat as a user message that never starts a model
 * turn. These helpers mark such a message, so the server plugin can keep every report out of
 * the model's requests (normal turns, compaction summaries, generated titles).
 */

/** Metadata key on every report message. OpenCode stores message metadata with the message. */
export const REPORT_METADATA_KEY = "orchUsage";

const START = "[orch-usage report]";
const END = "[End of orch-usage report]";
const REPORT_BLOCKS = /\[orch-usage report\][\s\S]*?\[End of orch-usage report\]/g;

/**
 * First and last line of every report. A compaction checkpoint copies recent message text
 * before plugin hooks run, losing the metadata; these lines let the report be cut back out.
 * @param {string} report
 */
export function formatReportMessage(report) {
  return `${START}\n${report}\n${END}`;
}

/** @param {string} text */
export function containsReport(text) {
  return text.includes(START);
}

/**
 * Text without every complete report block.
 * @param {string} text
 */
export function removeReports(text) {
  return text.replace(REPORT_BLOCKS, "");
}

/**
 * @typedef {{ type: string, text?: string | null }} Part
 * @typedef {{ role: string, metadata?: Readonly<Record<string, unknown>>, content: ReadonlyArray<Part> }} Message
 */

/** @param {Part} part */
function hasReportText(part) {
  return part.type === "text" && typeof part.text === "string" && containsReport(part.text);
}

/**
 * Drops report messages, found by their metadata, and cuts reports out of the text of the
 * remaining user messages.
 * @template {Message} M
 * @param {M[]} messages
 * @returns {M[]}
 */
export function withoutReports(messages) {
  return messages.flatMap((message) => {
    if (message.role !== "user") return [message];
    if (message.metadata?.[REPORT_METADATA_KEY] !== undefined) return [];
    if (!message.content.some(hasReportText)) return [message];
    const content = message.content.map((part) =>
      hasReportText(part) ? { ...part, text: removeReports(/** @type {string} */ (part.text)) } : part,
    );
    return [{ ...message, content }];
  });
}
