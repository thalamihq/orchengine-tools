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

## Path options

`forbid-casts` and `no-test-arena` take `allow_paths`, and `assert-density`
baseline entries take a `file`. All three are repo-relative paths matched on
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
