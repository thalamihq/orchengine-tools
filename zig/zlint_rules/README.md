# zlint custom rules

OrchEngine-specific per-file zlint rules. These are compiled into a zlint
binary with `-Dcustom_rules`; they do not live in the zlint fork.

The zlint fork at `orchengine-zig/tools/zlint` is only the Zig 0.17.1
compatibility fork. Custom rules and project policy live here.

## Rules

- `max_function_lines.zig`
- `max_complexity.zig`
- `max_params.zig`
- `max_nesting.zig`
- `production_file_size.zig`
- `max_file_imports.zig`
- `deinit_returns_void.zig`
- `assert_density.zig` — assertion density and zero-assert functions, with a
  token-hash baseline
- `forbid_casts.zig`
- `mutual_type_cycles.zig`
- `no_test_arena.zig`
- `no_real_clock_in_tests.zig` — real clock reads and sleeps in `test` blocks,
  in `*_test.zig` files, and in any call that uses `std.testing.io`. The rule recognises fake clocks by `fake`, `mock`,
  or `stub` in names and types, and treats `std.Io.failing` as a no-op.
  It cannot infer the implementation of an arbitrary `std.Io`.
  See [Clock helpers](#clock-helpers) for functions that wrap the clock.
- `uncalled_private_function.zig`
- `prefer_unmanaged.zig`
- `prefer_std_alias.zig` — canonical aliases for `std.testing`, `std.log`, and
  `std.debug.assert`
- `test_alias_placement.zig` — `const testing = std.testing;` sits in the test
  section, not in the file header
- `test_only_scope.zig` — private file-scope helpers used by one test belong
  inside that test; public API and shared helpers are excluded
- `test_file_naming.zig` — checks four file roles: `<subject>_test.zig` holds
  tests and has no public declarations; `<subject>_fixtures_test.zig` exposes
  shared public helpers and holds no tests; `<subject>_test_root.zig` only
  registers tests through imports; `<subject>_test_steps.zig` exposes a public
  build API without test declarations. Ordinary source files can contain
  inline tests. Legacy test-like names (`*_tests.zig`, `tests.zig`, and
  `*_test_support`/`*_test_fixtures`/`*_test_fixture` variants) are errors,
  with no allowlist.
- `no_deprecated.zig` — deprecated Zig 0.17.1 std APIs, with replacements
- `comment_history.zig` — ticket and PR references, review finding IDs, and
  change-history phrases in `//`, `///`, and `//!` comments
- `module_doc_length.zig` — caps the leading `//!` module doc at `max_lines`
  non-blank lines

## Comment rules

Both rules are off by default and enabled from `zlint.json`. They keep comments
describing the code as it is; git and the ticket hold history.

### `comment-history`

```json
"comment-history": ["error", {
  "issue_references": true,
  "finding_ids": true,
  "phrases": ["split out of", "moved from"]
}]
```

- `issue_references` (default `true`): `#<n>` with 2 to 5 digits as a standalone
  token, `owner/repo#<n>`, `repo-name#<n>`, and `github.com` URLs ending in
  `/issues/<n>` or `/pull/<n>`, and commit URLs on any host (`/commit/` and 7
  to 40 hex digits). Hex colors (`#0f0f0f`, `#abc123`, `#123456`),
  `&#123;`, and `#1` to `#9` are not matched; an all-digit three- or four-digit
  color such as `#000` is indistinguishable from a ticket number and is.
- `finding_ids` (default `true`): `R<n>` or `F<n>` (1 to 3 digits) in review
  form only: `(R7)` or `(F3, F4)`, after the word `review` or `finding`
  (`review R7`, `finding F3`), or at the start of the comment as `R7:` / `F3:`.
  A bare `R2` is never matched.
- `phrases`: case-insensitive, word-boundary phrases. The option **replaces** the
  default list; `[]` turns phrase checking off. The default list is "split out
  of", "split from", "moved from", "moved here", "renamed from", "previously",
  "the fix", "callers are unchanged", "pre-existing", and "used to" after a
  pronoun ("it", "this", "that", "which", "they"). A hyphen after a phrase
  continues the word, so "the fix-up" is not matched. A phrase is matched within
  one comment line, so a phrase wrapped across lines is missed. A bare "used to"
  is not listed: "a store used to check an owner" is far more common than the
  habitual sense. "no longer" and "moved to" are not listed either; on a real
  codebase they mostly describe present state or data movement. Add them to
  `phrases` to flag them.

Only comment text is scanned; string, character, and multiline-string
literals are skipped. One diagnostic is reported per comment line, at the
earliest match.

### `module-doc-length`

```json
"module-doc-length": ["error", { "max_lines": 10 }]
```

`max_lines` (default `10`) is the most non-blank lines the leading `//!` module
doc may have. Bare `//!` separator lines and plain `//` header comments do not
count. The diagnostic points at the first line over the limit.

## Clock helpers

`no-real-clock-in-tests` knows the clock calls of `std`. Name the functions of
your project that wrap them in `clock_helpers`:

```json
"no-real-clock-in-tests": ["error", { "clock_helpers": ["nowMs", "clock.awakeNs"] }]
```

An entry is a function name, optionally with its owners: `nowMs` matches
`history.nowMs`, and `clock.awakeNs` matches `runtime.clock.awakeNs` but not
`recorder.awakeNs`. Local `const` aliases are followed. A call is reported when
it is given an `io` and nothing in it looks like a fake, so
`awakeNs(io, null)` is reported and `awakeNs(io, .{ .clock = &fake })` is not.
Helpers that take no `io` argument are never reported.

## Path options

`forbid-casts`, `no-test-arena`, and `no-real-clock-in-tests` take
`allow_paths`, and `assert-density` baseline entries take a `file`.
These repo-relative paths are matched on
whole path components against the path zlint was given, after dropping a
leading `./`. `src/ok.zig` matches `src/ok.zig`, `./src/ok.zig` and
`/abs/repo/src/ok.zig`. When the given path does not match, the rule also
tries the file's real path (resolved from the working directory), so results
do not depend on where zlint runs. It
does not match `src/notok.zig`; `ok.zig` matches `src/ok.zig` but not
`src/notok.zig`.

## Build

Builds on macOS (aarch64 and x86_64) and Linux.

```bash
# default zlint checkout
ZLINT_DIR=~/Projects/orchengine-zig/tools/zlint \
  ~/Projects/orchengine-tools/zig/zlint-rules-build

# custom checkout
ZLINT_DIR=/path/to/zlint ~/Projects/orchengine-tools/zig/zlint-rules-build
```

The binary is written to `zig/bin/zlint-orche`.

## Golden test

`testdata/golden/` is a small project that trips a set of the rules.
`expected.json` holds its sorted JSON findings and `expected.status` the zlint
exit status. `zlint-rules-golden` fails when a built binary reports anything
else. It runs in CI and before a release.

```bash
cd ~/Projects/orchengine-tools/zig
./zlint-rules-build
./zlint-rules-golden           # checks bin/zlint-orche
./zlint-rules-golden --update  # after an intended behaviour change
```

Review the `expected.json` diff and commit it with the rule change. Pass a
path to check a different binary.

## Ownership

- Per-file zlint rules: this directory.
- Cross-file project rules: `zig/zdepends`.
- zlint compatibility: `thalamihq/zlint` fork.
- OrchEngine thresholds/allowlists: `orchengine-zig` configuration.
