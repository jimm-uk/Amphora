# shellcheck shell=bash
# The podman machine: its shares, what a bind needs from them, and `shares`.
# Sourced by bin/amphoractl, never run on its own.

# ---------------------------------------------------------- machine shares --
# The folders the podman machine shares into its VM are the real security boundary:
# root in the VM reads and writes all of them, as you. They are fixed at
# `podman machine init`, and podman's macOS default is /Users, /private and
# /var/folders — every home directory on the Mac. `amphoractl shares` prints the
# narrow list this stack needs; see THREAT-MODEL.md before widening it.
#
# Read from the VM's own mount table rather than from podman's machine config, for the
# same reason doctor reads mounts back off the sandbox: it is what actually arrived.
# amphoractl hands Mac paths to the VM unchanged, so each share must have identical
# source and target — the VM path is then the Mac path, and that is what is compared.
MACHINE_SHARES=(); MACHINE_SHARE_COUNT=0; MACHINE_SHARES_READ=0

# The machine's name when it exists, nothing otherwise.
machine_name() { podman machine inspect "$MACHINE" --format '{{.Name}}' 2>/dev/null | head -1 || true; }
machine_field() { podman machine inspect "$MACHINE" --format "$1" 2>/dev/null | head -1 || true; }

# 1 when the VM cannot be asked. Cached: `podman machine ssh` costs about a second.
load_machine_shares() {
  if [ "$MACHINE_SHARES_READ" = 1 ]; then return 0; fi
  local name raw list t
  name="$(machine_name)"
  if [ -z "$name" ]; then return 1; fi
  # The machine is named explicitly: with no name, podman guesses whether the first
  # word is a machine or the command.
  raw="$(podman machine ssh "$name" cat /proc/mounts 2>/dev/null | tr -d '\r' || true)"
  # Every mount table has a root entry. Without one this is not a mount table.
  case "$raw" in *" / "*) : ;; *) return 1 ;; esac
  # /proc/mounts escapes a space as \040 and a backslash as \134. Anything stranger
  # stays escaped, never matches, and so fails closed.
  list="$(printf '%s\n' "$raw" | awk '$3 == "virtiofs" || $3 == "9p" { print $2 }' \
    | sed -e 's/\\040/ /g' -e 's/\\134/\\/g' || true)"
  MACHINE_SHARES=(); MACHINE_SHARE_COUNT=0
  while IFS= read -r t; do
    if [ -n "$t" ]; then
      MACHINE_SHARES+=("$t")
      MACHINE_SHARE_COUNT=$((MACHINE_SHARE_COUNT + 1))
    fi
  done <<EOF
$list
EOF
  MACHINE_SHARES_READ=1
  return 0
}

# 0 when a canonical Mac path lies inside a share. Requires load_machine_shares.
under_share() {
  local p="$1" t i=0
  while [ "$i" -lt "$MACHINE_SHARE_COUNT" ]; do
    t="${MACHINE_SHARES[$i]}"
    i=$((i + 1))
    if [ "$t" = "/" ]; then return 0; fi
    case "$p" in "$t"|"$t"/*) return 0 ;; esac
  done
  return 1
}

# 0 when the share would expose your whole home folder, or the stack's own files.
share_too_wide() {
  local t="$1"
  case "$HOME/" in "$t"/*) return 0 ;; esac
  case "$STACK_DIR/" in "$t"/*) return 0 ;; esac
  case "$BACKUP_DIR/" in "$t"/*) return 0 ;; esac
  case "$RUNTIME_DIR/" in "$t"/*) return 0 ;; esac
  if [ "$t" = "/" ]; then return 0; fi
  return 1
}

# A bind whose source does not exist, or which the machine VM cannot see, does not
# fail — dind creates an empty directory and the agent quietly finds nothing there.
# That failure mode has cost enough time on this stack already, so refuse up front.
# Silent and 0 when the path is usable. Fails closed when the VM cannot be asked.
bind_source_check() {
  local path="$1" what="$2" canon
  if [ ! -d "$path" ]; then
    c_red "$what points at '$path', which is not a directory"
    return 1
  fi
  if ! load_machine_shares; then
    c_red "$what: could not read the podman machine's shared folders"
    info "is the machine running? podman machine start $MACHINE"
    return 1
  fi
  canon="$(cd "$path" && pwd -P)"
  if ! under_share "$canon"; then
    c_red "$what ($canon) is outside every folder the podman machine shares"
    info "a path the VM cannot see binds as an empty directory with no error at all"
    info "shares are fixed when the machine is created — amphoractl shares"
    return 1
  fi
  return 0
}

vault_kanban_check() {
  if bind_source_check "$VAULT_KANBAN" "AMPHORA_VAULT_KANBAN"; then return 0; fi
  if [ ! -d "$VAULT_KANBAN" ]; then
    info "create it, or unset AMPHORA_VAULT in etc/amphora.local"
  fi
  return 1
}

machine_running() { [ "$(machine_field '{{.State}}')" = "running" ]; }

# ------------------------------------------------------------------ shares --
# Every Mac folder a container binds, canonical, with anything nested inside another
# entry dropped. A folder that does not exist is left out; `up` and doctor report it.
REQ_SHARES=(); REQ_SHARE_COUNT=0
build_required_shares() {
  build_exposures
  REQ_SHARES=(); REQ_SHARE_COUNT=0
  local -a cands=()
  local nc=0 i=0 j p q keep
  while [ "$i" -lt "${#EX_HOST[@]}" ]; do
    p="${EX_HOST[$i]}"
    i=$((i + 1))
    if [ -d "$p" ]; then
      cands+=("$(cd "$p" && pwd -P)")
      nc=$((nc + 1))
    fi
  done
  i=0
  while [ "$i" -lt "$nc" ]; do
    p="${cands[$i]}"; keep=1; j=0
    while [ "$j" -lt "$nc" ]; do
      q="${cands[$j]}"
      if [ "$j" -ne "$i" ]; then
        case "$p" in "$q"/*) keep=0 ;; esac
        if [ "$p" = "$q" ] && [ "$j" -lt "$i" ]; then keep=0; fi
      fi
      j=$((j + 1))
    done
    if [ "$keep" = 1 ]; then
      REQ_SHARES+=("$p")
      REQ_SHARE_COUNT=$((REQ_SHARE_COUNT + 1))
    fi
    i=$((i + 1))
  done
}

cmd_shares() {
  have_podman
  ensure_runtime_dirs
  build_required_shares
  local i=0 p t have=0 need
  if load_machine_shares; then have=1; fi

  echo "folders this stack binds into containers"
  while [ "$i" -lt "$REQ_SHARE_COUNT" ]; do
    p="${REQ_SHARES[$i]}"
    i=$((i + 1))
    if [ "$have" = 0 ]; then
      info "$p"
    elif under_share "$p"; then
      c_grn "  $p"
    else
      c_red "  $p  (not shared)"
    fi
  done
  i=0
  while [ "$i" -lt "${#EX_HOST[@]}" ]; do
    p="${EX_HOST[$i]}"
    i=$((i + 1))
    if [ ! -d "$p" ]; then c_ylw "  $p  (does not exist — left out)"; fi
  done

  echo "folders the podman machine shares"
  if [ "$have" = 0 ]; then
    c_ylw "  could not ask the VM — is the machine running?"
  elif [ "$MACHINE_SHARE_COUNT" -eq 0 ]; then
    info "none"
  else
    i=0
    while [ "$i" -lt "$MACHINE_SHARE_COUNT" ]; do
      t="${MACHINE_SHARES[$i]}"
      i=$((i + 1))
      need=0
      for p in ${REQ_SHARES[@]+"${REQ_SHARES[@]}"}; do
        case "$p" in "$t"|"$t"/*) need=1 ;; esac
      done
      if share_too_wide "$t"; then
        c_ylw "  $t  — exposes your home folder or the stack's own files to the VM"
      elif [ "$need" = 1 ]; then
        c_grn "  $t"
      else
        info "$t  (not needed by this stack)"
      fi
    done
  fi

  machine_init_plan
  echo
  echo "a machine sharing only those folders (source and target must be identical):"
  printf '  %spodman machine init --rootful --cpus %s --memory %s --disk-size %s \\\n' \
    "${INIT_PROVIDER:+CONTAINERS_MACHINE_PROVIDER=$INIT_PROVIDER }" "$INIT_CPUS" "$INIT_MEM" "$INIT_DISK"
  i=0
  while [ "$i" -lt "$REQ_SHARE_COUNT" ]; do
    p="${REQ_SHARES[$i]}"
    i=$((i + 1))
    printf '    --volume %q \\\n' "$p:$p"
  done
  printf '    %s\n' "$MACHINE"
  if [ "$INIT_GUESSED" = 1 ]; then
    c_ylw "  no podman machine to measure — check --cpus, --memory and --disk-size"
    c_ylw "  before running it"
  elif [ "$INIT_SRC" != "$MACHINE" ]; then
    info "sized like the existing machine '$INIT_SRC'"
  fi
  if [ -n "$(machine_name)" ]; then
    info "that replaces the machine and everything in it: amphoractl machine replace"
    info "does it, with the backup, the secrets and the restore"
  else
    info "podman runs one VM at a time on macOS: stop any other podman machine first,"
    info "then start this one with: podman machine start $MACHINE"
  fi
}

# The `podman machine init` that recreates this machine sharing exactly REQ_SHARES (run
# build_required_shares first). Resources are carried over, so re-creating it changes the
# shares and nothing else; defaults are the README's. One source for `shares`, which
# prints it, and `machine replace`, which runs it (machine_init_args).
INIT_CPUS=""; INIT_MEM=""; INIT_DISK=""; INIT_PROVIDER=""; INIT_SRC=""; INIT_GUESSED=0
machine_init_plan() {
  local res=""
  INIT_GUESSED=0
  # Sized like the machine it replaces — or, before there is one, like whichever podman
  # machine exists now, so a first `init` keeps the VM type and disk you already chose.
  INIT_SRC="$MACHINE"
  if [ -z "$(machine_name)" ]; then
    INIT_SRC="$(podman machine ls --format '{{.Name}}' 2>/dev/null | sed 's/\*$//' | head -1 || true)"
  fi
  if [ -n "$INIT_SRC" ]; then
    res="$(podman machine inspect "$INIT_SRC" --format '{{.Resources.CPUs}} {{.Resources.Memory}} {{.Resources.DiskSize}}' 2>/dev/null | head -1 || true)"
  fi
  read -r INIT_CPUS INIT_MEM INIT_DISK <<EOF || true
$res
EOF
  case "$INIT_CPUS" in ''|*[!0-9]*) INIT_CPUS=4;    INIT_GUESSED=1 ;; esac
  case "$INIT_MEM"  in ''|*[!0-9]*) INIT_MEM=8192;  INIT_GUESSED=1 ;; esac
  case "$INIT_DISK" in ''|*[!0-9]*) INIT_DISK=60;   INIT_GUESSED=1 ;; esac
  # The VM type too (applehv, libkrun): init otherwise takes the installed default.
  # `machine ls` marks the default machine with a trailing *.
  INIT_PROVIDER="$(podman machine ls --format '{{.Name}} {{.VMType}}' 2>/dev/null \
    | awk -v n="${INIT_SRC:-$MACHINE}" '{ sub(/\*$/, "", $1) } $1 == n { print $2; exit }' || true)"
}

# The same plan as arguments to `podman machine init`.
INIT_ARGS=()
machine_init_args() {
  local i=0
  INIT_ARGS=(--rootful --cpus "$INIT_CPUS" --memory "$INIT_MEM" --disk-size "$INIT_DISK")
  while [ "$i" -lt "$REQ_SHARE_COUNT" ]; do
    INIT_ARGS+=(--volume "${REQ_SHARES[$i]}:${REQ_SHARES[$i]}")
    i=$((i + 1))
  done
  INIT_ARGS+=("$MACHINE")
}

# ---------------------------------------------------------- machine replace --
# README's "Replacing the machine" as one command: a new machine with exactly the shares
# `shares` lists, and everything carried across that can be. The volumes cross by
# snapshot. Podman's secret store goes with the machine, so every secret in it is read
# out first into a folder of the runtime folder (700, outside every share; the runtime
# root is never shared) and created again on the new machine. The whole store, not a
# list: the machine is Amphora's alone, and a list would miss the next feature's secret.
# The folder is removed once the secrets are back, or if the old machine was never
# touched; if the run stops in between, it is kept and named, because it is then the
# only copy.
MR_DIR=""; MR_KEEP=0
machine_replace_cleanup() {
  if [ -n "$MR_DIR" ] && [ -d "$MR_DIR" ]; then
    if [ "$MR_KEEP" = 1 ]; then
      c_red "the secrets of the old machine are in $MR_DIR — the only copy."
      info "  once the new machine runs: for each file there,"
      info "  podman secret create <file name> <file>; then rm -rf it"
    else
      rm -rf "$MR_DIR"
    fi
  fi
}

cmd_machine_replace() {
  local a snap found v n names count=0 got=0 i canon bad=0

  [ -n "$(machine_name)" ] || die "no podman machine '$MACHINE' to replace — amphoractl shares prints the init for a first one"
  machine_running || die "the machine is not running — podman machine start $MACHINE"

  echo "== doctor"
  if ! cmd_doctor; then
    c_ylw "doctor reported failures above. A replacement fixes the shares and nothing else."
    read -r -p "Replace the machine anyway? [y/N] " a
    [ "$a" = "y" ] || { echo "aborted"; return 0; }
  fi

  # The secrets' folder must be invisible to the VM, which a share would make it.
  load_machine_shares || die "could not read the machine's shares"
  canon="$(cd "$RUNTIME_DIR" && pwd -P)"
  if under_share "$canon"; then
    die "the runtime folder $canon is inside a machine share, so the secrets cannot be kept there safely"
  fi

  echo "== backup"
  LAST_SNAPSHOT=""
  cmd_backup run
  [ -n "${LAST_SNAPSHOT:-}" ] || die "no snapshot was taken — nothing changed"
  snap="$BACKUP_DIR/$LAST_SNAPSHOT"
  found=""
  for v in $BACKUP_VOLS; do
    if snapshot_archive "$snap" "$v" >/dev/null; then found="$found $v"; fi
  done
  case " $found " in *" $VOL_DATA "*) ;; *) die "snapshot $LAST_SNAPSHOT has no $VOL_DATA — nothing changed" ;; esac

  build_required_shares
  machine_init_plan
  machine_init_args
  names="$(podman secret ls --format '{{.Name}}' 2>/dev/null | sort || true)"
  for n in $names; do count=$((count + 1)); done

  echo
  c_ylw "This deletes the podman machine '$MACHINE' and everything in it, and makes a new one:"
  printf '  %spodman machine init' "${INIT_PROVIDER:+CONTAINERS_MACHINE_PROVIDER=$INIT_PROVIDER }"
  printf ' %q' "${INIT_ARGS[@]}"; printf '\n'
  info "then restores snapshot $LAST_SNAPSHOT (${found# }), carries $count secret(s)"
  info "across, and runs up and doctor."
  if [ "$INIT_GUESSED" = 1 ]; then c_ylw "  could not measure the machine: those are default sizes"; fi
  read -r -p "Replace the machine? [y/N] " a
  [ "$a" = "y" ] || { echo "aborted — nothing changed (snapshot $LAST_SNAPSHOT kept)"; return 0; }

  echo "== secrets out"
  MR_DIR="$(umask 077 && mktemp -d "$RUNTIME_DIR/.machine-replace.XXXXXX")" || die "could not make a folder for the secrets"
  chmod 700 "$MR_DIR"
  trap machine_replace_cleanup EXIT
  trap 'exit 130' INT TERM HUP
  for n in $names; do
    case "$n" in */*|.*|'') die "unexpected secret name '$n' — nothing changed" ;; esac
    # The template prints one newline after the value; the sentinel keeps a value's own
    # trailing newlines, which command substitution would otherwise strip with it.
    v="$(podman secret inspect --showsecret --format '{{.SecretData}}' "$n" 2>/dev/null && printf x)" || true
    case "$v" in *x) ;; *) die "could not read secret $n — nothing changed" ;; esac
    v="${v%x}"; v="${v%$'\n'}"
    [ -n "$v" ] || c_ylw "  $n is empty"
    (umask 077 && printf '%s' "$v" > "$MR_DIR/$n") || die "could not write secret $n — nothing changed"
    got=$((got + 1))
  done
  v=""
  [ "$got" = "$count" ] || die "read $got of $count secrets — nothing changed"
  c_grn "  $got secret(s) kept in $MR_DIR"

  echo "== the machine"
  MR_KEEP=1
  cmd_down
  podman machine stop "$MACHINE" >/dev/null 2>&1 || true
  podman machine rm -f "$MACHINE" || die "podman machine rm failed"
  if [ -n "$INIT_PROVIDER" ]; then
    CONTAINERS_MACHINE_PROVIDER="$INIT_PROVIDER" podman machine init "${INIT_ARGS[@]}" || die "podman machine init failed"
  else
    podman machine init "${INIT_ARGS[@]}" || die "podman machine init failed"
  fi
  podman machine start "$MACHINE" || die "podman machine start failed"

  MACHINE_SHARES_READ=0
  load_machine_shares || die "could not read the new machine's shares"
  i=0
  while [ "$i" -lt "$REQ_SHARE_COUNT" ]; do
    if under_share "${REQ_SHARES[$i]}"; then c_grn "  shared: ${REQ_SHARES[$i]}"
    else c_red "  not shared: ${REQ_SHARES[$i]}"; bad=1; fi
    i=$((i + 1))
  done
  [ "$bad" = 0 ] || die "the new machine lacks a share"

  echo "== secrets in"
  for n in $names; do
    podman secret create "$n" "$MR_DIR/$n" >/dev/null || die "could not create secret $n"
  done
  MR_KEEP=0
  machine_replace_cleanup
  MR_DIR=""
  trap - EXIT INT TERM HUP
  c_grn "  $count secret(s) carried across; the folder is gone"

  echo "== restore $LAST_SNAPSHOT"
  restore_snapshot "$snap" "$found" || die "restore incomplete — run: amphoractl restore $LAST_SNAPSHOT"
  echo "== up"
  cmd_up
  echo "== doctor"
  cmd_doctor || c_ylw "doctor reported failures above"
  c_grn "machine replaced"
  # Sign-ins (auth.json) are kept out of snapshots on purpose (BACKUP_EXCLUDE).
  local signin=""
  if profiles_enabled; then
    for n in $(profile_names); do
      if [ -n "$(profile_oauth_of "$n" 2>/dev/null || true)" ]; then signin="$signin $n"; fi
    done
  fi
  for n in $signin; do
    info "sign-ins are not in snapshots — next: amphoractl profiles login $n"
  done
}
