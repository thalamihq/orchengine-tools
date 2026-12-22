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
