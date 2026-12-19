# Zig tooling

Static analysis for Zig projects, built for `~/Projects/orchengine-zig`. Like
the Go tools, nothing here is imported by the analyzed project.

## Allocation rules

The Zig code here follows the same allocation, ownership, and capability
contract as the engine: [allocation-rules.md](docs/allocation-rules.md).

## orche

`orche` is the tooling runner. It operates on a target checkout and keeps all
tool implementation out of the analyzed repository.

```bash
cd ~/Projects/orchengine-tools/zig
zig build -Doptimize=ReleaseSafe

# local source build of zlint + full gate
./zig-out/bin/orche verify ~/Projects/orchengine-zig

# CI: use the pinned prebuilt zlint
./zig-out/bin/orche verify --release ~/Projects/orchengine-zig
```

Commands:

- `lint` — build/select zlint, run it, and `zig fmt --check`
- `check` — merge zlint findings with zdepends project findings; artifacts stay in a unique `.tmp/check-*` directory on failure
- `verify` — check, build, test, TSan, generation check, workflow e2e
- `e2e`, `generation-check`
- `coverage`, `coverage-view`, `test-audit`
- `typecheck-js`, `test-js`, `build-ui`, `test-ui`, `test-ui-update`, `watch-ui`

`orche` is Linux-only for now. The multiplatform follow-up is
[#26](https://github.com/OrchEngine/orchengine-tools/issues/26). The zlint
tooling is not: `zlint-rules-build`, `zlint-rules-test`, `zlint-rules-golden`,
and `zlint-release` all run on macOS (aarch64 and x86_64) as well as Linux.

## ci-run

`ci-run vm` runs the CI checks for one `orchengine` commit in a throwaway
QEMU/KVM virtual machine with no network device, and reports how long each
check took. Linux only; needs `qemu-system-x86_64` with KVM, `git`, `mke2fs`
(e2fsprogs), `nice`, `taskset`, `choom`, `setpriv`, and a filesystem with
reflinks (btrfs, xfs) for the state directory.

```bash
cd ~/Projects/orchengine-tools/zig
zig build -Doptimize=ReleaseSafe
./zig-out/bin/ci-run vm --repo ~/Projects/orchengine --commit "$(git -C ~/Projects/orchengine rev-parse HEAD)" \
  --tier push --cpu-set 12-15
```

Options: `--tier push|premerge`, `--image DIR` (default `<state>/image`),
`--state DIR` (default `~/.cache/orchengine-ci`), `--cache NAME`, `--cold`,
`--cpus 4`, `--cpu-set LIST`, `--memory 6144` (MiB), `--keep-going`,
`--only a,b`, `--keep-results 200`, `--min-free-gib 20`,
`--min-spare-memory-mib 3072`. The commit must
contain the Zig system-test harness (the `system_tests` build step) and the Bun
frontend (`frontend/bun.lock`); rebase an older branch first.

Exit status: 0 all checks passed, 1 a check failed, 2 usage, 75 infrastructure
failure. 75 covers a crash, a hang, an interrupt (`SIGINT`, `SIGTERM`,
`SIGHUP`), a bad image, a protocol violation, a busy cache lane, low disk space,
and two refusals that happen before any VM starts: a commit whose tree is not
acceptable (`refused commit`) and a commit and image that pin different tools
(`tools ref mismatch`). Those two still exit 75, but the JSON report names them
in `infrastructure_failure`, so a scheduler can tell that retrying the same
commit and image will be refused again.

- **Image.** Build it with [`ci-image/build`](ci-image/README.md). The image
  directory holds `vmlinuz`, `initrd.img`, `root.ext4` and
  `manifest.json`: `{"version": 1, "digest": "sha256:...", "tools_ref":
  "<40-hex commit>"}`. `digest` is what the guest reports in `ready`;
  `tools_ref` is the orchengine-tools commit the image's `orche` was built
  from. A run is refused when `tools_ref` is not exactly the
  `ORCHENGINE_TOOLS_REF` in the commit's `.github/workflows/ci.yml`, or when
  either is missing; the message names both values. The root image has to carry
  what the checks run: `bash` (the checks run through `bash -c`), `git`, the Zig
  version the commit pins, Bun or Node with npm, `orche` and the `ORCHENGINE_TOOLS`
  directory for `orche check --release`. The image's staleness check also
  covers `frontend/package.json`, next to the lockfile.
  `ORCHENGINE_TOOLS_REF` counts only when the file has it exactly once, as a
  plain key directly under the top-level `env:` with a matching pair of quotes
  or none. Any second spelling (a job or step `env:`, a block scalar, a flow
  mapping, a quoted key) makes the ref unknowable, because CI could use another
  one, and the commit is refused as a `tools ref mismatch`. This check is for an
  image that is out of date. It is no defence against a hostile commit, which can
  hide the name behind a YAML escape or have its workflow use other tools; the VM
  runs the image's own tools either way. A `ci.yml` over 1 MiB or unreadable is
  refused as a `refused commit`.
- **Source.** The commit is untrusted input. Its whole tree is validated before
  anything is written: no path component git treats as `.git` (any case, and the
  HFS and NTFS spellings), no duplicate path, no entry that is also the parent of
  another, no symlink target over 4096 bytes, no mode but 100644, 100755, 120000
  and 160000, at most 100000 files and 1 GiB of content. The limits are checked
  on the file list, which git stops writing once it passes a size cap, before
  any blob is read: a small commit can name one subtree many times. A refused
  commit is named by path and reason. Files are the commit's blobs read raw with
  `git cat-file`, one at a time from a scratch file, written through directory
  descriptors that never follow a symlink, with symlinks created last, so neither
  `.gitattributes` nor local git filters can change what is staged and nothing
  can land outside the stage. Scratch files live next to the stage, not in it:
  the job disk holds `job.json` and `src` and nothing else. Each file's
  modification time is derived from its blob id, so a file that is the same in
  two commits keeps its time, and Zig's cache (which keys a file on path, size,
  inode and time) keeps its entry. Equal times do not prove equal bytes: only 28
  bits of the id become seconds, so two different files share a time with a
  probability near 2^-28, and a stale hit would also need the same path, size and
  inode. The inode follows the order in which `mke2fs -d` adds files, so it
  changes when files are added or removed before it. When a selected check reads
  git state (`generation-check`, `system-tests`, `ui`), `.git` holds a one-commit
  repository with no history of the real one. It is built with plumbing only
  (`hash-object --no-filters`, `update-index --index-info`, `write-tree`,
  `commit-tree`), never `git add`, so no configuration or attribute from the
  commit is interpreted on the host.
- **Host helpers.** `git` and `mke2fs` run under `setpriv --pdeathsig SIGKILL`,
  so they die with `ci-run`; each has a deadline, its output is capped while it
  runs, and the interrupt ends it. Their standard error can contain names from
  the commit, so it is sanitized line by line before it is shown.
- **Disks.** The guest sees virtio disks with serials `root` and `job`
  (read-only) and `cache` (read-write). `job` is built with `mke2fs -d` and
  holds `/job.json` and `/src`. The two virtio-serial ports are
  `org.orchengine.log` (raw output) and `org.orchengine.result` (JSON lines).
- **Cache lane.** `<state>/lanes/<name>/cache.ext4` is a sparse ext4 image of
  48 GiB apparent size under an exclusive lock. A job writes a reflink clone, and
  the clone replaces the lane only when the guest sent `done`, QEMU exited 0 and
  the clone's ext4 superblock says it was cleanly unmounted (correct magic, no
  journal recovery pending, no recorded errors, state valid). QEMU can exit 0
  after a guest panic or reset, so the exit status alone is not enough. After a
  failed check the lane is still replaced; after a crash, hang, interrupt,
  protocol violation or unclean image the clone is discarded. `--cold` boots from
  an empty cache and still replaces the lane on a clean run. A lane is never
  deleted automatically. When one fills up (a build then fails with no space) or
  has gone bad, delete `<state>/lanes/<name>/` while no run uses it; the next run
  of that lane formats a new one. `<state>/jobs/<lane>` holds the job in
  progress and is removed when it ends.
- **Memory.** A run refuses to start (exit 75) unless the machine has the
  guest's `--memory` plus `--min-spare-memory-mib` (default 3072) available; 0
  turns the check off. It looks once, before the VM starts. QEMU also runs with
  an OOM score adjustment of 500, so the kernel ends the guest before ordinary
  programs. systemd-oomd picks whole units and ignores that score: run `ci-run`
  in a unit of its own, not in the terminal's or the desktop session's.
- **State directory.** A run refuses to start when less than `--min-free-gib`
  (default 20) GiB are free where the state lives, and says how much is free.
  `<state>/results` keeps the newest `--keep-results` (default 200) pairs of
  `.json` and `.log` and removes older ones before a run starts; a run still in
  progress (no `.json` yet, process alive) is never removed, and does not count.
  The cache disk is 48 GiB and the guest may write all of it, so the free space
  is also watched while the guest runs: about once a second the run is killed
  when less than half of `--min-free-gib` is free, reported as an infrastructure
  failure `low disk space` (exit 75), and its cache is not kept. Anything else
  filling that filesystem triggers it too. A floor of a few GiB is too low: a
  guest can write that much between two looks. `--min-free-gib 0` turns both
  checks off. Lane names may not end in `.lock`, which is the name of a
  lane's lock file.
- **Trust.** A cache lane is writable by whatever code ran in it: a build
  script, a test or a dependency from one run can leave files that the next run
  of the same lane uses, and the guest's `ci` user cannot tell them from honest
  cache entries. Never share a lane between code of different trust. Use one
  `--cache` name for pull request code (for example `pr`) and another for
  pre-merge and trusted runs (for example `trusted`). Cache hits are only as
  trustworthy as the least trusted code that ever used the lane.
- **Containment.** QEMU runs with `-nodefaults -nic none -monitor none`, a
  seccomp `-sandbox`, `-cpu host,vmx=off,svm=off` (no nested virtualization),
  `nice 10`, pinned with `taskset`, first in line for the OOM killer through
  `choom`, and under `setpriv --pdeathsig SIGKILL`, so
  it dies if `ci-run` is killed. The host ends it with `SIGKILL`, not `SIGTERM`,
  on a timeout, `SIGINT`, `SIGTERM`, `SIGHUP` or a protocol violation: a guest
  or a stand-in that ignores `SIGTERM` cannot hold the host. The job directory
  under `<state>/jobs/<lane>` is removed on exit, an interrupt during
  preparation included; one left by a killed `ci-run` is removed when the same
  lane next starts. A guest whose `ready` event names a different image than
  `manifest.json` is stopped at once, reported as an infrastructure failure, and
  its cache is discarded.
- **Untrusted guest.** Result lines are parsed strictly: known fields only,
  requested checks only, in order, in legal sequences. A result line over 4 KiB
  is a protocol violation and ends the run; a log line over 8 KiB is replaced by
  a notice; the log is capped at 64 MiB. Terminal escape sequences, C1 controls
  and invalid UTF-8 are removed before output is printed or stored.
- **Output.** A table of check, result, time and peak memory, then host phases
  (prepare, boot, checks, shutdown, total). The same data, plus the log and, for
  an infrastructure failure, QEMU's standard error and the console tail, is
  written to `<state>/results/<id>-<sha>-<tier>.{json,log}`. The terminal is
  never waited for: if it stops accepting output, output is dropped, counted and
  announced, and the log file keeps everything. The flags of the shell's own
  standard output are never changed: ci-run writes through a private
  non-blocking reopening of it, so killing ci-run cannot leave a terminal
  non-blocking. A regular file (`> log`) is written through the descriptor
  itself, so `> log 2>&1` keeps both streams in order. A failed write to the log
  file is counted, warned about on the terminal and recorded as
  `log_write_errors` in the JSON report. File names with a control character
  (any byte below 0x20, or 0x7f) are refused like any other bad path.

The check sets are data in `src/ci_checks.zig`, derived from orchengine's
`.github/workflows/ci.yml` and folded into one session. Two differences from
`ci.yml` are deliberate. There is no release build: release builds run nightly
and before a release, not on every merge. And there is no dependency preview
(`zigdepends-preview`), which gates nothing. A green `ci-run` is therefore not
a green `ci.yml`.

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
- `assert_density.zig`, `no_test_arena.zig`, `prefer_unmanaged.zig`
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
`.github/workflows/zlint-release.yml` currently publishes only the
`linux-x86_64` tarball on a `zlint-v*` tag; it runs the golden test and prints
the checksum for the consumer pin. macOS consumers build the same commit with
`zlint-release` or `zlint-rules-build`.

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

All of them are implemented except `architecture`, which is schema-ready for
its rule ticket: config accepts it, but it produces no findings.
`project_rules` sets each rule's severity (`error`, `warning`, `note`). Unknown
IDs are rejected.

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
- `test-only-import` — `<file>:<alias>`, or `<file>:<raw>` for a direct import.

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
