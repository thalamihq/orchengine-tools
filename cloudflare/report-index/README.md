# report-index

Cloudflare Worker in front of the CI report bucket. The bucket has no folder
listings, so the Worker makes two pages from its contents:

- `https://reports.thalamihq.com/dependencyReport/`: every pull request that has
  a dependency report, latest first.
- `https://reports.thalamihq.com/dependencyReport/pr-<number>/`: the reports of one
  pull request, one per commit, newest first.

Any other address under the route is served from the bucket unchanged. The Worker
holds no key: it reads the bucket through a binding. Cloudflare Access asks for
the GitHub login before a request reaches it. The pages show only what the bucket
holds: pull request numbers, commits, dates and sizes. They load no script.

`report-worker` (`zig/src/report_worker.zig`) writes the reports.

## Test

```bash
bun test cloudflare/report-index
```

## Deploy

In the Cloudflare dashboard, under **Workers & Pages**:

1. Open the Worker `report-index`, or create it from the **Hello World** template
   with that name.
2. **Edit code**: replace the code with `worker.js`, then **Deploy**.
3. **Settings > Bindings**: an R2 bucket binding named `REPORTS` for the bucket
   `ci-reports`, read only.
4. **Settings > Domains & Routes**: the route
   `reports.thalamihq.com/dependencyReport*` in the zone `thalamihq.com`. Turn the
   `workers.dev` address and preview URLs off, because Access does not cover them.

Deploy from `main`.
