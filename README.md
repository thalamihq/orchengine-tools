# orchengine-tools

Tooling for Zig repositories and OpenCode, originally built for
`~/Projects/OrchEngine`. Nothing here is imported by the OrchEngine module.

- [`zig/`](zig/README.md) — `zigdepends`: an interactive hierarchical
  facade/import graph, call graphs, call stacks, cycles, generated-code
  filtering, allocator/Io capability tags, field read/write ownership signals,
  and a technical-debt HTML report for Zig code.
- [`opencode-plugins/`](opencode-plugins/README.md) — OpenCode plugins and CLIs.
- [`cloudflare/report-index/`](cloudflare/report-index/README.md) — the
  Cloudflare Worker that lists the CI reports at `reports.thalamihq.com`.
- [`mcp/`](mcp/README.md) — MCP servers, including `acp-mcp-bridge` for
  delegating between OpenCode and Antigravity over ACP.

## Layout

- `zig/bin/` — built Zig binaries (git-ignored).
- `zig/out/` — generated Zig reports and graphs (git-ignored).

## Quick start

```bash
cd /path/to/repo

# Zig dependency/call/debt report, written to zig/out/<repo>/report.html and opened
~/Projects/orchengine-tools/zig/zigdepends ~/Projects/orchengine-zig
```

The Zig entry point is the repo-local `zig/zigdepends` wrapper.

## Contributing

Every version of these tools must work with the `orchengine` on `main`, because
its CI picks up new versions on its own.

- A new or stricter check starts switched off. Turn it on from `zlint.json` or
  `zigdepends.json` in `orchengine` once its code passes.
- A config or command change first accepts both the old and the new form. Drop
  the old form after `orchengine` has moved to the new one.

Before merging a change to the Zig tools, run
[`zig/orchengine-check`](zig/README.md#checking-against-orchengine). It checks
your branch against the current `orchengine` `main`.
