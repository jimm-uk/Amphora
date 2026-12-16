# shellcheck shell=bash
# Audit and debug records: what the agent ran, where its sandbox connected, what left by the
# relays, and the stack's warnings. Sourced by bin/amphoractl, never run on its own.
#
# Off unless AMPHORA_AUDIT=1. Every part is an ordinary tool with configuration in etc/audit/:
#   dind               docker events, printed to its log (DIND_EVENTS_SH in lifecycle.sh)
#   amphora-flows      ulogd2 in dind's network namespace: each connection, and its bytes
#   amphora-fluentbit  Fluent Bit: reads the VM's journal, selects, redacts, forwards
#   amphora-logs       VictoriaLogs: search, 90 days; its query page on the Mac's loopback
# and, every five minutes, launchd has `audit archive` copy what is new into
# <runtime>/logs/audit on the Mac. That copy is the record: the Mac pulls it, it is in no
# machine share, and nothing in the VM can reach what has been copied. The store can be
# altered by root in the VM, and rebuilt from the archive with `audit reload`.
AUDIT="${AMPHORA_AUDIT:-}"
AUDIT_KEEP_DAYS="${AMPHORA_AUDIT_KEEP_DAYS:-90}"
AUDIT_PORT=9428                    # on 127.0.0.1 only, never AMPHORA_BIND_ADDR
AUDIT_DIR="$RUNTIME_DIR/logs/audit"
C_FLOWS="amphora-flows"
C_COLLECT="amphora-fluentbit"      # etc/audit/fluent-bit.yaml must never read these two
C_LOGS="amphora-logs"
NET_AUDIT="amphora-audit-net"      # members: amphora-fluentbit, amphora-logs. Never dind or hermes.
VOL_LOGS="amphora-logs-data"
VOL_COLLECT="amphora-fluentbit-state"
SECRET_AUDIT="amphora_audit_password"
IMG_FLOWS="amphora-flows:local"
IMG_COLLECT="amphora-fluentbit:local"
# Pinned by digest, so an upgrade is a commit.
AUDIT_FLUENTBIT="docker.io/fluent/fluent-bit@sha256:eea52a2acac36efb36a1c19b14adce3b739ac2fe75aaa1a2cb6947a314db4caa"  # 5.2.2
IMG_LOGS="docker.io/victoriametrics/victoria-logs@sha256:66f069eca6c23ac2480e4344df62e70875834d90659d54897ab8ab46380ab673"  # v1.56.0
# Fixed for the reason Hermes' is (MCS_HERMES): a recreate at a fresh level cannot read
# what the last one wrote.
MCS_LOGS="s0:c423,c911"
# A day's file on the Mac stops here: the agent decides how much there is to record, and must
# not be able to fill the disk. Connections are what it can make in quantity, so they are left
# out first and everything else goes on being copied, up to twice this: otherwise a flood of
# them would be a way to keep later commands out. A `gap` line says what was left out.
AUDIT_DAY_MAX=$((512 * 1024 * 1024))
AUDIT_LABEL="local.amphora.audit"
AUDIT_PLIST="$HOME/Library/LaunchAgents/$AUDIT_LABEL.plist"
AUDIT_NOTED=0

audit_enabled() { [ "$AUDIT" = 1 ]; }

audit_check() {
  case "$AUDIT" in ''|0|1) ;; *) c_red "  AMPHORA_AUDIT is '$AUDIT' — 1 switches it on, empty off"; return 1 ;; esac
  case "$AUDIT_KEEP_DAYS" in
    ''|0*|*[!0-9]*) c_red "  AMPHORA_AUDIT_KEEP_DAYS '$AUDIT_KEEP_DAYS' is not a whole number of days"; return 1 ;;
  esac
}

# Owner-only, and ignoring itself, for the reasons in backup_guard_gitignore.
audit_dir_ready() {
  mkdir -p "$AUDIT_DIR" && chmod 700 "$AUDIT_DIR" || return 1
  if [ ! -f "$AUDIT_DIR/.gitignore" ]; then
    printf '# The record of what the agent ran. Never commit it.\n*\n' > "$AUDIT_DIR/.gitignore"
  fi
}

# 0 when the folder is inside a machine share, so that the VM could rewrite the record.
audit_dir_shared() {
  load_machine_shares || return 1
  under_share "$(cd "$AUDIT_DIR" 2>/dev/null && pwd -P || printf '%s' "$AUDIT_DIR")"
}

# One line for a command that changes the stack, from owner_check. Its first two words and
# never more: a later argument can be a captcha, a PIN or a message. Never fails a command.
audit_operator() {
  if ! audit_enabled || [ "$AUDIT_NOTED" = 1 ]; then return 0; fi
  AUDIT_NOTED=1
  local a
  a="$(printf '%s' "${AMPHORA_CMD:-}" | LC_ALL=C tr -cd 'A-Za-z0-9 ._-' | cut -c1-60)"
  ( umask 077; audit_dir_ready && printf '{"_time":"%s","kind":"operator","service.name":"amphoractl","_msg":"%s"}\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$a" >> "$AUDIT_DIR/operator.jsonl" ) 2>/dev/null || true
}

# ------------------------------------------------------------------- containers --

build_audit() {
  local log="${TMPDIR:-/tmp}/amphoractl-audit-build.$$.log" t img
  for t in flows collector; do
    case "$t" in flows) img="$IMG_FLOWS" ;; *) img="$IMG_COLLECT" ;; esac
    if ! podman build -t "$img" --target "$t" --build-arg FLUENTBIT="$AUDIT_FLUENTBIT" \
           "$STACK_DIR/etc/audit" > "$log" 2>&1; then
      tail -20 "$log" >&2
      rm -f "$log"
      die "audit image build failed ($t)"
    fi
  done
  rm -f "$log"
  c_grn "  $IMG_FLOWS and $IMG_COLLECT built"
}

# Before every removal of dind: podman refuses to remove a container whose network
# namespace another one is using, and start_dind would then find the name taken.
stop_flows() { podman rm -f "$C_FLOWS" >/dev/null 2>&1 || true; }

# In dind's namespace, because that is where a sandbox's connections still carry its own
# address. NET_ADMIN there could also undo the egress filter, so it mounts nothing, listens
# on nothing and takes no input but the kernel's.
start_flows() {
  stop_flows
  podman run -d \
    --name "$C_FLOWS" \
    --label "$OWNER_LABEL=$STACK_DIR" \
    --network "container:$C_DIND" \
    --restart unless-stopped \
    --read-only --cap-drop all --cap-add NET_ADMIN --security-opt no-new-privileges \
    --memory 32m --pids-limit 16 \
    "$IMG_FLOWS" >/dev/null
}

start_logs() {
  local i
  if ! secret_exists "$SECRET_AUDIT"; then
    openssl rand -hex 24 | tr -d '\n' | podman secret create "$SECRET_AUDIT" - >/dev/null
  fi
  podman network exists "$NET_AUDIT" 2>/dev/null || podman network create "$NET_AUDIT" >/dev/null
  podman rm -f "$C_COLLECT" "$C_LOGS" >/dev/null 2>&1 || true
  podman run -d \
    --name "$C_LOGS" \
    --label "$OWNER_LABEL=$STACK_DIR" \
    --network "$NET_AUDIT" --network-alias logs \
    --restart unless-stopped \
    --read-only --cap-drop all --security-opt no-new-privileges \
    --security-opt "label=level:$MCS_LOGS" \
    --memory 256m --pids-limit 256 \
    -p "127.0.0.1:$AUDIT_PORT:9428" \
    -v "$VOL_LOGS:/data" \
    --secret "$SECRET_AUDIT" \
    "$IMG_LOGS" \
    -storageDataPath=/data \
    -retentionPeriod="${AUDIT_KEEP_DAYS}d" \
    -retention.maxDiskSpaceUsageBytes=2GiB \
    -memory.allowedBytes=128MiB \
    -http.disableCORS \
    -httpAuth.username=amphora \
    -httpAuth.password="file:///run/secrets/$SECRET_AUDIT" >/dev/null || return 1
  for i in $(seq 1 20); do
    if audit_curl /health >/dev/null 2>&1; then break; fi
    sleep 1
  done
  # Labels off: the journal belongs to the VM, not to a container.
  podman run -d \
    --name "$C_COLLECT" \
    --label "$OWNER_LABEL=$STACK_DIR" \
    --network "$NET_AUDIT" \
    --restart unless-stopped \
    --read-only --cap-drop all --security-opt no-new-privileges \
    --security-opt label=disable \
    --memory 96m --pids-limit 64 \
    -v /var/log/journal:/var/log/journal:ro \
    -v "$VOL_COLLECT:/state" \
    --secret "$SECRET_AUDIT,type=env,target=AUDIT_PASSWORD" \
    "$IMG_COLLECT" >/dev/null
}

# From `up`, in a subshell: this is optional and a failure must not stop the stack.
start_audit() {
  audit_check || return 1
  audit_dir_ready || { c_red "  cannot write $AUDIT_DIR"; return 1; }
  if audit_dir_shared; then
    c_red "  $AUDIT_DIR is inside a machine share, so the VM could rewrite the record — not started"
    return 1
  fi
  build_audit
  start_flows || return 1
  start_logs || return 1
  audit_schedule_on || return 1
  c_grn "  recording — amphoractl audit status"
}

remove_audit() {
  stop_flows
  podman rm -f "$C_COLLECT" "$C_LOGS" >/dev/null 2>&1 || true
}

# ----------------------------------------------------------------------- archive --

# audit_curl <path> [curl args]. The password goes in on stdin: an argument is readable by
# every process on the Mac.
audit_curl() {
  local path="$1" pw
  shift
  pw="$(podman secret inspect --showsecret --format '{{.SecretData}}' "$SECRET_AUDIT" 2>/dev/null | tr -d '\r\n')"
  [ -n "$pw" ] || { c_red "  no audit login yet — amphoractl up" >&2; return 1; }
  printf 'user = "amphora:%s"\n' "$pw" \
    | curl -K - -fsS --noproxy '*' -m 120 "http://127.0.0.1:$AUDIT_PORT$path" ${1+"$@"}
}

# Seconds since the epoch, written out in UTC: GNU date first, then BSD's.
audit_utc() {
  date -u -d "@$1" "+$2" 2>/dev/null || date -u -r "$1" "+$2"
}

# LogsQL for a span of seconds, its end not included.
audit_span() {
  printf '_time:[%s, %s)' "$(audit_utc "$1" %Y-%m-%dT%H:%M:%SZ)" "$(audit_utc "$2" %Y-%m-%dT%H:%M:%SZ)"
}

# The n out of a `stats count() n` answer.
audit_n() { sed -n 's/.*"n":"\{0,1\}\([0-9]*\).*/\1/p'; }

audit_count() { # from to
  audit_curl /select/logsql/query --data-urlencode "query=$(audit_span "$1" "$2") | stats count() n" | audit_n
}

# In time order, stopping at so many bytes: 63 is curl's "too large". A curl before 8.4 only
# notices at the end, hence the second look.
audit_fetch() { # from to file bytes [more LogsQL to filter by]
  : > "$3"                           # an empty answer may leave the file untouched
  audit_curl /select/logsql/query -o "$3" --max-filesize "$4" \
    --data-urlencode "query=$(audit_span "$1" "$2") ${5:-} | sort by (_time) | delete _stream, _stream_id" || return $?
  if [ "$(file_size "$3")" -gt "$4" ]; then return 63; fi
}

# A line of our own in the copy, for what is missing from it.
audit_gap() { # at text
  printf '{"_time":"%s","kind":"gap","service.name":"amphoractl","_msg":"%s"}\n' "$(audit_utc "$1" %Y-%m-%dT%H:%M:%SZ)" "$2"
}
AUDIT_GAP_LINE='"kind":"gap","service.name":"amphoractl"'   # no record can hold this: JSON escapes its quotes

# Appends the store's records for a span to a file, an hour at a time, or less where an hour
# is more than the store can answer. The agent decides how much there is, so nothing here may
# fail for ever on a span that is too large: what cannot be copied becomes a gap line, and
# the copy goes on. Only a store that does not answer at all stops it.
audit_copy() { # from to file [position file, moved on after each part]
  local pos="$1" to="$2" file="$3" step=3600 end have room rc n span only tmp="$AUDIT_DIR/.fetch"
  while [ "$pos" -lt "$to" ]; do
    date +%s > "$AUDIT_BUSY"
    end=$((pos + step))
    if [ "$end" -gt "$to" ]; then end="$to"; fi
    have="$(file_size "$file")"
    have="${have:-0}"
    rc=63
    : > "$tmp"
    # Everything, or if that does not fit everything but connections. No room is never
    # passed on to curl, which reads 0 as no limit.
    for only in '' '!kind:flow'; do
      room=$((AUDIT_DAY_MAX - have))
      if [ -n "$only" ]; then room=$((room + AUDIT_DAY_MAX)); fi
      if [ "$room" -le 0 ]; then continue; fi
      rc=0
      audit_fetch "$pos" "$end" "$tmp" "$room" "$only" 2>/dev/null || rc=$?
      if [ "$rc" != 63 ]; then break; fi
    done
    if [ "$rc" != 0 ] && [ "$rc" != 63 ]; then
      audit_curl /health >/dev/null 2>&1 || return 1
      if [ $((end - pos)) -gt 60 ]; then step=$(( (end - pos) / 2 )); continue; fi
      audit_gap "$end" "the store could not read out the minute to this time" >> "$file" || return 1
    elif [ "$rc" = 0 ] && [ -z "$only" ]; then
      cat "$tmp" >> "$file" || return 1
    else
      n="$(audit_count "$pos" "$end" 2>/dev/null || true)"
      span="the day's file is full: of ${n:-an unknown number of} records from $(audit_utc "$pos" %H:%M:%S) to this time,"
      if [ "$rc" = 0 ]; then
        { cat "$tmp" && audit_gap "$end" "$span the connections were not copied"; } >> "$file" || return 1
      else
        # What did arrive, without its last line, which is cut short.
        { LC_ALL=C sed '$d' "$tmp" && audit_gap "$end" "$span not all were copied"; } >> "$file" || return 1
      fi
    fi
    if [ -n "${4:-}" ]; then
      printf '%s\n' "$end" > "$4.new" && mv -f "$4.new" "$4" || return 1
    fi
    pos="$end"
    step=$((step * 2))
    if [ "$step" -gt 3600 ]; then step=3600; fi
  done
  : > "$tmp"
}

# Appends everything since the last run, one file per UTC day, and moves the position only
# after the lines are written: a run cut short repeats lines rather than losing them. A
# finished day is then counted against the store once, and compressed. Nothing already
# written is changed.
audit_archive() {
  local now pos end day have want today yday f
  machine_running || return 0
  running "$C_LOGS" || { c_ylw "$(date '+%F %T') $C_LOGS is not running — nothing archived"; return 1; }
  umask 077
  audit_dir_ready || die "cannot write $AUDIT_DIR"
  # One run at a time: the file holds when the current one last did something, and is empty
  # between runs.
  now="$(date +%s)"
  AUDIT_BUSY="$AUDIT_DIR/.busy"
  pos="$(cat "$AUDIT_BUSY" 2>/dev/null || true)"
  case "$pos" in ''|*[!0-9]*) ;; *) if [ $((now - pos)) -lt 900 ]; then return 0; fi ;; esac
  printf '%s\n' "$now" > "$AUDIT_BUSY"
  trap ': > "$AUDIT_BUSY"' EXIT
  now=$((now - 60))                  # leaves the collector time to deliver
  pos="$(cat "$AUDIT_DIR/.position" 2>/dev/null || true)"
  case "$pos" in ''|*[!0-9]*) pos=$((now - 86400)) ;; esac
  while [ "$pos" -lt "$now" ]; do
    end=$(( (pos / 86400 + 1) * 86400 ))
    if [ "$end" -gt "$now" ]; then end="$now"; fi
    day="$(audit_utc "$pos" %Y-%m-%d)"
    case "$day" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;; *) die "could not work out the date" ;; esac
    audit_copy "$pos" "$end" "$AUDIT_DIR/$day.jsonl" "$AUDIT_DIR/.position" \
      || die "$(date '+%F %T') could not read the store or write the copy — will try again"
    pos="$end"
  done
  # Yesterday, once, an hour into today: records that came late, or a store that has changed.
  end=$((now / 86400 * 86400))
  today="$(audit_utc "$now" %Y-%m-%d)"
  yday="$(audit_utc $((end - 86400)) %Y-%m-%d)"
  f="$AUDIT_DIR/$yday.jsonl"
  if [ $((now - end)) -gt 3600 ] && [ -f "$f" ] && [ ! -f "$AUDIT_DIR/$yday.checked" ]; then
    have="$(wc -l < "$f" | tr -d ' ')"
    want="$(audit_count $((end - 86400)) "$end" || true)"
    if grep -qF "$AUDIT_GAP_LINE" "$f"; then
      printf 'archive %s store %s incomplete\n' "$have" "${want:-?}" > "$AUDIT_DIR/$yday.checked"
    elif [ -n "$want" ]; then
      if [ "$want" -gt "$have" ]; then
        : > "$AUDIT_DIR/$yday.late.jsonl"
        audit_copy $((end - 86400)) "$end" "$AUDIT_DIR/$yday.late.jsonl" || die "could not fetch the late records of $yday"
      fi
      printf 'archive %s store %s\n' "$have" "$want" > "$AUDIT_DIR/$yday.checked"
      if [ "$want" != "$have" ]; then c_ylw "$(date '+%F %T') $yday: archive $have lines, store $want"; fi
    fi
  fi
  # Finished days, yesterday only once it has been checked. Never -f: it would replace a day.
  for f in "$AUDIT_DIR"/20[0-9][0-9]-[0-9][0-9]-[0-9][0-9].jsonl "$AUDIT_DIR"/20[0-9][0-9]-[0-9][0-9]-[0-9][0-9].late.jsonl; do
    [ -f "$f" ] || continue
    case "$f" in */"$today".*) continue ;; esac
    case "$f" in */"$yday".*) if [ ! -f "$AUDIT_DIR/$yday.checked" ]; then continue; fi ;; esac
    gzip "$f" </dev/null || c_ylw "could not compress $f"
  done
  # Dated files only, in this folder only.
  find "${AUDIT_DIR:?}" -maxdepth 1 -type f -name '20[0-9][0-9]-[0-9][0-9]-[0-9][0-9].*' \
    -mtime "+$AUDIT_KEEP_DAYS" -delete
}

audit_schedule_on() {
  command -v launchctl >/dev/null 2>&1 || { c_ylw "  no launchd here — schedule 'amphoractl audit archive' yourself"; return 0; }
  mkdir -p "$HOME/Library/LaunchAgents"
  cat > "$AUDIT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$AUDIT_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>$STACK_DIR/bin/amphoractl</string>
    <string>audit</string>
    <string>archive</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>$(dirname "$(command -v podman)"):/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>StartInterval</key><integer>300</integer>
  <key>StandardOutPath</key><string>$AUDIT_DIR/archive.log</string>
  <key>StandardErrorPath</key><string>$AUDIT_DIR/archive.log</string>
</dict>
</plist>
PLIST
  launchctl unload "$AUDIT_PLIST" >/dev/null 2>&1 || true
  launchctl load "$AUDIT_PLIST"
}

audit_schedule_off() {
  [ -f "$AUDIT_PLIST" ] || return 0
  launchctl unload "$AUDIT_PLIST" >/dev/null 2>&1 || true
  rm -f "$AUDIT_PLIST"
}

# ---------------------------------------------------------------------- commands --

cmd_audit() {
  local sub="${1:-status}" f
  if [ "$#" -gt 0 ]; then shift; fi
  case "$sub" in
    status)
      if ! audit_enabled; then info "off — set AMPHORA_AUDIT=1 in etc/amphora.local, then amphoractl up"; return 0; fi
      podman ps --filter "name=^${C_FLOWS}$" --filter "name=^${C_COLLECT}$" --filter "name=^${C_LOGS}$" \
        --format 'table {{.Names}}\t{{.Status}}'
      echo
      echo "last 24 hours"
      audit_curl /select/logsql/query --data-urlencode 'query=_time:24h | stats by (kind) count() n | sort by (kind)' \
        | sed 's/^/  /'
      info "archive  $AUDIT_DIR"
      info "search   amphoractl audit open" ;;
    open)
      info "http://127.0.0.1:$AUDIT_PORT/select/vmui"
      info "user     amphora"
      info "password $(podman secret inspect --showsecret --format '{{.SecretData}}' "$SECRET_AUDIT" 2>/dev/null)" ;;
    query)
      [ -n "${1:-}" ] || die "usage: amphoractl audit query '<LogsQL>' [limit]   e.g. 'kind:exec _time:1h'"
      # JSON escapes control characters, so what the agent typed cannot drive the terminal.
      audit_curl /select/logsql/query --data-urlencode "query=$1" --data-urlencode "limit=${2:-200}" ;;
    archive) owner_ok; audit_archive ;;   # owner_ok: launchd's runs are not an operator's
    reload)
      owner_check
      [ "$#" -gt 0 ] || die "usage: amphoractl audit reload <file.jsonl[.gz]> ..."
      for f in "$@"; do
        [ -f "$f" ] || die "no such file: $f"
        # -T streams the file; --data-binary would hold all of it in memory.
        case "$f" in
          *.gz) audit_curl '/insert/jsonline?_stream_fields=service.name,kind' -X POST -H 'Content-Encoding: gzip' -T "$f" ;;
          *)    audit_curl '/insert/jsonline?_stream_fields=service.name,kind' -X POST -T "$f" ;;
        esac || die "$f was not loaded"
        c_grn "loaded $f"
      done ;;
    *) die "usage: amphoractl audit [status | open | query '<LogsQL>' [limit] | archive | reload <file> ...]" ;;
  esac
}

audit_doctor() {
  local bad=0 c d age n sb mark got i
  echo "audit record"
  audit_check || return 1
  if ! audit_enabled; then
    if [ -f "$AUDIT_PLIST" ] || podman container exists "$C_LOGS" 2>/dev/null; then
      c_ylw "  off, but parts of it remain — amphoractl up removes them"
    else
      info "off (AMPHORA_AUDIT)"
    fi
    return 0
  fi
  for c in "$C_FLOWS" "$C_COLLECT" "$C_LOGS"; do
    if ! running "$c"; then c_red "  $c not running — amphoractl up"; bad=1; fi
  done
  for c in "$C_DIND" "$C_HERMES" "$C_FLOWS"; do
    d="$(podman inspect -f '{{.HostConfig.LogConfig.Type}}' "$c" 2>/dev/null || true)"
    if [ -n "$d" ] && [ "$d" != journald ]; then
      c_red "  $c logs to $d, not journald — nothing it says is recorded"; bad=1
    fi
  done
  [ "$bad" = 0 ] || return 1
  # A dind that restarted by itself has a new namespace, and the logger is left in the old.
  d="$(podman exec "$C_DIND" readlink /proc/self/ns/net 2>/dev/null || true)"
  if [ -z "$d" ] || [ "$(podman exec "$C_FLOWS" readlink /proc/self/ns/net 2>/dev/null || true)" != "$d" ]; then
    c_red "  $C_FLOWS is not in $C_DIND's network — connections are not recorded; amphoractl up"; bad=1
  fi
  for c in $(podman network inspect "$NET_AUDIT" --format '{{range .Containers}}{{.Name}} {{end}}' 2>/dev/null || true); do
    case "$c" in "$C_COLLECT"|"$C_LOGS") ;; *) c_red "  $c is on $NET_AUDIT"; bad=1 ;; esac
  done
  d="$(podman port "$C_LOGS" 2>/dev/null | sed 's/.*-> //' | tr '\n' ' ' || true)"
  if [ "$d" != "127.0.0.1:$AUDIT_PORT " ]; then
    c_red "  the store is published on ${d:-nothing}, not 127.0.0.1:$AUDIT_PORT"; bad=1
  fi
  got="$(curl -s --noproxy '*' -m 10 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$AUDIT_PORT/select/logsql/query?query=x" || true)"
  if [ "$got" = 401 ]; then c_grn "  the store asks for its login"
  else c_red "  the store answered $got without a login, not 401"; bad=1; fi
  # End to end: a command in a live sandbox has to come out of the store.
  sb="$(podman exec "$C_DIND" docker ps -q --filter label=hermes-task-id 2>/dev/null | tr -d '\r' | sed -n 1p || true)"
  if [ -z "$sb" ]; then
    info "recording not verified: no agent sandbox is running — ask the agent for any command, then doctor"
  else
    mark="amphora-audit-check-$(date +%s)"
    podman exec "$C_DIND" docker exec "$sb" true "$mark" >/dev/null 2>&1 || true
    n=0
    for i in 1 2 3 4 5 6 7 8; do
      sleep 2
      n="$(audit_curl /select/logsql/query --data-urlencode "query=_time:5m kind:exec \"$mark\" | stats count() n" 2>/dev/null | audit_n || true)"
      if [ "${n:-0}" != 0 ]; then break; fi
    done
    if [ "${n:-0}" != 0 ]; then c_grn "  a command run in the sandbox reaches the record"
    else c_red "  a command run in the sandbox did not reach the record — podman logs $C_COLLECT"; bad=1; fi
  fi
  if audit_dir_shared; then c_red "  $AUDIT_DIR is inside a machine share — the VM can rewrite the record"; bad=1; fi
  # The job and the archive belong to the live checkout; doctor from dev has neither.
  if [ "$(stack_owner)" = "$STACK_DIR" ] && command -v launchctl >/dev/null 2>&1; then
    if ! grep -qF "<string>$STACK_DIR/bin/amphoractl</string>" "$AUDIT_PLIST" 2>/dev/null; then
      c_red "  the archive job is missing or runs another checkout — amphoractl up"; bad=1
    fi
  fi
  d="$(git -C "$AUDIT_DIR" rev-parse --show-toplevel 2>/dev/null || true)"
  if [ -n "$d" ] && ! git -C "$d" check-ignore -q "$AUDIT_DIR/x.jsonl" 2>/dev/null; then
    c_red "  $AUDIT_DIR is visible to git in $d"; bad=1
  fi
  n="$(audit_curl /select/logsql/query --data-urlencode 'query=_time:24h kind:gap | stats count() n' 2>/dev/null | audit_n || true)"
  if [ "${n:-0}" != 0 ]; then
    c_red "  the journal dropped records in the last day, to a flood of them: amphoractl audit query 'kind:gap'"; bad=1
  fi
  d="$AUDIT_DIR/$(date -u +%Y-%m-%d).jsonl"
  if [ -f "$d" ] && grep -qF "$AUDIT_GAP_LINE" "$d"; then
    c_red "  today's copy on the Mac is missing records: grep '\"kind\":\"gap\"' $d"; bad=1
  fi
  # Fewer in the store than were copied out of it: the store has lost or been made to lose some.
  d="$(find "$AUDIT_DIR" -maxdepth 1 -name '20*.checked' 2>/dev/null | sort | tail -n 1)"
  if [ -n "$d" ]; then
    n="$(sed -n 's/^archive \([0-9]*\) store \([0-9]*\)$/\1 \2/p' "$d")"
    if [ -n "$n" ] && [ "${n% *}" -gt "${n#* }" ]; then
      c_ylw "  $(basename "$d" .checked): ${n% *} records copied, ${n#* } in the store — it was reset, or altered"
    fi
  fi
  age="$(cat "$AUDIT_DIR/.position" 2>/dev/null || true)"
  case "$age" in
    ''|*[!0-9]*) c_ylw "  nothing archived yet — the job runs every five minutes" ;;
    *)
      age=$(( ( $(date +%s) - age ) / 60 ))
      if [ "$age" -le 60 ]; then c_grn "  archived up to ${age} min ago: $AUDIT_DIR"
      else c_ylw "  last archived ${age} min ago — see $AUDIT_DIR/archive.log"; fi ;;
  esac
  return $bad
}
