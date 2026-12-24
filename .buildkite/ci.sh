#!/usr/bin/env bash
# usage: .buildkite/ci.sh <job>
# Runs one CI job inside the orchengine-ci image on Buildkite.
set -euo pipefail
job=$1

prepare_and_drop_root() {
  set -a
  # shellcheck source=/dev/null
  . /etc/orchengine-ci/env
  set +a
  echo "zig $(zig version)"
  echo "bun $(bun --version)"

  exec 9>/cache/.tools-setup.lock
  flock 9
  mkdir -p /cache/zig-global /cache/home
  chown ci:ci /cache/zig-global /cache/home
  exec 9>&-

  chown -R ci:ci .
  exec setpriv --reuid ci --regid ci --init-groups env HOME=/cache/home \
    ZIG_GLOBAL_CACHE_DIR=/cache/zig-global ZIG_LOCAL_CACHE_DIR="/tmp/zig-local-$job" \
    "$0" "$job"
}

# step <name> <command>: a failing step does not stop the steps after it, but fails the job.
failed=0
step() {
  local start=$EPOCHSECONDS status=0
  echo "--- $1"
  bash -euo pipefail -c "$2" || status=$?
  if [ "$status" != 0 ]; then
    failed=1
    echo "^^^ +++"
  fi
  echo "TIME $1 $((EPOCHSECONDS - start))s exit=$status"
}

orch_usage_js() {
  step install "cd opencode-plugins/orch-usage/plugin && bun install --frozen-lockfile"
  step audit "cd opencode-plugins/orch-usage/plugin && bun audit --audit-level=high"
  step typecheck "cd opencode-plugins/orch-usage/plugin && bun run typecheck"
  step test "cd opencode-plugins/orch-usage/plugin && bun run test"
}

report_index() {
  step report-index "bun test cloudflare/report-index"
}

zig_checks() {
  step fmt "cd zig && zig fmt --check build.zig src/*.zig zlint_rules/*.zig"
  step build "cd zig && zig build -Doptimize=ReleaseSafe"
  step test "cd zig && zig build test"
  step zigdepends-diff-test "cd zig && ./zigdepends-diff-test"
  step zlint-rules-test "cd zig && ./zlint-rules-test"
  step zlint-scripts-test "cd zig && ./zlint-scripts-test && shellcheck zlint-scripts-test"
  step orchengine-check-test "cd zig && ./orchengine-check-test"
  step zlint-rules-build "cd zig && ./zlint-rules-build"
  step zlint-rules-golden "cd zig && ./zlint-rules-golden"
  step zlint-self "cd zig && ./bin/zlint-orche -q -c zlint.json src zlint_rules"
  step orch-usage "cd opencode-plugins/orch-usage && zig fmt --check build.zig src/*.zig && zig build -Doptimize=ReleaseSafe && zig build test && ../../zig/bin/zlint-orche --deny-warnings -c ../../zig/zlint.json src"
  step zigdepends-test "cd zig && ./zigdepends-test"
  step shellcheck "shellcheck .buildkite/ci.sh zig/orchengine-check zig/orchengine-check-test zig/zlint-src zig/zlint-release zig/zlint-rules-build zig/zlint-rules-golden zig/zlint-rules-test zig/zlint-scripts-test zig/zigdepends zig/zigdepends-build zig/zigdepends-test zig/zigdepends-diff-test opencode-plugins/orch-usage/systemd/daily-report.sh"
}

[ "$(id -u)" != 0 ] || prepare_and_drop_root
case $job in
  orch-usage-js) orch_usage_js ;;
  report-index) report_index ;;
  zig) zig_checks ;;
  *) echo "unknown job $job" >&2; exit 2 ;;
esac
exit $failed
