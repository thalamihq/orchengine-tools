# report-index

Cloudflare Worker in front of the CI report bucket. The bucket has no folder
listings, so the Worker makes two pages from its contents:

- `https://reports.thalamihq.com/dependencyReport/`: every pull request that has
  a dependency report, latest first.
- `https://reports.thalamihq.com/dependencyReport/pr-<number>/`: the reports of one
  pull request, one per commit, newest first.

Any other address under `/dependencyReport/` is served from the bucket.

It also serves the benchmark dashboard that `benchmark-worker` uploads:
`/benchmarks/` and `/benchmarks/<YYYY-MM-DD>` show `benchmarks/index.html`, and
`/benchmarks/data/history.json` and `/benchmarks/data/comparisons.json` are the data it reads. Nothing else under
`/benchmarks/` is served. The Worker
holds no key: it reads the bucket through a binding, which could also write, but
the code only reads. Cloudflare Access asks for the GitHub login on
`reports.thalamihq.com` before a request reaches the Worker. Access covers no other
address, so the Worker answers 404 on any other host, such as its `workers.dev`
address. The pages show only what the bucket
holds: pull request numbers, commits, dates and sizes. They load no script.

`report-worker` (`zig/src/report_worker.zig`) writes the reports.

## Test

```bash
bun test cloudflare/report-index
```

## Deploy

In the Cloudflare dashboard, under **Workers & Pages**:

1. Create the Worker `report-index` from the **Hello World** template, or open it.
2. **Settings > Domains & Routes**: turn off the `workers.dev` address and preview
   URLs, before the Worker can read the bucket.
3. **Edit code**: replace the code with `worker.js`, then **Deploy**.
4. **Settings > Bindings**: an R2 bucket binding named `REPORTS` for the bucket
   `ci-reports`.
5. **Settings > Domains & Routes**: the routes
   `reports.thalamihq.com/dependencyReport*` and `reports.thalamihq.com/benchmarks*`
   in the zone `thalamihq.com`, each failing closed.
6. Check without a login: `https://reports.thalamihq.com/dependencyReport/`,
   `https://reports.thalamihq.com/benchmarks/` and a report address must redirect
   to the Access login, and the bucket's **Public Development URL** must be
   disabled.

Deploy from `main`.
