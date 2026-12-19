# CI guest image

The guest half of the throwaway CI virtual machine: a root filesystem, a kernel
and an initrd, plus `ci-guest`, the agent that runs a job's checks and reports
over virtio-serial. The agent is `zig/src/ci_guest.zig`.

## Build

```bash
cd zig
nice -n 10 ci-image/build ~/.cache/orchengine-ci/image ~/Projects/orchengine
```

That is where `ci-run vm` looks by default; see [ci-run](../README.md#ci-run).
The image is built from the checkout's `HEAD`, not from its working tree.

Needs rootless podman, zig (the pinned version), git, python3, e2fsprogs 1.47+
(`mke2fs -d` reads a tarball, `debugfs` checks the result) and GNU `mv` 9.5+
(`--exchange`). It never uses root, and it checks every tool before it starts.

The container builds use podman's private network (pasta or slirp4netns). That
reaches the internet but not the host's loopback services, which matters because
dependency code runs during the build. `--host-network` shares the host's
network instead; use it only when no private backend is installed.

The four files are built in a sibling directory and swapped in with one atomic
exchange under a lock. A reader that opens the directory once sees one set. One
that opens the files by path across the exchange can see a mix, and the host's
image-id check refuses that.
Scratch directories and image tags are unique per build. `ORCHENGINE_TOOLS_REF`
must be an ancestor of `origin/main`, because that commit's `build.zig` runs on
the build machine; the tools are built locally from it.

Output:

| File            | Content                                                      |
| --------------- | ------------------------------------------------------------ |
| `root.ext4`     | Read-only root filesystem (ext4, no journal).                |
| `vmlinuz`       | Debian kernel, booted with `-kernel`.                        |
| `initrd.img`    | busybox plus the virtio, ext4 and overlay modules.           |
| `manifest.json` | `digest`, tool versions, kernel, `vmlinuz_sha256`, `initrd_sha256`. |

`digest` is the sha256 of the exported root filesystem tarball and is the image
id. It does not cover the kernel or initrd; the two extra hashes do (the host
ignores them).

`pins.env` holds every pinned download. Update a pin there and rebuild; the
build refuses a Zig or Node version that disagrees with orchengine's
`.zig-version` and `.node-version`. `CHROMIUM_TREE_SHA256` is checked after
Playwright installs its browser; a failed build prints the actual hash.

The Zig packages and `node_modules` for orchengine's lockfiles are baked in at
`/opt/orchengine/{zig-pkg,node_modules}` together with `inputs.json`: the hash
of `build.zig.zon`, `.zig-version`, `.node-version` and `.bun-version` (a
missing file hashes as `missing`), a digest of the dependency fields of
`frontend/package.json` (scripts and metadata do not count), and the path and
hash of the frontend lockfile. At the pinned orchengine commit these are the
files the installs read (it has no `.npmrc`, `bunfig.toml`, patches or
workspaces). A file of that kind added later is not noticed by this record; the
frozen install and the lockfile hash would still catch a change in what it
installs.

The tarballs `zig build --fetch=all` leaves in the global cache's `p/` are
shipped as `/opt/orchengine/zig-global-p`. At every boot the agent bind-mounts
that read-only directory over `/cache/zig-global/p` (symlink-safe, then checked
to be read-only), so a build outside `/work/src` resolves packages offline and
nothing an earlier job left on the cache disk is used.

The lockfile is `frontend/bun.lock` (installed with
`bun install --frozen-lockfile`) when the source has one, otherwise
`frontend/package-lock.json` (`npm ci`). The Bun version is read from
orchengine's `.bun-version` when it exists; `pins.env` needs a hash for it.
When any of these differs in a job, the agent emits an `error` event naming
that file and saying the image is stale; rebuild against the new commit.

orche, zigdepends and the zlint pin come from the orchengine-tools commit in
`ORCHENGINE_TOOLS_REF` of the source's `.github/workflows/ci.yml`, as CI builds
them. The manifest records it as `tools_ref`, and the agent's own commit as
`agent_commit`.

## What the pins prove

Each download is checked against a hash recorded in `pins.env` or the
Containerfile before use. What a hash proves depends on where it came from:

| Download | Hash source | Proves |
| -------- | ----------- | ------ |
| Debian packages | Debian's signed archive, frozen at one snapshot date | Authentic Debian content at that date. |
| PostgreSQL packages | PGDG's signed archive, key pinned by file hash; every PGDG package (servers, clients, libpq5, postgresql-common) pinned by exact version, and the build fails if the installed PGDG set differs | Authentic PGDG content; a version PGDG later removes stops building. Dependencies come from the Debian snapshot. |
| Zig | sha256 from ziglang.org's `index.json`, same host as the tarball; the minisign signature is not checked | Later builds get the same bytes. It does not prove ziglang.org was honest on the day of pinning. |
| Node | sha256 from nodejs.org `SHASUMS256.txt`, whose GPG signature was checked once against the keys in nodejs/release-keys | Authentic Node release. |
| Bun | sha256 from the release's `SHASUMS256.txt`, which matches the digest GitHub computes for the asset | Two independent hosts agree; Bun publishes no signature. |
| zlint | sha256 pinned in `zlint-release.env` of the tools ref | Same bytes as the release that file names. |
| Zig packages | hashes in `build.zig.zon`, checked by `zig build --fetch` | Content matches the lockfile the project committed. |
| npm / Bun modules | integrity hashes in `package-lock.json` or `bun.lock` | Content matches the lockfile. |
| Playwright browsers | `CHROMIUM_TREE_SHA256` over the installed directory | Later builds get the same bytes, and the installed Chromium and headless shell are byte-identical to the Chrome for Testing zips that Google's storage and Playwright's CDN both served on the day of pinning. The `ffmpeg` build comes from Playwright's CDN only. It does **not** prove Google or Microsoft published trustworthy content, because neither publishes a checksum or signature for these files. |

To move a pin, rebuild with the new value. `CHROMIUM_TREE_SHA256` covers file
contents, modes, types and link targets; build once with the old pin and the
failing step prints the new hash. Before recording
it, download the Chrome for Testing zips for the revision from both
`storage.googleapis.com/chrome-for-testing-public/<version>/linux64/` and
`cdn.playwright.dev/builds/cft/<version>/linux64/`, compare their sha256, and
compare the unzipped trees with `/opt/ms-playwright`.

## Guest contract

Devices (QEMU, no network device):

- virtio-blk by serial: `root` (read-only), `job` (read-only; `/job.json`,
  `/src`), `cache` (read-write, mounted at `/cache`).
- virtio-serial ports `org.orchengine.log` and `org.orchengine.result`.

Boot: the initrd mounts `root` under a tmpfs overlay and execs `ci-guest` as
PID 1. The agent then:

1. mounts `/proc`, `/sys`, `/dev` first, finds the disks and ports, then the
   rest (tmpfs, cgroup2, loopback), hardens the kernel (sysctls, written
   strictly; a failed write is fatal), and applies systemd-like defaults:
   `net.unix.max_dgram_qlen=512` (bare kernel: 10), `RLIMIT_NOFILE` 1024/524288
   and the host name. Left out: `fs.file-max`, `fs.nr_open`, `vm.max_map_count`,
   `kernel.pid_max`, `net.core.*`, `fs.inotify.*` (systemd does not set them);
2. mounts `job` and `cache`, copies `/src` to `/work/src` with mtimes preserved
   (owned by `ci`), and overlays the offline inputs onto `/work/src/zig-pkg` and
   `/work/src/frontend/node_modules`. All of this walks one path component at a
   time with `O_NOFOLLOW` and works on file descriptors, so a symlink planted on
   the cache disk or in the source is refused with an `error` naming it. Then
   `ready` is emitted, so `boot_ms` includes this preparation and the host's
   180 s boot limit applies to it. The copy is charged to the agent's cgroup,
   not to the checks, so the checks' `memory.max` is lowered by its size;
3. runs each check as `bash -euo pipefail -c` (stricter than GitHub Actions'
   `bash -e`, on purpose) as `ci` with every capability dropped, no-new-privs,
   and the ids verified, in its own cgroup under `checks/` and its own process
   group. `memory.max` for all checks is MemTotal minus the larger of 512 MiB and
   10%, `pids.max` 4096, and each check is an OOM group. tmpfs sizes are 35%
   (/work), 20% (/tmp), 10% (/dev/shm) of memory. The agent is PID 1 and a
   subreaper: it reaps orphans while a check runs. A timeout, and the end of
   every check, kills the whole cgroup and waits for it to be empty; if that
   fails the run fails and no `end` event is sent;
4. kills anything left, syncs, removes the package mount and unmounts the cache,
   then emits `done` (or `error` if an unmount fails) and powers off. The
   package mount is removed through a descriptor of the directory it covers,
   opened before the mount and never given to a check, with
   `umount2("/proc/self/fd/N")`. The kernel resolves that to the directory and
   then to the mount on it, so a job that renames `/cache/zig-global` cannot
   make the unmount miss. After any error `powerOff` detaches that mount lazily
   (it is read-only) so the cache disk itself is still unmounted without
   `MNT_DETACH`, and a failure to do so is printed on the console.

A failure before the result port is open (the disks, the ports, `/proc`, `/sys`
or `/dev` not mounting) cannot be reported as an `error` event, because there is
no port to write it on. The guest logs it on the console and powers off. The host
sees a guest that exits without `ready`, an infrastructure failure, and shows the
console tail.

Result events are JSON lines on the result port (`ready`, `start`, `end`,
`skipped`, `done`, `error`). The log port carries the checks' combined output.
Both ports are root-only; the log port reaches checks as an inherited
descriptor.

`max_rss_kb` is the largest resident set of any process of the check that was
reaped, as `wait4` reports it.

## Testing the agent without a VM

```bash
cd zig
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe --prefix .tmp/musl
ci-image/test-agent .tmp/musl/bin/ci-guest localhost/orchengine-ci-rootfs:latest
```

The second argument is the built rootfs image. The script refuses to start when
MemAvailable is under 8 GiB or under 1 GiB of swap is free, and every container has
hard memory and process limits.
This runs the agent's `--dev` mode in a rootless podman container and checks
exit codes, pipefail, the unprivileged user, timeout kills, and that processes
which leave their process group do not survive. Mounts, overlays, the virtio
ports and power-off only exist in a VM; `ci-image/test-vm` covers them.

## Testing the agent in a VM

`test-vm` boots real VMs (6 GiB each, one at a time) with hostile jobs. It runs
`ci-run` and QEMU in a container, so the host needs only podman and `/dev/kvm`.
Build both once, and again after a change to the host side:

```bash
cd zig
podman build -t localhost/orchengine-ci-bootbox -f ci-image/test-vm.Containerfile ci-image
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe --prefix ~/.cache/orchengine-ci/bootbox/out
ci-image/test-vm ~/.cache/orchengine-ci/image ~/Projects/orchengine
```

It refuses to start when MemAvailable is under 10 GiB or under 1 GiB of swap is
free.
