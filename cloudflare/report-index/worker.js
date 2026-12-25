// Cloudflare Worker in front of the CI report bucket at reports.thalamihq.com.
//
// The bucket has no folder listings, so this answers the two folder addresses
// with a page made from the bucket's contents:
//   /dependencyReport/          every pull request that has a dependency report
//   /dependencyReport/pr-<n>/   the reports of one pull request, one per commit
// Every other address under `/dependencyReport/` is served from the bucket.
//
// It also serves the benchmark dashboard, which `benchmark-worker` uploads:
//   /benchmarks/ and /benchmarks/<YYYY-MM-DD>   the page `benchmarks/index.html`
//   /benchmarks/data/history.json                the history it reads
//   /benchmarks/data/comparisons.json            the comparisons it reads
//
// It reads the bucket through the `REPORTS` binding and holds no key. The binding
// could write too; this code only reads. Cloudflare Access asks for the login on
// `host` before a request reaches the Worker, and on no other address, so the
// Worker answers nothing anywhere else, such as on its workers.dev address.

const host = "reports.thalamihq.com";
const prefix = "dependencyReport/";
const repo = "https://github.com/thalamihq/orchengine";
const reportKey = /^dependencyReport\/pr-([1-9][0-9]{0,9})\/([0-9a-f]{40})\/report\.html$/;
/** 1000 objects a page; more than 14 days of reports. */
const maxPages = 20;
/**
 * The dashboard's inline script may fetch only from this origin and load nothing
 * else, which limits what a bad `index.html` could do.
 */
const dashboardPolicy =
  "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; " +
  "img-src 'self' data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'";
const benchmarkDay = /^\/benchmarks\/(?:days\/)?[0-9]{4}-[0-9]{2}-[0-9]{2}\/?$/;

export default {
  async fetch(request, env) {
    if (request.method !== "GET" && request.method !== "HEAD") {
      return new Response("Method not allowed\n", { status: 405, headers: { Allow: "GET, HEAD" } });
    }
    const url = new URL(request.url);
    if (url.hostname !== host) return notFound();
    const path = url.pathname;
    if (path === "/benchmarks") return Response.redirect(`${url.origin}/benchmarks/`, 301);
    if (path === "/benchmarks/" || benchmarkDay.test(path)) {
      return object(env.REPORTS, "benchmarks/index.html", request, dashboardPolicy);
    }
    if (path === "/benchmarks/data/history.json" || path === "/benchmarks/data/comparisons.json") {
      return object(env.REPORTS, path.slice(1), request);
    }
    if (path === "/dependencyReport" || /^\/dependencyReport\/pr-[0-9]+$/.test(path)) {
      return Response.redirect(`${url.origin}${path}/`, 301);
    }
    if (path === "/dependencyReport/") return listing(await pullRequests(env.REPORTS));
    const pull = /^\/dependencyReport\/pr-([1-9][0-9]{0,9})\/$/.exec(path);
    if (pull) return listing(await commits(env.REPORTS, Number(pull[1])));
    if (!path.startsWith(`/${prefix}`)) return notFound();
    return object(env.REPORTS, path.slice(1), request);
  },
};

/** Reports under `within`, and whether there were more than it read. */
export async function readReports(bucket, within = prefix) {
  const reports = [];
  let cursor;
  for (let page = 0; page < maxPages; page++) {
    const result = await bucket.list({ prefix: within, cursor, limit: 1000 });
    for (const item of result.objects) {
      const match = reportKey.exec(item.key);
      if (!match) continue;
      reports.push({ number: Number(match[1]), sha: match[2], uploaded: new Date(item.uploaded), size: item.size });
    }
    if (!result.truncated) return { reports, partial: false };
    cursor = result.cursor;
  }
  return { reports, partial: true };
}

async function pullRequests(bucket) {
  const { reports, partial } = await readReports(bucket);
  const byNumber = new Map();
  for (const report of reports) {
    const pull = byNumber.get(report.number) ?? { number: report.number, latest: report.uploaded, count: 0 };
    pull.count += 1;
    if (report.uploaded > pull.latest) pull.latest = report.uploaded;
    byNumber.set(report.number, pull);
  }
  const pulls = [...byNumber.values()].sort((a, b) => b.latest - a.latest);
  const rows = pulls.map(
    (pull) =>
      `<tr><td><a href="pr-${pull.number}/">#${pull.number}</a></td><td>${time(pull.latest)}</td>` +
      `<td>${pull.count}</td><td><a href="${repo}/pull/${pull.number}">GitHub</a></td></tr>`,
  );
  return {
    title: "Dependency reports",
    intro: "Pull requests of thalamihq/orchengine with a dependency report. Reports are deleted after 14 days.",
    head: "<th>Pull request</th><th>Latest report</th><th>Reports</th><th></th>",
    rows,
    partial,
    empty: "No dependency reports yet.",
  };
}

async function commits(bucket, number) {
  const { reports, partial } = await readReports(bucket, `${prefix}pr-${number}/`);
  const mine = reports.sort((a, b) => b.uploaded - a.uploaded);
  if (mine.length === 0) return null;
  const rows = mine.map(
    (report) =>
      `<tr><td><a href="${report.sha}/report.html"><code>${report.sha.slice(0, 7)}</code></a></td>` +
      `<td>${time(report.uploaded)}</td><td>${kib(report.size)}</td>` +
      `<td><a href="${repo}/commit/${report.sha}">GitHub</a></td></tr>`,
  );
  return {
    title: `Dependency reports of #${number}`,
    intro: `One report per commit that was the head of <a href="${repo}/pull/${number}">#${number}</a>, newest first. <a href="../">All pull requests</a>`,
    head: "<th>Commit</th><th>Made</th><th>Size</th><th></th>",
    rows,
    partial,
    empty: "",
  };
}

async function object(bucket, key, request, policy) {
  const found =
    request.method === "HEAD" ? await bucket.head(key) : await bucket.get(key, { onlyIf: request.headers });
  if (!found) return notFound();
  const headers = new Headers();
  found.writeHttpMetadata(headers);
  headers.set("ETag", found.httpEtag);
  headers.set("Cache-Control", "private, no-cache");
  headers.set("X-Content-Type-Options", "nosniff");
  if (policy) headers.set("Content-Security-Policy", policy);
  if (request.method === "HEAD") {
    headers.set("Content-Length", String(found.size));
    return new Response(null, { headers });
  }
  // A failed condition leaves no body: the copy the browser has is current.
  if (!("body" in found)) return new Response(null, { status: 304, headers });
  return new Response(found.body, { headers });
}

function listing(page) {
  if (!page) return notFound();
  const table = page.rows.length
    ? `<table><thead><tr>${page.head}</tr></thead><tbody>${page.rows.join("")}</tbody></table>`
    : `<p>${page.empty}</p>`;
  const partial = page.partial ? "<p><strong>Only the first part of the bucket was read; some reports are missing.</strong></p>" : "";
  const html = `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>${page.title}</title><style>
body{font:15px system-ui,sans-serif;margin:2rem auto;max-width:56rem;padding:0 1rem;color:#1f2328}
table{border-collapse:collapse;width:100%}th,td{text-align:left;padding:.4rem .6rem;border-bottom:1px solid #d8dee4}
th{color:#6a737d;font-weight:600}a{color:#0969da}
</style></head><body><h1>${page.title}</h1><p>${page.intro}</p>${partial}${table}</body></html>`;
  return new Response(html, {
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'",
      "Cache-Control": "private, no-store",
      "X-Content-Type-Options": "nosniff",
    },
  });
}

function notFound() {
  return new Response("Not found\n", {
    status: 404,
    headers: { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "private, no-store" },
  });
}

function time(date) {
  return `${date.toISOString().slice(0, 16).replace("T", " ")} UTC`;
}

function kib(bytes) {
  return `${Math.max(1, Math.round(bytes / 1024))} KiB`;
}
