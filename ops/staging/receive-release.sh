#!/usr/bin/env bash
# Root-installed, immutable on the host. Invoked ONLY by an SSH forced command.
# Executing user: drvoerp-deploy. No unrestricted SSH shell required.
set -Eeuo pipefail
umask 027

if [[ "${SSH_ORIGINAL_COMMAND:-}" =~ ^deploy[[:space:]]([0-9a-f]{40})$ ]]; then
  sha="${BASH_REMATCH[1]}"
else
  echo "Unsupported DRVO ERP staging action" >&2
  exit 64
fi

base="/srv/drvo-erp/deploy"
releases="$base/releases"
[[ -d "$releases" ]] || { echo "Deployment layout missing" >&2; exit 65; }
exec 9>"$base/.deploy.lock"
flock -w 30 9 || { echo "Another DRVO deployment is running" >&2; exit 75; }
tmp="$(mktemp -d "$base/.incoming.XXXXXXXX")"
previous=""
switched=0

cleanup() {
  status=$?
  trap - EXIT
  if [[ "$status" -ne 0 && "$switched" -eq 1 && -n "$previous" ]]; then
    echo "Health check failed: restoring previous release" >&2
    ln -s "$previous" "$base/.current-rollback"
    mv -Tf "$base/.current-rollback" "$base/current"
    sudo -n /usr/bin/systemctl restart drvoerp-api.service || true
    sudo -n /usr/bin/systemctl restart drvoerp-web.service || true
  elif [[ "$status" -ne 0 && "$switched" -eq 1 ]]; then
    # No previous managed release: remove only our own symlink, then restart
    # the root-owned fallback launchers from the original repo build.
    echo "First deploy failed: restoring original /repo-based staging runtimes" >&2
    if [[ -L "$base/current" && "$(readlink "$base/current")" == "releases/$sha" ]]; then
      rm -f -- "$base/current"
    fi
    sudo -n /usr/bin/systemctl restart drvoerp-api.service || true
    sudo -n /usr/bin/systemctl restart drvoerp-web.service || true
  fi
  rm -rf -- "$tmp"
  exit "$status"
}
trap cleanup EXIT

# Do not accept arbitrary filesystem paths from a tar stream.
archive="$tmp/staged.tgz"
head -c 600000001 > "$archive"
[[ $(stat -c%s "$archive") -le 600000000 ]] || {
  echo "Artifact too large" >&2
  exit 65
}
while IFS= read -r member; do
  case "$member" in
    "."|"./"|"./release.sha"|"./web"|"./web/"|"./web/"*|"./api"|"./api/"|"./api/"*) ;;
    *) echo "Unexpected archive path" >&2; exit 65 ;;
  esac
  case "$member" in
    *"/../"*|*"/.."|*"//"*|/*) echo "Unsafe archive path" >&2; exit 65 ;;
  esac
done < <(tar -tzf "$archive")

mkdir "$tmp/extracted"
tar -xzf "$archive" -C "$tmp/extracted" --no-same-owner --no-same-permissions
[[ -f "$tmp/extracted/release.sha" && -f "$tmp/extracted/web/server.js" && -f "$tmp/extracted/api/dist/main.js" ]] || {
  echo "Incomplete release artifact" >&2; exit 65;
}
[[ "$(tr -d '\r\n' < "$tmp/extracted/release.sha")" == "$sha" ]] || {
  echo "Release SHA mismatch" >&2; exit 65;
}

# Prevent symlink escape outside extracted bundle, including symlinks to host files.
while IFS= read -r -d '' link; do
  target="$(realpath -m "$link")"
  [[ "$target" == "$tmp/extracted/"* ]] || {
    echo "Archive contains a symlink outside its release directory" >&2; exit 65;
  }
done < <(find "$tmp/extracted" -type l -print0)

release="$releases/$sha"
if [[ ! -e "$release" ]]; then
  mv "$tmp/extracted" "$release"
fi
[[ -f "$release/release.sha" && "$(tr -d '\r\n' < "$release/release.sha")" == "$sha" ]] || {
  echo "Existing release directory is not valid" >&2; exit 65;
}

if [[ -L "$base/current" ]]; then previous="$(readlink "$base/current")"; fi
if [[ "$previous" != "releases/$sha" ]]; then
  ln -s "releases/$sha" "$base/.current-next"
  mv -Tf "$base/.current-next" "$base/current"
  switched=1
fi

sudo -n /usr/bin/systemctl restart drvoerp-api.service
sudo -n /usr/bin/systemctl restart drvoerp-web.service

for service in "3311/api/health/drvo-api" "3310/health/drvo-web"; do
  port="${service%%/*}"
  endpoint="${service#*/}"
  # Service states may require a short startup; fail closed on permanent error.
  ready=0
  for attempt in {1..25}; do
    if [[ "$port" == "3311" ]]; then
      url="http://127.0.0.1:3311/api/health"
      expected="drvo-api"
    else
      url="http://127.0.0.1:3310/health"
      expected="drvo-web"
    fi
    if curl -fsS --max-time 2 "$url" | grep -q "\"service\":\"$expected\""; then ready=1; break; fi
    sleep 1
  done
  [[ "$ready" -eq 1 ]] || { echo "Health check failed: $expected" >&2; exit 1; }
done
# Retention is opt-in on the host until an operator verifies this directory is
# exclusive to these two managed services. Keep the last healthy predecessor
# locally until an independently tested offsite rollback is available.
prune_historical_releases() {
  local policy=/etc/drvoerp-release-retention.enabled
  local candidate name extra mounts link target protected
  [[ -f "$policy" && ! -L "$policy" ]] || return 0
  [[ "$(stat -c '%u:%a' "$policy")" == "0:644" ]] || return 1
  [[ "$previous" =~ ^releases/[0-9a-f]{40}$ && "$previous" != "releases/$sha" ]] || return 0
  [[ "$(readlink -e "$base/current")" == "$release" ]] || return 1
  [[ "$(realpath -e "$releases")" == "$releases" ]] || return 1
  [[ -d "$base/$previous" && ! -L "$base/$previous" ]] || return 1
  [[ "$(cat "$base/$previous/release.sha")" == "${previous#releases/}" ]] || return 1
  [[ -f "$base/$previous/api/dist/main.js" && -f "$base/$previous/web/server.js" ]] || return 1
  mounts="$(findmnt -rn -o TARGET)" || return 1
  if printf '%s\n' "$mounts" | grep -Eq "^$releases(/|$)"; then return 1; fi
  for protected in "$release" "$base/$previous"; do
    while IFS= read -r -d '' link; do
      target="$(realpath -e "$link")" || return 1
      [[ "$target" == "$protected/"* ]] || return 1
    done < <(find "$protected" -type l -print0)
  done
  # Validate the entire set before deleting any managed historical bundle.
  local -a candidates=()
  for candidate in "$releases"/*; do
    [[ -e "$candidate" || -L "$candidate" ]] || continue
    [[ "$candidate" != "$release" && "$candidate" != "$base/$previous" ]] || continue
    name="${candidate##*/}"
    [[ "$name" =~ ^[0-9a-f]{40}$ && -d "$candidate" && ! -L "$candidate" ]] || return 1
    [[ "$(realpath -e "$candidate")" == "$candidate" ]] || return 1
    [[ -f "$candidate/release.sha" && ! -L "$candidate/release.sha" ]] || return 1
    [[ "$(cat "$candidate/release.sha")" == "$name" ]] || return 1
    extra="$(find "$candidate" -mindepth 1 -maxdepth 1 ! -name api ! -name web ! -name release.sha -print -quit)" || return 1
    [[ -z "$extra" ]] || return 1
    candidates+=("$candidate")
  done
  for candidate in "${candidates[@]}"; do
    [[ "$(readlink -e "$base/current")" == "$release" ]] || return 1
    rm -rf --one-file-system -- "$candidate" || return 1
    [[ ! -e "$candidate" ]] || return 1
    printf 'Removed historical ERP release: %s\n' "${candidate##*/}"
  done
  du -sh "$releases" || return 1
}

# The deployment lock is still held. Never roll back an already healthy
# deployment because a maintenance operation failed.
switched=0
if ! prune_historical_releases; then
  echo "WARNING: ERP retention skipped or incomplete; operator review required" >&2
fi

printf 'DRVO ERP staging deployment successful: %s\n' "$sha"
