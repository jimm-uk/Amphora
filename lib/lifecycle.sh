# shellcheck shell=bash
# Starting, stopping and configuring the stack: secrets, containers, config push, project.
# Sourced by bin/amphoractl, never run on its own.

# ----------------------------------------------------------------- secrets --
# What `secrets set` can store, by the name you type: the OpenRouter key, the dashboard
# login, the mailbox password when a mailbox is configured, and each key a profile needs.
secret_set_names() {
  printf 'openrouter dashboard'
  if email_enabled; then printf ' email'; fi
  if testbed_wanted; then printf ' testbed'; fi
  # shellcheck disable=SC2046  # one word per key name
  if profiles_enabled; then printf ' %s' $(profile_key_names); fi
  printf '\n'
}

secret_set_openrouter() {
  local key
  read -r -s -p "OpenRouter API key (sk-or-...): " key; echo
  [ -n "$key" ] || die "empty key"
  printf '%s' "$key" | podman secret create --replace openrouter_api_key - >/dev/null
  unset key
  c_grn "  openrouter_api_key stored"
}

# The login, and a new session secret with it, which signs everyone out of the dashboard.
secret_set_dashboard() {
  local user pass
  read -r -p "Dashboard username [admin]: " user; user="${user:-admin}"
  read -r -s -p "Dashboard password: " pass; echo
  [ -n "$pass" ] || die "empty password"
  printf '%s' "$user" | podman secret create --replace hermes_dashboard_user - >/dev/null
  printf '%s' "$pass" | podman secret create --replace hermes_dashboard_pass - >/dev/null
  unset pass
  openssl rand -hex 32 | tr -d '\n' | podman secret create --replace hermes_dashboard_session - >/dev/null
  c_grn "  dashboard login stored"
}

# Every secret `secrets set` would ask for that is not stored, one per line.
secrets_missing() {
  local s
  for s in openrouter_api_key hermes_dashboard_user hermes_dashboard_pass hermes_dashboard_session; do
    secret_exists "$s" || printf '%s\n' "$s"
  done
  if email_enabled && ! secret_exists "$SECRET_EMAIL"; then printf '%s\n' "$SECRET_EMAIL"; fi
  if profiles_enabled; then profile_keys_missing; fi
}

# `secrets set` with no name: ask for what is missing and nothing else, so it is safe to
# run any time, and after `machine replace` asks nothing at all.
secrets_set_missing() {
  local asked=0
  if ! secret_exists openrouter_api_key; then secret_set_openrouter; asked=1; fi
  if ! secret_exists hermes_dashboard_user || ! secret_exists hermes_dashboard_pass; then
    secret_set_dashboard; asked=1
  elif ! secret_exists hermes_dashboard_session; then
    openssl rand -hex 32 | tr -d '\n' | podman secret create hermes_dashboard_session - >/dev/null
    asked=1
  fi
  if email_enabled && ! secret_exists "$SECRET_EMAIL"; then email_secret_set; asked=1; fi
  if profiles_enabled && [ -n "$(profile_keys_missing)" ]; then profile_secrets_set missing; asked=1; fi
  if [ "$asked" = 0 ]; then
    c_grn "every secret is stored"
    info "to replace one: amphoractl secrets set <name>  ($(secret_set_names | sed 's/ / | /g'))"
  else
    info "amphoractl up hands them to Hermes"
  fi
}

cmd_secrets() {
  need_podman
  local s
  case "${1:-set}" in
    list)
      podman secret ls
      s="$(secrets_missing)"
      if [ -n "$s" ]; then
        c_ylw "not stored — amphoractl secrets set asks for them:"
        printf '%s\n' "$s" | sed 's/^/  /'
      fi ;;
    rm)
      local pair name
      for pair in "${SECRET_MAP[@]}"; do name="${pair%%:*}"; podman secret rm "$name" 2>/dev/null || true; done
      # Outside the map when no mailbox is configured, and it must not outlive the others.
      podman secret rm "$SECRET_EMAIL" 2>/dev/null || true
      for name in $TESTBED_FILES public; do podman secret rm "testbed_$name" 2>/dev/null || true; done
      # The same for the profiles' keys, configured now or not.
      for name in $(profile_secret_candidates); do podman secret rm "$name" 2>/dev/null || true; done
      # Matrix's belong to its volume: the token and the bot's password are only any use
      # with the database that issued them, and without the password a kept database has
      # no way to give Hermes a token again.
      if podman volume exists "$VOL_MATRIX" 2>/dev/null; then
        c_ylw "kept the Matrix secrets: $VOL_MATRIX still exists (amphoractl matrix reset local removes both)"
      else
        podman secret rm "$SECRET_MATRIX_TOKEN" "$SECRET_MATRIX_BOTPW" "$SECRET_MATRIX_REG" 2>/dev/null || true
      fi
      c_grn "secrets removed" ;;
    set)
      case "${2:-}" in
        "") secrets_set_missing; return 0 ;;
        openrouter|openrouter_api_key) secret_set_openrouter ;;
        dashboard) secret_set_dashboard ;;
        email|"$SECRET_EMAIL") email_secret_set ;;
        testbed) secret_set_testbed "${3:-}"; return 0 ;;
        profiles) profile_secrets_set all ;;   # every profile key, Enter keeping each
        *)
          s="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
          case " $(secret_set_names) " in
            *" $s "*) ;;
            *) die "no secret called '$2' — one of: $(secret_set_names)" ;;
          esac
          if secret_exists "$s"; then profile_key_ask "$s" stored || true
          else profile_key_ask "$s" missing || true; fi ;;
      esac
      info "amphoractl up hands it to Hermes" ;;
    *) die "usage: amphoractl secrets [set [<name>]|list|rm]" ;;
  esac
}

# ---------------------------------------------------------------- lifecycle --
ensure_infra() {
  ensure_runtime_dirs
  write_stack_pointer
  podman network exists "$NET" 2>/dev/null || podman network create "$NET" >/dev/null
  local v
  for v in "$VOL_DATA" "$VOL_DIND" "$VOL_CERTS" "$VOL_SEARX"; do
    podman volume exists "$v" 2>/dev/null || podman volume create "$v" >/dev/null
  done
  if signal_enabled; then
    signal_networks
    signal_ensure_volume
  fi
  if matrix_ready; then matrix_networks; fi
}

# A subpath has to exist when the mount is made, and on a fresh volume Hermes has not
# created them yet. Missing ones are made here, owned by Hermes. The helper runs
# without label separation, so what it creates is categoryless s0, readable at any
# level — the same as a restore produces.
ensure_data_subdirs() {
  podman run --rm --entrypoint sh \
    --security-opt label=disable \
    --network none \
    -v "$VOL_DATA:/data" "$IMG_DIND" \
    -c 'for p in "$@"; do
          [ -d "/data/$p" ] && continue
          mkdir -p "/data/$p" || exit 1
          chown '"$HERMES_DATA_UID:$HERMES_DATA_UID"' "/data/$p" "$(dirname "/data/$p")"
        done' _ $DATA_SHARED >/dev/null
}

# Fills DATA_MOUNT_ARGS with one read-only, idmapped subpath mount per DATA_SHARED entry.
build_data_mounts() {
  DATA_MOUNT_ARGS=()
  local p
  for p in $DATA_SHARED; do
    DATA_MOUNT_ARGS+=(--mount "type=volume,src=$VOL_DATA,dst=$DATA_ROOT/$p,subpath=$p,ro,idmap=$DATA_IDMAP")
  done
}

# dind's entrypoint, in front of the image's own. The sandbox's traffic leaves through dind,
# and podman's network hands anything addressed to the host gateway (192.168.127.254) to the
# Mac's own 127.0.0.1, so without this the agent reached every service listening on the
# Mac's loopback (Claude Code, editors, other engines' VMs), the VM itself (sshd, published
# ports), the home network and the tailnet. Found 2026-12-09. The rules live in dind's own
# network namespace, in the mangle table, which dockerd does not touch:
#   AMPHORA-EGRESS, from FORWARD: drops what leaves dind's uplink for private, CGNAT,
#     link-local, loopback and multicast ranges. DNS to dind's own resolver is one
#     exception; the other is TCP to the host gateway on each AMPHORA_SANDBOX_HOST_PORTS
#     port (AMPHORA_HOST_PORTS in dind's environment), which reaches that port on the
#     Mac's 127.0.0.1. Unset, there is no such rule. Traffic between inner containers
#     never takes the uplink, and the internet is untouched. IPv6 is not used here, so all of it is dropped.
#   AMPHORA-INPUT, from INPUT: what the sandbox addresses to dind itself (the engine's TLS
#     port, on every bridge address) is not forwarded, so FORWARD never sees it. Only
#     loopback, the uplink, where Hermes comes in, and replies are let through.
# No default route means no rules, so it refuses to start rather than run unfiltered, and
# set -e does the same for a rule that does not go in. Re-applied on every start.
#
# amphora_rules prints the rules exactly as `iptables -S` prints them back: the entrypoint
# feeds its lines to iptables and doctor compares them with what is loaded, so a change here
# is a change to both. Keep that form (option order, /32 on an address).
DIND_EGRESS_RULES='
amphora_uplink() {
  ip -4 route show default | awk "{ for (i = 1; i < NF; i++) if (\$i == \"dev\") { print \$(i + 1); exit } }"
}
# The host gateway: podman hands what is addressed to it to 127.0.0.1 on the Mac.
amphora_gateway() {
  h=$(awk "\$2 == \"host.containers.internal\" { print \$1; exit }" /etc/hosts)
  [ -n "$h" ] || h=$(getent ahostsv4 host.containers.internal 2>/dev/null | awk "{ print \$1; exit }")
  case "$h" in *.*.*.*) echo "$h" ;; esac
}
amphora_rules() { # 4|6 uplink
  if [ "$1" = 4 ]; then
    for ns in $(awk "\$1 == \"nameserver\" { print \$2 }" /etc/resolv.conf); do
      case "$ns" in *:*) continue ;; esac
      echo "-A AMPHORA-EGRESS -d $ns/32 -o $2 -p udp -m udp --dport 53 -j RETURN"
      echo "-A AMPHORA-EGRESS -d $ns/32 -o $2 -p tcp -m tcp --dport 53 -j RETURN"
    done
    if [ -n "${AMPHORA_HOST_PORTS:-}" ]; then
      gw=$(amphora_gateway)
      if [ -n "$gw" ]; then
        for p in $AMPHORA_HOST_PORTS; do
          echo "-A AMPHORA-EGRESS -d $gw/32 -o $2 -p tcp -m tcp --dport $p -j RETURN"
        done
      fi
    fi
    for r in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 \
             192.0.0.0/24 192.168.0.0/16 198.18.0.0/15 224.0.0.0/3; do
      echo "-A AMPHORA-EGRESS -d $r -o $2 -j DROP"
    done
  else
    echo "-A AMPHORA-EGRESS -j DROP"
  fi
  echo "-A AMPHORA-INPUT -i lo -j RETURN"
  echo "-A AMPHORA-INPUT -i $2 -j RETURN"
  echo "-A AMPHORA-INPUT -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN"
  echo "-A AMPHORA-INPUT -j DROP"
}
# The families to filter: 6 only where the kernel has it.
amphora_families() { echo 4; if [ -e /proc/net/if_inet6 ]; then echo 6; fi; }
amphora_ipt() { # 4|6 args...
  if [ "$1" = 4 ]; then shift; iptables -t mangle "$@"; else shift; ip6tables -t mangle "$@"; fi
}
'
# The audit record's source for what the agent runs (lib/audit.sh), printed to dind's log as
# JSON lines: each command the engine is asked to run and its exit code, and each sandbox
# with its address. From the engine rather than from Hermes, so it does not depend on Hermes
# being honest. Reconnects for ever, since the engine is not up yet when it starts.
DIND_EVENTS_SH='
amphora_sandboxes() {
  for id in $(docker ps -q 2>/dev/null); do
    docker inspect -f "{\"Type\":\"sandbox\",\"name\":{{json .Name}},\"ip\":\"{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}\"}" "$id" 2>/dev/null || true
  done
}
amphora_events() {
  while :; do
    amphora_sandboxes
    docker events --filter type=container --filter event=exec_create --filter event=exec_die \
        --filter event=start --filter event=die --format "{{json .}}" 2>/dev/null |
      while IFS= read -r line; do
        case "$line" in *"\"Action\":\"start\""*) amphora_sandboxes ;; esac
        printf "%s\n" "$line"
      done
    sleep 1
  done
}
'
DIND_EGRESS_SH="$DIND_EGRESS_RULES$DIND_EVENTS_SH"'
set -eu
up=$(amphora_uplink)
[ -n "$up" ] || { echo "amphora: no default route; not starting without the egress filter" >&2; exit 1; }
if [ -n "${AMPHORA_HOST_PORTS:-}" ] && [ -z "$(amphora_gateway)" ]; then
  echo "amphora: host.containers.internal does not resolve; the sandbox gets no Mac port ($AMPHORA_HOST_PORTS)" >&2
fi
for f in $(amphora_families); do
  for c in EGRESS:FORWARD INPUT:INPUT; do
    hook=${c#*:}; c=AMPHORA-${c%%:*}
    amphora_ipt "$f" -N "$c" 2>/dev/null || amphora_ipt "$f" -F "$c"
    while amphora_ipt "$f" -D "$hook" -j "$c" 2>/dev/null; do :; done
    amphora_ipt "$f" -I "$hook" 1 -j "$c"
  done
  rules=$(amphora_rules "$f" "$up")
  while read -r rule; do
    # Word-split on purpose: each line is an argument list.
    amphora_ipt "$f" $rule
  done <<EOF
$rules
EOF
done
if [ "${AMPHORA_AUDIT:-}" = 1 ]; then
  # Byte counts on connections, for amphora-flows. This namespace only.
  echo 1 > /proc/sys/net/netfilter/nf_conntrack_acct || echo "amphora: no byte counts for connections" >&2
  ( set +e; amphora_events ) &
fi
exec dockerd-entrypoint.sh "$@"
'
# For doctor, run in dind: one line per family that is not exactly as above, or "ok".
DIND_EGRESS_CHECK_SH="$DIND_EGRESS_RULES"'
up=$(amphora_uplink)
[ -n "$up" ] || { echo "no default route"; exit 0; }
bad=0
for f in $(amphora_families); do
  for c in EGRESS:FORWARD INPUT:INPUT; do
    hook=${c#*:}; c=AMPHORA-${c%%:*}
    first=$(amphora_ipt "$f" -S "$hook" 2>/dev/null | awk "\$1 == \"-A\" { print; exit }")
    [ "$first" = "-A $hook -j $c" ] || { echo "IPv$f: $c is not first in $hook"; bad=1; }
  done
  got=$(for c in AMPHORA-EGRESS AMPHORA-INPUT; do amphora_ipt "$f" -S "$c" 2>/dev/null; done | sed -n "/^-A /p")
  [ "$got" = "$(amphora_rules "$f" "$up")" ] || { echo "IPv$f: the rules are not the ones this checkout installs"; bad=1; }
done
if [ "$bad" = 0 ]; then echo ok; fi
'

# AMPHORA_SANDBOX_HOST_PORTS: port numbers, and none the stack itself publishes, so the
# sandbox never reaches the dashboard or the Matrix server this way.
host_ports_check() {
  local p bad=0
  for p in $SANDBOX_HOST_PORTS; do
    case "$p" in
      *[!0-9]*) c_red "  AMPHORA_SANDBOX_HOST_PORTS / AMPHORA_TESTBEDS / AMPHORA_TESTBED_DOOR: '$p' is not a port number"; bad=1; continue ;;
    esac
    if [ "$p" -lt 1024 ] || [ "$p" -gt 65535 ]; then
      c_red "  AMPHORA_SANDBOX_HOST_PORTS / AMPHORA_TESTBEDS / AMPHORA_TESTBED_DOOR: $p is outside 1024-65535"; bad=1
    elif [ "$p" = "$PORT_DASH" ] || [ "$p" = "$MATRIX_PORT" ] || [ "$p" = "$AUDIT_PORT" ]; then
      c_red "  AMPHORA_SANDBOX_HOST_PORTS / AMPHORA_TESTBEDS / AMPHORA_TESTBED_DOOR: $p is the stack's own (dashboard, Matrix or audit)"; bad=1
    fi
  done
  return "$bad"
}

# The test beds: AMPHORA_TESTBEDS names them and their ports, AMPHORA_TESTBED_USER the
# account on each, and `up` does the rest (testbed_ensure): one key made once, an ssh config
# written from the settings every time, and each test bed's host key scanned once and
# pinned. All three are podman secrets testbed_<file> and nowhere else; the public half
# is kept as testbed_public, never mounted, for doctor to print. One key for all of them:
# every sandbox would hold each key anyway, so separate ones would protect nothing. No key
# is ever made again by itself: a new one would have to be installed on each test bed.
testbed_wanted() { [ -n "$TESTBEDS" ] && [ -n "$TESTBED_USER" ]; }
testbed_stored() {
  local f
  for f in $TESTBED_FILES; do secret_exists "testbed_$f" || return 1; done
}
testbed_enabled() { testbed_wanted && testbed_stored; }

# Before the old dind goes: settings that would make a config ssh refuses. The first test
# bed also answers to "testbed", so only it may have that name.
testbed_check() {
  local e n p i=0 bad=0 names=" " ports=" "
  if [ -n "$TESTBEDS" ] && [ -z "$TESTBED_USER" ]; then
    c_red "  AMPHORA_TESTBEDS is set without AMPHORA_TESTBED_USER"; return 1
  fi
  if [ -n "$TESTBED_DOOR" ] && ! testbed_wanted; then
    c_red "  AMPHORA_TESTBED_DOOR is set without AMPHORA_TESTBEDS and AMPHORA_TESTBED_USER"; return 1
  fi
  testbed_wanted || return 0
  case "$TESTBED_USER" in
    -*|*[!A-Za-z0-9._-]*) c_red "  AMPHORA_TESTBED_USER: '$TESTBED_USER' is not a user name"; return 1 ;;
  esac
  for e in $TESTBEDS; do
    i=$((i + 1)); n="${e%%=*}"; p="${e#*=}"
    case "$e" in *=*) ;; *) c_red "  AMPHORA_TESTBEDS: '$e' is not <name>=<port>"; bad=1; continue ;; esac
    case "$n" in ''|-*|*[!A-Za-z0-9-]*) c_red "  AMPHORA_TESTBEDS: '$n' is not a name (letters, digits, '-')"; bad=1 ;; esac
    case "$p" in ''|*[!0-9]*) c_red "  AMPHORA_TESTBEDS: '$p' is not a port number"; bad=1 ;; esac
    if [ "$n" = testbed ] && [ "$i" -gt 1 ]; then
      c_red "  AMPHORA_TESTBEDS: only the first may be called testbed"; bad=1
    fi
    case "$names" in *" $n "*) c_red "  AMPHORA_TESTBEDS: $n is listed twice"; bad=1 ;; esac
    case "$ports" in *" $p "*) c_red "  AMPHORA_TESTBEDS: port $p is listed twice"; bad=1 ;; esac
    names="$names$n "; ports="$ports$p "
  done
  case "$TESTBED_DOOR" in
    *[!0-9]*) c_red "  AMPHORA_TESTBED_DOOR: '$TESTBED_DOOR' is not a port number"; bad=1 ;;
  esac
  case "$ports" in *" ${TESTBED_DOOR:-none} "*) c_red "  AMPHORA_TESTBED_DOOR: $TESTBED_DOOR is a test bed's own port"; bad=1 ;; esac
  return "$bad"
}

TB_TMP=""
testbed_tmp_cleanup() { if [ -n "$TB_TMP" ]; then rm -rf "$TB_TMP"; TB_TMP=""; fi; }

# The key pair, made with ssh-keygen in a folder of the runtime folder (700; its root is
# never shared) that is deleted at once, so no private key is left on disk. No trap: this
# runs inside up, and so inside promote, whose own EXIT trap must survive. A folder left
# by an interrupted run is removed by the next. 1 on failure.
testbed_make_key() {
  command -v ssh-keygen >/dev/null 2>&1 || { c_red "  ssh-keygen not found"; return 1; }
  rm -rf "$RUNTIME_DIR"/.testbed-key.*
  TB_TMP="$(umask 077 && mktemp -d "$RUNTIME_DIR/.testbed-key.XXXXXX")" || return 1
  if ssh-keygen -q -t ed25519 -N '' -C "amphora-sandbox" -f "$TB_TMP/id_ed25519" </dev/null \
     && podman secret create --replace testbed_id_ed25519 "$TB_TMP/id_ed25519" >/dev/null \
     && podman secret create --replace testbed_public "$TB_TMP/id_ed25519.pub" >/dev/null; then
    testbed_tmp_cleanup
    return 0
  fi
  testbed_tmp_cleanup
  return 1
}

# The test beds' host keys, from the Mac's own 127.0.0.1, pinned under the name the sandbox
# uses. Trusted on first sight: the scan is of the Mac's loopback, and once pinned a change
# makes ssh refuse (StrictHostKeyChecking), which doctor reports. $1 = empty: scan only
# those not pinned yet; "all", or a test bed's name: scan those again. One that does not
# answer keeps the pin it had, and never holds up the others.
testbed_pins() {
  podman secret inspect --showsecret --format '{{.SecretData}}' testbed_known_hosts 2>/dev/null || true
}
testbed_pin_line() {   # $1 = port
  testbed_pins | awk -v h="[host.containers.internal]:$1" '$1 == h && !d { print; d = 1 }'
}
testbed_pin_hosts() {
  local e n p old line key new=""
  for e in $TESTBEDS; do
    n="${e%%=*}"; p="${e#*=}"
    old="$(testbed_pin_line "$p")"; line="$old"
    if [ -z "$old" ] || [ "${1:-}" = all ] || [ "${1:-}" = "=$n" ]; then
      key="$(ssh-keyscan -T 5 -t ed25519 -p "$p" 127.0.0.1 2>/dev/null \
             | awk '$2 == "ssh-ed25519" && !d { print $2, $3; d = 1 }' || true)"
      if [ -n "$key" ]; then
        line="[host.containers.internal]:$p $key"
        if [ "$line" != "$old" ]; then c_grn "  $n: host key pinned (port $p)"; fi
      elif [ -n "$old" ]; then
        c_ylw "  $n does not answer on the Mac's port $p: its old host-key pin stays"
      else
        c_ylw "  $n does not answer on the Mac's port $p, so its host key is not pinned and the"
        c_ylw "  agent cannot use it yet. Start it, then amphoractl up again"
      fi
    fi
    if [ -n "$line" ]; then new="$new$line
"; fi
  done
  [ -n "$new" ] || return 0
  [ "$new" != "$(testbed_pins)
" ] || return 0
  printf '%s' "$new" | podman secret create --replace testbed_known_hosts - >/dev/null \
    || c_red "  could not store the test beds' host keys"
}

# The ssh config: one Host block a test bed, the first also as "testbed". The door's port goes
# in as a comment, which ssh skips and `testbed` in the sandbox reads.
testbed_config() {
  local e n p first=1
  if [ -n "$TESTBED_DOOR" ]; then printf '# testbed-door host.containers.internal %s\n' "$TESTBED_DOOR"; fi
  for e in $TESTBEDS; do
    n="${e%%=*}"; p="${e#*=}"
    if [ "$first" = 1 ] && [ "$n" != testbed ]; then n="$n testbed"; fi
    first=0
    printf 'Host %s\n  HostName host.containers.internal\n  Port %s\n  User %s\n  IdentityFile %s/id_ed25519\n  IdentitiesOnly yes\n  UserKnownHostsFile %s/known_hosts\n  StrictHostKeyChecking yes\n' \
      "$n" "$p" "$TESTBED_USER" "$SB_TESTBED" "$SB_TESTBED"
  done
}

# Runs `ssh <test bed> true` in a sandbox, for doctor. $1 = the sandbox's id, or "trial": a
# throwaway container of the sandbox image with the same key mount, behind the same egress
# filter, for when no sandbox is running. Prints nothing when the login works.
testbed_try() {
  local -a how=(exec "$1" ssh)
  if [ "$1" = trial ]; then
    how=(run --rm --pull never --entrypoint ssh -v "$SB_TESTBED:$SB_TESTBED:ro" "$IMG_SANDBOX")
  fi
  podman exec "$C_DIND" docker "${how[@]}" -F "$SB_TESTBED/config" \
    -o BatchMode=yes -o ConnectTimeout=5 "$2" true </dev/null 2>&1 | tr -d '\r' || true
}

# Runs `testbed status` (the door's client) the same way, for doctor.
testbed_door_try() {
  local -a how=(exec "$1" testbed)
  if [ "$1" = trial ]; then
    how=(run --rm --pull never --entrypoint testbed -v "$SB_TESTBED:$SB_TESTBED:ro" "$IMG_SANDBOX")
  fi
  podman exec "$C_DIND" docker "${how[@]}" status </dev/null 2>&1 | tr -d '\r' || true
}

# Logins doctor has seen with the stored key: which test beds still lack one, by name.
testbed_unseen() {
  local e pub seen out=""
  pub="$(testbed_public_key)"
  seen="$(cat "$TESTBED_OK" 2>/dev/null || true)"
  for e in $TESTBEDS; do
    case "
$seen
" in *"
${e#*=} $pub
"*) ;; *) out="$out${out:+, }${e%%=*}" ;; esac
  done
  printf '%s' "$out"
}
testbed_mark_seen() {   # $1 = port
  local pub keep
  pub="$(testbed_public_key)"
  mkdir -p "$(dirname "$TESTBED_OK")"
  # Lines for another key, and the one-line file of before 2026-12-16, go.
  keep="$(awk -v p="$1" -v pub="$pub" '$1 != p && substr($0, length($1) + 2) == pub' "$TESTBED_OK" 2>/dev/null || true)"
  printf '%s\n' "${keep:+$keep
}$1 $pub" > "$TESTBED_OK"
}

# The public key, for the test bed's authorized_keys.
testbed_public_key() {
  podman secret inspect --showsecret --format '{{.SecretData}}' testbed_public 2>/dev/null | head -1 || true
}

# Run by start_dind after the old dind has gone. $1 = rotate: a new key and a new scan.
# Never fatal: without the three secrets, dind starts with the ports alone.
testbed_ensure() {
  testbed_wanted || return 0
  if [ "${1:-}" = rotate ] || ! secret_exists testbed_id_ed25519 || ! secret_exists testbed_public; then
    if testbed_make_key; then
      c_ylw "  a new key for the test beds. Authorise it for $TESTBED_USER on each one"
      c_ylw "  (~/.ssh/authorized_keys, or wherever it keeps them), in place of an older"
      c_ylw "  amphora-sandbox key:"
      printf '\n%s\n\n' "$(testbed_public_key)"
    else
      c_red "  could not make the test-bed key — the sandbox gets the ports alone"; return 0
    fi
  fi
  testbed_config | podman secret create --replace testbed_config - >/dev/null \
    || { c_red "  could not store the test-bed ssh config"; return 0; }
  if [ "${1:-}" = rotate ]; then testbed_pin_hosts all; else testbed_pin_hosts; fi
}

# The closing lines of `up`, while doctor has not yet seen this key log in everywhere.
testbed_reminder() {
  testbed_wanted || return 0
  local pub left
  pub="$(testbed_public_key)"
  [ -n "$pub" ] || return 0
  left="$(testbed_unseen)"
  [ -n "$left" ] || return 0
  echo
  c_ylw "test beds: no login seen yet on $left. Authorise this key for $TESTBED_USER there"
  c_ylw "(replacing an older amphora-sandbox key), then run amphoractl doctor with the test bed"
  c_ylw "running. This reminder stops once doctor has seen the key log in on each."
  printf '\n%s\n' "$pub"
}

# `secrets set testbed`: rotate, a new key and a fresh scan of every host key; then up.
# `secrets set testbed <name>`: only that test bed's host key, after it was rebuilt.
secret_set_testbed() {
  testbed_check || die "fix the test-bed settings first"
  testbed_wanted || die "set AMPHORA_TESTBEDS and AMPHORA_TESTBED_USER in etc/amphora.local; up then makes the key"
  local a
  if [ -n "${1:-}" ]; then
    case " $TESTBEDS" in *" $1="*) ;; *) die "no test bed called '$1' in AMPHORA_TESTBEDS" ;; esac
    c_ylw "This trusts whatever answers as $1 on the Mac now, in place of its pinned host key."
    c_ylw "Do it only if you know why the host key changed."
    read -r -p "Pin $1 again? [y/N] " a
    [ "$a" = "y" ] || { echo "aborted — nothing changed"; return 0; }
    testbed_pin_hosts "=$1"
    info "then: amphoractl up"
    return 0
  fi
  c_ylw "This makes a new test-bed key and pins every test bed's host key afresh. The new key"
  c_ylw "works only once its public half is on each test bed."
  read -r -p "Make a new key? [y/N] " a
  [ "$a" = "y" ] || { echo "aborted — nothing changed"; return 0; }
  testbed_ensure rotate
  info "then: amphoractl up"
}

# dind's half: each secret mounted at /mounts/testbed/<file>, owned by the sandbox user
# (dind has no user namespace, so the ids pass through to the sandbox unchanged) and
# readable by it alone, which is what ssh asks of a private key. The sandbox's half is
# the directory bind config_volume_block adds.
TESTBED_ARGS=()
build_testbed_args() {
  TESTBED_ARGS=()
  testbed_enabled || return 0
  local f
  for f in $TESTBED_FILES; do
    TESTBED_ARGS+=(--secret "testbed_$f,type=mount,target=$SB_TESTBED/$f,uid=$HOST_UID,gid=$HOST_GID,mode=0400")
  done
}

start_dind() {
  # Checked before the old container goes, so a bad path cannot leave dind down.
  host_ports_check || return 1
  testbed_check || return 1
  bind_source_check "$WORKSPACE_HOST" "the projects folder" || return 1
  bind_source_check "$OUTBOX_HOST" "the outbox (AMPHORA_OUTBOX)" || return 1

  # An array, not an unquoted ${VAR:+...}: a vault path with a space in it would
  # otherwise word-split into two broken arguments. bash 3.2 has indexed arrays.
  # Empty array + "${a[@]}" under `set -u` is why the ${a[@]+"${a[@]}"} form is used.
  local -a vault_bind=()
  if vault_kanban_enabled; then
    vault_kanban_check || return 1
    vault_bind=(-v "$VAULT_KANBAN:$SB_KANBAN")
  fi

  stop_flows
  podman rm -f "$C_DIND" >/dev/null 2>&1 || true
  testbed_ensure
  build_testbed_args

  # Extra folders from etc/mounts, on the same footing. This is the first of the two
  # hops; the second is the docker_volumes block push_config generates, and the two are
  # built from the same list so they cannot disagree.
  load_mounts
  build_mount_binds

  # Before the subdirectories: `profile create` refuses a folder that already exists.
  ensure_profiles || return 1
  ensure_directsdk
  ensure_data_subdirs || { c_red "  could not create Hermes' shared state folders in $VOL_DATA"; return 1; }
  build_data_mounts

  podman run -d \
    --name "$C_DIND" \
    --label "$OWNER_LABEL=$STACK_DIR" \
    --network "$NET" --network-alias docker \
    --restart unless-stopped \
    --privileged \
    -e DOCKER_TLS_CERTDIR=/certs \
    -e AMPHORA_HOST_PORTS="$SANDBOX_HOST_PORTS" \
    -e AMPHORA_AUDIT="$AUDIT" \
    -v "$VOL_CERTS:/certs" \
    -v "$VOL_DIND:/var/lib/docker" \
    -v "$WORKSPACE_HOST:$SB_PROJECTS" \
    -v "$OUTBOX_HOST:$SB_OUTBOX" \
    ${vault_bind[@]+"${vault_bind[@]}"} \
    ${MOUNT_BIND_ARGS[@]+"${MOUNT_BIND_ARGS[@]}"} \
    ${TESTBED_ARGS[@]+"${TESTBED_ARGS[@]}"} \
    "${DATA_MOUNT_ARGS[@]}" \
    --entrypoint /bin/sh \
    "$IMG_DIND" -c "$DIND_EGRESS_SH" amphora-dind --storage-driver overlay2 >/dev/null
  info "waiting for the inner engine to generate its TLS material"
  local i
  for i in $(seq 1 90); do
    if podman exec "$C_DIND" test -f /certs/client/cert.pem >/dev/null 2>&1 \
       && podman exec "$C_DIND" docker info >/dev/null 2>&1; then
      c_grn "  inner engine up"
      return 0
    fi
    sleep 2
  done
  c_red "  inner engine did not come up — podman logs $C_DIND"
  return 1
}

# The only check that matters: hermes -> dind over mTLS. `docker info` run *inside*
# dind uses its local unix socket and proves nothing about this path.
check_engine_link() {
  local out i
  for i in $(seq 1 10); do
    if out="$(podman exec "$C_HERMES" docker info 2>&1)"; then
      return 0
    fi
    sleep 2
  done
  c_red "  hermes cannot talk to the inner engine"
  printf '%s\n' "$out" | tail -6 | sed 's/^/    /' >&2
  return 1
}

build_sandbox() {  local f log
  f="$STACK_DIR/etc/sandbox/Containerfile"
  [ -f "$f" ] || die "etc/sandbox/Containerfile missing"
  log="/tmp/amphoractl-sandbox-build.$$.log"
  info "building $IMG_SANDBOX for uid $HOST_UID:$HOST_GID"
  case "$SANDBOX_BASE" in *@sha256:*) ;; *) c_ylw "  $SANDBOX_BASE is not pinned by digest — SANDBOX_PY_PIN in lib/settings.sh" ;; esac
  case "$SANDBOX_NODE" in *@sha256:*) ;; *) c_ylw "  $SANDBOX_NODE is not pinned by digest — SANDBOX_NODE_PIN in lib/settings.sh" ;; esac
  # Dockerfile on stdin: no build context is needed and none is sent.
  if ! podman exec -i "$C_DIND" docker build \
       --build-arg "HOST_UID=$HOST_UID" \
       --build-arg "HOST_GID=$HOST_GID" \
       --build-arg "BASE=$SANDBOX_BASE" \
       --build-arg "NODE=$SANDBOX_NODE" \
       -t "$IMG_SANDBOX" - < "$f" > "$log" 2>&1; then
    tail -40 "$log" >&2
    rm -f "$log"
    die "sandbox image build failed (full log was $log)"
  fi
  rm -f "$log"
  c_grn "  $IMG_SANDBOX built"
}

# SearXNG's entrypoint rewrites settings.yml in place to substitute the secret, so
# the file cannot be bind-mounted read-only from this repo. Copy it into the volume
# on every `up` instead, keeping etc/searxng/settings.yml as the source of truth.
# Fed on stdin, not through a bind: etc/ is deliberately not a machine share.
seed_searxng_config() {
  local src="$STACK_DIR/etc/searxng/settings.yml"
  [ -f "$src" ] || die "etc/searxng/settings.yml missing"
  podman run --rm -i --entrypoint sh \
    -v "$VOL_SEARX:/dest" \
    "$IMG_DIND" -c 'cat > /dest/settings.yml' < "$src" >/dev/null
}

start_searxng() {
  # Auto-provisioned, never prompted: it only signs this private instance's
  # preferences, and nothing outside amphora-net can reach the service.
  if ! secret_exists searxng_secret; then
    openssl rand -hex 32 | tr -d '\n' | podman secret create searxng_secret - >/dev/null
  fi
  seed_searxng_config
  podman rm -f "$C_SEARX" >/dev/null 2>&1 || true
  podman run -d \
    --name "$C_SEARX" \
    --label "$OWNER_LABEL=$STACK_DIR" \
    --network "$NET" --network-alias searxng \
    --restart unless-stopped \
    --memory 1g \
    -v "$VOL_SEARX:/etc/searxng" \
    --tmpfs /var/cache/searxng:rw,size=128m \
    --secret searxng_secret,type=env,target=SEARXNG_SECRET \
    "$IMG_SEARX" >/dev/null
  local i
  for i in $(seq 1 45); do
    # python3 rather than curl: the Hermes image guarantees Python, not curl.
    if podman exec "$C_HERMES" python3 -c \
         "import urllib.request as u; u.urlopen('http://searxng:8080/search?q=test&format=json', timeout=5).read(1)" \
         >/dev/null 2>&1; then
      c_grn "  searxng answering JSON"
      return 0
    fi
    sleep 2
  done
  c_ylw "  searxng not answering JSON yet — check: podman logs $C_SEARX"
  return 0
}

start_hermes() {
  # Checked before the old container goes, so a typo cannot leave Hermes down.
  mcs_level_ok "$MCS_HERMES" \
    || die "AMPHORA_HERMES_MCS_LEVEL '$MCS_HERMES' is not s0:cN,cM with N < M <= 1023"
  case "$TIMEZONE" in
    ''|*[!A-Za-z0-9_+/-]*) die "AMPHORA_TIMEZONE '$TIMEZONE' is not an IANA zone name such as America/New_York" ;;
  esac
  bind_source_check "$OUTBOX_HOST" "the outbox (AMPHORA_OUTBOX)" || return 1
  email_check || die "fix the email settings in etc/amphora.local (see etc/amphora.local.example)"
  signal_check || die "fix the Signal settings in etc/amphora.local (see etc/amphora.local.example)"
  matrix_check || die "fix the Matrix settings in etc/amphora.local (see etc/amphora.local.example)"
  profiles_ready || die "fix AMPHORA_PROFILES or etc/profiles/ (see etc/profiles/README.md)"
  if matrix_ready; then matrix_networks; fi
  podman rm -f "$C_HERMES" >/dev/null 2>&1 || true
  # shellcheck disable=SC2046
  podman run -d \
    --name "$C_HERMES" \
    --label "$OWNER_LABEL=$STACK_DIR" \
    --network "$NET" \
    --restart unless-stopped \
    --security-opt "label=level:$MCS_HERMES" \
    --memory "$MEM_HERMES" --cpus "$CPUS_HERMES" \
    -p "$BIND_ADDR:$PORT_DASH:9119" \
    -v "$VOL_DATA:/opt/data" \
    -v "$VOL_CERTS:/certs:ro" \
    -v "$OUTBOX_HOST:$SB_OUTBOX:ro" \
    --tmpfs "$SB_PROJECTS:ro,size=64k,mode=0555" \
    -e DOCKER_HOST="tcp://docker:2376" \
    -e DOCKER_TLS_VERIFY=1 \
    -e DOCKER_CERT_PATH=/certs/client \
    -e HERMES_DASHBOARD=1 \
    -e HERMES_WRITE_SAFE_ROOT="$WRITE_SAFE_ROOT" \
    -e HERMES_TIMEZONE="$TIMEZONE" \
    -e SEARXNG_URL="http://searxng:8080" \
    $(secret_args) \
    $(signal_args) \
    $(email_args) \
    $(matrix_args) \
    $(profile_secret_args) \
    $(directsdk_args) \
    "$IMG_HERMES" gateway run >/dev/null
}

# The sandbox half of every mount. This list has to agree with the binds on the dind
# container, so it is generated from the same source rather than maintained by hand in
# two files — the failure mode of a disagreement is an empty directory and no error.
# $1 is the inbound-document cache to carry at its own path: the default profile's unless
# a profile's config is being rendered.
config_volume_block() {
  local docs="${1:-$DATA_DOCS}"
  build_exposures
  printf '  docker_volumes:\n'
  local i=0
  while [ "$i" -lt "${#EX_SB[@]}" ]; do
    if [ "${EX_MODE[$i]}" = "ro" ]; then
      printf '    - "%s:%s:ro"\n' "${EX_DIND[$i]}" "${EX_SB[$i]}"
    else
      printf '    - "%s:%s"\n' "${EX_DIND[$i]}" "${EX_SB[$i]}"
    fi
    i=$((i + 1))
  done
  # Not an exposure: nothing on the Mac is bound, the files are secrets in dind (start_dind).
  if testbed_enabled; then printf '    - "%s:%s:ro"\n' "$SB_TESTBED" "$SB_TESTBED"; fi
  printf '    - "%s:%s:ro"\n' "$docs" "$docs"
}

# etc/config.yaml is copied verbatim except between two pairs of markers: the mounts,
# from etc/mounts, and the profiles, from AMPHORA_PROFILES (lib/profiles.sh). Without the
# mount markers — an older config.yaml, say — the volume list is left as the file has it,
# and said so, rather than quietly giving the agent one nothing else here agrees with.
# $2 names a profile: its documents cache, and no routes, which are the default's alone.
render_config() {
  local dest="$1" prof="${2:-}" src="$STACK_DIR/etc/config.yaml" mblock="" pblock="" docs
  docs="$DATA_DOCS"
  [ -z "$prof" ] || docs="$DATA_ROOT/profiles/$prof/cache/documents"
  if ! grep -qF "$MOUNT_MARK_BEGIN" "$src" || ! grep -qF "$MOUNT_MARK_END" "$src"; then
    c_ylw "  no '$MOUNT_MARK_BEGIN' block in etc/config.yaml — its docker_volumes go as written"
    info "  the agent will get whatever docker_volumes that file lists, which is not"
    info "  necessarily what 'amphoractl mount ls' shows"
  else
    mblock="$(config_volume_block "$docs")"
  fi
  if [ -z "$prof" ]; then
    pblock="$(profiles_block)"
    if [ -n "$pblock" ] && ! grep -qF "$PROFILE_MARK_BEGIN" "$src"; then
      c_red "  no '$PROFILE_MARK_BEGIN' block in etc/config.yaml — the profiles have no routes"
      return 1
    fi
  fi
  # Done in bash rather than awk. macOS ships the one-true-awk, which rejects a newline
  # inside a -v assignment outright ("awk: newline in string"), so a generated block
  # cannot be passed to it that way at all — and gawk accepts it, so a Linux test says
  # nothing about this. Same class as the bash 3.2 rule above cmd_signal.
  local line skip=0
  : > "$dest"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *"$MOUNT_MARK_BEGIN"*)
        printf '%s\n' "$line" >> "$dest"
        if [ -n "$mblock" ]; then printf '%s\n' "$mblock" >> "$dest"; skip=1; fi
        continue ;;
      *"$PROFILE_MARK_BEGIN"*)
        printf '%s\n' "$line" >> "$dest"
        if [ -n "$pblock" ]; then printf '%s\n' "$pblock" >> "$dest"; fi
        skip=1
        continue ;;
      *"$MOUNT_MARK_END"*|*"$PROFILE_MARK_END"*)
        skip=0 ;;
    esac
    if [ "$skip" -eq 0 ]; then printf '%s\n' "$line" >> "$dest"; fi
  done < "$src"
}

push_config() {
  [ -f "$STACK_DIR/etc/config.yaml" ] || { c_ylw "  etc/config.yaml missing — skipped"; return 0; }
  local i staged
  staged="${TMPDIR:-/tmp}/amphoractl-config.$$.yaml"
  if ! render_config "$staged"; then
    rm -f "$staged"
    c_red "  config.yaml not rendered — nothing pushed"
    return 1
  fi
  for i in $(seq 1 60); do
    podman exec "$C_HERMES" test -f /opt/data/config.yaml >/dev/null 2>&1 && break
    sleep 1
  done
  podman cp "$staged" "$C_HERMES:/opt/data/config.yaml"
  rm -f "$staged"
  podman exec --user root "$C_HERMES" chown 10000:10000 /opt/data/config.yaml
  c_grn "  config.yaml pushed into the data volume"
  push_profiles
}

# Before anything is removed: podman run would pull a missing image itself, but only after
# the old container has gone, and a failed pull would then leave the stack down.
ensure_hermes_image() {
  podman image exists "$IMG_HERMES" && return 0
  echo "pulling $IMG_HERMES"
  podman pull "$IMG_HERMES" >/dev/null || die "could not pull $IMG_HERMES — nothing was changed"
}

cmd_up() {
  local feeds_ok=1 audit_ok=1
  need_podman
  require_secrets
  signal_check || die "fix the Signal settings in etc/amphora.local"
  matrix_check || die "fix the Matrix settings in etc/amphora.local"
  profiles_ready || die "fix AMPHORA_PROFILES or etc/profiles/ (see etc/profiles/README.md)"
  ensure_hermes_image
  ensure_infra
  echo "starting inner container engine"
  start_dind
  echo "building the agent sandbox image"
  build_sandbox
  # Optional like the feeds below, and contained the same way. Before Hermes, so that its
  # first command is recorded.
  if audit_enabled; then
    echo "building and starting the audit record"
    if ! ( start_audit ); then
      audit_ok=0
      c_ylw "  nothing is being recorded — carrying on without it"
    fi
  else
    remove_audit
    audit_schedule_off
  fi
  # The sandbox container lives in the dind volume and survives down/up, so a
  # rebuilt image would be ignored until the stale container is removed.
  cmd_reset_sandbox
  if signal_enabled; then
    if signal_registered; then
      echo "building the Signal relay and starting signal-cli"
      build_signal_relay
      start_signal
    else
      c_ylw "signal: $SIGNAL_ACCOUNT is not registered yet — amphoractl signal register '<captcha>'"
    fi
  else
    # Switched off since: nothing else would remove it, and it can still send as the bot.
    remove_signal
  fi
  if email_enabled; then
    email_check || die "fix the email settings in etc/amphora.local (see etc/amphora.local.example)"
    echo "building and starting the mail relay"
    build_mail
  fi
  start_mail
  if matrix_enabled; then
    if matrix_ready; then
      echo "starting the Matrix homeserver"
      start_matrix
      if matrix_py - wait </dev/null; then c_grn "  homeserver answering"
      else c_ylw "  homeserver not answering yet — amphoractl logs matrix"; fi
    else
      c_ylw "matrix: no accounts yet — amphoractl matrix init, then matrix rooms"
    fi
  fi
  retire_matrix || true
  # The fetcher is optional and nothing else depends on it, so its failures cost the
  # digest and never the agent: a list that does not parse once stopped `up` here, with
  # Hermes and SearXNG still to start. The subshell is what contains the `die`s; a
  # fetcher that was already running is left as it was.
  if feeds_enabled; then echo "building and starting the feeds fetcher"; fi
  if ! ( if feeds_enabled; then build_feeds; fi && start_feeds ); then
    feeds_ok=0
    c_ylw "  feeds not started — carrying on without it; fix the above, then: amphoractl feeds push"
  fi
  echo "starting hermes"
  start_hermes
  push_config
  echo "starting searxng"
  start_searxng
  podman restart "$C_HERMES" >/dev/null
  echo "checking the hermes -> engine link"
  if check_engine_link; then c_grn "  ok"; else c_ylw "  engine link is down — see the error above"; fi
  c_grn "up"
  info "dashboard  http://$BIND_ADDR:$PORT_DASH"
  info "chat       amphoractl chat"
  if signal_enabled; then info "signal     amphoractl signal status"; fi
  if email_enabled; then info "email      $EMAIL_ACCOUNT — amphoractl doctor"; fi
  if matrix_enabled; then info "matrix     https://$MATRIX_SERVER through tailscale serve — amphoractl matrix status"; fi
  if [ "$feeds_ok" = 0 ]; then c_ylw "feeds      NOT started — see the error above, then: amphoractl feeds push"; fi
  if [ "$audit_ok" = 0 ]; then c_ylw "audit      NOT recording — see the error above, then: amphoractl up"; fi
  testbed_reminder
}

cmd_down() {
  need_podman
  podman rm -f "$C_HERMES" >/dev/null 2>&1 || true
  podman rm -f "$C_SEARX"  >/dev/null 2>&1 || true
  remove_signal
  remove_matrix || true
  podman rm -f "$C_MAIL"   >/dev/null 2>&1 || true
  podman rm -f "$C_FEEDS"  >/dev/null 2>&1 || true
  remove_audit
  podman rm -f "$C_DIND"   >/dev/null 2>&1 || true
  c_grn "down (volumes and secrets kept)"
}

# Recreate rather than restart: environment variables are fixed when a container is
# created, so `podman restart` would keep stale ones. Callers have run owner_check.
cmd_config_push() {
  require_secrets
  profiles_ready || die "fix AMPHORA_PROFILES or etc/profiles/ (see etc/profiles/README.md)"
  ensure_hermes_image
  ensure_infra
  push_config
  email_check || die "fix the email settings in etc/amphora.local"
  signal_check || die "fix the Signal settings in etc/amphora.local"
  matrix_check || die "fix the Matrix settings in etc/amphora.local"
  start_mail
  refresh_signal
  start_hermes
  retire_matrix || true
  # The sandbox's mounts are fixed when it is created, so a changed docker_volumes reaches
  # the agent only in a new one. Hermes was just recreated, so nothing is mid-command.
  cmd_reset_sandbox
  if check_engine_link; then c_grn "recreated"; else c_ylw "recreated, engine link down"; fi
}

cmd_status() {
  need_podman
  podman ps --filter "name=^${C_HERMES}$" --filter "name=^${C_DIND}$" --filter "name=^${C_SEARX}$" --filter "name=^${C_SIGNAL}$" --filter "name=^${C_SIGRELAY}$" --filter "name=^${C_MAIL}$" --filter "name=^${C_MATRIX}$" --filter "name=^${C_FEEDS}$" \
    --filter "name=^${C_FLOWS}$" --filter "name=^${C_COLLECT}$" --filter "name=^${C_LOGS}$" \
    --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
  if running "$C_DIND"; then
    echo
    echo "sandbox containers inside the inner engine:"
    podman exec "$C_DIND" docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}' || true
  fi
}

cmd_logs() {
  need_podman
  local c
  # From the VM's journal, by name: `podman logs` knows only the current container, and
  # every `up` makes a new one. Nothing is stored by this.
  if [ "${2:-}" = "--since" ]; then
    case "${3:-}" in ''|*[!A-Za-z0-9:\ .-]*) die "usage: amphoractl logs <name> --since <2h | 3d | 'YYYY-MM-DD HH:MM'>" ;; esac
    case "$1" in
      hermes|dind|searxng|signal|signal-relay|mail|matrix|feeds|flows|fluentbit) ;;
      *) die "no journal for '$1'" ;;
    esac
    c="amphora-$1"; if [ "$1" = hermes ]; then c="$C_HERMES"; fi
    case "$3" in *[0-9][smhd]) set -- "$1" "$2" "-$3" ;; esac
    podman machine ssh "$MACHINE" "sudo journalctl --no-pager -o short-iso --since '$3' CONTAINER_NAME=$c" \
      | LC_ALL=C tr -d '\000-\010\013-\037\177'
    return
  fi
  case "${1:-hermes}" in
    hermes)  podman logs -f "$C_HERMES" ;;
    dind)    podman logs -f "$C_DIND" ;;
    searxng) podman logs -f "$C_SEARX" ;;
    signal)  signal_logs ;;
    signal-relay) podman logs -f "$C_SIGRELAY" ;;
    mail)    podman logs -f "$C_MAIL" ;;
    matrix)  podman logs -f "$C_MATRIX" ;;
    feeds)   podman logs -f "$C_FEEDS" ;;
    flows)   podman logs -f "$C_FLOWS" ;;
    fluentbit) podman logs -f "$C_COLLECT" ;;
    agent)   podman exec -it "$C_HERMES" hermes logs --follow ;;
    *) die "usage: amphoractl logs [hermes|dind|searxng|signal|signal-relay|mail|matrix|feeds|flows|fluentbit|agent] [--since <time>]" ;;
  esac
}

# Hermes is pinned (HERMES_PIN), so a plain update moves only the images that follow a
# tag, and ends by saying whether a newer stable Hermes is waiting. --notes-read takes it,
# in the same run: the flag is the record that its release notes were read, since an
# upgrade can change the toolsets, the state schema or a path this stack depends on, and
# going back past a state migration costs data. It is a promote in all but source — clean
# main, snapshot first, a commit, a line in the deploy log that `rollback --data` reads, a
# push — and then up. dev has to take the commit from origin before its next promote.
#
# The target is :stable unless --version names a tag. Any tag that is not the current
# stable release is warned about and asked for; one older than the running pin is
# refused, because an older Hermes cannot open a newer state.db — rollback --data is the
# way back.
cmd_update() {
  local notes=0 tag="" from to f="$STACK_DIR/lib/settings.sh" a note
  case "${1:-}" in check) cmd_update_check; return ;; esac
  while [ $# -gt 0 ]; do
    case "$1" in
      --notes-read) notes=1 ;;
      --version)    [ -n "${2:-}" ] || die "--version needs a tag, e.g. --version v0.24.0"
                    tag="$2"; shift ;;
      --version=*)  tag="${1#--version=}" ;;
      *) die "usage: amphoractl update [--notes-read [--version <tag>]] | update check" ;;
    esac
    shift
  done
  case "$tag" in
    *[!A-Za-z0-9._-]*) die "not a tag: $tag" ;;
    stable) tag="" ;;
  esac
  [ -z "$tag" ] || [ "$notes" = 1 ] || die "--version takes a release, so it needs --notes-read"
  need_podman
  hermes_stable_probe
  hermes_target_probe "$tag"
  if hermes_target_pinned || [ "$notes" = 0 ]; then
    [ -z "$tag" ] || ! hermes_target_pinned || c_grn "$tag is already the pin"
    podman pull "$IMG_DIND"
    podman pull "$IMG_SEARX"
    cmd_backup run
    cmd_up
    if hermes_stable_pinned; then
      c_grn "Hermes is on the stable release"
    elif [ "$(hermes_ver_cmp "$STABLE_VER" "$PIN_VER")" = 1 ]; then
      c_ylw "Hermes $STABLE_VER is the stable release; you run ${PIN_VER:-an unknown version}. Read its release notes:"
      info "$HERMES_NOTES_URL"
      info "then take it: amphoractl update --notes-read"
    else
      info "Hermes ${PIN_VER:-(version unknown)} is pinned; stable is ${STABLE_VER:-(version unknown)}"
    fi
    return 0
  fi
  [ -z "${AMPHORA_HERMES_IMAGE:-}" ] \
    || die "AMPHORA_HERMES_IMAGE overrides the pin, so pinning would change nothing — unset it first"
  hermes_target_notices || die "nothing changed"
  if [ -n "$tag" ] && [ "$TARGET_ID" != "$STABLE_ID" ]; then
    read -r -p "Take Hermes ${TARGET_VER:-$tag}, which is not the stable release? [y/N] " a
    [ "$a" = "y" ] || { echo "aborted — nothing changed"; return 0; }
  fi
  deploy_preflight
  [ "$(grep -c '^HERMES_PIN=' "$f")" = 1 ] || die "expected exactly one HERMES_PIN= line in $f"
  from="$(git_here rev-parse HEAD)"
  podman pull "$IMG_DIND"
  podman pull "$IMG_SEARX"
  cmd_backup run
  [ -n "$LAST_SNAPSHOT" ] || die "no snapshot was taken — nothing changed"
  note="${TARGET_VER:-version unknown}"
  if [ -n "$tag" ] && [ "$TARGET_ID" != "$STABLE_ID" ]; then
    [ "$tag" = "$TARGET_VER" ] || note="$note, tag $tag"
    note="$note, not stable"
  fi
  hermes_write_pin "$f" "HERMES_PIN=\"$TARGET_DIGEST\"  # $note; notes read $(date +%Y-%m-%d)"
  git_here commit -q -m "Hermes: pin ${TARGET_VER:-$TARGET_DIGEST}" \
    -m "From :${tag:-stable} ($note). Release notes read; taken by amphoractl update --notes-read." \
    -- lib/settings.sh \
    || { git_here checkout -- lib/settings.sh; die "could not commit the pin — nothing changed but the snapshot"; }
  to="$(git_here rev-parse HEAD)"
  mkdir -p "$(dirname "$DEPLOY_LOG")"
  printf '%s update %s %s %s\n' "$(date +%Y%m%d-%H%M%S)" "$from" "$to" "$LAST_SNAPSHOT" >> "$DEPLOY_LOG"
  c_grn "main is now $(git_here rev-parse --short HEAD): Hermes ${TARGET_VER:-$TARGET_DIGEST}"
  if git_here remote get-url origin >/dev/null 2>&1; then
    git_here push -q origin main || c_ylw "  push to origin failed — main is ahead of it"
  fi
  info "undo with: amphoractl rollback --data"
  info "dev: git pull --ff-only origin main, before the next promote"
  # A new process: this one still holds the old pin.
  exec "$STACK_DIR/bin/amphoractl" up
}

# What a non-stable target means, said before anything changes. Fails on a downgrade.
hermes_target_notices() {
  if [ "$(hermes_ver_cmp "$TARGET_VER" "$PIN_VER")" = -1 ]; then
    c_red "refused: $TARGET_VER is older than the pinned $PIN_VER, and an older Hermes cannot open"
    c_red "  a newer state.db. To go back to before an update: amphoractl rollback --data"
    return 1
  fi
  [ -n "$TARGET_TAG" ] || return 0
  if [ "$TARGET_ID" = "$STABLE_ID" ]; then
    info "notice: $TARGET_TAG is the current stable release (${STABLE_VER:-version unknown})"
  else
    c_ylw "warning: ${TARGET_VER:-$TARGET_TAG} is not the stable release (${STABLE_VER:-version unknown})"
    case "$(hermes_ver_cmp "$TARGET_VER" "$STABLE_VER")" in
      1) c_ylw "  it is newer than stable: a release upstream has not marked stable yet" ;;
      -1) c_ylw "  it is older than stable" ;;
      '') c_ylw "  its version could not be compared with stable's" ;;
    esac
  fi
  case "$(printf '%s' "$TARGET_TAG" | tr 'A-Z' 'a-z')" in
    latest|edge)
      c_ylw "  '$TARGET_TAG' is a moving tag: the pin records today's image, which may not be a release" ;;
    main|master|dev|nightly|*nightly*|*-dev*|*dev[0-9]*)
      c_ylw "  '$TARGET_TAG' names a development build, not a release" ;;
    *rc*|*alpha*|*beta*|*pre*)
      c_ylw "  '$TARGET_TAG' is named as a pre-release" ;;
  esac
  if [ -n "$TARGET_VER" ] && [ "$TARGET_ID" != "$STABLE_ID" ]; then
    info "its release notes: $HERMES_NOTES_URL"
  fi
  return 0
}

# Prints 1, 0 or -1 for vA.B.C against vX.Y.Z, and nothing if either is not that shape
# (a suffix such as -rc1 is compared on its numbers only).
hermes_ver_cmp() {
  local a b i x y
  a="$(printf '%s' "$1" | sed -n 's/^v\{0,1\}\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')"
  b="$(printf '%s' "$2" | sed -n 's/^v\{0,1\}\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\).*/\1/p')"
  [ -n "$a" ] && [ -n "$b" ] || return 0
  for i in 1 2 3; do
    x="$(printf '%s' "$a" | cut -d. -f$i)"; y="$(printf '%s' "$b" | cut -d. -f$i)"
    if [ "$x" -gt "$y" ]; then echo 1; return 0; fi
    if [ "$x" -lt "$y" ]; then echo -1; return 0; fi
  done
  echo 0
}

# A throwaway container with no network and no volumes: it cannot touch the live state.
hermes_image_version() {
  local out
  out="$(podman run --rm --network none --entrypoint /opt/hermes/bin/hermes "$1" --version 2>/dev/null)" || out=""
  out="$(printf '%s\n' "$out" | sed -n 's/^Hermes Agent *//p' | sed -n 1p)"
  printf '%s' "${out:-version unknown}"
}

HERMES_NOTES_URL="https://github.com/NousResearch/hermes-agent/releases"

# Pulls one tag and sets PROBE_ID, PROBE_DIGEST (the manifest list's, the one Hub shows)
# and PROBE_VER (e.g. v0.24.0, or empty).
hermes_probe() {
  local ref="$HERMES_REPO:$1" ver
  echo "pulling $ref"
  podman pull "$ref" >/dev/null || die "could not pull $ref — is '$1' a published tag?"
  PROBE_ID="$(podman image inspect "$ref" --format '{{.Id}}')"
  # Not `image inspect`: its digest is this architecture's; the list's is the one Hub shows.
  PROBE_DIGEST="$(podman image ls --digests --filter "reference=$ref" --format '{{.Digest}}' | sed -n 1p)"
  case "$PROBE_DIGEST" in sha256:*) ;; *) die "could not read the digest of $ref" ;; esac
  ver="$(hermes_image_version "$ref")"
  PROBE_VER="${ver%% *}"
  [ "$ver" = "version unknown" ] && PROBE_VER=""
  return 0
}

# Sets STABLE_ID/DIGEST/VER, and PIN_ID/PIN_VER for the configured image. Changes
# nothing running; the pinned image is pulled if it is not here yet.
hermes_stable_probe() {
  local ver
  hermes_probe stable
  STABLE_ID="$PROBE_ID"; STABLE_DIGEST="$PROBE_DIGEST"; STABLE_VER="$PROBE_VER"
  info "stable   ${STABLE_VER:-version unknown}"
  if [ "$STABLE_DIGEST" = "$HERMES_PIN" ]; then
    PIN_ID="$STABLE_ID"; PIN_VER="$STABLE_VER"
  else
    PIN_ID="$(podman image inspect "$IMG_HERMES" --format '{{.Id}}' 2>/dev/null || true)"
    ver="$(hermes_image_version "$IMG_HERMES")"
    PIN_VER="${ver%% *}"
    [ "$ver" = "version unknown" ] && PIN_VER=""
  fi
  info "pinned   ${PIN_VER:-version unknown}"
  if [ -n "${AMPHORA_HERMES_IMAGE:-}" ]; then
    c_ylw "  AMPHORA_HERMES_IMAGE is set and overrides the pin: $AMPHORA_HERMES_IMAGE"
  fi
}

# Sets TARGET_*: :stable when no tag is given, else that tag. After hermes_stable_probe.
hermes_target_probe() {
  TARGET_TAG="$1"
  if [ -z "$1" ]; then
    TARGET_ID="$STABLE_ID"; TARGET_DIGEST="$STABLE_DIGEST"; TARGET_VER="$STABLE_VER"
    return 0
  fi
  hermes_probe "$1"
  TARGET_ID="$PROBE_ID"; TARGET_DIGEST="$PROBE_DIGEST"; TARGET_VER="$PROBE_VER"
  info "target   ${TARGET_VER:-version unknown}$( [ "$TARGET_VER" = "$1" ] || printf ' (tag %s)' "$1")"
}

# By digest as well as id: the pinned image need not have been pulled here yet.
hermes_stable_pinned() {
  [ "$STABLE_DIGEST" = "$HERMES_PIN" ] || [ "$STABLE_ID" = "$PIN_ID" ]
}
hermes_target_pinned() {
  [ "$TARGET_DIGEST" = "$HERMES_PIN" ] || [ "$TARGET_ID" = "$PIN_ID" ]
}

# Replaces the one HERMES_PIN= line. In place (cat >), not sed -i or mv, so the file
# keeps its mode.
hermes_write_pin() {
  local f="$1" line="$2" tmp
  tmp="$(mktemp)" || die "mktemp failed"
  awk -v l="$line" '/^HERMES_PIN=/ { print l; next } { print }' "$f" > "$tmp" \
    || { rm -f "$tmp"; die "could not rewrite $f"; }
  cat "$tmp" > "$f"
  rm -f "$tmp"
  /bin/bash -n "$f" || { git_here checkout -- lib/settings.sh; die "the new pin did not parse — reverted"; }
}

# Downloads the stable release and reports it. The running container is not touched.
cmd_update_check() {
  local runid=""
  need_podman
  runid="$(podman inspect "$C_HERMES" --format '{{.Image}}' 2>/dev/null || true)"
  if [ -n "$runid" ]; then info "running  $(hermes_image_version "$runid")"; else info "running  no hermes container"; fi
  hermes_stable_probe
  if hermes_stable_pinned; then
    if [ "$STABLE_ID" = "$runid" ]; then c_grn "up to date"; else c_ylw "configured but not running — amphoractl up"; fi
    return 0
  fi
  c_ylw "stable differs from the configured image; read the notes before taking it:"
  info "$HERMES_NOTES_URL"
  echo "then, in the live checkout: amphoractl update --notes-read"
}

# Not a command since 2026-12-14: up, config push and build-sandbox each end with it.
cmd_reset_sandbox() {
  need_podman
  podman exec "$C_DIND" sh -c \
    'ids=$(docker ps -aq --filter label=hermes-task-id); [ -n "$ids" ] && docker rm -f $ids' \
    >/dev/null 2>&1 || true
  c_grn "agent sandbox containers removed — the next tool call creates a fresh one"
}

cmd_nuke() {
  need_podman
  read -r -p "Delete containers, volumes, network AND secrets? All Hermes state is lost. [y/N] " a
  [ "$a" = "y" ] || { echo "aborted"; return 0; }
  cmd_down
  podman volume rm -f "$VOL_DATA" "$VOL_DIND" "$VOL_CERTS" "$VOL_SEARX" "$VOL_FEEDS" "$VOL_LOGS" "$VOL_COLLECT" >/dev/null 2>&1 || true
  audit_schedule_off   # the archive on the Mac stays
  # Kept out of the sweep above on purpose: this one cannot be rebuilt by running up again.
  if podman volume exists "$VOL_SIGNAL" 2>/dev/null; then
    c_ylw "$VOL_SIGNAL holds the Signal account's identity keys."
    info "Deleting it does NOT deregister the number at Signal — a later register will"
    info "need --reregister, or 'amphoractl signal reset server' first."
    read -r -p "Delete it as well? [y/N] " sa
    if [ "$sa" = "y" ]; then podman volume rm -f "$VOL_SIGNAL" >/dev/null 2>&1 || true; fi
  fi
  # The same for Matrix: up does not rebuild accounts, rooms or their history.
  if podman volume exists "$VOL_MATRIX" 2>/dev/null; then
    c_ylw "$VOL_MATRIX holds the Matrix accounts, rooms and their history."
    info "Without it the server starts empty: matrix init again, and new rooms."
    read -r -p "Delete it as well? [y/N] " sa
    if [ "$sa" = "y" ]; then podman volume rm -f "$VOL_MATRIX" >/dev/null 2>&1 || true; fi
  fi
  podman network rm -f "$NET_SIGNAL" >/dev/null 2>&1 || true
  podman network rm -f "$NET_SIGNALD" >/dev/null 2>&1 || true
  podman network rm -f "$NET_MAIL" >/dev/null 2>&1 || true
  podman network rm -f "$NET_MATRIX" >/dev/null 2>&1 || true
  podman network rm -f "$NET_FEEDS" >/dev/null 2>&1 || true
  podman network rm -f "$NET_AUDIT" >/dev/null 2>&1 || true
  podman secret rm "$SECRET_AUDIT" >/dev/null 2>&1 || true
  podman secret rm searxng_secret >/dev/null 2>&1 || true
  podman network rm -f "$NET" >/dev/null 2>&1 || true
  cmd_secrets rm
  c_grn "nuked"
}

cmd_project() {
  local action name
  action="${1:-ls}"
  case "$action" in
    ls)
      if [ -n "$(ls -A "$WORKSPACE_HOST" 2>/dev/null)" ]; then
        ls -1 "$WORKSPACE_HOST"
      else
        info "no projects yet — amphoractl project new <name>"
      fi ;;
    new)
      shift; name="${1:-}"
      [ -n "$name" ] || die "usage: amphoractl project new <name>"
      case "$name" in
        */*|.*) die "project name must be a plain folder name" ;;
      esac
      if [ -d "$WORKSPACE_HOST/$name" ]; then die "$name already exists"; fi
      mkdir -p "$WORKSPACE_HOST/$name"
      c_grn "created projects/$name  ->  /projects/$name in the sandbox" ;;
    *) die "usage: amphoractl project [ls|new <name>]" ;;
  esac
}
