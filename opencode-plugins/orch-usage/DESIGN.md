# orch-usage design

orch-usage replaces the `opencode-quota` fork, `opencode-quota-rune` and
`opencode-usage-review` with one Zig backend and two thin UIs.

```
Rune desktop (Psychoscript, JSDoc)  --Server.RpcAsync-->  server plugin (JS, JSDoc)
OpenCode TUI (TUI part, JSDoc)      --RPC-------------->    | spawns per request,
any terminal  ------------------------------------------>  orch-usage (Zig)  <- credentials on stdin
                                                            |-> provider quota APIs
                                                            |-> opencode.db (read-only)
                                                            '-> history.sqlite (own)
```

## Rules

- **All logic lives in Zig.** Provider checks, sampling, history, pricing,
  allowance math, usage review, and display formatting (`value_text`,
  `detail_text`). The JS parts only forward requests and draw what they get.
- **OpenCode owns logins.** The Zig binary never refreshes an OAuth token or
  writes a credential: refresh tokens rotate, so refreshing outside OpenCode
  could log the user out. The server plugin reads logins through OpenCode's
  integration API (which refreshes them) and passes them on stdin. The
  standalone CLI reads them read-only from `opencode.db`; an expired one is
  reported as an error row.
- **Stateless process.** No daemon. The server plugin runs the binary per
  request and on a sampling timer. The only state is `history.sqlite`.
- **JSON wire = `types.zig`.** `--json` prints `std.json.Stringify` of the
  types in `src/types.zig`, snake_case. JS consumers read those names.
- Zig code follows `zig/docs/allocation-rules.md` (capabilities at the
  boundary, one init/deinit, arenas per command) and must pass `zig fmt`,
  `zig build test`, and the repo's zlint (`zig/bin/zlint-orche -c zig/zlint.json`).
- **No email address is ever stored or printed.** Provider account names are the
  user's alias for the login (never an email, nor the `login` name some credentials
  carry), else none: `finishAccounts` then numbers them ("Login 2") and the unit
  label falls back to the key tail (`rows.shortTail`). `rows.aliasOf` rejects a
  label with an email anywhere in it (`me@example.com (Pro)`); `rows.percentRow`,
  `textRow` and `cloneRow` drop an account that holds one; `history.record`, `load`
  and `readingsFromSnapshot` never write or return one; `http.scrub` replaces any
  address in error text with `[email]`. Accounts may be compared by email in memory,
  never kept. Opening the history database runs `purgeStoredEmails`: it clears
  `readings.account` values and `provider_state.last_rows_json` caches that hold an
  email (cooldown, strikes and `last_ok_ms` stay), then `VACUUM`s and truncates the
  WAL (`secure_delete`), so the text leaves the file; it is idempotent and runs only
  when it finds something.
- Zig is 0.17.1 (std.Io era). Check APIs against
  `$(zig env | jq -r .lib_dir)/std`, not memory.

## CLI

| Command | Output |
|---|---|
| `orch-usage quota [--json] [--provider ID] [--record] [--credentials-stdin]` | `types.Snapshot` |
| `orch-usage allowance [--json] [--provider ID] [--days N] [--sync]` | `types.AllowanceReport` (reads stored samples; `--sync` updates incrementally first) |
| `orch-usage integrations [--json]` | `{"integration_ids":[...]}`: the OpenCode logins the providers use; the server plugin resolves only these |
| `orch-usage import-history [PATH]` | imports the PR #145 `allowance-history.jsonl`; an email account becomes "Account <n>" (n counts the provider's distinct addresses in file order, no hash of the address), and when a provider has several, each gets credential id `legacy-account-<n>` so the series stay apart; re-running adds nothing |
| `orch-usage review [report] [--day today\|yesterday\|YYYY-MM-DD \| --days N \| --week DAY] [--json] [--text] [--out FILE] [--no-save] [--no-quota] [--db PATH]` | Markdown report; `--json` is `review_types.ReviewReport`, `--text` a compact summary |
| `orch-usage review week` | `report --days 7` (the last seven days up to now) |
| `orch-usage review labels list \| set ID useful\|rework\|abandoned\|explore [--note T] [--task T] \| remove ID` | outcome labels |
| `orch-usage review done add TEXT... [--session ID] [--tag T] \| list [--days N]` | done items |
| `orch-usage review history list \| show KEY \| compare [CURRENT [PREVIOUS]]` | saved report snapshots |
| `orch-usage review doctor` | database health check |

`--credentials-stdin` reads `{"credentials":[Credential...]}`. `--record`
appends one `Reading` per percent row to the history database (equal to the
row's latest stored reading → skipped). Rows of a provider with `ok = false` are
recorded too (a multi-login provider fails when one login does, yet the other
logins' rows are good); `stale` rows are never recorded. A failure to record
(corrupt, locked or unwritable history) only warns on stderr: the snapshot is
still printed and the command exits 0, because the JS plugin treats any
non-zero exit as a failed run and drops stdout, which would lose quota rows
that were already fetched.

## Paths

- OpenCode database: `$XDG_DATA_HOME/opencode/opencode.db` (default `~/.local/share`).
- History: `$XDG_STATE_HOME/orch-usage/history.sqlite` (default `~/.local/state`).
  The tool creates the file with mode 0600 and a directory it has to create
  with 0700 (an existing directory is never changed; an existing database file
  and its `-wal`/`-shm` are tightened to 0600).
- Plan prices: embedded `src/data/plans.json`, overridable by
  `$XDG_CONFIG_HOME/orch-usage/plans.json`. Shape:
  `{"plans": {"<provider_id>": {"<plan>": USD}}, "providers": {"<provider_id>": USD}, "pools": {"<provider_id>[.<pool>]": USD},
  "credentials": {"<credential_id>": USD}}`; a credential price beats a pool price,
  which beats the price of the pool's plan (latest non-empty `Reading.plan`), which beats the provider default. Override entries replace embedded ones key by key.

## Usage review (`orch-usage review`)

Port of `opencode-usage-review` (TypeScript, same sections: quota, at a glance,
activity attribution, agent economics, exploration, rework hotspots, top
sessions, model mix, leaks, outcome labels, done, experiments, appendix).

- Reads `opencode.db` read-only (`opencode_review_db.zig`): sessions
  (`session_v2`), messages in the range, and tool calls from `session_part`
  rows (OpenCode 2) or from the assistant message's `content` array (older
  rows). Fork copies are skipped by `seq` against `fork_boundary`.
- List value = `pricing.apiCostUsd` (free models cost 0; unpriced steps are
  counted and excluded). Quota lines are the latest stored reading of each row
  from `history.sqlite` (`orch-usage quota --record`); no network.
- One model: `review_types.ReviewReport` is what the metrics code builds and what
  `--json` prints (snake_case; `*_text` fields are display-ready).
- State, in the TypeScript review's directory so existing files carry over:
  `$XDG_STATE_HOME/opencode-usage-review/{labels.json,done.json,history/,daily/,weekly/,latest.md,latest-week.md,logs/}`.
  `labels.json` and `done.json` keep the TypeScript format (camelCase,
  `version: 1`). New snapshots in `history/<key>.json` are
  `{"version":2,"key":...,"report":<ReviewReport>}`; version 1 snapshots written
  by the TypeScript review still list and compare (not `history show`).
- `--week DAY` is the ISO week (Monday to Sunday, local days, so a daylight-saving week is
  still seven calendar days) containing `DAY`, labelled `week YYYY-Www` like `date +%G-W%V`; a week
  that has not ended stops at now.
- `systemd/` has the daily timer and `daily-report.sh` (not installed by the build). It runs at
  00:10 for yesterday; when yesterday was a Sunday it also writes `weekly/<YYYY-Www>.md` with
  `--week <that Sunday>`, the full Monday-to-Sunday week the file name says.
- Quota lines name the login (`QuotaLine.account`: the account name, `Plus 2` when two logins share
  a name, `login 2` without one; never an id) when the provider has more than one login.
- **Only a missing state file is empty.** A `labels.json` or `done.json` that cannot be read, is not
  valid, or has another `version` is a problem, not "no labels": the writers (`labels set|remove`,
  `done add`) refuse with an error naming the file and leave it byte-for-byte unchanged; the readers
  (reports, `labels list`, `done list`) carry on without those items and show a note
  (`ReviewReport.notes`, drawn by the Markdown, `--text` and both UIs). Writers hold an exclusive
  `flock` on `<file>.lock` for their whole read-modify-write, so two processes never lose each
  other's update (the lock dies with the process; the empty `.lock` file stays).
- The "Weekly Go allowance is low" experiment looks at the `opencode-go` quota lines only.

## Providers (phase 1)

Only the providers in use: `openai` (ChatGPT plans, one row set per login),
`anthropic`, `google-agy` (Antigravity: `gemini` and `claude_gpt` pools),
`opencode-go`. Reference implementations: `opencode-plugins/opencode-quota/src/providers/*.ts`
and `src/lib/*.ts`.

### Polling limits: attempts, cooldown and last-good rows

The binary is stateless, but the server plugin samples every few minutes and
several processes (timer, manual refresh, CLI) may run at once, so polling is
limited by state in the history database: `provider_state(source_key,
retry_after_ms, strikes, last_ok_ms, last_rows_json, last_attempt_ms)`, one row
per fetch unit (`<provider_id>.<credential key | account key>`, never a secret;
`strikes` counts consecutive rate limits). Existing databases gain
`last_attempt_ms` in place (no data lost, `user_version` unchanged).

The rule: a provider is never asked more than once per its minimum spacing
(Claude 5 minutes per login, the others 1 minute), whatever happened to the
earlier request, and a 429 is always respected.

- **Claim before the request.** One `BEGIN IMMEDIATE` transaction reads every
  unit's state, decides and stores `last_attempt_ms = now` for the units that
  may be polled, then commits and closes. A second process runs its claim after
  the first committed and sees the attempt, so only one polls. The database is
  never open during a network request.
- **Spacing runs from the last attempt**, not the last success: a crash, 401,
  5xx, timeout or any other failure still counts. The last contact is the later of
  `last_attempt_ms` and `last_ok_ms` (a database from before attempts were
  stored only has the latter). A unit inside its spacing makes no request.
- A unit inside its spacing or cooldown shows its last good rows with
  `Row.stale = true` and `detail_text` recomputed as "resets in 3h 12m"
  (spacing, falling back to "cached 2m ago" when the row has no reset time) or
  "resets in 3h 12m · rate limited, retry in 8m" (cooldown, falling back to
  "cached 12m ago · rate limited, retry in 8m"), and its provider stays `ok = true`.
  With no cache, or one that does not parse, it is `ok = false`: "Claude checked
  2m ago, next check in 3m" (spacing), or "Claude is rate limiting quota checks,
  retry in 8m" (cooldown). After fixing a bad login a wait of up to the spacing
  is therefore normal (a failed attempt counts).
- A 429, or a 503 with `Retry-After`, sets `retry_after_ms`: the `Retry-After`
  delay (seconds or HTTP date, kept within 1 s..24 h; a date past year 9999 is
  ignored) or, without one, 5, 10, 20, 40 then 60 minutes for each consecutive
  rate limit. The wait is never shorter than the provider's spacing, so a short
  `Retry-After` cannot make Claude pollable inside 5 minutes. A 429 whose body
  is too large or cannot be decoded still counts: status and headers are kept.
- **Save merges.** After the requests, one transaction merges each answer with
  the row as it is then: rows and `last_ok_ms` only move forward; a success
  clears the cooldown only if no newer attempt was claimed since; a 429 is added
  on top of the current row (more strikes, the longer cooldown, rows kept). A
  slower, older request never erases a newer cooldown.
- **Clock moved backwards** (a stored time is later than now): the stored times
  move back together, so the waits left stay as long as they were. No free poll,
  and no lock-out until the old time comes round again; a cooldown is also cut to
  at most 24 h from now.
- `stale` rows are display-only: `--record` skips them, so a cached value never
  makes a fake flat interval in the history.
- **No state, no polling.** If the history path is unknown, or the database
  cannot be opened or written (locked, permissions, disk full), no provider is
  asked: each unit fails with "Claude not checked: history database unavailable
  (<reason>)". Nothing is moved or deleted for such errors.
- **Corrupt database.** A file SQLite positively reports as corrupt or not a
  database (`SQLITE_CORRUPT`, `SQLITE_NOTADB`) is moved aside, with its `-wal`
  and `-shm`, to `history.sqlite.corrupt-<ms>` (a name no earlier backup has;
  never deleted or overwritten), a warning goes to stderr and a fresh database
  is created. The polling memory is lost with it, so the next check is not
  spaced once.

## Server plugin (`plugin/`)

JS with `// @ts-check` + JSDoc, checked by `tsc --noEmit` (`allowJs`,
`checkJs`) against `@opencode/plugin` types. Registers RPC id
`orchengine.usage`:

- `snapshot` → last `Snapshot` (cached in memory), `refresh` → run `quota --record --json`.
- `allowance` → `allowance --json`.
- event `changed` → every new snapshot.
- `review` `{day?, days?}` → `review report --json --no-save` (`{report, error}`); the `/usage-review`
  slash command posts the Markdown report. The TUI "Usage review" dialog and the Rune Review tab draw
  its `*_text` fields; the labels flow of the old TypeScript TUI is not wired yet.

Every quota run the plugin makes passes `--record`, the `/quota` command included: a live
fetch moves the binary's minimum fetch spacing forward, so an unrecorded one would leave the
next timed sample stale (stale rows are never recorded) and lose the reading. A reading equal to
the row's latest stored one is skipped, so recording more often never adds duplicate points.

A timer (default 10 min, `ORCH_USAGE_INTERVAL_MS`) runs `refresh`; the binary
also enforces a per-provider minimum spacing (Anthropic 5 min, see above). `/quota` and `/allowance` slash
commands post the text output into the session (works in every client). The
TUI part is optional and only draws RPC results.

## Rune plugin (`rune/`)

Psychoscript CommonJS with JSDoc types (Rune's `plugins/tsconfig.json`
checks plain `.js`). Panel + composer pill + Allowance view, all from
`Server.RpcAsync("orchengine.usage", ...)` and `Server.OnEvent`. No process
spawning, no local computation beyond layout.

## Allowance model

A multiplier is plan dollars consumed per real-API dollar for one model in
one pool: 1% of a window costs `plan_usd_month × window_share / 100`, compared
with the message's API price. Intervals between two readings of the same row
are attributed when one model dominates the pool's messages in that interval.
The PR #145 TypeScript estimator (`feat/quota-allowance`,
`opencode-plugins/opencode-quota/src/core/allowance*.ts`) and its tests
(`scripts/test-allowance.mjs`) are the reference, with these fixes:

1. Free/Zen models (`provider = opencode`, `*-free`) never count toward a pool.
2. Messages are attributed to an account by `credential_id`; a row with a
   `credential_id` only sees that login's messages. Antigravity rows carry the
   account's `Credential.id` (`cli` for the CLI login), so several accounts are
   separate pools; with more than one, the transcripts (no login) cannot be tied to
   any and the pools say so ("could not be attributed", plus that the log names no
   login). The same note covers Claude Code logs with several Anthropic logins.
   One account keeps working as before: readings recorded without a key join it.
3. Consecutive readings with the same percent and reset epoch collapse to the
   earliest.
4. A pool with no explicit model-family routing uses the provider's whole
   message list.
5. One observation window per pool (shortest window with readings), so one
   burn is not counted once per window.
6. Calibration between windows only over spans where both were tracked.
7. A month is 52/12 weeks (monthly = weekly × 52/12): a weekly-only pool's nominal
   share is 12/52 of the plan month (daily and 5 h nest inside the week).
8. The joint fit gives models beyond its limit (12) one shared "other" column, so
   their burn is explained there and not charged to the fitted models.

### Incremental allowance store (`allowance_store.zig`)

`orch-usage allowance` does not re-scan `opencode.db` or the Claude Code / Antigravity JSONL logs
on every call. It keeps compact pre-aggregated state inside `history.sqlite` (same `user_version`,
upgraded in place with `CREATE TABLE IF NOT EXISTS`):

- `allowance_meta`: backfill flag, `last_sync_ms` watermark, and earliest log message timestamps
  (`claude_log_from_ms`, `agy_log_from_ms`) so covered `opencode.db` messages stay deduplicated.
- `allowance_intervals` + `allowance_interval_models`: closed burn intervals with per-model tallies
  and foreign-message counts, capped at the newest 500 intervals per series.
- `allowance_seen`: deduplicated messages from the last 48 hours for overlap dedupe, streamed
  token deltas, and tallying newly closed intervals across sync boundaries.
- `allowance_month_spend`: running local calendar month-to-date API list-price spend per canonical
  `(month, provider_id, pool, credential_id)` bucket (so total MTD sums every message once).

`quota --record` (and `allowance --sync`, or the first `allowance` run before backfill) advances
the store incrementally from `last_sync_ms - 10 min`, touching only recently modified log files
and newly completed DB rows. Default UIs and text output show the overall pool result, compact
per-model results, and month-to-date spend without observation/methodology text.
