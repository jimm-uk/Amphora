#!/usr/bin/env bash
# pin-sandbox-images.sh — pin the sandbox's two base images to their current digests.
#
# Pulls SANDBOX_PY_TAG and SANDBOX_NODE_TAG (lib/settings.sh) into amphora-dind, which is
# where build-sandbox builds, writes the digests into SANDBOX_PY_PIN and SANDBOX_NODE_PIN,
# and commits lib/settings.sh. Run it in the dev worktree; promote and build-sandbox from
# the live checkout afterwards, as for any change.
#
#   scripts/pin-sandbox-images.sh             pull, pin, commit
#   scripts/pin-sandbox-images.sh --no-commit pull and pin, leave the commit to you
#
# The digest is the one `docker pull` reports for the tag: the multi-platform index, not
# one architecture's image, so a pin works on an Intel Mac and an Apple-silicon one alike.
# Pulling into the live dind is safe from any checkout: it adds two images to dind's
# store and touches no container.
#
# Plain bash 3.2, like amphoractl.

set -euo pipefail

STACK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -f "$STACK_DIR/etc/amphora.local" ]; then
  # shellcheck disable=SC1091
  . "$STACK_DIR/etc/amphora.local"
fi
# shellcheck disable=SC1091
. "$STACK_DIR/lib/settings.sh"
# shellcheck disable=SC1091
. "$STACK_DIR/lib/common.sh"

SETTINGS="$STACK_DIR/lib/settings.sh"
commit=1
case "${1:-}" in
  "") ;;
  --no-commit) commit=0 ;;
  *) die "usage: scripts/pin-sandbox-images.sh [--no-commit]" ;;
esac

# Checked before pulling, so a refusal costs nothing.
if [ "$commit" = 1 ]; then
  branch="$(git -C "$STACK_DIR" rev-parse --abbrev-ref HEAD)"
  [ "$branch" != "main" ] \
    || die "this is main — pin in the dev worktree and promote, or pass --no-commit"
  git -C "$STACK_DIR" diff --quiet -- lib/settings.sh \
    && git -C "$STACK_DIR" diff --cached --quiet -- lib/settings.sh \
    || die "lib/settings.sh has uncommitted changes — commit or stash them first"
fi

need_podman
running "$C_DIND" || die "$C_DIND is not running — it is where the sandbox is built; amphoractl up"

# Echoes the digest `docker pull` reports for $1.
pull_digest() {
  local out digest
  out="$(podman exec "$C_DIND" docker pull "$1" 2>&1)" \
    || { printf '%s\n' "$out" | tail -5 >&2; die "could not pull $1"; }
  digest="$(printf '%s\n' "$out" | sed -n 's/^Digest: \(sha256:[0-9a-f]\{64\}\)$/\1/p' | tail -1)"
  [ -n "$digest" ] || die "no digest in the output of docker pull $1"
  printf '%s' "$digest"
}

# Rewrites the line `$1="..."` in lib/settings.sh. Written in place with cat rather than
# moved over the file, so the file keeps its mode; macOS awk is fine with this (no -v
# value holds a newline).
set_pin() {
  local var="$1" digest="$2" tmp n
  n="$(grep -c "^$var=" "$SETTINGS" || true)"
  [ "$n" = 1 ] || die "expected one $var= line in lib/settings.sh, found $n"
  tmp="$(mktemp "${TMPDIR:-/tmp}/pin-sandbox.XXXXXX")"
  awk -v var="$var" -v val="$digest" -v day="$(date +%Y-%m-%d)" '
    index($0, var "=") == 1 { printf "%s=\"%s\"  # %s\n", var, val, day; next }
    { print }
  ' "$SETTINGS" > "$tmp"
  cat "$tmp" > "$SETTINGS"
  rm -f "$tmp"
}

echo "pulling into $C_DIND"
py="$(pull_digest "$SANDBOX_PY_TAG")"
info "$SANDBOX_PY_TAG  $py"
node="$(pull_digest "$SANDBOX_NODE_TAG")"
info "$SANDBOX_NODE_TAG  $node"

if [ "$py" = "$SANDBOX_PY_PIN" ] && [ "$node" = "$SANDBOX_NODE_PIN" ]; then
  c_grn "already pinned to these digests — nothing to do"
  exit 0
fi
set_pin SANDBOX_PY_PIN "$py"
set_pin SANDBOX_NODE_PIN "$node"
git -C "$STACK_DIR" --no-pager diff -- lib/settings.sh

if [ "$commit" = 1 ]; then
  git -C "$STACK_DIR" commit -q -m "Sandbox: pin $(basename "$SANDBOX_PY_TAG") and $(basename "$SANDBOX_NODE_TAG")" \
    -m "$SANDBOX_PY_TAG@$py" -m "$SANDBOX_NODE_TAG@$node" -- lib/settings.sh
  c_grn "committed: $(git -C "$STACK_DIR" log --oneline -1)"
fi
info "next, in the live checkout: amphoractl promote, then amphoractl build-sandbox"
if [ -n "${AMPHORA_SANDBOX_BASE:-}" ] || [ -n "${AMPHORA_SANDBOX_NODE:-}" ]; then
  c_ylw "  AMPHORA_SANDBOX_BASE or AMPHORA_SANDBOX_NODE is set in etc/amphora.local, and outranks these pins"
fi
