// @ts-check
import assert from "node:assert/strict";
import { test } from "node:test";
import { formatReportMessage, REPORT_METADATA_KEY, withoutReports } from "../report-message.js";

test("report messages are dropped and copied report text is cut from other user messages", () => {
  const report = formatReportMessage("openai 5h 42% left");
  const messages = [
    { role: "user", metadata: { [REPORT_METADATA_KEY]: { command: "quota" } }, content: [{ type: "text", text: report }] },
    { role: "user", content: [{ type: "text", text: `hello ${report} bye` }] },
    { role: "assistant", content: [{ type: "text", text: report }] },
    { role: "user", content: [{ type: "text", text: "plain" }] },
  ];
  const kept = withoutReports(messages);
  assert.equal(kept.length, 3);
  assert.equal(kept[0]?.content[0]?.text, "hello  bye");
  assert.equal(kept[1]?.content[0]?.text, report, "assistant text is left alone");
  assert.equal(kept[2]?.content[0]?.text, "plain");
});
