# shellcheck shell=bash
# Matrix: a homeserver of our own (amphora-matrix), the adapter environment handed to
# Hermes, and `matrix`. Sourced by bin/amphoractl, never run on its own. MATRIX.md has the
# reasoning.
#
# Optional: set AMPHORA_MATRIX_SERVER_NAME in etc/amphora.local to switch it on. With it
# empty, nothing below is created, started or passed to Hermes, and the stack behaves
# exactly as it did before Matrix existed.
#
# The server is Continuwuity, Conduit's maintained fork, with federation off and
# registration closed once `matrix init` has made its two accounts, yours and the bot's.
# That is the whole sending allowlist: the bot can reach only the accounts on a server
# that has no others and talks to no other server, so unlike Signal and email there is no
# relay. doctor checks both properties live. The phone reaches it over Tailscale: the
# client port is published to the Mac's loopback only, and `tailscale serve` on the Mac
# puts HTTPS in front of it (README: Matrix).
C_MATRIX="amphora-matrix"
VOL_MATRIX="amphora-matrix-data"  # both accounts, every room and its history
NET_MATRIX="amphora-matrix-net"   # members: hermes, amphora-matrix. Never dind or amphora-net.
# Pinned by digest, like Hermes and signal-cli, so an upgrade is a commit. There is no going
# back: a release migrates the database, and an older one refuses it. Never pin below the
# version that last ran. Tags: forgejo.ellis.link/continuwuation/continuwuity.
IMG_MATRIX="${AMPHORA_MATRIX_IMAGE:-forgejo.ellis.link/continuwuation/continuwuity:v26.11.1@sha256:85e6ebbd27532cc71c7be3cd41357fb13c03ddf8cffce348eda396caf45e2fc2}"
MATRIX_DB="/var/lib/continuwuity"
MATRIX_URL="http://matrix:8008"   # as Hermes reaches it, over amphora-matrix-net
# The image runs as root and declares no user; this one owns nothing else in the VM.
MATRIX_UID=10101
SECRET_MATRIX_TOKEN="matrix_access_token"     # the bot's, handed to Hermes
SECRET_MATRIX_BOTPW="matrix_bot_password"     # for `matrix token` alone; never mounted
SECRET_MATRIX_REG="matrix_registration_token" # exists only while `matrix init` runs

MATRIX_SERVER="${AMPHORA_MATRIX_SERVER_NAME:-}"  # permanent: the *.ts.net name the phone uses
MATRIX_USER="${AMPHORA_MATRIX_USER:-}"           # your localpart; the only account the bot answers
MATRIX_BOT="${AMPHORA_MATRIX_BOT:-hermes}"       # the bot's localpart
MATRIX_ROOMS="${AMPHORA_MATRIX_ROOMS:-}"         # name=!room ...; written by `matrix rooms`
MATRIX_PORT="${AMPHORA_MATRIX_PORT:-8008}"       # on 127.0.0.1, for tailscale serve
# Pinned for the reason Hermes' is (CLAUDE.md): a new file takes the creating process's MCS
# level and podman does not relabel a named volume, so a fresh pair at each recreate would
# strand the database written under the last one.
MATRIX_MCS="${AMPHORA_MATRIX_MCS_LEVEL:-s0:c233,c618}"

matrix_enabled() { [ -n "$MATRIX_SERVER" ]; }
# Initialised: `matrix init` has made the accounts and stored the bot's token.
matrix_ready() { matrix_enabled && secret_exists "$SECRET_MATRIX_TOKEN"; }
matrix_mxid() { printf '@%s:%s' "$1" "$MATRIX_SERVER"; }

# The room id for a name in AMPHORA_MATRIX_ROOMS (main is the default profile); 1 if none.
matrix_room() {
  local e
  for e in $MATRIX_ROOMS; do
    [ "${e%%=*}" = "$1" ] || continue
    printf '%s' "${e#*=}"
    return 0
  done
  return 1
}

matrix_room_ids() {
  local e out=""
  for e in $MATRIX_ROOMS; do out="${out:+$out,}${e#*=}"; done
  printf '%s' "$out"
}

# A room id as the server makes them: ! and base64url, with :server before room version 12.
# Anything else is refused: the value lands in a sourced file and in config.yaml.
matrix_room_id_ok() {
  printf '%s\n' "$1" | grep -Eq '^![A-Za-z0-9._~+/=-]+(:[a-z0-9.-]+)?$'
}

# Everything that can be checked without the engine. Prints what is wrong; 1 if anything
# is. matrix_args() is word-split into podman arguments, so whitespace is refused.
matrix_check() {
  matrix_enabled || return 0
  local bad=0 e n id seen=" " ids=" "
  if ! printf '%s\n' "$MATRIX_SERVER" | grep -Eq '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'; then
    c_red "  matrix: AMPHORA_MATRIX_SERVER_NAME is not a lower-case host name such as mac.tailnet-0000.ts.net"
    bad=1
  fi
  for e in "AMPHORA_MATRIX_USER:$MATRIX_USER" "AMPHORA_MATRIX_BOT:$MATRIX_BOT"; do
    n="${e%%:*}"; id="${e#*:}"
    case "$id" in
      '') c_red "  matrix: $n is empty"; bad=1 ;;
      *[!a-z0-9._=-]*) c_red "  matrix: $n '$id' is not a localpart (a-z, 0-9, . _ = -)"; bad=1 ;;
    esac
  done
  if [ -n "$MATRIX_USER" ] && [ "$MATRIX_USER" = "$MATRIX_BOT" ]; then
    c_red "  matrix: AMPHORA_MATRIX_USER and AMPHORA_MATRIX_BOT are the same account"; bad=1
  fi
  case "$MATRIX_PORT" in
    ''|*[!0-9]*) c_red "  matrix: AMPHORA_MATRIX_PORT '$MATRIX_PORT' is not a port number"; bad=1 ;;
    *) if [ "$MATRIX_PORT" -lt 1024 ] || [ "$MATRIX_PORT" -gt 65535 ] || [ "$MATRIX_PORT" = "$PORT_DASH" ]; then
         c_red "  matrix: AMPHORA_MATRIX_PORT must be 1024-65535 and not the dashboard's"; bad=1
       fi ;;
  esac
  if ! mcs_level_ok "$MATRIX_MCS" || [ "$MATRIX_MCS" = "$MCS_HERMES" ]; then
    c_red "  matrix: AMPHORA_MATRIX_MCS_LEVEL '$MATRIX_MCS' is not s0:cN,cM (N < M <= 1023) or is Hermes' own"
    bad=1
  fi
  for e in $MATRIX_ROOMS; do
    n="${e%%=*}"; id="${e#*=}"
    case "$e" in *=*) ;; *) c_red "  matrix: '$e' in AMPHORA_MATRIX_ROOMS is not name=<room id>"; bad=1; continue ;; esac
    case "$seen" in *" $n "*) c_red "  matrix: '$n' has two rooms in AMPHORA_MATRIX_ROOMS"; bad=1 ;; esac
    seen="$seen$n "
    if [ "$n" != main ]; then
      case " $(profile_names | tr '\n' ' ') " in
        *" $n "*) ;;
        *) c_red "  matrix: room '$n' names no profile in AMPHORA_PROFILES (main is the default)"; bad=1 ;;
      esac
    fi
    if ! matrix_room_id_ok "$id"; then
      c_red "  matrix: $n — '$id' is not a room id"; bad=1
    else
      case "$id" in
        *:*) [ "${id#*:}" = "$MATRIX_SERVER" ] \
               || { c_red "  matrix: $n's room is on ${id#*:}, not $MATRIX_SERVER"; bad=1; } ;;
      esac
      # Two routes on one room: whichever Hermes matched first would answer for both.
      case "$ids" in *" $id "*) c_red "  matrix: '$n' has the same room as another name in AMPHORA_MATRIX_ROOMS"; bad=1 ;; esac
      ids="$ids$id "
    fi
  done
  return $bad
}

matrix_require() {
  matrix_enabled || die "no Matrix server configured — set AMPHORA_MATRIX_SERVER_NAME in etc/amphora.local (see etc/amphora.local.example)"
  matrix_check || die "fix the Matrix settings in etc/amphora.local (see etc/amphora.local.example)"
}

# The adapter's environment as KEY=value lines, token excluded. One source for both
# matrix_args() and doctor's read-back. The rooms hold you and the bot, and Hermes treats a
# room of two as a DM, which threads only with DM_AUTO_THREAD: on, so each new top-level
# message is a session of its own. A reply in that thread continues it.
matrix_env() {
  printf 'MATRIX_HOMESERVER=%s\n' "$MATRIX_URL"
  printf 'MATRIX_USER_ID=%s\n' "$(matrix_mxid "$MATRIX_BOT")"
  printf 'MATRIX_ALLOWED_USERS=%s\n' "$(matrix_mxid "$MATRIX_USER")"
  printf 'MATRIX_E2EE_MODE=off\n'
  printf 'MATRIX_REQUIRE_MENTION=false\n'
  printf 'MATRIX_DM_AUTO_THREAD=true\n'
  printf 'MATRIX_ALLOW_PUBLIC_ROOMS=false\n'
  if matrix_room main >/dev/null; then printf 'MATRIX_HOME_ROOM=%s\n' "$(matrix_room main)"; fi
  if [ -n "$MATRIX_ROOMS" ]; then printf 'MATRIX_ALLOWED_ROOMS=%s\n' "$(matrix_room_ids)"; fi
  return 0
}

# The adapter's network, token and environment, or nothing until `matrix init` has run.
# Callers ran matrix_check, which makes the word-splitting safe.
matrix_args() {
  matrix_ready || return 0
  local kv
  printf -- '--network\n%s\n' "$NET_MATRIX"
  printf -- '--secret\n%s,type=env,target=MATRIX_ACCESS_TOKEN\n' "$SECRET_MATRIX_TOKEN"
  matrix_env | while IFS= read -r kv; do printf -- '-e\n%s\n' "$kv"; done
  return 0
}

# isolate=strict, as for Signal's daemon network; doctor probes rather than trusting it.
matrix_networks() {
  podman network exists "$NET_MATRIX" 2>/dev/null \
    || podman network create --opt isolate=strict "$NET_MATRIX" >/dev/null
}

# The server runs as MATRIX_UID, and a fresh volume is root's. Labels disabled for the same
# reason as the feeds volume: files keep the MCS level of whoever wrote them.
matrix_ensure_volume() {
  podman volume exists "$VOL_MATRIX" 2>/dev/null || podman volume create "$VOL_MATRIX" >/dev/null
  podman run --rm --user 0 --entrypoint chown \
    --network none --read-only --cap-drop all --cap-add CHOWN \
    --security-opt label=disable --security-opt no-new-privileges \
    -v "$VOL_MATRIX:$MATRIX_DB" "$IMG_DIND" -R "$MATRIX_UID:$MATRIX_UID" "$MATRIX_DB" >/dev/null \
    || die "could not give $VOL_MATRIX to $MATRIX_UID"
}

# Before anything is removed, as for Hermes: a failed pull must not leave the server down.
ensure_matrix_image() {
  podman image exists "$IMG_MATRIX" && return 0
  echo "pulling $IMG_MATRIX"
  podman pull "$IMG_MATRIX" >/dev/null || die "could not pull $IMG_MATRIX — nothing was changed"
}

# Configured by environment alone: no file to seed, and nothing to edit by hand. Published
# to the Mac's loopback only; tailscale serve is the one way in from the phone. Never on
# amphora-net: sandbox traffic leaves through dind onto that network, and the client API
# would then be the agent's to probe. $1 = register opens registration, for `matrix init`.
start_matrix() {
  local mode="${1:-serve}"
  local -a reg=()
  ensure_matrix_image
  matrix_networks
  matrix_ensure_volume
  if [ "$mode" = register ]; then
    reg=(--secret "$SECRET_MATRIX_REG,type=mount,target=$SECRET_MATRIX_REG,uid=$MATRIX_UID,gid=$MATRIX_UID,mode=0400"
         -e CONTINUWUITY_ALLOW_REGISTRATION=true
         -e "CONTINUWUITY_REGISTRATION_TOKEN_FILE=/run/secrets/$SECRET_MATRIX_REG")
  else
    reg=(-e CONTINUWUITY_ALLOW_REGISTRATION=false)
  fi
  podman rm -f "$C_MATRIX" >/dev/null 2>&1 || true
  podman run -d \
    --name "$C_MATRIX" \
    --label "$OWNER_LABEL=$STACK_DIR" \
    --network "$NET_MATRIX" --network-alias matrix \
    -p "127.0.0.1:$MATRIX_PORT:8008" \
    --restart unless-stopped \
    --user "$MATRIX_UID:$MATRIX_UID" \
    --read-only --tmpfs /tmp --cap-drop all --security-opt no-new-privileges \
    --security-opt "label=level:$MATRIX_MCS" \
    --memory 512m \
    -v "$VOL_MATRIX:$MATRIX_DB" \
    -e CONTINUWUITY_SERVER_NAME="$MATRIX_SERVER" \
    -e CONTINUWUITY_DATABASE_PATH="$MATRIX_DB" \
    -e CONTINUWUITY_ADDRESS=0.0.0.0 \
    -e CONTINUWUITY_PORT=8008 \
    -e CONTINUWUITY_ALLOW_FEDERATION=false \
    -e 'CONTINUWUITY_TRUSTED_SERVERS=[]' \
    -e CONTINUWUITY_ALLOW_ANNOUNCEMENTS_CHECK=false \
    -e CONTINUWUITY_ALLOW_LOCAL_PRESENCE=false \
    -e CONTINUWUITY_ALLOW_INCOMING_PRESENCE=false \
    -e CONTINUWUITY_ALLOW_OUTGOING_PRESENCE=false \
    -e CONTINUWUITY_NEW_USER_DISPLAYNAME_SUFFIX= \
    -e CONTINUWUITY_REQUIRE_AUTH_FOR_PROFILE_REQUESTS=true \
    -e CONTINUWUITY_WELL_KNOWN__CLIENT="https://$MATRIX_SERVER" \
    -e CONTINUWUITY_MAX_REQUEST_SIZE=52428800 \
    "${reg[@]}" \
    "$IMG_MATRIX" >/dev/null
}

# 1, and says so, when the container is still there.
remove_matrix() {
  container_removed "$C_MATRIX" && return 0
  c_red "  $C_MATRIX could not be removed — podman -c $CONNECTION rm -f $C_MATRIX"
  return 1
}

# For `up` and config push: a server the settings no longer call for. Either Matrix was
# switched off, or a `matrix init` died too hard for its trap and left registration open.
# The init's registration token goes whatever the state, since only a running init needs it.
retire_matrix() {
  podman secret rm "$SECRET_MATRIX_REG" >/dev/null 2>&1 || true
  if matrix_ready || absent container "$C_MATRIX"; then return 0; fi
  remove_matrix || return 1
  if matrix_enabled; then c_ylw "matrix: removed the server an unfinished matrix init left"
  else c_grn "matrix: switched off, so its server was removed ($VOL_MATRIX kept)"; fi
}

# Client-server calls, run in Python from the Hermes image: the Mac's own python3 is not
# guaranteed. Passwords and tokens arrive by environment (podman secrets) or stdin, never
# on a command line. Each action prints its result on stdout; errors go to stderr, exit 1.
read -r -d '' MATRIX_PY <<'PY' || true
import json, os, sys, time, urllib.error, urllib.parse, urllib.request

URL = os.environ.get("MX_URL", "http://matrix:8008")
TOKEN = os.environ.get("MX_TOKEN") or os.environ.get("MATRIX_ACCESS_TOKEN") or ""


def call(method, path, body=None, token=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(URL + path, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    if token:
        req.add_header("Authorization", "Bearer " + token)
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            return r.status, json.loads(r.read() or b"{}")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"{}")
        except ValueError:
            return e.code, {}


def fail(status, res):
    sys.stderr.write("matrix: %s %s %s\n" % (status, res.get("errcode", ""), res.get("error", "")))
    raise SystemExit(1)


def q(s):
    return urllib.parse.quote(s, safe="")


def need_token():
    if not TOKEN:
        sys.stderr.write("matrix: no access token\n")
        raise SystemExit(1)
    return TOKEN


def secret(name):
    return os.environ.get(name) or sys.stdin.readline().rstrip("\n")


def wait():
    for _ in range(60):
        try:
            if call("GET", "/_matrix/client/versions")[0] == 200:
                return
        except OSError:
            pass
        time.sleep(1)
    sys.stderr.write("matrix: the server did not answer in 60 s\n")
    raise SystemExit(1)


# User-interactive registration with a registration token, the only flow the server offers.
def register(localpart):
    pw, tok = secret("MX_PASSWORD"), secret("MX_REGTOKEN")
    body = {"username": localpart, "password": pw, "inhibit_login": True}
    status, res = call("POST", "/_matrix/client/v3/register", body)
    for _ in range(4):
        if status == 200:
            print(res.get("user_id", ""))
            return
        if status != 401 or "flows" not in res:
            fail(status, res)
        flows = [f.get("stages", []) for f in res["flows"]]
        usable = [f for f in flows if set(f) <= {"m.login.registration_token", "m.login.dummy"}]
        if not usable:
            sys.stderr.write("matrix: no registration flow this can complete: %s\n" % flows)
            raise SystemExit(1)
        done = res.get("completed", [])
        stage = [s for s in usable[0] if s not in done][0]
        auth = {"type": stage, "session": res.get("session")}
        if stage == "m.login.registration_token":
            auth["token"] = tok
        status, res = call("POST", "/_matrix/client/v3/register", dict(body, auth=auth))
    fail(status, res)


# A fixed device id: logging in again replaces the token on that device, revoking the old.
def login(localpart):
    status, res = call("POST", "/_matrix/client/v3/login", {
        "type": "m.login.password",
        "identifier": {"type": "m.id.user", "user": localpart},
        "password": secret("MX_PASSWORD"),
        "device_id": "AMPHORA",
        "initial_device_display_name": "Hermes (amphoractl)"})
    if status != 200:
        fail(status, res)
    sys.stdout.write(res["access_token"])


def displayname(user_id, name):
    status, res = call("PUT", "/_matrix/client/v3/profile/%s/displayname" % q(user_id),
                       {"displayname": name}, token=need_token())
    if status != 200:
        fail(status, res)


# Private and invite-only, made by the bot with nothing in its initial state asking for
# m.room.encryption. The invitee gets the same power as the bot, so the room is yours too.
def mkroom(name, invitee):
    tok = need_token()
    status, me = call("GET", "/_matrix/client/v3/account/whoami", token=tok)
    if status != 200:
        fail(status, me)
    status, res = call("POST", "/_matrix/client/v3/createRoom", {
        "name": name, "preset": "private_chat", "visibility": "private",
        "invite": [invitee],
        "power_level_content_override": {"users": {me["user_id"]: 100, invitee: 100}},
        "initial_state": [{"type": "m.room.history_visibility", "state_key": "",
                           "content": {"history_visibility": "joined"}}]}, token=tok)
    if status != 200:
        fail(status, res)
    print(res["room_id"])


# "closed" only when the server itself refuses. With registration open, even behind a token,
# it answers an empty request with its sign-up flows; anything else proves nothing.
def registration():
    status, res = call("POST", "/_matrix/client/v3/register", {})
    if status == 401 and "flows" in res:
        return "open"
    if res.get("errcode") == "M_FORBIDDEN":
        return "closed"
    return "unclear: %s %s" % (status, res.get("errcode", ""))


def closed():
    try:
        state = registration()
    except (OSError, ValueError) as e:
        state = "unclear: %s" % e
    if state != "closed":
        sys.stderr.write("matrix: registration is %s\n" % state)
        raise SystemExit(1)


# For doctor: one "ok ...", "warn ..." or "fail ..." line per finding. Reads only.
def audit(bot, user, *rooms):
    tok = need_token()
    out = []
    status, res = call("GET", "/_matrix/client/v3/account/whoami", token=tok)
    if status != 200:
        out.append("fail the bot's token is refused (%s %s) — amphoractl matrix token" % (status, res.get("errcode", "")))
    elif res.get("user_id") != bot:
        out.append("fail the token belongs to %s, not %s" % (res.get("user_id"), bot))
    else:
        out.append("ok the bot's token is %s's" % bot)
    reg = registration()
    if reg == "open":
        out.append("fail registration is open — amphoractl up closes it")
    elif reg == "closed":
        out.append("ok registration closed")
    else:
        out.append("fail registration is %s, not a refusal" % reg)
    status, res = call("GET", "/_matrix/federation/v1/version")
    if status == 200:
        out.append("fail federation answers")
    else:
        out.append("ok federation off")
    # The rooms the server has the bot in, against the ones listed. They part company when a
    # restore brings back one without the other, or a `matrix rooms` was cut short.
    status, res = call("GET", "/_matrix/client/v3/joined_rooms", token=tok)
    if status != 200:
        out.append("fail cannot list the bot's rooms (%s %s)" % (status, res.get("errcode", "")))
        joined = None
    else:
        joined = res.get("joined_rooms", [])
        for room in sorted(set(joined) - set(rooms)):
            out.append("warn the bot is in room %s, which AMPHORA_MATRIX_ROOMS does not list" % room)
    for room in rooms:
        if joined is not None and room not in joined:
            out.append("fail room %s: listed, but the bot is not in it" % room)
            continue
        r = q(room)
        status, res = call("GET", "/_matrix/client/v3/rooms/%s/state/m.room.encryption/" % r, token=tok)
        if status == 200:
            out.append("fail room %s is encrypted — the bot cannot read it" % room)
            continue
        if status != 404:
            out.append("fail room %s: cannot read its state (%s %s)" % (room, status, res.get("errcode", "")))
            continue
        status, res = call("GET", "/_matrix/client/v3/rooms/%s/state/m.room.join_rules/" % r, token=tok)
        rule = res.get("join_rule") if status == 200 else "?"
        status, res = call("GET", "/_matrix/client/v3/rooms/%s/members" % r, token=tok)
        members = sorted(e.get("state_key", "") for e in res.get("chunk", [])
                         if e.get("content", {}).get("membership") in ("join", "invite"))
        if rule != "invite":
            out.append("fail room %s: join rule %s, not invite" % (room, rule))
        elif members == [bot]:
            out.append("fail room %s: %s is not in it" % (room, user))
        elif members != sorted([bot, user]):
            out.append("fail room %s: members %s" % (room, ", ".join(members)))
        else:
            out.append("ok room %s" % room)
    print("\n".join(out))


ACTIONS = {"wait": wait, "register": register, "login": login,
           "displayname": displayname, "mkroom": mkroom, "closed": closed, "audit": audit}
if len(sys.argv) < 2 or sys.argv[1] not in ACTIONS:
    sys.stderr.write("matrix: unknown action\n")
    raise SystemExit(2)
ACTIONS[sys.argv[1]](*sys.argv[2:])
PY

# One call, from a throwaway container on the server's network. $1 lists the podman
# secrets to hand it as secret:ENV pairs, comma-separated, or -; the rest is the action and
# its arguments. stdin is passed through, for what has no secret of its own.
matrix_py() {
  local sec="$1" s old_ifs="$IFS"
  local -a sa=()
  shift
  if [ "$sec" != "-" ]; then
    IFS=','
    for s in $sec; do sa+=(--secret "${s%%:*},type=env,target=${s#*:}"); done
    IFS="$old_ifs"
  fi
  podman run --rm -i --network "$NET_MATRIX" \
    --read-only --cap-drop all --security-opt no-new-privileges \
    --user "$HERMES_DATA_UID:$HERMES_DATA_UID" \
    ${sa[@]+"${sa[@]}"} \
    --entrypoint python3 "$IMG_HERMES" -c "$MATRIX_PY" "$@"
}

# A new server prints a one-time token for its first account, and takes no other for that
# one. Colour codes stripped; empty once the first account exists.
matrix_first_token() {
  podman logs "$C_MATRIX" 2>&1 | tr -d '\033' | sed -e 's/\[[0-9;]*m//g' \
    | sed -n 's/.*using the registration token \([A-Za-z0-9]*\).*/\1/p' | tail -1
}

# `matrix init` runs this from its EXIT trap, so it covers a die, set -e and Ctrl-C alike.
# Stopped, not restarted closed: that can fail too, and would leave the open server up. And
# not removed unless it will not stop, so `logs matrix` still says what went wrong. A kill
# -9 or a crash of the Mac runs no trap; retire_matrix and doctor cover those.
matrix_init_close() {
  trap '' INT TERM HUP   # a second Ctrl-C must not cut this short
  podman secret rm "$SECRET_MATRIX_REG" >/dev/null 2>&1 || true
  podman stop -t 10 "$C_MATRIX" >/dev/null 2>&1 || true
  if container_halted "$C_MATRIX" || container_removed "$C_MATRIX"; then
    c_ylw "matrix init did not finish; the homeserver is stopped" >&2
  else
    c_red "matrix init did not finish and $C_MATRIX may still accept registrations — stop it: podman -c $CONNECTION rm -f $C_MATRIX" >&2
  fi
  if secret_exists "$SECRET_MATRIX_TOKEN"; then
    info "both accounts exist: amphoractl up starts it closed, then amphoractl doctor" >&2
  else
    info "try amphoractl matrix init again; if it says accounts exist, amphoractl matrix reset local first" >&2
  fi
}

# Reads `tailscale serve status` on stdin and succeeds if Funnel publishes the Matrix port.
# Each address is a line ending "(Funnel on)" or "(tailnet only)", with what it forwards to
# on the lines below it. Reads to the end: an early exit would SIGPIPE the writer.
matrix_funnelled() {
  awk -v port="$MATRIX_PORT" '
    /Funnel on\)/ { f = 1 }
    /tailnet only\)/ { f = 0 }
    f && $0 ~ ("(127[.]0[.]0[.]1|localhost|\\[::1\\]):" port "([^0-9]|$)") { hit = 1 }
    END { exit !hit }'
}

# What tailscale serve forwards, when the CLI is there to ask. Outside the stack, so a
# finding here is a warning, except one: Funnel on the Matrix port puts the login, which is
# not rate-limited, on the internet, and returns 1. The app's CLI is not always on PATH.
matrix_tailscale_check() {
  local ts out
  ts="$(command -v tailscale 2>/dev/null || true)"
  if [ -z "$ts" ] && [ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]; then
    ts=/Applications/Tailscale.app/Contents/MacOS/Tailscale
  fi
  if [ -z "$ts" ]; then
    c_ylw "  no tailscale CLI found — the phone needs: tailscale serve --bg --https=443 http://127.0.0.1:$MATRIX_PORT"
    return 0
  fi
  out="$("$ts" serve status 2>&1 || true)"
  case "$out" in
    *"$MATRIX_SERVER"*"127.0.0.1:$MATRIX_PORT"*) c_grn "  tailscale serves https://$MATRIX_SERVER -> 127.0.0.1:$MATRIX_PORT" ;;
    *"127.0.0.1:$MATRIX_PORT"*)
      c_ylw "  tailscale serves 127.0.0.1:$MATRIX_PORT, but not as $MATRIX_SERVER — is this the machine the name belongs to?" ;;
    *) c_ylw "  tailscale does not serve 127.0.0.1:$MATRIX_PORT — tailscale serve --bg --https=443 http://127.0.0.1:$MATRIX_PORT" ;;
  esac
  if matrix_funnelled <<<"$out"; then
    c_red "  tailscale Funnel publishes 127.0.0.1:$MATRIX_PORT to the INTERNET — turn it off: tailscale funnel reset"
    info "  that clears every serve setting too; then: tailscale serve --bg --https=443 http://127.0.0.1:$MATRIX_PORT"
    return 1
  fi
  # Matched loosely as well, since the output is not a stable interface.
  case "$out" in
    *[Ff]unnel\ on*|*"(Funnel"*) c_ylw "  tailscale Funnel is on for something on this Mac — make sure it is not this port" ;;
  esac
  return 0
}

# doctor's section. 1 if anything fails.
matrix_doctor() {
  local bad=0 v n line nets members
  if ! matrix_enabled; then
    if podman container exists "$C_MATRIX" 2>/dev/null; then
      echo "matrix"
      c_red "  off in etc/amphora.local, but $C_MATRIX is still there — amphoractl config push removes it"
      bad=1
    fi
    if running "$C_HERMES" \
       && [ -n "$(podman exec "$C_HERMES" printenv MATRIX_HOMESERVER </dev/null 2>/dev/null | tr -d '\r' || true)" ]; then
      [ "$bad" = 1 ] || echo "matrix"
      c_ylw "  the running container still has Matrix settings that etc/amphora.local no longer"
      info "configures — amphoractl config push to drop them"
    fi
    return $bad
  fi
  echo "matrix"
  info "server  $MATRIX_SERVER — 127.0.0.1:$MATRIX_PORT on the Mac"
  info "people  $(matrix_mxid "$MATRIX_USER") and the bot $(matrix_mxid "$MATRIX_BOT")"
  matrix_check || bad=1
  if ! matrix_ready; then
    c_red "  not initialised — amphoractl matrix init"
    if podman container exists "$C_MATRIX" 2>/dev/null && ! container_halted "$C_MATRIX"; then
      c_red "  $C_MATRIX is running all the same, perhaps with registration open — an init is in progress, or died; amphoractl up removes it"
    fi
    return 1
  fi
  if ! secret_exists "$SECRET_MATRIX_BOTPW"; then
    c_ylw "  no $SECRET_MATRIX_BOTPW — matrix token cannot renew the bot's login"
  fi
  if secret_exists "$SECRET_MATRIX_REG"; then
    c_red "  $SECRET_MATRIX_REG is still stored — an init was interrupted; amphoractl up clears it"
    bad=1
  fi
  if ! running "$C_MATRIX"; then
    c_red "  $C_MATRIX not running — amphoractl up"
    podman logs --tail 3 "$C_MATRIX" 2>/dev/null | sed 's/^/    /' || true
    return 1
  fi
  c_grn "  $C_MATRIX running"
  v="$(podman inspect "$C_MATRIX" --format '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{.HostIp}}:{{.HostPort}} {{end}}{{end}}' 2>/dev/null || true)"
  if [ "$v" = "127.0.0.1:$MATRIX_PORT " ]; then
    c_grn "  published on 127.0.0.1:$MATRIX_PORT only"
  else
    c_red "  published as '${v:-nothing}', not 127.0.0.1:$MATRIX_PORT alone — amphoractl up"; bad=1
  fi
  nets="$(podman inspect "$C_MATRIX" --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' 2>/dev/null || true)"
  if [ "$nets" != "$NET_MATRIX " ]; then
    c_red "  $C_MATRIX is on: ${nets:-nothing} — only $NET_MATRIX belongs; amphoractl up"; bad=1
  fi
  members="$(podman network inspect "$NET_MATRIX" --format '{{range .Containers}}{{.Name}} {{end}}' 2>/dev/null || true)"
  for n in $members; do
    case "$n" in
      "$C_HERMES"|"$C_MATRIX") ;;
      *) c_red "  $n is on $NET_MATRIX — only hermes and $C_MATRIX belong"; bad=1 ;;
    esac
  done
  if ! running "$C_HERMES"; then
    c_ylw "  hermes not running — the adapter and the server's state are unchecked"
    matrix_tailscale_check || bad=1
    return $bad
  fi
  # Read back, not assumed: environment is fixed when a container is created.
  local kv key want got drift=0
  while IFS= read -r kv; do
    key="${kv%%=*}"; want="${kv#*=}"
    got="$(podman exec "$C_HERMES" printenv "$key" </dev/null 2>/dev/null | tr -d '\r' || true)"
    if [ "$got" != "$want" ]; then
      c_red "  $key is '${got:-<unset>}' in the running container, expected '$want'"
      drift=1
    fi
  done <<EOF
$(matrix_env)
EOF
  if ! podman exec "$C_HERMES" sh -c '[ -n "${MATRIX_ACCESS_TOKEN:-}" ]' </dev/null >/dev/null 2>&1; then
    c_red "  no MATRIX_ACCESS_TOKEN in the running container"; drift=1
  fi
  if [ "$drift" = 0 ]; then
    c_grn "  running container has the expected settings"
  else
    info "the container predates the change — amphoractl config push"
    bad=1
  fi
  # The server as the bot sees it, from the hermes container with the token it already
  # holds: the token, registration closed, federation off, and each room unencrypted,
  # invite-only and holding the two of you.
  v="$(podman exec -i -e MX_URL="$MATRIX_URL" "$C_HERMES" python3 -c "$MATRIX_PY" audit \
         "$(matrix_mxid "$MATRIX_BOT")" "$(matrix_mxid "$MATRIX_USER")" $(matrix_room_ids | tr ',' ' ') \
         </dev/null 2>&1 | tr -d '\r' || true)"
  case "$v" in
    ok\ *|warn\ *|fail\ *) ;;
    *) c_red "  could not ask the server from hermes: ${v:-no output}"; v=""; bad=1 ;;
  esac
  while IFS= read -r line; do
    case "$line" in
      ok\ *)   c_grn "  ${line#ok }" ;;
      warn\ *) c_ylw "  ${line#warn }" ;;
      fail\ *) c_red "  ${line#fail }"; bad=1 ;;
    esac
  done <<EOF
$v
EOF
  if ! matrix_room main >/dev/null; then
    c_ylw "  no room for the default profile — amphoractl matrix rooms"
  fi
  for n in $(profile_names); do
    matrix_room "$n" >/dev/null || info "profile $n has no Matrix room — amphoractl matrix rooms"
  done
  matrix_tailscale_check || bad=1
  return $bad
}

# ------------------------------------------------------------------ matrix --
cmd_matrix() {
  need_podman
  local sub="${1:-status}"
  shift || true
  case "$sub" in

    # Makes the two accounts and nothing else. The first account a new server registers
    # becomes its admin, so yours goes first, with the token the server prints for it; the
    # bot's uses a token of our own, which is removed again before the server is reopened
    # closed. Registration is open only between those two restarts.
    init)
      matrix_require
      if secret_exists "$SECRET_MATRIX_TOKEN"; then
        die "already initialised — amphoractl matrix token renews the bot's login; matrix reset local starts over"
      fi
      ensure_hermes_image
      local pw pw2 first tok user bot
      user="$(matrix_mxid "$MATRIX_USER")"; bot="$(matrix_mxid "$MATRIX_BOT")"
      info "creates $user (you, the server's admin) and $bot (Hermes) on $MATRIX_SERVER"
      # Continuwuity does not rate-limit /login (45 wrong passwords in 0.7 s, 2026-12-09),
      # so every device in the tailnet can guess at machine speed. Length is the guard:
      # use a password manager's generated one.
      info "the server does not slow down password guessing: use a generated password, 20+ characters"
      read -r -s -p "Choose a password for $user (Element X asks for it): " pw; echo
      [ "${#pw}" -ge 20 ] || die "at least 20 characters — a password manager's generated one"
      read -r -s -p "Again: " pw2; echo
      [ "$pw" = "$pw2" ] || die "the two differ"
      unset pw2
      # From here until registration is seen closed, every way out stops the server.
      trap matrix_init_close EXIT
      trap 'exit 130' INT TERM HUP
      openssl rand -hex 24 | tr -d '\n' | podman secret create --replace "$SECRET_MATRIX_REG" - >/dev/null
      openssl rand -hex 24 | tr -d '\n' | podman secret create --replace "$SECRET_MATRIX_BOTPW" - >/dev/null
      echo "starting the homeserver with registration open"
      start_matrix register
      matrix_py - wait </dev/null || die "the server did not start — amphoractl logs matrix"
      first="$(matrix_first_token)"
      [ -n "$first" ] || die "the server printed no first-account token, so it already has accounts — amphoractl matrix reset local starts over"
      printf '%s\n%s\n' "$pw" "$first" | matrix_py - register "$MATRIX_USER" >/dev/null \
        || die "could not register $user"
      unset pw first
      c_grn "  $user registered"
      matrix_py "$SECRET_MATRIX_REG:MX_REGTOKEN,$SECRET_MATRIX_BOTPW:MX_PASSWORD" register "$MATRIX_BOT" </dev/null >/dev/null \
        || die "could not register $bot"
      tok="$(matrix_py "$SECRET_MATRIX_BOTPW:MX_PASSWORD" login "$MATRIX_BOT" </dev/null)" \
        || die "could not log $bot in"
      [ -n "$tok" ] || die "the server returned no token for $bot"
      printf '%s' "$tok" | podman secret create --replace "$SECRET_MATRIX_TOKEN" - >/dev/null
      unset tok
      c_grn "  $bot registered; its token is podman secret $SECRET_MATRIX_TOKEN"
      matrix_py "$SECRET_MATRIX_TOKEN:MX_TOKEN" displayname "$bot" Hermes </dev/null || true
      podman secret rm "$SECRET_MATRIX_REG" >/dev/null 2>&1 || true
      echo "restarting the homeserver with registration closed"
      start_matrix serve
      matrix_py - wait </dev/null || die "the server did not come back — amphoractl logs matrix"
      matrix_py - closed </dev/null || die "the server does not refuse registrations — amphoractl logs matrix"
      trap - EXIT INT TERM HUP
      c_grn "  registration closed"
      info "next: amphoractl matrix rooms" ;;

    # One room per profile, made by the bot, unencrypted, with you invited. A name that
    # already has one is skipped, so this is safe to repeat after adding a profile.
    # Writes etc/amphora.local, so the dispatch line owner_checks it.
    rooms)
      matrix_require
      matrix_ready || die "not initialised — amphoractl matrix init"
      running "$C_MATRIX" || die "needs $C_MATRIX running — amphoractl up"
      local a e n title id cur="$MATRIX_ROOMS" added=0 titles=" "
      for a in ${1+"$@"}; do
        case "$a" in
          *=*) n="${a%%=*}"; title="${a#*=}"
               case "$title" in ''|*[![:print:]]*) die "'$a': a room title is printable text" ;; esac
               titles="$titles$n " ;;
          *) die "usage: amphoractl matrix rooms [<profile>=<title> ...]   (main is the default profile)" ;;
        esac
      done
      for n in main $(profile_names); do
        if matrix_room "$n" >/dev/null; then c_grn "  $n — has a room"; continue; fi
        title=""
        for a in ${1+"$@"}; do [ "${a%%=*}" = "$n" ] && title="${a#*=}"; done
        if [ -z "$title" ]; then
          if [ "$n" = main ]; then title="Hermes"
          else title="$(printf '%s' "${n:0:1}" | tr '[:lower:]' '[:upper:]')${n:1}"; fi
        fi
        id="$(matrix_py "$SECRET_MATRIX_TOKEN:MX_TOKEN" mkroom "$title" "$(matrix_mxid "$MATRIX_USER")" </dev/null)" \
          || die "could not create the room for $n"
        matrix_room_id_ok "$id" || die "the server returned an unexpected room id for $n"
        cur="${cur:+$cur }$n=$id"
        added=1
        c_grn "  $n — room '$title' made, $(matrix_mxid "$MATRIX_USER") invited"
      done
      [ "$added" -eq 1 ] || return 0
      MATRIX_ROOMS="$cur"
      matrix_check || die "refusing to write that list"
      local_setting_write AMPHORA_MATRIX_ROOMS "$cur" "Matrix rooms, one per profile; main is the default (amphoractl matrix rooms)"
      c_grn "AMPHORA_MATRIX_ROOMS updated in etc/amphora.local"
      info "accept the invitations in Element X; rename the rooms there as you like"
      read -r -p "Apply now? This runs config push, which recreates hermes. [y/N] " a
      if [ "$a" = "y" ]; then cmd_config_push; else info "later: amphoractl config push"; fi ;;

    # Logs the bot in again on its one device, which revokes the old token, and hands the
    # new one to Hermes.
    token)
      matrix_require
      secret_exists "$SECRET_MATRIX_BOTPW" \
        || die "no $SECRET_MATRIX_BOTPW — reset the bot's password from the admin room, or start over with matrix reset local"
      running "$C_MATRIX" || die "needs $C_MATRIX running — amphoractl up"
      local tok
      tok="$(matrix_py "$SECRET_MATRIX_BOTPW:MX_PASSWORD" login "$MATRIX_BOT" </dev/null)" \
        || die "could not log the bot in"
      [ -n "$tok" ] || die "the server returned no token"
      printf '%s' "$tok" | podman secret create --replace "$SECRET_MATRIX_TOKEN" - >/dev/null
      unset tok
      c_grn "new token stored; the old one is revoked"
      cmd_config_push ;;

    status)
      matrix_require
      info "server  https://$MATRIX_SERVER (127.0.0.1:$MATRIX_PORT on this Mac)"
      info "you     $(matrix_mxid "$MATRIX_USER")"
      info "bot     $(matrix_mxid "$MATRIX_BOT")"
      local e
      if [ -n "$MATRIX_ROOMS" ]; then
        for e in $MATRIX_ROOMS; do info "room    ${e%%=*}"; done
      else
        info "rooms   <none — amphoractl matrix rooms>"
      fi
      if matrix_ready; then c_grn "  initialised"; else c_red "  not initialised — amphoractl matrix init"; fi
      if running "$C_MATRIX"; then c_grn "  server running"; else c_ylw "  server not running"; fi
      matrix_tailscale_check || true ;;

    logs)
      podman container exists "$C_MATRIX" 2>/dev/null \
        || die "no $C_MATRIX container yet — amphoractl up creates it once matrix init has run"
      podman logs -f "$C_MATRIX" ;;

    reset)
      matrix_require
      case "${1:-}" in
        local)
          c_ylw "This deletes $VOL_MATRIX: both accounts, every room and all their history."
          info "Element X keeps a session for the old server; sign out there afterwards."
          read -r -p "Type the server name to confirm: " a
          [ "$a" = "$MATRIX_SERVER" ] || { echo "aborted"; return 0; }
          local e
          remove_matrix || die "nothing was deleted"
          podman volume rm -f "$VOL_MATRIX" >/dev/null 2>&1 || true
          # The secrets last: they are only any use with the database, and it with them.
          absent volume "$VOL_MATRIX" \
            || die "$VOL_MATRIX could not be deleted, so the secrets were kept — podman -c $CONNECTION volume rm $VOL_MATRIX says why; amphoractl up starts the server again"
          for e in "$SECRET_MATRIX_TOKEN" "$SECRET_MATRIX_BOTPW" "$SECRET_MATRIX_REG"; do
            podman secret rm "$e" >/dev/null 2>&1 || true
            absent secret "$e" || die "the server's data is gone, but podman secret $e is not — run this again"
          done
          if [ -n "$MATRIX_ROOMS" ]; then
            local_setting_write AMPHORA_MATRIX_ROOMS "" "Matrix rooms, one per profile; main is the default (amphoractl matrix rooms)"
          fi
          c_grn "server state gone"
          info "next: amphoractl matrix init, then matrix rooms; config push drops the old token from hermes" ;;
        *) die "usage: amphoractl matrix reset local" ;;
      esac ;;

    *) die "usage: amphoractl matrix [init|rooms|token|status|logs|reset local]" ;;
  esac
}
