#!/bin/sh
# Points each hosts/mini/services/<name>/release at the newest universe release of its app and
# pushes that to main, as ArgoCD Image Updater does for the cluster's apps. The mini's reconciler
# then deploys it. Runs every minute (cronjob.yaml) and only logs when it acts.
#
# The app is the release tag minus its version: `embeddings-worker-v0.0.9` follows
# `embeddings-worker-v*`, so embeddings-image-worker, which runs embeddings-worker's release, moves
# with it. It only ever moves a service forward. A service with AUTO_UPDATE=false in its
# service.env is left alone, which is how to pin it (e.g. after a rollback).
#
# Knobs, for testing: HOMELAB_REPO and RELEASES_REPO (any git URL or path), WORK_DIR.
set -eu

HOMELAB_REPO="${HOMELAB_REPO:-https://github.com/wuguishifu/homelab.git}"
RELEASES_REPO="${RELEASES_REPO:-https://github.com/wuguishifu/universe.git}"
WORK_DIR="${WORK_DIR:-/work/homelab}"
SERVICES_DIR=hosts/mini/services
TRIES=3

log() { printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$*"; }

# X.Y.Z, one per line, oldest first.
sort_versions() { sort -t. -k1,1n -k2,2n -k3,3n; }

export GIT_TERMINAL_PROMPT=0
export GIT_AUTHOR_NAME="Mini Release Updater" GIT_COMMITTER_NAME="Mini Release Updater"
export GIT_AUTHOR_EMAIL="mini-release-updater@wuguishifu.dev"
export GIT_COMMITTER_EMAIL="mini-release-updater@wuguishifu.dev"
# Credentials come from the environment, so they're never written to disk or put in a URL.
# shellcheck disable=SC2016 # expanded when git runs the helper
CREDENTIAL_HELPER='!f() { echo "username=$GIT_USERNAME"; echo "password=$GIT_PASSWORD"; }; f'

# Release tags are created with the release (universe's build-server-apps workflow), and
# ls-remote isn't subject to the GitHub API's rate limit.
tags=$(git ls-remote --tags --refs "$RELEASES_REPO" | sed -n 's|.*refs/tags/||p')

newest_version() {
  printf '%s\n' "$tags" | grep -E "^$1-v[0-9]+\.[0-9]+\.[0-9]+\$" | sed "s|^$1-v||" | sort_versions | tail -n 1
}

# Clones main and commits a bump for each service that's behind. Sets $changed.
prepare() {
  changed=0
  rm -rf "$WORK_DIR"
  git -c credential.helper="$CREDENTIAL_HELPER" clone --quiet --branch main --depth 1 --filter=blob:none --sparse \
    "$HOMELAB_REPO" "$WORK_DIR"
  git -C "$WORK_DIR" sparse-checkout set "$SERVICES_DIR"

  for dir in "$WORK_DIR/$SERVICES_DIR"/*/; do
    [ -f "$dir/release" ] || continue
    name=$(basename "$dir")
    if grep -qE '^AUTO_UPDATE="?false"?[[:space:]]*$' "$dir/service.env" 2> /dev/null; then
      continue
    fi

    current=$(tr -d '[:space:]' < "$dir/release")
    app=${current%-v*}
    current_version=${current##*-v}
    latest_version=$(newest_version "$app")
    if [ -z "$latest_version" ]; then
      log "$name: no $app-vX.Y.Z releases found, skipping"
      continue
    fi
    if [ "$(printf '%s\n%s\n' "$current_version" "$latest_version" | sort_versions | tail -n 1)" = "$current_version" ]; then
      continue
    fi

    latest="$app-v$latest_version"
    echo "$latest" > "$dir/release"
    git -C "$WORK_DIR" add "$SERVICES_DIR/$name/release"
    git -C "$WORK_DIR" commit --quiet -m "build: automatic update of $name" \
      -m "updates release '$current' to '$latest'"
    log "$name: $current -> $latest"
    changed=1
  done
}

try=1
while :; do
  prepare
  [ "$changed" = 1 ] || exit 0
  # Rejected when main moved since the clone (Image Updater and people push to it too): start over
  # from the new main rather than rebase.
  if git -C "$WORK_DIR" -c credential.helper="$CREDENTIAL_HELPER" push --quiet origin HEAD:main; then
    log "pushed"
    exit 0
  fi
  if [ "$try" -ge "$TRIES" ]; then
    log "push failed $TRIES times, giving up until the next run"
    exit 1
  fi
  try=$((try + 1))
  log "push failed, retrying from a fresh clone"
  sleep 5
done
