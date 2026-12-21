# shellcheck shell=bash
# Hermes profiles served by the one gateway (etc/profiles/README.md): each a personality on its own
# model, reached through a Signal group of its own, a Matrix room of its own, or both.
# Sourced by bin/amphoractl, never run on its own; after settings.sh, signal.sh and
# matrix.sh, because it extends DATA_SHARED at load time and checks its groups against
# AMPHORA_SIGNAL_GROUPS.
#
# Off unless AMPHORA_PROFILES is set, with the Signal and email shape: unset, nothing here
# adds a mount, a secret, a config key or a container argument, and the stack is the one
# it was before profiles existed.
#
# What a profile is here (Hermes v0.23.6, read 2026-12-07):
#   - a home at /opt/data/profiles/<name>, created by upstream's own `hermes profile
#     create`, so it is a profile Hermes recognises and its bundled skills are seeded;
#   - a config.yaml rendered from etc/config.yaml, with only the blocks in
#     PROFILE_OVERRIDES replaced from etc/profiles/<name>/config.yaml. Everything that
#     makes this stack safe — disabled_toolsets, skills.disabled, docker_forward_env: [],
#     the mounts — is inherited, and cannot be overridden;
#   - its keys, read by a `secrets.command` helper from podman secrets mounted as files
#     at /run/secrets. A profile served by a multiplexing gateway never sees the process
#     environment (agent/secret_scope.py), and a key in its .env would sit in plain text
#     in hermes-data and in every snapshot;
#   - a route sending one Signal group to it, and one for its Matrix room
#     (AMPHORA_MATRIX_ROOMS), generated into the default profile's config between the
#     profiles markers. A room route covers every thread in the room. Direct messages, all
#     email and the main room stay on the default.

PROFILES="${AMPHORA_PROFILES:-}"     # space-separated name=<signal group id>, or name alone
PROFILES_DIR="$STACK_DIR/etc/profiles"
PROFILE_MARK_BEGIN="# >>> amphoractl:profiles"
PROFILE_MARK_END="# <<< amphoractl:profiles"

# The only top-level blocks a profile may set. Anything else would let a profile turn off
# what the base config turns off for a reason.
PROFILE_OVERRIDES="model fallback_providers auxiliary provider_routing"

# Upstream's reserved names, and `main`, which names the default profile's sessions.
PROFILE_RESERVED="default main hermes test tmp root sudo"

# Which key each provider authenticates with. A provider not listed is refused rather than
# guessed: a profile that quietly finds no key fails every turn. `custom` names its key
# itself, with key_env.
PROFILE_PROVIDER_KEYS="openrouter:OPENROUTER_API_KEY anthropic:ANTHROPIC_API_KEY claude-subscription-directsdk-experimental:CLAUDE_CODE_OAUTH_TOKEN"

# Providers that sign in rather than take a key: no podman secret, and a login kept in the
# profile's own auth.json, which Hermes refreshes there (hermes_cli/auth_codex.py). That
# is a live credential in the volume, so it is left out of snapshots (BACKUP_EXCLUDE) and
# a restore means signing in again: `amphoractl profiles login <name>`. Never anthropic,
# which is an API key. A Claude subscription goes through DirectSDK (below), whose login
# is a token, so it is a key here and not a sign-in.
PROFILE_OAUTH_PROVIDERS="openai-codex"

# Where the key files land in the hermes container. Not in the volume, not in a snapshot.
PROFILE_SECRET_DIR="/run/secrets"

# A Claude subscription, through Nous' DirectSDK plugin (the user's decision, 2026-12-07,
# made knowing Anthropic has not approved this route; etc/profiles/README.md). The plugin
# runs the official Claude Code CLI inside the hermes container as a model client: no
# tools (--tools ''), no session files, Hermes runs every tool in the sandbox. Its login is
# a `claude setup-token` token, CLAUDE_CODE_OAUTH_TOKEN, which the plugin reads through
# the profile's secret scope, so it is one more podman secret behind the secrets.command
# helper: nothing refreshes in the volume and nothing lands in a snapshot.
#
# Both halves are pinned by hash, fetched on the Mac, checked there, and copied into the
# data volume by a container with no network. Nothing is installed by a package manager
# and nothing runs an install script:
#   - the plugin, from hermes-official-plugins at one commit, into the profile's own
#     plugins/<dir>/, where v0.23.6 imports a kind: model-provider plugin for that home
#     alone (providers/__init__.py _scan_home_layer). No Python dependencies;
#   - Claude Code's native binary, from the npm registry's per-platform tarball for the
#     VM's CPU (the same file npm would pick), into $DATA_ROOT/amphora, which no sandbox
#     mounts. Opus 5.5 needs 2.1.280+ (Sonnet 5.5 2.1.284+). Snapshots leave it out; `up` puts it back.
#     Hermes finds it by CLAUDE_SUBSCRIPTION_DIRECTSDK_COMMAND, read from the process
#     environment (hermes_cli/auth_external_process.py).
# `up` and doctor check every installed file against these hashes, and any other file in
# the plugin folder counts as tampering: a stray module or .pyc could load in place of a
# checked one. An upgrade of either is a commit here, like HERMES_PIN.
DIRECTSDK_PROVIDER="claude-subscription-directsdk-experimental"
DIRECTSDK_DIR="claude-subscription-directsdk"
DIRECTSDK_COMMIT="29d4315d151fed9cd4c8c4e196f3dc5007ad4167"   # plugin 0.5.6, read 2026-12-21
DIRECTSDK_URL="https://raw.githubusercontent.com/NousResearch/hermes-official-plugins/$DIRECTSDK_COMMIT/$DIRECTSDK_DIR"
DIRECTSDK_FILES="
plugin.yaml:ca873b0efa8552fbaa1e259f9fe7d1a3a4c310aa6c24eb4f3ae7a120980eb726
LICENSE:f26e906c042707a257816cf8a0396556b596be540b8add290132b8d72c080d60
__init__.py:48fdb3aceeba47e43b1afc1a06dd076e7232ad76a1f8a07402f45fe8848aa45d
admission.py:7dd3934ba9606700211a9695c6150870affe9712accc193d74222dd5a5ff5afb
concurrency.py:bf8085bc39432c783c7f38ba163161c77f92f9a8e163754b9a381d8be82aa1b4
directsdk.py:5f03c97c5c6a12e54c991b534e5afdfb03e1ceb3eb1b4d4d12b474f246ddc4d9
directsdk_setup.py:ef1f776df02297c3a079606dfeea95fbeade7f5c2422446db77767d726ebc962
extra_usage.py:102e9baeab8ca1cfb67f25170aca87057981325fe8e6eb69411092080db5a0f2
inert_mcp.py:bf20a09b2358600981b115c32845ec24722cb66adfc18d247d1c35ed999a0e0a
login_pool.py:d1fc8bf428f1f257321e2c83ceea96cbc5f996cb531f8c4511e3d4ed753f2508
model_catalog.py:cff1d1ccdad952ca22b5c7f5ead941fa38c68ef5dfbbb1089c08ebb0f52ffcaf
process_tree.py:a81a27b7d70cdb6de667ba3670fb648559db565dc8eb8f90a3b4b2edeac5b2d9
"
CLAUDE_CODE_PIN="2.1.332"                                       # npm stable, 2026-12-07
# Per VM CPU: the registry tarball's sha256, then the binary's inside it. The tarballs
# matched the registry's own sha512 integrity when recorded.
claude_code_hashes() {
  case "$1" in
    arm64) echo "171a15f1192f411094f606a6602d11617e20d69984733ded2a79e85d9f5cc236 50c305fcb8912851ce774429131d94ed6f84edbe3d8d0ed7a59dade5d893acc0" ;;
    x64)   echo "1c89f2f1e0bee93742cff8de9181fc07c702ce0651f1492bb3b97487d3a84af1 a2df1f41bb00250992926420d0063f89b127cb81abdd284dbefb80c50ff1d026" ;;
    *)     return 1 ;;
  esac
}
CLAUDE_CODE_PREFIX="$DATA_ROOT/amphora/claude-code"
CLAUDE_CODE_BIN="$CLAUDE_CODE_PREFIX/bin/claude"

profiles_enabled() { [ -n "$PROFILES" ]; }

# Upstream's grammar (hermes_constants.PROFILE_ID_RE: ^[a-z0-9][a-z0-9_-]{0,63}$), less
# the reserved names. Classes rather than ranges: a-z in a bracket can match capitals in
# some locales.
profile_name_ok() {
  case "$1" in
    ''|[!a-z0-9]*|*[![:lower:][:digit:]_-]*) return 1 ;;
  esac
  [ "${#1}" -le 64 ] || return 1
  case " $PROFILE_RESERVED " in *" $1 "*) return 1 ;; esac
  return 0
}

profile_names() {
  local e
  for e in $PROFILES; do printf '%s\n' "${e%%=*}"; done
}

# The bare group id for a profile; group:<id> is accepted in the setting too. 1 for a
# profile listed without one, which Matrix alone reaches.
profile_group() {
  local e g
  for e in $PROFILES; do
    [ "${e%%=*}" = "$1" ] || continue
    case "$e" in *=*) ;; *) return 1 ;; esac
    g="${e#*=}"
    printf '%s' "${g#group:}"
    return 0
  done
  return 1
}

# A podman secret is named after the variable it carries, lower-cased: openrouter_api_key
# is the one `secrets set` already stores for the default profile.
profile_secret_of() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# Each profile's shared state, at the same paths in dind as in Hermes. A satellite's
# sandbox asks for its own home's skills and caches (terminal_backends/credential_files.py
# roots them at the turn's HERMES_HOME), and anything dind does not have arrives empty.
# Only names that pass the grammar get here; profiles_check reports the rest.
_profile_shared=""
for _e in $PROFILES; do
  _n="${_e%%=*}"
  profile_name_ok "$_n" || continue
  for _p in $DATA_SHARED; do _profile_shared="$_profile_shared profiles/$_n/$_p"; done
done
DATA_SHARED="$DATA_SHARED$_profile_shared"
unset _profile_shared _e _n _p

# Top-level keys of a YAML file, one per line. A line at column 0 that is neither a key,
# a comment nor blank prints as "-" (not "?", which an unquoted for would glob), and the
# caller refuses it.
yaml_top_keys() {
  awk '
    /^[[:space:]]*$/ || /^#/ { next }
    /^[A-Za-z_][A-Za-z0-9_]*:/ { k = $0; sub(/:.*/, "", k); print k; next }
    /^[^[:space:]]/ { print "-" }' "$1"
}

# etc/config.yaml with the profile's blocks replaced: $1 profile, $2 base, $3 dest. A
# block runs from its top-level key to the next; comments go with the block they sit in.
profile_merge() {
  local n="$1" base="$2" dest="$3" over keys line key skip=0
  over="$PROFILES_DIR/$n/config.yaml"
  keys=" $(yaml_top_keys "$over" | tr '\n' ' ') "
  : > "$dest"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      [A-Za-z_]*:*)
        key="${line%%:*}"
        case "$keys" in *" $key "*) skip=1 ;; *) skip=0 ;; esac ;;
    esac
    if [ "$skip" -eq 0 ]; then printf '%s\n' "$line" >> "$dest"; fi
  done < "$base"
  {
    printf '\n# ------------------------------------------- profile %s ----\n' "$n"
    printf '# From etc/profiles/%s/config.yaml; everything above is etc/config.yaml.\n' "$n"
    cat "$over"
    printf '\n'
  } >> "$dest"
}

# The variables a merged config authenticates with, one per line. 1, saying why, when a
# provider is one amphoractl cannot supply a key for.
profile_keys_of() {
  local f="$1" p k pair found bad=0 out="" nkey=0
  for p in $(sed -n "s/^[[:space:]]*-\{0,1\}[[:space:]]*provider:[[:space:]]*[\"']\{0,1\}\([A-Za-z0-9_-]*\).*/\1/p" "$f" | sort -u); do
    [ "$p" = custom ] && continue
    case " $PROFILE_OAUTH_PROVIDERS " in *" $p "*) continue ;; esac
    found=""
    for pair in $PROFILE_PROVIDER_KEYS; do
      [ "${pair%%:*}" = "$p" ] && found="${pair#*:}"
    done
    if [ -n "$found" ]; then
      out="$out $found"
    else
      c_red "  profiles: provider '$p' — no key known for it (PROFILE_PROVIDER_KEYS in lib/profiles.sh)" >&2
      bad=1
    fi
  done
  # A custom endpoint names its key. Only *_API_KEY: this is a list of files to mount
  # into Hermes, and it must not become a way to ask for any secret in the store.
  for k in $(sed -n "s/^[[:space:]]*key_env:[[:space:]]*[\"']\{0,1\}\([A-Za-z0-9_]*\).*/\1/p" "$f" | sort -u); do
    case "$k" in
      [A-Z]*_API_KEY) case "$k" in *[!A-Z0-9_]*) bad=1 ;; *) out="$out $k"; nkey=1 ;; esac ;;
      *) c_red "  profiles: key_env '$k' — must be an upper-case *_API_KEY name" >&2; bad=1 ;;
    esac
  done
  if grep -Eq "^[[:space:]]*-?[[:space:]]*provider:[[:space:]]*[\"']?custom" "$f" && [ "$nkey" = 0 ]; then
    c_red "  profiles: a custom provider without key_env — it would have no key" >&2
    bad=1
  fi
  printf '%s\n' $out | sed '/^$/d' | sort -u
  return $bad
}

profile_keys() {
  local n="$1" tmp rc=0
  tmp="${TMPDIR:-/tmp}/amphoractl-profile-keys.$$.yaml"
  profile_merge "$n" "$STACK_DIR/etc/config.yaml" "$tmp"
  profile_keys_of "$tmp" || rc=1
  rm -f "$tmp"
  return $rc
}

# The sign-in providers a profile's merged config names, one per line.
profile_oauth_of() {
  local n="$1" tmp p
  tmp="${TMPDIR:-/tmp}/amphoractl-profile-oauth.$$.yaml"
  profile_merge "$n" "$STACK_DIR/etc/config.yaml" "$tmp"
  for p in $(sed -n "s/^[[:space:]]*-\{0,1\}[[:space:]]*provider:[[:space:]]*[\"']\{0,1\}\([A-Za-z0-9_-]*\).*/\1/p" "$tmp" | sort -u); do
    case " $PROFILE_OAUTH_PROVIDERS " in *" $p "*) printf '%s\n' "$p" ;; esac
  done
  rm -f "$tmp"
}

# `amphoractl profiles login <name>`: the profile's own sign-in, by device code (a URL
# and a code to enter in a browser anywhere), run as Hermes' user so the gateway can read
# and refresh what it writes. -p is what makes it the profile's grant: a bare `hermes
# auth` signs in the default profile, whose logins every profile can fall back to.
cmd_profiles() {
  local sub="${1:-}" n="${2:-}" p
  case "$sub" in
    login) ;;
    *) die "usage: amphoractl profiles login <name>" ;;
  esac
  profiles_enabled || die "AMPHORA_PROFILES is not set"
  [ -n "$n" ] || die "usage: amphoractl profiles login <name>"
  case " $(profile_names | tr '\n' ' ') " in
    *" $n "*) ;;
    *) die "'$n' is not in AMPHORA_PROFILES" ;;
  esac
  p="$(profile_oauth_of "$n" | head -1)"
  [ -n "$p" ] || die "$n signs in with a key, not a login — amphoractl secrets set"
  running "$C_HERMES" || die "hermes is not running — amphoractl up"
  podman exec "$C_HERMES" test -d "$DATA_ROOT/profiles/$n" </dev/null >/dev/null 2>&1 \
    || die "profile $n does not exist yet — amphoractl up creates it"
  info "signing $n in to $p: open the URL it prints, on any device, and enter the code"
  podman exec -it --user "$HERMES_DATA_UID:$HERMES_DATA_UID" "$C_HERMES" \
    hermes -p "$n" auth add "$p" \
    || die "sign-in did not complete"
  c_grn "$n signed in — the gateway picks it up on its next turn"
}

# `chat [profile]`: an interactive Hermes session, on the default profile or a named one.
# A named one runs as Hermes' own user, as `profiles login` does, so what it writes into the
# profile's folder stays readable by the gateway.
cmd_chat() {
  local n="${1:-}"
  [ $# -le 1 ] || die "usage: amphoractl chat [profile]"
  if [ -z "$n" ] || [ "$n" = "main" ] || [ "$n" = "default" ]; then
    exec podman exec -it "$C_HERMES" hermes
  fi
  profiles_enabled || die "AMPHORA_PROFILES is not set — plain amphoractl chat opens the default profile"
  case " $(profile_names | tr '\n' ' ') " in
    *" $n "*) ;;
    *) die "'$n' is not in AMPHORA_PROFILES (profiles: $(profile_names | tr '\n' ' ' | sed 's/ $//'))" ;;
  esac
  running "$C_HERMES" || die "hermes is not running — amphoractl up"
  podman exec "$C_HERMES" test -d "$DATA_ROOT/profiles/$n" </dev/null >/dev/null 2>&1 \
    || die "profile $n does not exist yet — amphoractl up creates it"
  exec podman exec -it --user "$HERMES_DATA_UID:$HERMES_DATA_UID" "$C_HERMES" hermes -p "$n"
}

# Every podman secret some profile needs, one per line.
profile_secret_names() {
  local n k
  for n in $(profile_names); do
    for k in $(profile_keys "$n" 2>/dev/null); do profile_secret_of "$k"; printf '\n'; done
  done | sort -u
}

# A profile is on when every key it needs is in podman's store. Keys are optional: a
# profile whose key was never stored is left off (not created, not routed, no key
# mounted) and the rest of the stack goes ahead. A sign-in provider needs no key here,
# so a profile using one is on as soon as its other keys are; doctor says if it has not
# signed in.
profile_ready() {
  local k
  for k in $(profile_keys "$1" 2>/dev/null); do
    secret_exists "$(profile_secret_of "$k")" || return 1
  done
}

# The configured profiles that are on, one per line.
profile_ready_names() {
  local n
  for n in $(profile_names); do profile_ready "$n" && printf '%s\n' "$n"; done
  return 0
}

# What a profile that is off is missing, for messages: "anthropic_api_key".
profile_missing() {
  local k s out=""
  for k in $(profile_keys "$1" 2>/dev/null); do
    s="$(profile_secret_of "$k")"
    secret_exists "$s" || out="$out $s"
  done
  printf '%s' "${out# }"
}

# Everything that can be checked without the engine. Prints what is wrong; 1 if anything is.
profiles_check() {
  profiles_enabled || return 0
  local bad=0 e n g f k seen_n=" " seen_g=" "
  if ! signal_enabled && ! matrix_enabled; then
    c_red "  profiles: AMPHORA_PROFILES needs Signal or Matrix — a profile is reached through a Signal group or a Matrix room"
    return 1
  fi
  if ! grep -qF "$PROFILE_MARK_BEGIN" "$STACK_DIR/etc/config.yaml" \
     || ! grep -qF "$PROFILE_MARK_END" "$STACK_DIR/etc/config.yaml"; then
    c_red "  profiles: no '$PROFILE_MARK_BEGIN' block in etc/config.yaml — nowhere to put the routes"
    bad=1
  fi
  for e in $PROFILES; do
    # Not a `*=` pattern: a base64 group id ends in = itself.
    case "$e" in
      *=*) if [ -z "${e#*=}" ]; then
             c_red "  profiles: '$e' in AMPHORA_PROFILES is not name=<group id>, or the name alone"; bad=1; continue
           fi ;;
    esac
    n="${e%%=*}"
    if ! profile_name_ok "$n"; then
      c_red "  profiles: '$n' is not a usable name (a-z, 0-9, _ and -, first a letter or digit; not $PROFILE_RESERVED)"
      bad=1; continue
    fi
    case "$seen_n" in *" $n "*) c_red "  profiles: '$n' is listed twice"; bad=1 ;; esac
    seen_n="$seen_n$n "
    case "$e" in
      *=*)
        g="${e#*=}"; g="${g#group:}"
        if ! signal_enabled; then
          c_red "  profiles: $n names a Signal group, and Signal is off"; bad=1
        fi
        # Base64 as signal-cli prints it. Anything else could not be a group, and the id is
        # written into config.yaml inside double quotes.
        case "$g" in
          ''|*[!A-Za-z0-9+/=_-]*) c_red "  profiles: $n — '$g' is not a Signal group id"; bad=1; continue ;;
        esac
        case "$seen_g" in *" $g "*) c_red "  profiles: two profiles share one group — a route can name only one"; bad=1 ;; esac
        seen_g="$seen_g$g "
        case ",$SIGNAL_GROUPS," in
          *",$g,"*) ;;
          *) c_red "  profiles: $n's group is not in AMPHORA_SIGNAL_GROUPS — the adapter would drop its messages before routing"; bad=1 ;;
        esac ;;
      *)
        # Listed without a group: only a Matrix room can reach it.
        if ! matrix_enabled; then
          c_red "  profiles: $n has no Signal group and Matrix is off — nothing would reach it"; bad=1
        fi ;;
    esac
    f="$PROFILES_DIR/$n/config.yaml"
    if [ ! -f "$f" ]; then
      c_red "  profiles: no etc/profiles/$n/config.yaml (etc/profiles/README.md)"
      bad=1; continue
    fi
    for k in $(yaml_top_keys "$f"); do
      case " $PROFILE_OVERRIDES " in
        *" $k "*) ;;
        -) c_red "  profiles: etc/profiles/$n/config.yaml has a column-0 line that is not a key"; bad=1 ;;
        *) c_red "  profiles: etc/profiles/$n/config.yaml sets '$k' — only $PROFILE_OVERRIDES may differ"; bad=1 ;;
      esac
    done
    if grep -q 'SET-ME' "$f"; then
      c_red "  profiles: etc/profiles/$n/config.yaml still has a SET-ME placeholder"; bad=1
    fi
    # A key in a file that is pushed into the volume is a key in every snapshot.
    if grep -Eq '^[[:space:]]*-?[[:space:]]*(api_key|key_cmd|token)[[:space:]]*:' "$f"; then
      c_red "  profiles: etc/profiles/$n/config.yaml holds a credential — keys are podman secrets (amphoractl secrets set)"
      bad=1
    fi
    profile_keys "$n" >/dev/null || bad=1
  done
  return $bad
}

# profiles_check, and a notice for each profile left off for want of a key. Run before
# anything is removed: profile_secret_args runs in a command substitution, where a die
# would only end the subshell.
profiles_ready() {
  profiles_enabled || return 0
  profiles_check || return 1
  local n
  for n in $(profile_names); do
    profile_ready "$n" && continue
    c_ylw "  profile $n is off: no $(profile_missing "$n") — amphoractl secrets set to turn it on"
  done
  return 0
}

# One read-only file per needed key, readable by Hermes' user alone. Callers ran profiles_ready.
profile_secret_args() {
  profiles_enabled || return 0
  local s n k
  for s in $(for n in $(profile_ready_names); do
               for k in $(profile_keys "$n" 2>/dev/null); do profile_secret_of "$k"; printf '\n'; done
             done | sort -u); do
    printf -- '--secret\n%s,type=mount,target=%s,uid=%s,gid=%s,mode=0400\n' \
      "$s" "$s" "$HERMES_DATA_UID" "$HERMES_DATA_UID"
  done
}

# The default profile's half: multiplexing explicit, and one route per profile. Explicit
# true matters: unset, Hermes decides at boot and writes the answer into this file
# (hermes_cli/gateway_multiplex_mode.py, persist_resolved_default), which `config push`
# owns. Top-level keys, which win over the same keys under gateway: (gateway/config_loader.py).
profiles_block() {
  profiles_enabled || return 0
  local n g r routes=""
  printf '# GENERATED by `amphoractl config push` from AMPHORA_PROFILES and AMPHORA_MATRIX_ROOMS — edits are discarded.\n'
  printf 'multiplex_profiles: true\n'
  # A profile that is off has no route: its group's and its room's messages go to the
  # default profile. A Matrix room route matches the room and, through parent_chat_id,
  # every thread in it (gateway/profile_routing.py), which is how a topic stays with the
  # profile whose room it was started in.
  for n in $(profile_ready_names); do
    if g="$(profile_group "$n")"; then
      routes="$routes  - name: $n
    platform: signal
    chat_id: \"group:$g\"
    profile: $n
"
    fi
    if matrix_ready && r="$(matrix_room "$n")"; then
      routes="$routes  - name: $n-matrix
    platform: matrix
    chat_id: \"$r\"
    profile: $n
"
    fi
  done
  if [ -z "$routes" ]; then printf 'profile_routes: []\n'; return 0; fi
  printf 'profile_routes:\n%s' "$routes"
}

# The helper Hermes runs to read a profile's keys (agent/secret_sources/command.py): it
# prints KEY=VALUE lines, and set -e makes a missing file a failed helper rather than an
# empty key. YAML single quotes, so nothing in it may contain one.
profile_secrets_block() {
  local keys="$1" k pairs=""
  for k in $keys; do pairs="$pairs $k:$(profile_secret_of "$k")"; done
  printf '\n# GENERATED: the keys, from podman secrets mounted at %s. Never in this file.\n' "$PROFILE_SECRET_DIR"
  printf 'secrets:\n  command:\n    enabled: true\n'
  printf '    command: '\''set -e; for p in%s; do v=$(/bin/cat "%s/${p#*:}"); printf "%%s=%%s\\n" "${p%%%%:*}" "$v"; done'\''\n' \
    "$pairs" "$PROFILE_SECRET_DIR"
}

# The config a profile runs on: $1 profile, $2 dest.
render_profile_config() {
  local n="$1" dest="$2" base keys rc=0
  base="${TMPDIR:-/tmp}/amphoractl-profile-base.$$.yaml"
  render_config "$base" "$n" || { rm -f "$base"; return 1; }
  profile_merge "$n" "$base" "$dest"
  rm -f "$base"
  keys="$(profile_keys_of "$dest" | tr '\n' ' ')" || rc=1
  [ "$rc" -eq 0 ] || return 1
  profile_secrets_block "$keys" >> "$dest"
}

# The profiles that are on and run on DirectSDK, one per line.
directsdk_profiles() {
  local n tmp
  for n in $(profile_ready_names); do
    tmp="${TMPDIR:-/tmp}/amphoractl-profile-dsdk.$$.yaml"
    profile_merge "$n" "$STACK_DIR/etc/config.yaml" "$tmp"
    if grep -Eq "^[[:space:]]*-?[[:space:]]*provider:[[:space:]]*[\"']?$DIRECTSDK_PROVIDER" "$tmp"; then
      printf '%s\n' "$n"
    fi
    rm -f "$tmp"
  done
  return 0
}

# For start_hermes: where Hermes finds Claude Code, when a profile needs it.
directsdk_args() {
  [ -n "$(directsdk_profiles)" ] || return 0
  printf -- '-e\nCLAUDE_SUBSCRIPTION_DIRECTSDK_COMMAND=%s\n' "$CLAUDE_CODE_BIN"
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}

# The VM's CPU in the registry's naming, or nothing.
directsdk_arch() {
  case "$(podman info --format '{{.Host.Arch}}' 2>/dev/null)" in
    arm64|aarch64) echo arm64 ;;
    amd64|x86_64)  echo x64 ;;
    *) return 1 ;;
  esac
}

# A shell script, run inside a container that has the data volume at $DATA_ROOT, that
# prints BIN when Claude Code is not the pinned binary and "PLUGIN <name>" for each
# profile whose plugin folder is not exactly the pinned files. Arguments: the binary's
# hash, then the profile names. Shared by `up` (to fetch only what is needed) and doctor.
# shellcheck disable=SC2016
DIRECTSDK_STATE_SH='
bh="$1"; shift
[ "$(sha256sum "'"$CLAUDE_CODE_BIN"'" 2>/dev/null | cut -d" " -f1)" = "$bh" ] || echo BIN
names=""; for fh in '"$(printf '%s' "$DIRECTSDK_FILES" | tr '\n' ' ')"'; do names="$names ${fh%%:*}"; done
for n; do
  p="'"$DATA_ROOT"'/profiles/$n/plugins/'"$DIRECTSDK_DIR"'"; ok=1
  [ -d "$p" ] && [ ! -L "$p" ] || ok=0
  for fh in '"$(printf '%s' "$DIRECTSDK_FILES" | tr '\n' ' ')"'; do
    f="${fh%%:*}"; h="${fh#*:}"
    if [ ! -f "$p/$f" ] || [ -L "$p/$f" ] || [ "$(sha256sum "$p/$f" | cut -d" " -f1)" != "$h" ]; then ok=0; fi
  done
  for e in "$p"/* "$p"/.[!.]* "$p"/..?*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    case " $names " in *" ${e##*/} "*) ;; *) ok=0 ;; esac
  done
  [ "$ok" = 1 ] || echo "PLUGIN $n"
done'

# What ensure_directsdk would fetch, one line each (BIN, PLUGIN <name>); empty when all is
# current. $1 the VM's CPU, then the profiles. Run on the volume with no network.
directsdk_state() {
  local arch="$1" bh; shift
  bh="$(claude_code_hashes "$arch" | cut -d' ' -f2)"
  podman run --rm --network none \
    --user "$HERMES_DATA_UID:$HERMES_DATA_UID" \
    --security-opt "label=level:$MCS_HERMES" \
    --entrypoint sh \
    -v "$VOL_DATA:$DATA_ROOT" \
    "$IMG_HERMES" -c "$DIRECTSDK_STATE_SH" _ "$bh" "$@"
}

# Puts the pinned plugin into each DirectSDK profile and the pinned Claude Code into the
# volume, fetching only what is missing or does not match its hash. Run by `up` after
# ensure_profiles. A failure is reported and does not stop `up`: the rest of the stack
# does not need Claude, and the Claude profile then answers with the plugin's own
# install hint.
ensure_directsdk() {
  local profs arch need fix="" n stage f want got rc=0 out pkg bin
  profs="$(directsdk_profiles | tr '\n' ' ')"
  [ -n "${profs// /}" ] || return 0
  if ! arch="$(directsdk_arch)"; then
    c_red "  DirectSDK: the VM's CPU is neither arm64 nor x86_64 — no Claude Code for it"
    c_ylw "  DirectSDK is not ready; the rest of the stack goes ahead — amphoractl doctor"
    return 0
  fi
  # shellcheck disable=SC2086
  if ! need="$(directsdk_state "$arch" $profs 2>&1)"; then
    c_red "  DirectSDK: could not read what is installed: $need"
    c_ylw "  DirectSDK is not ready; the rest of the stack goes ahead — amphoractl doctor"
    return 0
  fi
  [ -n "$need" ] || return 0
  stage="$(mktemp -d "${TMPDIR:-/tmp}/amphoractl-dsdk.XXXXXX")"

  # The plugin, for the profiles whose folder is not exactly the pinned files.
  fix="$(printf '%s\n' "$need" | sed -n 's/^PLUGIN //p' | tr '\n' ' ')"
  if [ -n "${fix// /}" ]; then
    mkdir "$stage/$DIRECTSDK_DIR"
    for f in $DIRECTSDK_FILES; do
      want="${f#*:}"; f="${f%%:*}"
      if ! curl -fsSL --proto '=https' "$DIRECTSDK_URL/$f" -o "$stage/$DIRECTSDK_DIR/$f"; then
        c_red "  DirectSDK: could not fetch $f"; rc=1; break
      fi
      got="$(sha256_of "$stage/$DIRECTSDK_DIR/$f")"
      if [ "$got" != "$want" ]; then
        c_red "  DirectSDK: $f does not match its pinned hash — not installed"; rc=1; break
      fi
    done
    if [ "$rc" = 0 ]; then
      chmod 0644 "$stage/$DIRECTSDK_DIR"/*
      chmod 0755 "$stage/$DIRECTSDK_DIR"
      # Into a new folder, then renamed over the old one, so a half-written plugin never
      # loads. COPYFILE_DISABLE: macOS tar would otherwise add a ._ file per file.
      # shellcheck disable=SC2016,SC2086
      if ! out="$(COPYFILE_DISABLE=1 tar -C "$stage" -cf - "$DIRECTSDK_DIR" | podman run --rm -i --network none \
          --user "$HERMES_DATA_UID:$HERMES_DATA_UID" \
          --security-opt "label=level:$MCS_HERMES" \
          --entrypoint sh \
          -v "$VOL_DATA:$DATA_ROOT" \
          "$IMG_HERMES" -c '
            d="$1"; root="$2"; shift 2; t="$(mktemp -d)" || exit 1; tar -C "$t" -xf - || exit 1
            for n; do
              p="$root/profiles/$n/plugins"
              mkdir -p "$p" || exit 1
              rm -rf "$p/.$d.new"; cp -R "$t/$d" "$p/.$d.new" || exit 1
              rm -rf "$p/$d"; mv "$p/.$d.new" "$p/$d" || exit 1
            done' _ "$DIRECTSDK_DIR" "$DATA_ROOT" $fix 2>&1)"; then
        c_red "  DirectSDK: could not install the plugin:"; printf '%s\n' "$out" | sed 's/^/    /' >&2
        rc=1
      else
        c_grn "  DirectSDK plugin ${DIRECTSDK_COMMIT%"${DIRECTSDK_COMMIT#???????}"} installed in:$(printf ' %s' $fix)"
      fi
    fi
  fi

  # Claude Code: the registry's tarball for this CPU (~180 MB), checked, then only the
  # binary inside it, checked again here and once more after the copy.
  case "$need" in *BIN*)
    pkg="$(claude_code_hashes "$arch" | cut -d' ' -f1)"
    bin="$(claude_code_hashes "$arch" | cut -d' ' -f2)"
    echo "  fetching Claude Code $CLAUDE_CODE_PIN for linux-$arch"
    if ! curl -fsSL --proto '=https' -o "$stage/cc.tgz" \
        "https://registry.npmjs.org/@anthropic-ai/claude-code-linux-$arch/-/claude-code-linux-$arch-$CLAUDE_CODE_PIN.tgz"; then
      c_red "  DirectSDK: could not fetch Claude Code"; rc=1
    elif [ "$(sha256_of "$stage/cc.tgz")" != "$pkg" ]; then
      c_red "  DirectSDK: Claude Code's package does not match its pinned hash — not installed"; rc=1
    elif ! tar -xzf "$stage/cc.tgz" -C "$stage" package/claude \
        || [ "$(sha256_of "$stage/package/claude")" != "$bin" ]; then
      c_red "  DirectSDK: Claude Code's binary does not match its pinned hash — not installed"; rc=1
    # shellcheck disable=SC2016
    elif ! out="$(podman run --rm -i --network none \
        --user "$HERMES_DATA_UID:$HERMES_DATA_UID" \
        --security-opt "label=level:$MCS_HERMES" \
        --entrypoint sh \
        -v "$VOL_DATA:$DATA_ROOT" \
        "$IMG_HERMES" -c '
          pre="$1"; h="$2"
          rm -rf "$pre.new"; mkdir -p "$pre.new/bin" || exit 1
          cat > "$pre.new/bin/claude" || exit 1
          [ "$(sha256sum "$pre.new/bin/claude" | cut -d" " -f1)" = "$h" ] || { echo "changed in the copy"; exit 1; }
          chmod 0755 "$pre.new/bin/claude"
          rm -rf "$pre"; mv "$pre.new" "$pre"' _ "$CLAUDE_CODE_PREFIX" "$bin" < "$stage/package/claude" 2>&1)"; then
      c_red "  DirectSDK: could not install Claude Code:"; printf '%s\n' "$out" | sed 's/^/    /' >&2
      rc=1
    else
      c_grn "  Claude Code $CLAUDE_CODE_PIN installed (linux-$arch)"
    fi ;;
  esac
  rm -rf "$stage"
  [ "$rc" = 0 ] || c_ylw "  DirectSDK is not ready; the rest of the stack goes ahead — amphoractl doctor"
  return 0
}

# Creates any configured profile Hermes does not have yet, with upstream's own command so
# the result is a profile Hermes recognises, its bundled skills seeded. It has to happen
# before start_dind: dind's subpath mounts need the folders to exist, and `profile create`
# refuses a folder that exists without one of its identity files and will not remove it.
#
# A one-shot container on the data volume rather than an exec, so a stopped Hermes is no
# obstacle: Hermes' user, the pinned MCS level (what it writes, the gateway can read), no
# network, and the CLI called directly — the image's entrypoint is s6, which chowns and
# reseeds /opt/data on the way up. --no-credentials: nothing is copied from the default
# profile. Upstream still lets a profile read the default's auth.json logins for a
# provider it has none of; the default has none here, since every key is process env.
ensure_profiles() {
  profiles_enabled || return 0
  local out line
  # shellcheck disable=SC2016
  if ! out="$(podman run --rm --network none \
      --user "$HERMES_DATA_UID:$HERMES_DATA_UID" \
      --security-opt "label=level:$MCS_HERMES" \
      --entrypoint sh \
      -e HERMES_HOME="$DATA_ROOT" \
      -v "$VOL_DATA:$DATA_ROOT" \
      "$IMG_HERMES" -c '
        for n; do
          d="$HERMES_HOME/profiles/$n"
          for m in config.yaml .env SOUL.md profile.yaml auth.json state.db; do
            if [ -e "$d/$m" ] || [ -L "$d/$m" ]; then continue 2; fi
          done
          if ! hermes profile create "$n" --no-credentials --no-alias >/tmp/create.log 2>&1; then
            echo "FAILED $n"; sed "s/^/    /" /tmp/create.log; exit 1
          fi
          echo "CREATED $n"
        done' _ $(profile_ready_names) 2>&1)"; then
    c_red "  could not create a profile:"
    printf '%s\n' "$out" | grep -v '^CREATED ' >&2 || true
    return 1
  fi
  printf '%s\n' "$out" | while IFS= read -r line; do
    case "$line" in CREATED\ *) c_grn "  profile ${line#CREATED } created" ;; esac
  done
}

# Each profile's config, and its SOUL.md if the checkout has one. A profile Hermes does
# not have yet is skipped with a warning: only `up` can create it, because dind needs
# its folders.
push_profiles() {
  profiles_enabled || return 0
  local n staged soul pushed=""
  for n in $(profile_names); do
    if ! podman exec "$C_HERMES" test -d "$DATA_ROOT/profiles/$n" >/dev/null 2>&1; then
      c_ylw "  profile $n does not exist yet — amphoractl up creates it"
      continue
    fi
    staged="${TMPDIR:-/tmp}/amphoractl-profile-$n.$$.yaml"
    if ! render_profile_config "$n" "$staged"; then
      rm -f "$staged"
      c_red "  profile $n: config not rendered — nothing pushed for it"
      return 1
    fi
    podman cp "$staged" "$C_HERMES:$DATA_ROOT/profiles/$n/config.yaml"
    rm -f "$staged"
    podman exec --user root "$C_HERMES" chown "$HERMES_DATA_UID:$HERMES_DATA_UID" "$DATA_ROOT/profiles/$n/config.yaml"
    soul="$PROFILES_DIR/$n/SOUL.md"
    if [ -f "$soul" ]; then
      podman cp "$soul" "$C_HERMES:$DATA_ROOT/profiles/$n/SOUL.md"
      podman exec --user root "$C_HERMES" chown "$HERMES_DATA_UID:$HERMES_DATA_UID" "$DATA_ROOT/profiles/$n/SOUL.md"
    fi
    pushed="$pushed $n"
  done
  if [ -n "$pushed" ]; then c_grn "  profile config pushed:$pushed"; fi
}

# Each key a profile needs, beyond the OpenRouter one. Every profile key is optional, and
# a profile without its keys is simply off; anything too short to be a key is refused
# rather than stored.
# Ask for one profile key and store it. $2 is "stored" when one is already there (Enter
# keeps it, - removes it) or "missing" (Enter skips it). 0 when something changed.
profile_key_ask() {
  local s="$1" how="$2" k key
  k="$(printf '%s' "$s" | tr '[:lower:]' '[:upper:]')"
  if [ "$how" = stored ]; then
    read -r -s -p "$k for profiles (Enter keeps the stored one, - removes it): " key; echo
    [ -n "$key" ] || return 1
    if [ "$key" = "-" ]; then
      podman secret rm "$s" >/dev/null
      info "  $s removed; the profiles that need it go off at the next up"
      return 0
    fi
  else
    read -r -s -p "$k for profiles (Enter to skip; the profiles that need it stay off): " key; echo
    [ -n "$key" ] || { info "  $s skipped"; return 1; }
  fi
  # A Console API key bills the API, not the plan; the plugin refuses it at every turn.
  if [ "$s" = claude_code_oauth_token ]; then
    case "$key" in
      sk-ant-api*) c_ylw "  $s: that is an API key — the token comes from 'claude setup-token'"; unset key; return 1 ;;
    esac
  fi
  # A placeholder ("n/a") would switch the profile on with a key its provider rejects.
  case "$key" in
    *[[:space:]]*) c_ylw "  $s: contains whitespace — not stored"; unset key; return 1 ;;
  esac
  if [ "${#key}" -lt 20 ]; then
    c_ylw "  $s: too short for an API key — not stored"; unset key; return 1
  fi
  printf '%s' "$key" | podman secret create --replace "$s" - >/dev/null
  unset key
  return 0
}

# The keys the profiles need beyond OpenRouter's, one per line, and those of them not stored.
profile_key_names() { profile_secret_names | grep -v '^openrouter_api_key$' || true; }
profile_keys_missing() {
  local s
  for s in $(profile_key_names); do secret_exists "$s" || printf '%s\n' "$s"; done
}

# $1: missing (ask only for keys not stored; `secrets set`) or all (every key, Enter
# keeping each; `secrets set profiles`, kept as an alias for one release).
profile_secrets_set() {
  profiles_enabled || die "AMPHORA_PROFILES is not set — nothing needs a key"
  profiles_check || die "fix AMPHORA_PROFILES and etc/profiles/ first"
  local s changed=0
  for s in $(profile_key_names); do
    if secret_exists "$s"; then
      [ "${1:-all}" = all ] || continue
      if profile_key_ask "$s" stored; then changed=1; fi
    else
      if profile_key_ask "$s" missing; then changed=1; fi
    fi
  done
  if [ "$changed" = 1 ]; then c_grn "profile keys stored in podman's secret store"; fi
}

# For `secrets rm` and nuke: every key a profile could have been given, configured now or not.
profile_secret_candidates() {
  local pair
  for pair in $PROFILE_PROVIDER_KEYS; do profile_secret_of "${pair#*:}"; printf '\n'; done
  profiles_enabled && profile_secret_names
  printf 'openai_api_key\n'
}

# Profiles that exist in the volume: a folder with one of upstream's identity files.
profiles_on_disk() {
  # shellcheck disable=SC2016
  podman exec "$C_HERMES" sh -c '
    for d in "$HERMES_HOME"/profiles/*/; do
      [ -d "$d" ] || continue
      d="${d%/}"
      for m in config.yaml .env SOUL.md profile.yaml auth.json state.db; do
        if [ -e "$d/$m" ]; then echo "${d##*/}"; break; fi
      done
    done' </dev/null 2>/dev/null | tr -d '\r' || true
}

# doctor's section. 1 if anything fails.
profiles_doctor() {
  local bad=0 disk n g live plive s envkeys dsdk dsdk_arch
  echo "profiles"
  if ! running "$C_HERMES"; then c_ylw "  needs hermes running"; return 0; fi
  dsdk="$(directsdk_profiles | tr '\n' ' ')"
  dsdk_arch=""
  if [ -n "${dsdk// /}" ]; then
    dsdk_arch="$(directsdk_arch || true)"
    # The plugin falls back to an unscrubbed environment for Claude Code, with a warning,
    # when Hermes' child-env policy cannot be imported. That would hand it every key
    # Hermes holds, so it is a failure here.
    # Read whole and matched with case, never `... | grep -q`: under pipefail a grep that
    # stops at its match fails the writer, and the pipeline with it, so a long log would
    # hide the very line looked for.
    s="$(podman logs "$C_HERMES" 2>&1 || true)"
    case "$s" in
      *"child-env policy is unavailable"*)
        c_red "  DirectSDK: Hermes' child-env scrub did not load — Claude Code inherits every secret"; bad=1 ;;
    esac
  fi
  disk="$(profiles_on_disk | tr '\n' ' ')"
  if ! profiles_enabled; then
    if [ -z "${disk// /}" ]; then
      info "none (AMPHORA_PROFILES unset)"
      return 0
    fi
    c_red "  in the volume but not in AMPHORA_PROFILES: $disk"
    info "  two profiles make Hermes multiplex whatever this file says, with keys and"
    info "  config amphoractl does not manage. Add them to AMPHORA_PROFILES, or remove"
    info "  them: amphoractl shell, then hermes profile delete <name>"
    return 1
  fi
  profiles_check || bad=1
  for n in $disk; do
    case " $(profile_names | tr '\n' ' ') " in
      *" $n "*) ;;
      *) c_red "  $n — in the volume, not in AMPHORA_PROFILES: served, unmanaged"; bad=1 ;;
    esac
  done
  live="$(podman exec "$C_HERMES" cat "$DATA_ROOT/config.yaml" </dev/null 2>/dev/null | tr -d '\r' || true)"
  # A here-string, not a pipe: no writer to die of SIGPIPE when grep stops at its match.
  if ! grep -q '^multiplex_profiles:[[:space:]]*true' <<<"$live"; then
    c_red "  the default config does not set multiplex_profiles: true — amphoractl config push"; bad=1
  fi
  for n in $(profile_names); do
    if ! profile_ready "$n"; then
      c_ylw "  $n — off: no $(profile_missing "$n") (amphoractl secrets set); its group and room go to the default"
      continue
    fi
    # case, not | grep -q: under pipefail a match kills printf with SIGPIPE and reads as
    # a miss (CLAUDE.md).
    if g="$(profile_group "$n")"; then
      case "$live" in
        *"chat_id: \"group:$g\""*) ;;
        *) c_red "  $n — no Signal route in the default config — amphoractl config push"; bad=1 ;;
      esac
    fi
    if matrix_ready && g="$(matrix_room "$n")"; then
      case "$live" in
        *"chat_id: \"$g\""*) ;;
        *) c_red "  $n — no Matrix route in the default config — amphoractl config push"; bad=1 ;;
      esac
    fi
    case " $disk " in
      *" $n "*) ;;
      *) c_red "  $n — not in the volume — amphoractl up creates it"; bad=1; continue ;;
    esac
    # plive, not live: live is the default config, which the next profile's route check reads.
    plive="$(podman exec "$C_HERMES" cat "$DATA_ROOT/profiles/$n/config.yaml" </dev/null 2>/dev/null | tr -d '\r' || true)"
    if [ -z "$plive" ]; then
      c_red "  $n — no config.yaml — amphoractl config push"; bad=1; continue
    fi
    s="$(toolsets_missing "$plive")"
    if [ -n "$s" ]; then
      c_red "  $n — not disabled:$s — the agent can run code in the Hermes container"; bad=1
    fi
    if printf '%s\n' "$plive" | awk '/^[^[:space:]#]/ { top = $1 } top == "platforms:" && /enabled:/ { f = 1 } END { exit !f }'; then
      c_red "  $n — its config sets a platform's enabled: a second bot, or one switched off"; bad=1
    fi
    # A here-string, as above: piped, a long config with a match read as having none.
    if grep -Eq '^[[:space:]]*-?[[:space:]]*(api_key|key_cmd|token)[[:space:]]*:' <<<"$plive"; then
      c_red "  $n — its live config holds a credential, so every snapshot does"; bad=1
    fi
    # Key names only; values are never read out.
    envkeys="$(podman exec "$C_HERMES" sh -c \
                "grep -oE '^[[:space:]]*(export[[:space:]]+)?($ENV_OWNED|[A-Z_]*_API_KEY|[A-Z_]*_TOKEN)=' '$DATA_ROOT/profiles/$n/.env' 2>/dev/null" \
                </dev/null 2>/dev/null \
              | sed -e 's/^[[:space:]]*//' -e 's/^export[[:space:]]*//' -e 's/=$//' \
              | sort -u | tr '\n' ' ' | sed 's/ $//' || true)"
    if [ -n "$envkeys" ]; then
      c_red "  $n — its .env sets: $envkeys"
      info "  a key there is plain text in the volume and every snapshot; keys are podman"
      info "  secrets (amphoractl secrets set). Remove the lines, then config push"
      bad=1
    fi
    # A sign-in provider: the profile's own auth.json must exist. Its contents are never read.
    for s in $(profile_oauth_of "$n"); do
      if ! podman exec "$C_HERMES" test -s "$DATA_ROOT/profiles/$n/auth.json" </dev/null >/dev/null 2>&1; then
        c_red "  $n — not signed in to $s — amphoractl profiles login $n"; bad=1
      fi
    done
    # DirectSDK: the pinned plugin in this profile and the pinned Claude Code, checked file
    # by file against their hashes, and Hermes told where Claude Code is. `up` fixes each.
    case " $dsdk " in
      *" $n "*)
        if [ -z "$dsdk_arch" ]; then
          c_red "  $n — cannot tell the VM's CPU, so Claude Code is unchecked"; bad=1
        else
          s="$(podman exec "$C_HERMES" sh -c "$DIRECTSDK_STATE_SH" _ \
                 "$(claude_code_hashes "$dsdk_arch" | cut -d' ' -f2)" "$n" </dev/null 2>&1 || echo FAILED)"
          case "$s" in *PLUGIN*) c_red "  $n — DirectSDK plugin missing, or not the pinned files — amphoractl up"; bad=1 ;; esac
          case "$s" in *BIN*) c_red "  $n — Claude Code missing, or not the pinned $CLAUDE_CODE_PIN — amphoractl up"; bad=1 ;; esac
          case "$s" in *FAILED*) c_red "  $n — could not check DirectSDK: $s"; bad=1 ;; esac
        fi
        # Matched with case, one whole line (pipefail: see the log check above).
        s="$(podman inspect "$C_HERMES" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null || true)"
        case "
$s
" in
          *"
CLAUDE_SUBSCRIPTION_DIRECTSDK_COMMAND=$CLAUDE_CODE_BIN
"*) ;;
          *) c_red "  $n — Hermes was started without Claude Code's path — amphoractl up"; bad=1 ;;
        esac ;;
    esac
    for s in $(profile_keys "$n" 2>/dev/null); do
      s="$(profile_secret_of "$s")"
      if ! secret_exists "$s"; then
        c_red "  $n — podman secret $s missing — amphoractl secrets set"; bad=1
      elif ! podman exec "$C_HERMES" test -r "$PROFILE_SECRET_DIR/$s" </dev/null >/dev/null 2>&1; then
        c_red "  $n — $PROFILE_SECRET_DIR/$s not in the container — amphoractl config push"; bad=1
      fi
    done
  done
  # A sign-in in the default profile is one every profile without its own falls back to,
  # and refreshes there. Key names only.
  for s in $PROFILE_OAUTH_PROVIDERS; do
    if podman exec "$C_HERMES" grep -q "\"$s\"" "$DATA_ROOT/auth.json" </dev/null >/dev/null 2>&1; then
      c_red "  the default profile holds a $s login, which every profile can use"
      info "  sign in per profile (amphoractl profiles login <name>); remove the default's"
      info "  with: amphoractl shell, then hermes auth remove $s"
      bad=1
    fi
  done
  if [ "$bad" = 0 ]; then
    n="$(profile_ready_names | tr '\n' ' ')"
    if [ -n "$n" ]; then c_grn "  ${n}— routed, keys and sign-ins in place, toolsets off"; fi
  fi
  return $bad
}
