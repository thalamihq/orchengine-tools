# orch-usage for Rune

Psychoscript (CommonJS, no build step) window plugin. It draws what the `orch-usage` server
plugin's RPC `orchengine.usage` returns and computes nothing:

- **Panel** (`/quota-panel`, titlebar pill, usage window): providers with their rows
  (`label`, `value_text`, `detail_text`, a meter from `percent_remaining`), "Summary only" fold,
  the server's last refresh error, a **Refresh from providers** button.
- **Allowance view** (`/allowance-panel`, or the panel's *Allowance* button): per pool its
  `label`, `summary_text`, `note`, each model's `value_text`, confidence and samples, and
  `unattributed_text` when non-empty.
- **Review view** (`/review-panel`, or the *Review* tab, in the panel and the usage window): a
  Today / Yesterday / 7 days picker over `review` RPC answers: quota lines, "at a glance"
  totals, top sessions, models, outcomes and experiments, all as the server's `*_text` fields,
  with the report's `notes` (for example an unreadable labels file) shown first.
- **Composer pill**: the lowest row's `value_text` (the session provider's when the host says
  which), with a warning tone under 25% and danger under 10%.
- **Model picker meter**: `Models.SetGoUsage` from the `opencode-go` rows, when all three windows exist.

Data path: `Server.RpcAsync("orchengine.usage", "snapshot" | "refresh" | "allowance")` and
`Server.OnEvent("rpc.orchengine.usage.changed")`. There is no process spawning and no fallback:
without the server plugin the panel shows the RPC error.

Slash names avoid `/quota` and `/allowance`: those are the server plugin's text reports.

## Checks

```sh
npx --prefix ../plugin tsc --noEmit -p .   # types: types/opencode.d.ts is Rune's, vendored
node tests/fixture-harness.js              # stubbed Rune host + fixture RPC answers
```
