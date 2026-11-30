#!/usr/bin/env bash
# Test only the retention function against disposable fixtures, never real releases.
set -Eeuo pipefail
source_file="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/receive-release.sh"
sandbox="$(mktemp -d)"
trap 'rm -rf -- "$sandbox"' EXIT
export TEST_POLICY="$sandbox/enabled"
# Substitute only the hardcoded policy path for the isolated test.
awk '/^prune_historical_releases\(\) \{/{emit=1} emit{print} emit && /^}/{exit}' "$source_file" |
  sed 's@local policy=/etc/drvoerp-release-retention.enabled@local policy="$TEST_POLICY"@' > "$sandbox/function.sh"
grep -q '^prune_historical_releases() {' "$sandbox/function.sh"
source "$sandbox/function.sh"
# Fixture policy ownership and mount table are independent of CI host privileges.
stat() {
  if [[ "$*" == "-c %u:%a $TEST_POLICY" ]]; then
    printf '%s\n' "${TEST_OWNER:-0:644}"
  else
    command stat "$@"
  fi
}
findmnt() { printf '%s\n' "${TEST_MOUNT:-/}"; }
sha="$(printf 'a%.0s' {1..40})"
older="$(printf 'b%.0s' {1..40})"
obsolete="$(printf 'c%.0s' {1..40})"
make_release() {
  local id="$1"
  mkdir -p "$releases/$id/api/dist" "$releases/$id/web"
  printf '%s\n' "$id" > "$releases/$id/release.sha"
  touch "$releases/$id/api/dist/main.js" "$releases/$id/web/server.js"
}
reset_fixture() {
  base="$sandbox/deploy"
  releases="$base/releases"
  rm -rf -- "$base"
  mkdir -p "$releases"
  make_release "$sha"; make_release "$older"; make_release "$obsolete"
  release="$releases/$sha"
  previous="releases/$older"
  ln -s "releases/$sha" "$base/current"
  touch "$TEST_POLICY"
  unset TEST_OWNER TEST_MOUNT
}
assert_preserved() { [[ -d "$release" && -d "$releases/$older" && -d "$releases/$obsolete" ]]; }
expect_refusal() {
  if prune_historical_releases; then echo "Unexpected retention success" >&2; exit 1; fi
  assert_preserved
}
reset_fixture
rm "$TEST_POLICY"
prune_historical_releases
assert_preserved
echo "PASS: disabled policy"
reset_fixture
prune_historical_releases
[[ -d "$release" && -d "$releases/$older" && ! -e "$releases/$obsolete" ]]
echo "PASS: current and predecessor kept"
reset_fixture
previous="releases/$sha"
prune_historical_releases
assert_preserved
echo "PASS: same-SHA retry"
reset_fixture
previous=""
prune_historical_releases
assert_preserved
echo "PASS: first deployment"
reset_fixture
TEST_OWNER=1000:644
expect_refusal
echo "PASS: invalid policy owner"
reset_fixture
TEST_MOUNT="$releases/$obsolete/web"
expect_refusal
echo "PASS: mounted directory"
reset_fixture
touch "$releases/$obsolete/unexpected"
expect_refusal
echo "PASS: unexpected content"
reset_fixture
printf 'wrong\n' > "$releases/$obsolete/release.sha"
expect_refusal
echo "PASS: invalid metadata"
reset_fixture
ln -s "$releases/$obsolete/web" "$release/web/linked-old"
expect_refusal
echo "PASS: cross-release symlink"
reset_fixture
ln -sfn "releases/$older" "$base/current"
expect_refusal
echo "PASS: changed current symlink"
echo "Retention fixture tests complete."
