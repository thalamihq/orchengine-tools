# Zig tooling

Static analysis for Zig projects, built for `~/Projects/orchengine-zig`. Like
the Go tools, nothing here is imported by the analyzed project.

## Allocation rules

The Zig code here follows the same allocation, ownership, and capability
contract as the engine: [allocation-rules.md](docs/allocation-rules.md).

## Checking against orchengine

orchengine lints itself with `zig build lint`, which runs the prebuilt zlint
and `zigdepends` pinned in its `lint/build.zig.zon`. `-Dzlint=<path>` and
`-Dzigdepends=<path>` run other builds of them, such as the ones built here:

```bash
cd ~/Projects/orchengine
zig build lint -Dzlint=$HOME/Projects/orchengine-tools/zig/bin/zlint-orche \
    -Dzigdepends=$HOME/Projects/orchengine-tools/zig/zig-out/bin/zigdepends
```

`orchengine-check` does that on a fresh clone of `orchengine` `main`, with
zlint built with the rules of this checkout and `zigdepends` built from it. It
checks the checkout it is in, so run it from the root of your branch's
worktree:

```bash
zig/orchengine-check
```

It exits non-zero when there is an error, and removes the clone either way.
`orchengine` is private, so this needs access to it and is not part of this
repository's CI. `ORCHENGINE_REPO` overrides the URL or path it clones.

It does not notice:

- a renamed or removed rule option, because zlint ignores options it does not
  know;
- a problem in a published release. After publishing one and pointing
  orchengine's `lint/build.zig.zon` at it, run `zig build lint` there.

The zlint tooling, `zlint-rules-build`, `zlint-rules-test`, `zlint-rules-golden`
and `zlint-release`, runs on macOS (aarch64 and x86_64) as well as Linux.

## github-wire

`github-wire` extracts the selected GitHub issue/pull-request schemas from a
locally downloaded `github/rest-api-description` document and emits the
private wire types consumed by `orchengine`'s SDK parity tests. It never
touches the network, never writes partial output, and refuses malformed
commit pins.

```bash
cd ~/Projects/orchengine-tools/zig
zig build
commit=$(git ls-remote https://github.com/github/rest-api-description refs/heads/main | cut -f1)
curl -fsSL -o /tmp/api.github.com.json \
  "https://raw.githubusercontent.com/github/rest-api-description/$commit/descriptions/api.github.com/api.github.com.json"
./zig-out/bin/github-wire --commit "$commit" /tmp/api.github.com.json \
  ../orchengine/src/sdks/github/wire_gen.zig
./zig-out/bin/github-wire --check --commit "$commit" /tmp/api.github.com.json \
  ../orchengine/src/sdks/github/wire_gen.zig
```

The selection manifest and mapping rules live in `src/github_wire_extract.zig`
and `src/github_wire_gen.zig`. The full upstream description is never vendored;
the generated header records the upstream repository, path, commit, and
description SHA-256. A refresh resolves the current upstream commit,
regenerates into a temp file, and opens a PR only when the generated types
change; review that PR as the record of upstream contract drift. The normal
`orchengine` build stays offline and runs only the parity tests against the
committed `wire_gen.zig`.

## zlint rules

OrchEngine's per-file zlint rules live in `zlint_rules/` and are compiled into
a zlint binary at build time. The zlint fork is cloned into `zlint/`
(gitignored) by `zlint-src` and pinned by `zlint.lock`; it only carries Zig
0.17.1 compatibility.

Rules:

- `max_function_lines.zig`, `max_complexity.zig`, `max_params.zig`,
  `max_nesting.zig`
- `production_file_size.zig`, `max_file_imports.zig`
- `forbid_casts.zig`, `mutual_type_cycles.zig`,
  `uncalled_private_function.zig`, `deinit_returns_void.zig`
- `assert_density.zig`, `no_test_arena.zig`, `no_real_clock_in_tests.zig`,
  `prefer_unmanaged.zig`
- `std_aliases.zig`, `prefer_std_alias.zig`, `test_only_scope.zig`,
  `test_file_naming.zig`, `no_deprecated.zig` (detection-only; no autofix)

Build:

```bash
# default zlint checkout
~/Projects/orchengine-tools/zig/zlint-rules-build

# custom zlint checkout
ZLINT_DIR=/path/to/zlint ~/Projects/orchengine-tools/zig/zlint-rules-build
```

The binary is written to `zig/bin/zlint-orche`. zlint compiles custom rules as
static inputs; pass one `-Dcustom_rules=<path>` flag per rule. Comma-separated
paths do not work.

Custom rule tests:

```bash
# uses the pinned zlint checkout
~/Projects/orchengine-tools/zig/zlint-rules-test

# custom zlint checkout
ZLINT_DIR=/path/to/zlint ~/Projects/orchengine-tools/zig/zlint-rules-test
```

Linting this repository:

```bash
./zlint-rules-build
./bin/zlint-orche -q -c zlint.json src zlint_rules
```

`zlint.json` enables `std-aliases` and `no-deprecated` for the tooling source.
The rule tests and their fixtures under `zlint_rules/tests/` and
`zlint_rules/testdata/` are intentionally excluded because they contain
violating examples. `prefer-std-alias` is intentionally not enabled here: the
tooling's own test blocks still spell out `std.testing`, and the rule is meant
to gate the projects it lints.

### Deprecation table

`zlint_rules/no_deprecated.zig` carries the curated list of Zig 0.17.1 std
deprecations. `tasks/deprecations-check.ts` re-reads the deprecation comments
in the installed Zig's `lib/std` and fails on any declaration the table does
not cover (or names that are no longer deprecated). `zlint-rules-test` runs it
when `bun` works, and the release workflow always does, so a Zig bump surfaces
the gap:

```bash
cd zig
./tasks/deprecations-check.ts            # uses the `zig` on PATH
./tasks/deprecations-check.ts --std-dir /path/to/lib/zig/std
```

Golden test:

```bash
./zlint-rules-build
./zlint-rules-golden
```

It compares the findings and exit status for the fixture project under
`zlint_rules/testdata/golden/` with the committed expectations. See
[`zlint_rules/README.md`](zlint_rules/README.md#golden-test) for how to update
them.

Rule thresholds, severities, and allowlists are project configuration and stay
in the analyzed repository, not here.

### Prebuilt release

CI consumes a pinned prebuilt binary instead of building zlint on every run.

```bash
# build the host artifact, run the golden test, write out/release/
~/Projects/orchengine-tools/zig/zlint-release
```

`zig/zlint.lock` pins the zlint commit. `zlint-release` builds and smoke-tests
the artifact for the host — `zlint-linux-x86_64`, `zlint-macos-aarch64`, or
`zlint-macos-x86_64` — and writes it to `out/release/`. The release workflow at
`.github/workflows/zlint-release.yml` publishes only `linux-x86_64` tarballs on a
`zlint-v*` tag: zlint, after the golden test, and `zigdepends` from the same
commit. orchengine pins both in its `lint/build.zig.zon` for `zig build lint`,
the only pin of a release. macOS consumers build the same commit with
`zlint-release` or `zlint-rules-build`. A local `zlint-release` takes its version
from the newest `zlint-v*` tag it sees, or `ZLINT_VERSION`.

The binary contains the rule set from this repository at that commit. Changing
a rule requires a new release; use the source build during rule development.

## zigdepends

A small NDepend-style report: hierarchical dependency graphs, call graph, call
stacks, recursion and import cycles, allocator/Io capability requirements, field
read/write ownership signals, and a heuristic technical-debt score. It writes a
single `report.html` (with Graphviz SVG embedded) plus the `.dot` / `.svg`
sources next to it, then opens the HTML in the default browser. Generated files
are detected by their standard header and excluded from metrics while remaining
visible as import boundaries.

### Build

```bash
~/Projects/orchengine-tools/zig/zigdepends-build
# builds only zigdepends and installs zig/bin/zigdepends
```

`zigdepends` is also a wrapper that builds on first use and rebuilds when
`src/`, `build.zig`, or `build.zig.zon` is newer than the binary. Both scripts
use `$TOOLS_BIN` instead of `zig/bin` when it is set:

```bash
~/Projects/orchengine-tools/zig/zigdepends ~/Projects/orchengine-zig
```

Requires Zig 0.17.1 and Graphviz `dot`. Analysis itself has no dependencies
beyond the Zig standard library.

### Usage

```bash
# report in zig/out/<project>/ and open it
zigdepends ~/Projects/orchengine-zig

# explicit output directory and title
zigdepends -o /tmp/report --title "OrchEngine Zig" ~/Projects/orchengine-zig

# only show functions with at least 30 debt minutes; skip graphs; no browser
zigdepends --min-debt 30 --no-graph --no-open .
```

Flags:

- `-o, --out <dir>` — output directory; default
  `~/Projects/orchengine-tools/zig/out/<project>`.
- `--title <text>` — report title; default is the project directory name.
- `--min-debt <n>` — hide functions below `n` debt minutes.
- `--max-call-nodes <n>` — cap the call graph at `n` functions (default 80).
- `--no-graph` — skip Graphviz; the HTML report is still written.
- `--no-open` — do not open the report in a browser (default opens it).
- `--config <file>` — read a `zigdepends.json`; default is
  `<analyzed-path>/zigdepends.json` when present.
- `--exclude <glob>` — fully exclude a file or directory (repeatable).
- `--graph-exclude <glob>` — hide matching files from the dependency graph only
  (repeatable).
- `--include-generated` — analyze generated bodies instead of boundary mode.
- `--list-files` — print source / generated / excluded classification.
- `--no-capabilities` — skip allocator/Io capability analysis.
- `--no-fields` — skip field read/write and ownership analysis.
- `--debug-io` — count `std.debug.print`, `std.debug.info`, and `std.log` as Io requirements
  (off by default).
- `--check` — print findings and exit nonzero on errors; no report or browser.
- `--format text|json` — check output format (default: text).
- `--zlint-report <file>` — read zlint `--format json` JSONL findings.
- `--diff <ref|dir>` — compare call stacks, call edges, capabilities, struct
  contracts, and imports against a git ref or directory. Renders a focused
  review report: call-stack trees with one-hop caller/callee context,
  capability changes (`alloc`/`io`) for functions whose requirements changed,
  struct contract changes (added/removed/retyped fields, changed defaults, and
  method signature changes), module-grouped import changes with per-edge
  counts, and a dependency graph pruned to the changed files and their forward
  imports.
- `--diff-depth <n>` — import-graph focus depth for `--diff` (default 2).
- `--diff-full` — include all general report sections and graphs in `--diff`
  mode.

### Configuration

```json
{
  "version": 1,
  "exclude": ["vendor/**"],
  "graph": {
    "exclude": ["src/unit_tests.zig", "src/integration_tests.zig"]
  },
  "test_roots": ["src/unit_tests.zig", "src/integration_tests.zig"],
  "generated": {
    "markers": ["@generated"],
    "paths": ["src/proto_gen/**", "customworkflows/**/*_gen.zig"],
    "include_in_metrics": false
  },
  "capabilities": {
    "debug_io": false,
    "track": true
  },
  "fields": {
    "track": true
  },
  "findings": {
    "error": 10,
    "warning": 1,
    "note": 0
  },
  "weights": {
    "max-file-imports": 5,
    "module-cycle": 10
  },
  "project_rules": {
    "import-cycle": "warning",
    "module-cycle": "warning",
    "call-cycle": "warning",
    "uncalled-private-function": "warning",
    "architecture": "note",
    "test-only-import": "warning"
  },
  "suppressions": [
    {
      "rule": "import-cycle",
      "key": "src/a.zig,src/b.zig",
      "reason": "legacy cycle, scheduled for removal"
    }
  ]
}
```

Findings are weighted by rule ID when `weights` has an entry, otherwise by
severity defaults. Project configuration supplies OrchEngine-specific weights,
severities, and suppressions.

### Project rules and suppressions

Stable project rule IDs:

- `import-cycle`
- `module-cycle`
- `call-cycle`
- `uncalled-private-function`
- `architecture`
- `test-only-import`

`project_rules` sets each rule's severity (`error`, `warning`, `note`), or
switches it `off` so it reports nothing. A rule that is not listed is a
`warning`, except `architecture`, which is off. A new rule must also default to
off in `Model.projectSeverity`, because `orchengine` cannot list it before its
CI has the new version. Unknown IDs are rejected.

`architecture` checks layer import rules from the `architecture` section. It is
off by default. When its severity is `error`, a missing section is reported, so
misspelling the section's key cannot disable it.

```json
"architecture": {
  "include": ["src"],
  "exclude": ["src/vendored"],
  "layers": [
    {
      "name": "core",
      "paths": ["src/core.zig", "src/core"],
      "imports": ["core"],
      "modules": { "allow": ["clock"] }
    },
    {
      "name": "plugins",
      "paths": ["src/plugins"],
      "imports": ["plugins", { "layer": "core", "only": ["src/core/http.zig"] }],
      "modules": { "allow": ["api", "client_*"] }
    },
    {
      "name": "app",
      "paths": ["src/app"],
      "imports": ["core", "plugins", "app"],
      "modules": { "deny": ["assets"] }
    },
    { "name": "ui", "paths": ["src/ui"], "imports": "*", "modules": "*" }
  ],
  "groups": [
    {
      "name": "pure-plugins",
      "files": ["src/plugins/pure"],
      "deny_modules": ["client_*"],
      "deny_paths": ["src/plugins/remote"]
    }
  ]
}
```

- `include` and `exclude` choose the files the rule checks; without `include`
  it checks every analysed file. Paths use the same patterns as `exclude`: a
  plain path matches that file or everything below that directory, and `*`
  is a glob that also crosses directories. They are relative to the analysed
  path, so run zigdepends on the project root.
- `layers` are matched in order, and a file belongs to the first layer whose
  `paths` match it, so list a narrower layer before a wider one. A checked file
  in no layer is reported.
- `imports` lists the layers a layer may import by path. Relative imports
  resolve against the importing file; the target's layer must be listed, and a
  target in no layer is rejected. `{"layer": "...", "only": [...]}` allows only
  some files of that layer. `"*"` allows every path, in a layer or not.
- `modules` limits named imports (`@import("name")`) with an `allow` or a
  `deny` list of names or globs such as `client_*`; `"*"` allows every module.
  `std` and `builtin` are always allowed.
- `groups` add limits for the files matching `files`, whatever their layer
  allows: `deny_modules` and `deny_paths` reject a named import or a resolved
  path. A pattern that matches no file is not reported.
- An import is a path when it ends in `.zig` or `.zon` or has a `/`, and a
  module otherwise. An import written with string escapes is rejected.
- `name`, `paths`, `imports`, and `modules` are required on every layer, an
  unknown layer name or key is rejected, and a group needs a deny list, so a
  mistake there fails config loading. When `include` and `exclude` leave no
  analysed file to check, or a checked file does not parse, that is reported.

Each forbidden import is reported once per file, at its first line, with the
layer and the rule it breaks, for example
`src/core/events.zig:3: error [architecture] layer 'core' may not import
"../app/storage.zig": src/app/storage.zig is in layer 'app', which layer 'core'
may not import`. An allowed exception for one file and one
import is a suppression with the key `<file>:<import>`.

`module-cycle` aggregates resolved imports between top-level facades/modules and
reports SCC cycles such as `editor, workflowlower`. It is advisory by default:
use `"warning"` plus a weight to add debt without failing `--check`. Root files,
generated files, test-only imports, and files hidden by `graph.exclude` do not
participate. The suppression key is the sorted module list, for example
`editor,workflowlower`.

`test-only-import` rejects test-only dependency edges. An `@import` declared
inside a named `test` block is always reported, including direct
`_ = @import("...")` forms and imports in test roots: move the test to the
module that already owns the dependency, or to an integration test. Unnamed
`test { ... }` registration blocks are exempt, so test roots can keep importing
test files there. A file-scope aliased import is reported when every alias
reference is inside a `test` declaration, except in `test_roots`. Public
`pub const` re-exports are facade API and stay exempt. `test_roots` adds
project-specific test roots to the built-in `src/unit_tests.zig` and
`src/integration_tests.zig` defaults; entries accept glob patterns. Generated
files are skipped. The finding key is `<file>:<alias>`, or `<file>:<raw>` for a
direct import. Test-only imports do not contribute to `module-cycle` edges.

Test-only types are excluded from the structural report. A non-`pub` type
referenced only inside `test` declarations (or declared inside one) is test
scaffolding — capture/fake transports, case tables — so the Types table,
ownership cards/signals, field graph, and `--diff` struct changes skip it.
Public types are API and always shown.

`suppressions` entries require `rule`, `key`, and `reason`. The key is the
stable identity of the finding, with parts of a cycle key joined by `,`:

- `import-cycle` — the sorted file paths;
- `module-cycle` — the sorted module list;
- `call-cycle` — the members as `<file>:<name>` (`<file>:<Type>.<name>` for
  methods), sorted by file and then name;
- `uncalled-private-function` — `<file>:<name>`;
- `test-only-import` — `<file>:<alias>`, or `<file>:<raw>` for a direct import;
- `architecture` — `<file>:<import>` as written, `<file>` for a file in no
  layer, `<file>:<parse>` for a file that does not parse, or `zigdepends.json`
  when there is nothing to check.

Unknown rules, missing keys, and missing reasons fail config loading before
analysis.
Suppressed findings stay visible in the report with their reason and do not
affect `--check` or debt.

Precedence: defaults < `zigdepends.json` < CLI flags. Generated detection is
header-first (`Code generated ... DO NOT EDIT`, `@generated`) and does not
hardcode project paths; add unusual generators to `generated.paths` or
`generated.markers`. `exclude` removes files entirely, while `generated` keeps
them as import-boundary nodes. `graph.exclude` only hides matching files from
the dependency graph; analysis, findings, and debt still include them. The
`--graph-exclude <glob>` flag adds entries for one run.

Output:

- `report.html` — self-contained summary, findings, tables, cycles, call stacks,
  and an interactive dependency graph.
- `imports.dot` / `imports.svg` — the dependency graph source and a static
  fallback SVG. The report embeds one interactive graph instead of separate
  facade and file graphs.
- `calls.dot` / `calls.svg` — call graph of top-debt functions, recursion
  groups, and call-stack nodes.
- `fields.dot` / `fields.svg` — function → type field read/write graph.
- Generated files are excluded from function, debt, capability, and
  field-access metrics while remaining import boundary nodes.

The dependency hierarchy follows the repository convention: `src/<module>.zig`
is a facade, `src/<module>/` contains its internals, and a directory such as
`src/editor/graph/` becomes a submodule inside `editor` when `graph.zig` exists.
Facades and submodules are collapsible containers. Auto layout ranks
dependencies left to right; cycle-closing edges remain visible as feedback.
Dragging a file node moves only that file; dragging a container header moves the
whole subtree. Edges are redrawn while dragging and aggregated when a container
is collapsed. Use the wheel to zoom, the controls to fit/reset/collapse/expand,
and `graph.exclude` to keep noisy files such as test roots out of the dependency
view without removing them from analysis. `--no-graph` still writes every
`.dot` file.

### What it extracts

- Files, functions, parameters, `pub` status, doc comments.
- Relative `@import("...")` edges. `std`, `builtin`, and `root` are external;
  module names from `build.zig` are listed as unresolved boundaries.
- Direct calls, with heuristic resolution:
  - unqualified call → unique function in the same file, then globally unique;
  - `self.foo()` → method named `foo` on the caller's enclosing container;
  - `Type.foo()` → method on that container in the same file;
  - `alias.foo()` → function/method in the file imported as `alias`;
  - `x.foo()` where `x` is a variable → unresolved. Type inference is out of
    scope for this version.
- Function LOC, cyclomatic proxy, control-flow nesting, and parameter counts as
  display-only metrics. They do not create rules or debt.
- Capability requirements:
  - direct: `std.mem.Allocator`, `std.Io`/`Io.Writer`/`Io.Reader`/`Io.Dir`/
    `Io.File` parameters, `std.process.Init`, allocator/Io API calls, and
    `self.allocator` / `self.io` field access;
  - inherited: requirements propagated from callees to callers through the
    resolved call graph;
  - unattributed: inherited requirements with no visible parameter, field, or local
    source.
- Generated files: standard generated headers are detected in the first lines;
  their imports are kept for the dependency graph, but their functions are not
  analyzed unless `--include-generated` is passed.
- Field accesses: `self.field`, typed parameters/locals, nested fields, and
  static `Type.field`; assignments and compound assignments count as writes.
- Ownership signals: allocator/Io fields, pointer/slice fields, and
  `init`/`create`/`deinit`/`destroy`/`free` candidates per type.

Vendored/generated directories (`zig-cache`, `zig-out`, `zig-pkg`, `.tmp`,
`node_modules`, `.git`) are skipped by default. `std.debug.print` and
`std.log` are tracked as debug/logging, not as Io, unless `--debug-io` is set.

### Findings and debt

`--zlint-report` ingests zlint's `--format json` output. Debt is the sum of
non-suppressed finding weights. Defaults are 10 minutes per error, 1 per
warning, and 0 per note; `weights` overrides individual rule IDs.

Function LOC, cyclomatic proxy, nesting, and parameter counts remain visible as
display-only metrics. They do not create findings or debt.

Import cycles are emitted as `import-cycle` project findings. Module cycles are
emitted as `module-cycle` project findings; they are advisory by default and add
the configured weight to debt. Test-only imports are emitted as
`test-only-import` project findings. Call cycles are emitted as `call-cycle`
findings and support the same severities, weights, and suppressions.

The total is converted to hours and dev-days at 6 productive hours per day.
These are configurable estimates, not measurements.

### Limits

- Call resolution is syntactic and name-based; comptime dispatch, generics,
  function pointers, and variables with method calls remain unresolved. The
  report shows how many calls were resolved, unresolved, and external.
- `build.zig` is not interpreted; module imports are reported as unresolved
  boundaries instead of guessed.
- The facade hierarchy is path-based. A module is `src/<name>.zig` plus
  `src/<name>/`; nested submodules require a matching `<dir>/<name>.zig` facade
  file. Directories without that facade are rolled up into their parent module,
  so generated paths do not create artificial singleton submodules.
- Auto layout breaks import cycles, ranks the remaining graph, and orders nodes
  within each rank to reduce crossings. That is best-effort: crossings remain
  possible, and feedback edges are kept visible. `Reset` restores the original
  Graphviz positions.
- `module-cycle` aggregates to top-level modules only. Nested submodule cycles
  are visible in the graph but are not reported as separate findings.
- Import cycles are legal in Zig (`@import` is lazy); the report highlights
  them as architectural coupling, not as compiler errors.
- Capability detection is heuristic: allocator/Io stored in a struct field is
  recognized when its field type contains `Allocator`/`Io`, but aliases,
  comptime polymorphism, and unresolved calls can hide requirements. The
  “unattributed requirements” list is intentionally conservative.
- Field access is intraprocedural and type-name based; imported types, return
  values, slices of structs, function-pointer dispatch, and mutations through
  method calls remain unresolved. Struct-literal initializers are not counted
  as field writes. Ownership markers are signals, not proofs.
- `std.debug.info` is not part of Zig 0.17's stdlib; it is matched textually so
  a user-defined helper with that name still triggers the debug-output rule.
  `std.debug.print` and `std.log.debug/info` are the real stdlib patterns.
- `@ptrCast`/`catch unreachable` counts are textual and include comments/tests.

## report-worker

Makes the dependency report of every open `thalamihq/orchengine` pull request,
on creation and on each push. It uploads the report to
`https://reports.thalamihq.com/dependencyReport/pr-<number>/<commit>/report.html`
and links it from the `Dependency report` commit status, which `pr-worker` shows
on its cards. `src/report_worker.zig` describes the rules.

It never builds or runs anything from a pull request. `zigdepends` reads the
files in a sandbox without network, secrets, or access to the rest of the
machine.

It needs `git`, `curl` 8.3 or newer, `prlimit`, and `bwrap`. Build it and `zigdepends` from
`main`:

```bash
cd ~/Projects/orchengine-tools/zig
zig build -Doptimize=safe
install -m 755 zig-out/bin/report-worker zig-out/bin/zigdepends ~/.local/bin/
```

`~/.config/report-worker/env`, readable only by its user (`chmod 600`):

```sh
# Fine-grained token for thalamihq/orchengine only: Contents and Pull requests
# read, Commit statuses read and write.
GITHUB_TOKEN=
# S3 endpoint and bucket.
REPORT_STORE_URL=https://ACCOUNT_ID.r2.cloudflarestorage.com/ci-reports
# Key that can read and write objects in this bucket only.
REPORT_STORE_KEY_ID=
REPORT_STORE_KEY_SECRET=
```

`~/.config/systemd/user/report-worker.service`:

```ini
[Unit]
Description=OrchEngine dependency report worker
After=network-online.target

[Service]
EnvironmentFile=%h/.config/report-worker/env
ExecStart=%h/.local/bin/report-worker --zigdepends %h/.local/bin/zigdepends --work-dir %h/.local/state/report-worker
Restart=on-failure
RestartSec=60
Nice=10
MemoryMax=4G
OOMPolicy=continue

[Install]
WantedBy=default.target
```

Try it on one pull request without uploading anything or setting a status:

```bash
GITHUB_TOKEN=$(gh auth token) ~/.local/bin/report-worker --dry-run --pr 1234 \
  --zigdepends ~/.local/bin/zigdepends --work-dir /tmp/report-worker
```

A commit that has the status is never tried again, also when its report was
refused. A failed download or upload is retried after 5 minutes; `zigdepends`
failing 3 times in a row on a commit refuses it. The bucket
deletes old reports by its own lifecycle rule; the status keeps its link.

## health-worker

Posts the health of the other workers to the `Pulse` topic of the
`infra-updates` Zulip stream, and reports PR worker crashes, changes of
`orchengine`'s `main` that Buildkite did not make, and whether the CI image
build passes with the newest `orchengine-tools` (topic `CI image`).
`src/health_worker.zig` describes the rules.

With a CI bot in its settings, the last two go to the `ci` stream instead, along
with new tickets for slow tests (topic `Slow tests`) and merge builds that failed
(topic `Failed merges`). The bot must be subscribed to `ci`.

Build it from `main`:

```bash
cd ~/Projects/orchengine-tools/zig
zig build -Doptimize=safe
install -m 755 zig-out/bin/health-worker ~/.local/bin/
```

`~/.config/health-worker/env`, readable only by its user (`chmod 600`):

```sh
# Fine-grained token for thalamihq/orchengine: Contents read and Issues read.
GITHUB_TOKEN=
ZULIP_SERVER=
ZULIP_EMAIL=
ZULIP_API_KEY=
# Optional: the bot that posts to `ci`, on the same server. Set both or neither:
# with only one, the worker does not start.
CI_ZULIP_EMAIL=
CI_ZULIP_API_KEY=
# Optional: Buildkite API token with only read_builds, for `Failed merges`.
BUILDKITE_TOKEN=
```

A systemd user timer runs it every 5 minutes. The state is in
`~/.local/state/health-worker/state.json` (`--state FILE` moves it).
`--check-only` prints the health report and posts nothing.

## benchmark-worker

Records the nightly benchmark runs of `thalamihq/orchengine`, publishes the
dashboard, and posts summaries to the `#benchmarks` Zulip stream. It holds the
keys that write the history and the dashboard, so CI does not.
`src/benchmark_worker.zig` describes the rules.

The `benchmark.yml` workflow hands its results over in the log of its
`Hand over the benchmark results` job, as one line
`benchmark-results-base64: <base64>`. For each new completed scheduled or
manual run on `main`, the worker reads that line, checks the results strictly
(the dashboard renders them as HTML), and commits them to
`data/history.json` of `thalamihq/orchengine-benchmarks`. Results it refuses, and
logs that are gone, are not tried again until the run is re-run. When the history
or `index.html` there changed and every history entry passes the same injection
rules, it uploads both to the report store, where
`https://reports.thalamihq.com/benchmarks/` serves them behind Cloudflare
Access.

With `BUILDKITE_TOKEN` it also reads the daily comparison of `main` with a fixed
reference commit from the Buildkite pipeline `orchengine-benchmark`. It records
each new result in `data/comparisons.json`, uploads that file for the dashboard
and posts one message to the `Benchmark comparison` topic of `#benchmarks`: the
benchmarks that are worse than their limit, or that there are none. A failed
build is posted too. The first run with the token, or without a state file,
posts the last 20 builds. `data/comparisons.json` must exist before that.
[Daily benchmark comparison](https://github.com/thalamihq/orchengine/blob/main/docs/daily-comparison.md)
explains the numbers.

It needs `curl` 8.3 or newer. Build it from `main`:

```bash
cd ~/Projects/orchengine-tools/zig
zig build -Doptimize=safe
install -m 755 zig-out/bin/benchmark-worker ~/.local/bin/
```

`~/.config/benchmark-worker/env`, readable only by its user (`chmod 600`):

```sh
# Fine-grained token: thalamihq/orchengine Actions read, and
# thalamihq/orchengine-benchmarks Contents read and write.
GITHUB_TOKEN=
ZULIP_SERVER=
ZULIP_EMAIL=
ZULIP_API_KEY=
# S3 endpoint and bucket.
REPORT_STORE_URL=https://ACCOUNT_ID.r2.cloudflarestorage.com/ci-reports
# Key that can read and write objects in this bucket only.
REPORT_STORE_KEY_ID=
REPORT_STORE_KEY_SECRET=
# Optional: Buildkite API token with only read_builds, for the daily comparison.
BUILDKITE_TOKEN=
```

`~/.config/systemd/user/benchmark-worker.service`:

```ini
[Unit]
Description=OrchEngine benchmark worker
After=network-online.target

[Service]
Type=oneshot
TimeoutStartSec=10min
EnvironmentFile=%h/.config/benchmark-worker/env
ExecStart=%h/.local/bin/benchmark-worker
```

`~/.config/systemd/user/benchmark-worker.timer`:

```ini
[Unit]
Description=Run the OrchEngine benchmark worker every 15 minutes

[Timer]
OnCalendar=*:0/15
Persistent=true

[Install]
WantedBy=timers.target
```

The state is in `~/.local/state/benchmark-worker/state.json` (`--state FILE`
moves it). See what a tick would do without committing, uploading, posting or
writing state:

```bash
set -a; . ~/.config/benchmark-worker/env; set +a
~/.local/bin/benchmark-worker --check-only
```

Besides the summaries, it posts to the `Benchmark publishing` topic of
`#benchmarks`: one message when it refuses a run attempt (the run link and the
reason, nothing from the results), and one when publishing starts failing, not
again until a tick publishes without failing. A publish failure never stops the
summaries: an error on one run leaves the next runs and the dashboard going, a
conflicting or failed commit skips the rest of publishing, and either way the
unit exits non-zero and the next tick retries.
