# Threat model

What Amphora protects, from whom, where the boundaries are, and what is left over. It covers
the whole stack. The component documents go deeper on their own parts and are not repeated
here: [SIGNAL.md](SIGNAL.md), [EMAIL.md](EMAIL.md), [MATRIX.md](MATRIX.md), [FEEDS.md](FEEDS.md) and
[tools/obsidian-kanban/README.md](tools/obsidian-kanban/README.md).

## Scope and assumptions

In scope: one person running one Amphora deployment on their own Mac, talking to the agent
through the dashboard, the terminal, Signal, email and Matrix.

Assumed, and outside this model:

- **The Mac and its user account are trusted.** Anything that runs as that user can
  already drive podman, read `etc/amphora.local` and read the snapshots. FileVault is what
  protects data at rest.
- **The upstream projects are not malicious:** Hermes, podman, signal-cli, SearXNG,
  Continuwuity and the container images. Their compromise is listed under residual risk, not defended
  against.
- **The model provider behaves as its terms say.** Every prompt and every file the agent
  reads goes to it.

## The central assumption: the agent is untrusted

The agent has terminal access, internet access and a model that reads text written by
other people: web pages, email, feeds, documents. Any of that text can carry instructions.
The design therefore treats the agent and its sandbox as the most likely thing to be
compromised. The aim is that a compromised agent can do no more than the agent was
already allowed to do. It must not gain credentials, new recipients, new sources, or a
route to the things that enforce its limits.

## Assets

| Asset | Where it lives | Why it matters |
|---|---|---|
| Hermes state: sessions, memories, skills | `hermes-data` volume; snapshots in `<runtime>/backups/` | A complete record of everything the agent was told |
| Signal identity keys | `amphora-signal-data` volume | Whoever holds them can read and send as the bot. The only state that cannot be rebuilt |
| Credentials: OpenRouter key, dashboard login, mailbox app password | podman secret store, injected as env into `hermes` (and `amphora-mail`) | Spend, dashboard access, the mailbox |
| Profile keys: Anthropic, a custom provider's `*_API_KEY`, and OpenRouter again (only when `AMPHORA_PROFILES` is set) | podman secret store, mounted as 0400 files under `/run/secrets` in `hermes` | Spend on each provider |
| Claude subscription token: `CLAUDE_CODE_OAUTH_TOKEN` from `claude setup-token`, for the `claude` profile's DirectSDK provider (only when it is stored) | podman secret store, mounted as a 0400 file under `/run/secrets` in `hermes`; passed only to the Claude Code processes the plugin starts | The Claude account's plan usage, and the account itself, for a year or until revoked |
| Subscription sign-ins: the `codex` profile's ChatGPT login (only when a profile uses a sign-in provider) | that profile's `auth.json` in `hermes-data`, refreshed there by Hermes; left out of snapshots | The ChatGPT account's plan usage, until the login is revoked |
| Matrix server state: both accounts, every room and its history, unencrypted (only when `AMPHORA_MATRIX_SERVER_NAME` is set) | `amphora-matrix-data` volume; snapshots | The record of every Matrix conversation, readable offline. Not rebuilt by `up` |
| Matrix credentials: the bot's access token, and the bot's password kept to renew it | podman secret store; the token injected as env into `hermes` alone, the password into nothing but `amphoractl`'s one-shot login | Reading and writing the bot's rooms as the bot, and registering a pusher that forwards its messages to a public web address |
| Test-bed key: one SSH key to a non-admin user on every test bed, with its ssh config and `known_hosts` (only when `AMPHORA_TESTBED_USER` and `AMPHORA_TESTBEDS`, or `AMPHORA_SANDBOX_HOST_PORTS`, are set) | podman secret store alone, made by `up`; each host key trusted on first scan of the Mac's loopback, then pinned; mounted into dind and from there read-only, 0400, into every sandbox at `/mounts/testbed` | Running anything that user can on each test bed, including reaching the internet from it, and using one to pass data to another through the sandbox. Deliberately in the sandbox: the one credential there |
| The audit record: commands the agent ran, where its sandbox connected, what the relays sent (only when `AMPHORA_AUDIT` is 1) | `<runtime>/logs/audit/` on the Mac, the copy that counts; a searchable one in the `amphora-logs-data` volume | What happened, if something does. Redacted, but command lines can still say a lot |
| The Mac's files | The Mac's disk | Only what the machine shares is reachable from the VM |
| The person's other accounts: personal Signal, personal mailbox | Elsewhere | Must not be involved at all |
| Control code and its configuration: `bin/`, `lib/`, `etc/`, `tools/` | The checkout | The code that enforces every limit on the agent |

## Trust boundaries

```
Mac (trusted)
│   checkout, amphora.local, snapshots, launchd jobs ─── never shared with the VM
│
└── podman machine VM ─── sees only the shared folders: projects/, outbox/,
    │                     the vault's Kanban folder, etc/mounts sources
    ├── amphora-dind    privileged; root here is root in the VM
    │   └── sandbox     the agent: unprivileged, the Mac's uid, no sudo, network on
    ├── hermes          unprivileged; holds the secrets and the dind client certs
    ├── amphora-signal  unauthenticated daemon, on amphora-signald-net only
    ├── amphora-signal-relay  the Signal sending allowlist, between it and hermes
    ├── amphora-mail    the sending allowlist, on amphora-mail-net only
    ├── amphora-matrix  homeserver, federation off, registration closed; on
    │                   amphora-matrix-net only, published to the Mac's 127.0.0.1
    ├── amphora-searxng search, on amphora-net
    ├── amphora-feeds   fetcher; no secrets, no network shared with the others
    ├── amphora-flows   logs connections from inside dind's network namespace (audit)
    ├── amphora-fluentbit  reads the VM's journal, redacts, forwards (audit)
    └── amphora-logs    the searchable record, on amphora-audit-net; behind a login on
                        the Mac's 127.0.0.1 (audit)
```

The boundaries the design relies on, from the outside in:

1. **Mac ↔ VM: the machine's shares.** Root in the VM can read and write every shared
   folder as the Mac user, so the share list is the reach of any escape. It is narrowed to
   what the stack binds. The checkout, `amphora.local` and the snapshots are never shared,
   and cross by `podman cp` or stdin instead.
2. **VM ↔ dind ↔ sandbox: container isolation.** The sandbox runs unprivileged as the
   Mac's uid, with no sudo or setuid route to root. dind is privileged, so an escape from
   the sandbox into dind is root in the VM. Boundary 1 is what is left after that.
3. **Sandbox ↔ everything else on the VM: networks.** Sandbox traffic leaves through
   dind's interface on `amphora-net`, so anything on `amphora-net` is reachable by IP. The
   Signal daemon, the mail relay and the Matrix server therefore sit on networks dind
   has no interface on. Beyond the VM's networks, podman forwards the host gateway
   (192.168.127.254) to the Mac's own `127.0.0.1`, and the Mac routes to the home network
   and the tailnet. dind's egress filter drops the sandbox's traffic to every private,
   CGNAT, link-local and loopback range where it leaves dind, and what it addresses to
   dind itself, so the sandbox has the internet and nothing local.
4. **Agent ↔ files: mounts and the write gate.** The agent sees `/projects` and `/mounts`
   and nothing else of the Mac. The file tools write only under
   `HERMES_WRITE_SAFE_ROOT`. The terminal tool can write anywhere in the sandbox, but the
   sandbox holds only those mounts.
5. **Agent ↔ the world: channels.** Inbound, the gateway admits only allowlisted senders.
   Outbound, there is no `send_message` tool, so the only proactive route is a cron job's
   delivery target, and email from it still has to pass the relay. Matrix has no relay: its
   server has no other accounts and no federation, so there is no one else to write to.
6. **Above the mount.** Anything that enforces a rule on the agent, or that launchd runs
   as the Mac user, lives outside every folder the agent can write. That covers the
   control script, the kanban sweep and the research checker.
7. **Tailnet ↔ Mac: loopback and `tailscale serve`.** With Matrix on, the homeserver's
   client port is published to the Mac's `127.0.0.1`, and the phone reaches it through
   `tailscale serve`, inside the tailnet only. Every device in the tailnet can reach the
   login; an account password is still needed past it.

## Adversaries

| Adversary | Capability | Main entry points |
|---|---|---|
| **Prompt injector** | Writes text the agent will read | Web pages, inbound email, feeds, documents in mounts, a message from an allowlisted account that has itself been compromised |
| **Stranger** | Can message the Signal number or email the mailbox | The gateway's inbound path |
| **Tailnet device** | Can reach the Matrix server's client API through `tailscale serve` | The login: no registration, two accounts |
| **Compromised agent** | Arbitrary commands in the sandbox, as the Mac's uid, with the internet but no local addresses | Everything the sandbox can reach |
| **Container escape** | Code execution in a container beyond the sandbox | dind, hermes, signal-cli, the mail relay, the Matrix server, the feed fetcher |
| **Network observer** | Sees traffic between the Mac and the internet | TLS everywhere outbound. The relay verifies STARTTLS |
| **Model provider** | Sees every prompt | By construction |
| **Careless operator** | `git add -A`, `docker system prune`, `podman machine reset` | The checkout, the engine, the volumes |

## Threats and controls

### Inbound messages

| Threat | Control | Checked by |
|---|---|---|
| A stranger drives the agent over Signal | Default-deny `SIGNAL_ALLOWED_USERS`, matched on number and ACI UUID | `doctor` (allowlist set) |
| A stranger drives it through a group | Groups are off unless listed. A listed group still checks each sender against `SIGNAL_ALLOWED_USERS`. `*` is refused, and `platforms.signal.extra.group_allowed_chats`, which would grant the whole group, is never set | `signal_check`, `doctor` |
| A forged From: on email | Upstream refuses mail without DMARC or aligned SPF/DKIM. `AMPHORA_EMAIL_AUTHSERV_ID` pins which `Authentication-Results` header is trusted | `doctor` (IMAP login) |
| A stranger drives the agent over Matrix | Federation off and registration closed: no stranger has an account. `MATRIX_ALLOWED_USERS` is your account alone, and the bot joins only on invitations from it | `doctor` (registration refused, federation silent, each room's members) |
| Settings inside Hermes replace Amphora's | `/opt/data/.env` overrides the container's environment. `doctor` fails on mailbox, Signal, allowlist, engine or sandbox keys there | `doctor` |

### A compromised or misled agent

| Threat | Control | Checked by |
|---|---|---|
| Reads a credential | `terminal.docker_forward_env: []`. Secrets go only to `hermes` and `amphora-mail`, except the test-bed key, which is meant for the sandbox and is never in `hermes-data` or a snapshot. The `/opt/data` root is not shared into dind, so `.env`, `auth.json` and `state.db` land empty | `doctor` (shared paths) |
| Emails someone new | The relay accepts only recipients on `AMPHORA_EMAIL_ALLOWED`, and only the mailbox's own login and sender. Mail-client skills are disabled | `doctor` (relay session offers a listed recipient and an outsider) |
| Disguises a link in an email | The agent writes plain text or markdown, never markup. The relay's HTML version renders the markdown with raw HTML off, links only `http(s)` URLs and `mailto` to listed addresses, turns images into links, and shows the real host after any link whose text is not exactly its URL, bare look-alike domains included | Construction (`etc/mail/htmlbody.py`) |
| Messages someone new on Signal | The relay passes on messages only to listed people and groups, and only the calls Hermes makes. Neither the sandbox nor Hermes has a route to the daemon | `doctor` (an unlisted number and a forbidden call are refused; addresses probed) |
| Messages someone new on Matrix | There is no one else: the server federates with nothing and has two accounts. Each listed room is invite-only and holds the two of you | `doctor` (as above) |
| Reaches the Matrix server directly | It is on `amphora-matrix-net` with `hermes` alone, never on `amphora-net`. Its loopback publish and the `tailscale serve` address are behind dind's egress filter | `doctor` (membership; addresses probed from dind) |
| Reaches services on the Mac's loopback, the VM, the home network or the tailnet | dind's egress filter (`DIND_EGRESS_SH`) drops the sandbox's traffic to private, CGNAT, link-local and loopback ranges; DNS to dind's resolver is one exception, and each port in `AMPHORA_SANDBOX_HOST_PORTS` and `AMPHORA_TESTBEDS` on the host gateway (a test bed's SSH, reached with a key to a non-admin user there, which reaches the sandbox as podman secrets through dind; and the test beds' door, `AMPHORA_TESTBED_DOOR`, next row) is the other, empty by default; IPv6 is dropped whole. Before 2026-12-09 the sandbox reached all of these, the Mac's loopback through podman's host gateway | `doctor` (compares every loaded rule with the installed ones; tries the host gateway from each running sandbox, with dind and the internet as controls; each listed port is tried too, and the running dind's list must match the settings; the test-bed files must be in dind and read-only in every sandbox, and the key must be absent from the newest snapshot) |
| Starts and stops virtual machines on the Mac (only when `AMPHORA_TESTBED_DOOR` is set) | The new reach is start and stop for the test beds the door offers this port (`deb1` and `fed1`, say), and their names and states. The door is outside this stack and decides alone: it must take one line, accept only those three requests, check names against its own list, and never learn who is asking from the request. Nothing here limits what is sent: every profile's sandbox can open the port without the `testbed` client. Left over: a hijacked agent can keep those test beds running, using the Mac's memory and any limit on how many run at once, can stop one another program is using unless the door refuses, can open many connections at once, and has one more program on the Mac reading its input as the Mac's user | `doctor` (asks the door for its list from each running sandbox and shows it; the port is in the filter comparison above). What the door refuses is for its own tests |
| Talks to the Signal daemon or the relay directly | Separate networks, membership `hermes` plus that service only | `doctor` |
| Rewrites what enforces its limits | The control script, sweep and research checker live above the mount. The research shim looks for the checker only above the projects folder, so a copy planted in a project is never used | Construction |
| Reaches files beyond what it was given | Mounts come from one list (`etc/mounts`) that writes both hops. `mount add`, and every load of the list, refuse the checkout, the runtime folder, the snapshots, the outbox, `$HOME` itself and the vault as a whole, after resolving symlinks. The load also refuses a bad name or an unknown mode. Read-only mounts are enforced by the mount itself | `doctor` (reads modes back off the running sandbox; fails on a refused entry) |
| Uses a symlink to aim something outside the sandbox at another file | The agent's symlinks in a mounted folder are real symlinks on the Mac. The Kanban sweep, which runs as the person, reads only plain files and writes by temp file and rename, so it never follows a link. The Signal relay opens attachments without following links and passes the daemon their bytes. The daemon does not mount the outbox | Construction (`read_plain` in the sweep, `outbox_open` in the relay); `doctor` (the daemon has no outbox) |
| Reads the notes vault | Only `<vault>/Kanban` is bound, plus any vault folder the person adds with `mount add`. A note's checklist reaches the board only if the person tags the note `_TODO`, at note granularity | Tagging and mounting are the person's decisions |
| Gains root | No sudo or setuid in the image. The uid is baked in at build time | Image build |
| Runs code in the Hermes container, beside the secrets and the engine's certs | Toolsets that execute there (`browser`, `connections`, `catalog`, `computer_use`) are disabled. A Hermes release can add another | `doctor` (live config; scripts, hooks, plugins and MCP servers) |
| Reaches the Docker engine | dind drops what the sandbox sends to its own addresses, the engine's TLS port included; behind that, Hermes holds the dind client certs and the sandbox does not | `doctor` (compares the rules; tries the port from each running sandbox) |
| Exfiltrates over the internet | **Not prevented.** With `AMPHORA_AUDIT=1` connections are recorded, with their addresses and byte counts. See residual risk | `doctor` (the recorder is in dind's network) |
| Covers its tracks | Commands are recorded by the engine, not by Hermes, and copied every five minutes to a folder of the Mac that the machine does not share. The store is on a network dind and Hermes have no interface on, behind a login. Hostile command lines cannot stall the recorder (input capped, patterns linear), and text made to look like Hermes' own wrapper or like a file's contents is kept rather than trusted. A flood of connections is left out of the Mac's copy before any command is, and what is lost is counted | `doctor` (runs a marked command in a sandbox and finds it in the store; network, login, folder) |

### Containers and the VM

| Threat | Control | Checked by |
|---|---|---|
| A sandbox escape reaches the Mac | Only the shared folders, which the design narrows to what the stack binds. The egress filter does not survive an escape: from dind or the VM, the Mac's loopback services, the home network and the tailnet are reachable again | `doctor` (fails on unshared binds, warns on a share containing home, the checkout or the snapshots) |
| Another container reads Hermes' files | SELinux enforcing in the VM. Hermes runs at a pinned MCS level | `doctor` (ProcessLabel, unreadable files) |
| Something on the Mac drives Amphora's engine by accident | Named connection only. `doctor` fails while `docker.sock` or `DOCKER_HOST` leads to podman | `doctor` |
| A container's environment goes stale | Every change recreates. `doctor` compares the running environment with what the settings would give now | `doctor` |

### Data at rest and in the repository

| Threat | Control | Checked by |
|---|---|---|
| Another user of the Mac reads a snapshot | `backup` makes the snapshot folder owner-only (700) and each archive 600 | `doctor` (warns if the folder is readable by others) |
| A snapshot is committed to git | The root `.gitignore`, a self-ignoring `backups/.gitignore`, and `doctor` | `doctor` (the only backup finding that fails) |
| Per-machine details are committed | `etc/amphora.local`, `etc/mounts`, `etc/feeds.csv`, `.amphora-stack`, handovers and scratch output are all ignored. Secrets never enter the checkout | `.gitignore` |
| The volumes are deleted | `nuke` prompts. Snapshots, optionally nightly through launchd, are the recovery. `podman machine reset` and `rm` do not prompt | `doctor` (snapshot age) |
| A snapshot drops data silently | Excludes are per-volume. A size check warns when an archive shrinks by half | `backup` |

## If a component is compromised

| Compromised | Reach | Does not reach |
|---|---|---|
| **Agent sandbox** | Everything under `/projects` and `/mounts`, read and write as mounted. The network. Text that Hermes sends to allowlisted recipients | Credentials, the Signal daemon, the relays, the Matrix server, the engine, the Mac outside the mounts (its files and its loopback services), the VM, the home network, the tailnet, vault folders that are not mounted |
| **amphora-dind** | Root in the VM: every container, every volume (Hermes state, Signal keys, Matrix history), the shared folders as the Mac user, and the network services on the Mac's loopback, the home network and the tailnet (it can remove its own egress filter) | The Mac's files outside its shares, the checkout, `amphora.local`, the snapshots |
| **hermes** | Every secret, the dind engine (so the same reach as dind, the Signal daemon included), the mailbox directly, around the relay | The same as dind |
| **amphora-signal-relay** | The Signal daemon, and the outbox read-only. It reads attachments and passes their bytes on | Hermes, the agent, the mailbox |
| **amphora-signal** | The bot's Signal identity: read its messages, send as it | Hermes, the agent, the mailbox, the outbox (attachments arrive as bytes from the relay) |
| **amphora-mail** | The mailbox password, any recipient | Hermes' other secrets, the agent |
| **amphora-matrix** | Every account and room on the server, yours included, and its history; ordinary outbound network, so it can send those anywhere, and reach the Mac's loopback and the networks the Mac is on (below) | Hermes' secrets, the agent, other Matrix servers: it federates with nothing |
| **amphora-feeds** | Write into the feed inbox (the same reach as a hostile feed), outbound requests | Secrets, other networks |
| **amphora-flows** | dind's network settings, its egress filter included: it holds `NET_ADMIN` there. It mounts nothing and listens on nothing | Files, secrets, the engine |
| **amphora-fluentbit** | The VM's journal, unredacted, and the store's login | Other secrets, the Mac's archive, the agent |
| **amphora-logs** | The searchable record: read, forge or delete it | What the Mac has already copied |
| **An allowlisted Signal or email account** | An authenticated injection channel into the agent | Beyond what the agent itself can do |
| **Your Tailscale account** | A device in the tailnet, and so the Matrix login page | The accounts behind it, without their passwords |
| **The Signal number's SIM** | Re-registration of the account, subject to its registration PIN | The volume's existing keys |
| **The Mac user account** | Everything | — |

## Residual risk

These are accepted, or not yet addressed. Each one is a reason for care, not a defect
that has been overlooked.

- **Exfiltration from the sandbox.** The sandbox has the internet so the agent can work. A
  hijacked agent can send anything it can read (`/projects` and `/mounts`) to anywhere on
  it. Local addresses are filtered, the internet is not.
  `terminal.docker_network: false` would close this and break most work. Mount less, and
  mount `--ro`, where it matters. `AMPHORA_AUDIT=1` records the connections; it blocks none.
- **The audit record is not complete** (when `AMPHORA_AUDIT=1`). It has what Hermes asked the
  engine to run, not what a script then does inside the sandbox, though its connections show.
  What is piped into a command (file writes, mostly) is not recorded, nor are tools that act
  inside Hermes (memory, skills, cron). Connections show addresses, not names, and those the
  egress filter drops are not listed. A DNS look-up shows its size, not the name asked for,
  which can itself carry data out. The VM's journal limits how fast one container may write, so
  a flood of connections loses some of them; `doctor` fails when it has. Redaction knows common
  shapes of secret and can miss an unusual one. Command lines stay unredacted in the VM's journal until it rotates,
  readable by root there. Root in the VM can forge or stop new records, and alter the store,
  but not what the Mac has copied: up to five minutes are exposed, or longer while the Mac
  sleeps.
- **Some tools still act in the Hermes process.** `skill_manage`, `memory`, `text_to_speech`,
  `web_extract` and cron jobs write or fetch there, within Hermes' own checks. Cron can run
  scripts from `/opt/data/scripts`, where the agent's remaining tools are not known to be able
  to write.
- **Prompt injection from allowlisted channels.** Authentication proves who sent a
  message, not that it is benign. Hermes' approval gate and the sandbox are what stand
  behind it.
- **One sandbox for all projects.** State one project installs is visible to every other.
- **Profiles are separated by Hermes, not by the OS** (when `AMPHORA_PROFILES` is set).
  Each profile has its own memory, sessions, skills and sandbox container, and its keys
  enter only its own secret scope, which upstream fails closed on. But every profile runs
  in the one `hermes` process as the one user, and every key file under `/run/secrets` is
  readable by that user. A Hermes bug in scoping, or a compromised Hermes process, crosses
  profiles. Their sandboxes share `/projects` and `/mounts`, so files pass between them
  there. A profile without a bot of its own sends through the default's Signal or Matrix
  adapter, only to chats a route maps to it, and on Signal still through the relay.
  Inbound, each adapter's allowlist is checked before routing.
- **Third-party code in the Hermes process** (when a profile uses DirectSDK). The plugin
  is Python that Hermes imports, and Claude Code is a Node program it starts, both in the
  `hermes` container, which holds every secret and the engine's client certificates. Both
  are pinned by sha256 (each plugin file, and Claude Code's binary), checked on the Mac,
  copied in without network, re-checked by `up` and `doctor`, and kept where no sandbox
  reaches. Claude Code runs with no tools, no session files, no `CLAUDE.md` or `@file`
  reading and its updater off; Hermes' child-env policy strips every key Hermes holds
  from its environment, and `doctor` fails if that policy did not load. The plugin sends
  requests only to `api.anthropic.com` through a loopback relay that admits one request
  per turn. A compromised release still has Hermes' reach, so a pin moves only after
  reading what changed. The plugin reads its settings, including `upstream_url` (where the
  login token goes), from each profile's config; profiles cannot set them, but a dashboard
  edit could until the next `config push`. Anthropic has not approved this way of using a
  subscription.
- **dind is privileged.** A sandbox escape into dind is root in the VM. Narrow shares are
  the mitigation, and they are worth keeping narrow.
- **Hermes holds everything.** A Hermes compromise reaches every secret and the engine.
  The relay limits Hermes' *code*, not a compromised Hermes *process*: only a restriction
  at the mail provider would.
- **Matrix rooms are not end-to-end encrypted.** Tailscale's WireGuard carries them from
  the phone to the Mac, and the server is on the Mac, but `amphora-matrix-data` and its
  snapshots hold the history in plain text, as `hermes-data` already holds the sessions.
  Element X's push notifications go through Element's push gateway and Apple, which see
  at least that a notification happened; what it carries is not yet checked. The phone
  reaches the server only while the Mac is awake and the tailnet holds.
- **The dashboard is guarded by its login alone.** It is published to `127.0.0.1` only,
  and the sandbox's egress filter keeps the agent from it. Any process on the Mac can
  reach it, and so can every container on the VM's networks other than the sandbox.
- **Containers other than the sandbox reach the Mac's loopback.** The egress filter is in
  dind and covers only the agent's sandboxes. `hermes`, SearXNG, the feed fetcher, the mail
  relay and the Matrix server can each reach whatever listens on the Mac's `127.0.0.1`
  through podman's host gateway. None runs the agent's code, so this matters only once one
  of them is compromised, and `hermes` already holds the engine. Services on the Mac's
  loopback should still require their own authentication.
- **The Matrix login is not rate-limited.** Every device in the tailnet can guess at your
  password at machine speed. `matrix init` requires 20 characters, and profile lookups
  need a login, so the username is not given away either.
- **The model provider sees everything the agent reads.** `provider_routing` with
  `data_collection: deny` excludes hosts that may train on requests. Retention for abuse
  monitoring still applies.
- **Third parties see what the agent looks up.** Searches go out through SearXNG to its
  engines. `web_extract` is unpinned, so a URL the agent reads may be fetched through
  whichever extraction backend Hermes rotates to.
- **Images other than Hermes, signal-cli and the Matrix server are pulled by tag, not
  digest.** An upstream compromise of one reaches the stack on the next `update` or
  `build`. Hermes is pinned by digest, so a
  moved tag cannot change it, but nothing vets a release before you pin it.
- **Skill-declared credential files.** Upstream mounts any file a skill declares in
  `required_credential_files` into the terminal backend. Under this nesting it should
  land empty, which is untested. Verify it before enabling any skill that declares one.
- **Snapshots are plaintext.** They are a full copy of the agent's memory, in the runtime
  folder on the Mac's disk. FileVault and the folder's permissions protect them.
- **Two podman commands delete the volumes without asking:** `podman machine reset` and
  `podman machine rm`. Keep snapshots current.

## Operator responsibilities

The model above holds only if the person running it:

- creates the machine from `amphoractl shares` and never with podman's default shares;
- keeps the allowlists to people they trust, and adds only groups whose members are on
  them;
- gives the agent its own Signal number and its own mailbox, never personal ones;
- keeps the tailnet to their own devices, never turns on Tailscale Funnel for the
  Matrix port, gives their Matrix account a generated password of 20 characters or more,
  and talks to the bot only in the rooms `matrix rooms` made;
- requires authentication of every service they run on the Mac's own `127.0.0.1`: the
  sandbox is filtered from it, but the stack's other containers are not;
- tags only notes whose every checklist line may be shown to the agent;
- treats everything the agent can write as the agent's output, not as the stack's own
  documentation or code. That covers `projects/`, the outbox and every mount, including
  the `AGENTS.md` files, skills, scripts and notes there. It is unreviewed work by an
  error-prone author that injected text may have steered. It is never run on the Mac
  outside a container, and never copied above the mount without being read first;
- after a Hermes update, checks for new tools that run outside the sandbox;
- runs `amphoractl doctor` after every change, and treats a red line as a stop;
- keeps the Signal registration PIN and the SIM safe;
- reads a `promote`'s advice and runs what it says.

## Keeping this current

This document describes the stack as it is. A change that adds a container, a network, a
mount, a channel, a credential or a scheduled job moves a boundary and updates this file
in the same commit.
