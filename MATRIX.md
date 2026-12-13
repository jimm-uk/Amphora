# Matrix on a homeserver of its own

Why the Matrix channel is wired the way it is. The *how* lives in README.md ("Matrix");
this file is the reasoning.

## Why Matrix, beside Signal

Signal is the private remote channel and stays so. What it cannot do well is topics: a
chat is one rolling session, and a group per subject is as far as it goes. Matrix gives
rooms and threads, and Hermes' adapter turns each thread into a session of its own, so a
question asked on Tuesday and another on Friday stay apart without any `/title`
bookkeeping. Telegram and Discord would give the same shape but put a third party, with
the keys, in the middle (SIGNAL.md, "Alternatives weighed"). A homeserver run here gives
the shape without that.

## Why Continuwuity

The plan named Conduit, the small Rust homeserver. By late 2026 Conduit itself takes only
security fixes and has no OAuth, so Element X could sign in to it only by the password
route Element keeps "during the migration". Continuwuity is Conduit's maintained fork:
the same single binary and small footprint (about 50 MB of memory idle here), native
sliding sync, which Element X requires, and OAuth and password login together
(`compatibility_mode = "hybrid"`), so Element X signs in natively and the bot logs in with
a password. Tuwunel, another fork, would also do; Continuwuity was chosen for its built-in
OAuth.

It is pinned by digest, and **a release migrates its database one way**: never pin below
the version that last ran, the rule signal-cli already imposes.

## Topology

```
iPhone (Element X) ── tailnet ── Mac: tailscale serve :443 ── 127.0.0.1:8008
                                                                 │
                                         amphora-matrix (Continuwuity), alias matrix
                                                                 │ amphora-matrix-net
                                                              hermes

amphora-dind and the agent's sandbox: not on amphora-matrix-net; the server not on amphora-net
```

The server joins one network, `amphora-matrix-net`, which it shares with Hermes alone, and
which is created `isolate=strict`. It is never on `amphora-net`: the sandbox's traffic
leaves through dind onto that network, so anything there is the agent's to probe. `doctor`
checks who is on the network and tries the server's addresses from dind.

The port the phone reaches is published to the Mac's **loopback only**. Element X on iOS
needs HTTPS with a publicly trusted certificate, and `tailscale serve` provides one, for the
Mac's `*.ts.net` name, reachable only inside the tailnet. Nothing listens on the internet:
no port forwarding, no public DNS, no federation port. `doctor` checks that the publish is
`127.0.0.1` alone and, where the Tailscale CLI is installed, that `tailscale serve` forwards
to it. It fails if Tailscale Funnel publishes the port, which would put it on the internet.

**Loopback is not out of the sandbox's reach on its own.** Podman's network hands traffic for
the host gateway (`host.containers.internal`, 192.168.127.254) to the Mac's own `127.0.0.1`,
and the tailnet is a route the Mac holds. So until 2026-12-09 the agent's sandbox could reach
this port, and every other service on the Mac's loopback, through the gateway, and the
`tailscale serve` address through the Mac. What closes both is dind's egress filter
(`DIND_EGRESS_SH` in `lib/lifecycle.sh`): the sandbox's traffic to private, tailnet,
link-local and loopback ranges is dropped where it leaves dind, and the internet is left
open. `doctor` compares the loaded rules with the installed ones and tries the gateway from
every running sandbox.

**The login is the only guard on the tailnet, and it is not rate-limited.** Continuwuity
throttles some unauthenticated routes but not `/login`: 45 wrong passwords took 0.7 s in
testing. Registration is closed, so guessing needs your username, which profile lookups no
longer give away without a login (`require_auth_for_profile_requests`), and your password,
which `matrix init` requires to be at least 20 characters. Use a password manager's
generated one.

Two consequences of that certificate are worth knowing before you start. The server name is
the Mac's Tailscale name, and **a homeserver's name is permanent**: renaming means a new
database. And every certificate is logged publicly in certificate-transparency logs, so the
machine and tailnet names in it are public. Pick a machine name that says nothing.

## Who it can write to: the server is the allowlist

For Signal and email a relay of ours sits between Hermes and the network, because Hermes'
adapters will address anyone they are handed (SIGNAL.md, EMAIL.md). Matrix has no relay, and
does not need one. The server is the boundary instead:

- **Federation is off**, so no other server can be addressed or address this one.
- **Registration is closed** once `matrix init` has made two accounts, yours and the bot's.

So the bot can reach exactly one person, you, whatever a cron job or a misled agent asks for.
Hermes' own allowlist (`MATRIX_ALLOWED_USERS`, your account) covers who it listens to. `doctor`
checks both server properties live, as the bot: registration refuses, the federation API
does not answer.

Your account is the server's admin, because the first account a new server registers is.
The bot's is not. `matrix init` makes yours with the one-time token the server prints for
its first account, then the bot's with a token of its own, which it deletes before
restarting the server closed. Registration is open only between those two restarts, and then
only to a holder of one of the tokens. An init that fails or is interrupted in between stops
the server; if it was killed outright, `up` and `config push` remove what it left, and
`doctor` fails until they have.

## Why the rooms are unencrypted

Element X encrypts the rooms it creates. Hermes' adapter can do end-to-end encryption, but
it would need a crypto store in `hermes-data`, a recovery key to cross-sign the bot's device,
and Element has announced that its clients will hide messages from devices that are not
cross-signed. Weighed
against what encryption would protect here, it buys little:

- in transit, traffic is inside Tailscale's WireGuard tunnel from the phone to the Mac;
- at rest, the server is on the Mac, and Hermes keeps every message in plain text in
  `state.db` anyway.

So the bot creates the rooms itself (`matrix rooms`), with nothing asking for encryption,
and invites you. Hermes runs with `MATRIX_E2EE_MODE=off`. A chat you start yourself in
Element X is encrypted and the bot cannot read it, which is why `doctor` checks that every
listed room is unencrypted, invite-only, and holds the two of you and no one else. It also
names any room the bot is in that is not listed, as there can be after a restore.

## Push notifications

Nothing listens on the internet, but the server does reach out to it. Element X registers a
pusher with the server, and the server sends each notification to Element's push gateway,
which hands it to Apple. That is the one route out it needs, and the reason it is not on an
internal-only network. What a notification carries depends on the format Element X asks
for; Element's gateway and Apple see at least that a notification happened, and when. Not
yet checked live (2026-12-09).

## Rooms, profiles and threads

One room per profile: `main` for the default, and one for each name in `AMPHORA_PROFILES`.
The default profile's room is Hermes' home room, where scheduled output lands. Each
satellite profile is reached through a route in the default config
(`platform: matrix`, `chat_id: "!room"`), the same mechanism as a Signal group. One bot
account serves them all; upstream allows one token to one profile, and the satellites
share the default's bot.

Hermes treats a room of two members as a DM, and in a DM it threads only when told to, so
`MATRIX_DM_AUTO_THREAD=true`: each new top-level message starts a thread, and each thread is
a session. Element X shows threads only with **Enable thread replies** switched on under
Settings → Labs (checked 2026-12-13); without it each reply is a new top-level message, and
so a new session. A route on a room also matches every thread in it (upstream's
`gateway/profile_routing.py` compares `chat_id` with the thread's `parent_chat_id`), so a
topic stays with the profile whose room it began in, and replies go back into its thread.
Choosing a profile per thread inside one room is not possible this way: routes are static
config, and a thread's id exists only once it is written. It would take a bot per profile,
three accounts in one room, addressed by mention. Weighed and not built (2026-12-09).

`catch_up_window_seconds: 3600` in `etc/config.yaml` has Hermes answer, after a restart, what
arrived in the last hour while the gateway was down, such as during a backup.

## State and backups

`amphora-matrix-data` holds both accounts, every room and its history. `up` does not
rebuild it, so `nuke` asks about it separately, and backups stop the server for the
snapshot, since RocksDB torn mid-write is worse than seconds of downtime. The volume is
copied whole. A restored database knows the bot by the token it had then; if `matrix token`
has run since, run it again. The server runs at a fixed SELinux level
(`AMPHORA_MATRIX_MCS_LEVEL`), for the reason Hermes does: files keep the level of the process
that wrote them, and a fresh level at each recreate would strand the database.

Two secrets live in podman's store: the bot's access token, which Hermes is given, and the
bot's password, which only `matrix token` uses, to log the bot in again on its one device
and so revoke the old token. Your own password is asked for once and kept nowhere here.

## Blast radius

| If this is compromised | Reach |
|---|---|
| Agent sandbox | No route to the server: not on its network, and dind's egress filter drops the host gateway and the tailnet. No Matrix credential in its environment. It can write text that Hermes sends to you, and only to you. |
| `hermes` container | The bot's token: it can read and write the bot's rooms, as the bot, and message no one but you. It can also register a pusher, which has the server send notifications of the bot's messages, text included, to any public web address. Not your account. |
| `amphora-matrix` container | Every room and account on the server, yours included. No other Matrix server, since nothing federates, but it has ordinary outbound network: it can send what it holds anywhere on the internet, and reach what listens on the Mac's loopback and the networks the Mac is on (THREAT-MODEL.md). |
| `amphora-matrix-data` volume, or a snapshot of it | The same history, readable offline. Unencrypted rooms mean the volume is the conversation. |
| Your Tailscale account | Reach to the server's login page from a new device; an account password is still needed, guessed without a rate limit, so a long one. |
| A device in your tailnet | The same: it can reach the client API, not use it without a login. |

What is left is the tailnet itself and the Mac staying awake: the phone reaches the server
only while both hold.
