import { describe, expect, test } from "bun:test";
import worker, { readReports } from "./worker.js";

const shaA = "a".repeat(40);
const shaB = "b".repeat(40);
const shaC = "c".repeat(40);

/** The parts of an R2 bucket binding the worker uses, over a list of objects. */
function bucket(objects, pageSize = 1000) {
  const sorted = [...objects].sort((a, b) => a.key.localeCompare(b.key));
  const find = (key) => sorted.find((item) => item.key === key);
  const etag = (item) => `"${item.key.length}"`;
  const stored = (item, withBody = true) => ({
    httpEtag: etag(item),
    size: item.size,
    ...(withBody ? { body: item.body ?? "" } : {}),
    writeHttpMetadata(headers) {
      headers.set("Content-Type", item.type ?? "text/html; charset=utf-8");
    },
  });
  return {
    async list({ prefix, cursor, limit }) {
      const matching = sorted.filter((item) => item.key.startsWith(prefix));
      const start = cursor ? Number(cursor) : 0;
      const size = Math.min(limit, pageSize);
      const end = start + size;
      return {
        objects: matching.slice(start, end).map(({ key, size: bytes, uploaded }) => ({ key, size: bytes, uploaded })),
        truncated: end < matching.length,
        cursor: end < matching.length ? String(end) : undefined,
      };
    },
    async get(key, options) {
      const item = find(key);
      if (!item) return null;
      const match = options?.onlyIf?.get?.("If-None-Match");
      return stored(item, match !== etag(item));
    },
    async head(key) {
      const item = find(key);
      return item ? stored(item) : null;
    },
  };
}

const objects = [
  { key: `dependencyReport/pr-7/${shaA}/report.html`, size: 2048, uploaded: "2026-12-20T10:00:00Z", body: "<html>a</html>" },
  { key: `dependencyReport/pr-7/${shaB}/report.html`, size: 4096, uploaded: "2026-12-21T10:00:00Z" },
  { key: `dependencyReport/pr-9/${shaC}/report.html`, size: 1024, uploaded: "2026-12-22T10:00:00Z" },
  // Not reports: other names, a short commit, and a key that only looks like one.
  { key: "dependencyReport/pr-7/notes.txt", size: 1, uploaded: "2026-12-22T11:00:00Z" },
  { key: "dependencyReport/pr-7/abc/report.html", size: 1, uploaded: "2026-12-22T11:00:00Z" },
  { key: `dependencyReport/pr-<b>8</b>/${shaA}/report.html`, size: 1, uploaded: "2026-12-22T11:00:00Z" },
  { key: "uiReport/1/index.html", size: 1, uploaded: "2026-12-22T11:00:00Z" },
  { key: "benchmarks/index.html", size: 9, uploaded: "2026-12-22T11:00:00Z", body: "<html>b</html>" },
  {
    key: "benchmarks/data/history.json",
    size: 2,
    uploaded: "2026-12-22T11:00:00Z",
    body: "[]",
    type: "application/json",
  },
  { key: "benchmarks/data/comparisons.json", size: 3, uploaded: "2026-12-22T11:00:00Z", body: "[1]", type: "application/json" },
  { key: "benchmarks/other.html", size: 1, uploaded: "2026-12-22T11:00:00Z" },
];

async function get(path, env = { REPORTS: bucket(objects) }, method = "GET", headers = {}) {
  const url = path.startsWith("https://") ? path : `https://reports.thalamihq.com${path}`;
  return worker.fetch(new Request(url, { method, headers }), env);
}

describe("report index", () => {
  test("lists pull requests, latest report first", async () => {
    const response = await get("/dependencyReport/");
    expect(response.status).toBe(200);
    expect(response.headers.get("Content-Security-Policy")).toContain("default-src 'none'");
    const html = await response.text();
    expect(html.indexOf('href="pr-9/"')).toBeGreaterThan(0);
    expect(html.indexOf('href="pr-9/"')).toBeLessThan(html.indexOf('href="pr-7/"'));
    expect(html).toContain("<td>2</td>");
    expect(html).not.toContain("<b>8</b>");
    expect(html).not.toContain("<script");
  });

  test("lists the commits of one pull request, newest first", async () => {
    const html = await (await get("/dependencyReport/pr-7/")).text();
    expect(html.indexOf(`${shaB}/report.html`)).toBeLessThan(html.indexOf(`${shaA}/report.html`));
    expect(html).toContain("<code>aaaaaaa</code>");
    expect(html).toContain("2026-12-20 10:00 UTC");
    expect(html).toContain("4 KiB");
    expect(html).not.toContain("notes.txt");
  });

  test("answers an unknown pull request with not found", async () => {
    expect((await get("/dependencyReport/pr-8/")).status).toBe(404);
  });

  test("adds the slash to a folder address", async () => {
    for (const [path, target] of [
      ["/dependencyReport", "/dependencyReport/"],
      ["/dependencyReport/pr-7", "/dependencyReport/pr-7/"],
    ]) {
      const response = await get(path);
      expect(response.status).toBe(301);
      expect(response.headers.get("Location")).toBe(`https://reports.thalamihq.com${target}`);
    }
  });

  test("serves a report from the bucket as it is", async () => {
    const response = await get(`/dependencyReport/pr-7/${shaA}/report.html`);
    expect(response.status).toBe(200);
    expect(response.headers.get("Content-Type")).toBe("text/html; charset=utf-8");
    expect(response.headers.get("Cache-Control")).toBe("private, no-cache");
    expect(response.headers.get("X-Content-Type-Options")).toBe("nosniff");
    expect(await response.text()).toBe("<html>a</html>");
    const head = await get(`/dependencyReport/pr-7/${shaA}/report.html`, undefined, "HEAD");
    expect(head.status).toBe(200);
    expect(head.headers.get("Content-Length")).toBe("2048");
    expect(await head.text()).toBe("");
    const etag = response.headers.get("ETag");
    const again = await get(`/dependencyReport/pr-7/${shaA}/report.html`, undefined, "GET", { "If-None-Match": etag });
    expect(again.status).toBe(304);
    expect(await again.text()).toBe("");
    expect((await get("/dependencyReport/pr-7/missing.html")).status).toBe(404);
  });

  test("answers nothing on another host or outside the report folder", async () => {
    for (const url of [
      `https://report-index.example.workers.dev/dependencyReport/pr-7/${shaA}/report.html`,
      "https://report-index.example.workers.dev/dependencyReport/",
      "https://reports.thalamihq.com/uiReport/1/index.html",
    ]) {
      expect((await get(url)).status).toBe(404);
    }
  });

  test("lists one pull request even when the whole bucket is larger than a listing reads", async () => {
    const many = Array.from({ length: 25 }, (_, i) => ({
      key: `dependencyReport/pr-${i + 100}/${shaA}/report.html`,
      size: 1,
      uploaded: "2026-12-22T10:00:00Z",
    }));
    const env = { REPORTS: bucket([...many, ...objects], 1) };
    const html = await (await get("/dependencyReport/pr-7/", env)).text();
    expect(html).toContain(`${shaA}/report.html`);
    expect(html).toContain(`${shaB}/report.html`);
    expect(html).not.toContain("Only the first part");
  });

  test("serves the benchmark dashboard for its own address and each day", async () => {
    for (const path of ["/benchmarks/", "/benchmarks/2026-12-22", "/benchmarks/2026-12-22/", "/benchmarks/days/2026-12-22"]) {
      const response = await get(path);
      expect(response.status).toBe(200);
      expect(response.headers.get("Content-Security-Policy")).toContain("connect-src 'self'");
      expect(await response.text()).toBe("<html>b</html>");
    }
    const history = await get("/benchmarks/data/history.json");
    expect(history.headers.get("Content-Type")).toBe("application/json");
    expect(await history.text()).toBe("[]");
    expect(await (await get("/benchmarks/data/comparisons.json")).text()).toBe("[1]");
    const bare = await get("/benchmarks");
    expect(bare.status).toBe(301);
    expect(bare.headers.get("Location")).toBe("https://reports.thalamihq.com/benchmarks/");
  });

  test("answers nothing else under the benchmark dashboard", async () => {
    for (const path of ["/benchmarks/other.html", "/benchmarks/2026-12-2", "/benchmarks/data/", "/benchmarks/index.html"]) {
      expect((await get(path)).status).toBe(404);
    }
    expect((await get("https://report-index.example.workers.dev/benchmarks/")).status).toBe(404);
  });

  test("refuses other methods", async () => {
    expect((await get("/dependencyReport/", undefined, "POST")).status).toBe(405);
  });

  test("reads every page of the bucket, and says when it stopped early", async () => {
    const many = Array.from({ length: 25 }, (_, i) => ({
      key: `dependencyReport/pr-${i + 1}/${shaA}/report.html`,
      size: 1,
      uploaded: "2026-12-22T10:00:00Z",
    }));
    const all = await readReports(bucket(many, 3));
    expect(all.reports.length).toBe(25);
    expect(all.partial).toBe(false);
    const cut = await readReports(bucket([...many, ...many.map((o) => ({ ...o, key: o.key.replace("report", "x") }))], 1));
    expect(cut.partial).toBe(true);
    const html = await (await get("/dependencyReport/", { REPORTS: bucket(many, 1) })).text();
    expect(html).toContain("Only the first part of the bucket was read");
  });
});
