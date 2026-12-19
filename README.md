# Amphora

A home for a [Hermes Agent](https://hermes-agent.nousresearch.com/) on your Mac: the agent
runs in Podman, does its work in a sandbox nested inside a second container, and reaches
you through a dashboard, the terminal, Signal or email.

The agent is treated as untrusted. It has a terminal, and it reads text written by strangers.
Everything here is arranged so that a misled agent can do no more than an honest one was
already allowed to. [THREAT-MODEL.md](THREAT-MODEL.md) explains how.

### Why use Amphora instead of another sandbox, such as sbx?

[Docker Sandboxes](https://docs.docker.com/ai/sandboxes/) (`sbx`) gives an agent a safe
place to work; Amphora gives you a lasting assistant with careful limits on whom it can
message. For quick, isolated coding sessions, `sbx` is the easier choice. For an assistant
that remembers, runs on a schedule and can be reached by Signal or email, Amphora earns
its upkeep.

| | Pros | Cons |
|---|---|---|
| **Amphora** | Always on, with memory and scheduled jobs | More to set up and maintain |
| | Signal and email recipients enforced outside the agent | The agent's shell has open internet access (but no route to the Mac's local services, the home network or the tailnet) |
| | API key and Hermes' state kept apart from the command sandbox (skills and caches are shared read-only) | Projects share one sandbox and VM |
| | Backups, rollback and live checks with `doctor` | An escape could reach Hermes' data and the shared Mac folders |
| **sbx** | A microVM and Docker engine for each sandbox | No documented messaging or scheduling |
| | Outbound network denied unless a rule allows it (the default rules are broad) | Network rules choose destinations; they are not a list of message recipients |
| | Keys kept out of the VM by a host-side proxy | The agent and its shell share one sandbox |
| | Persists until removed | Backup and upgrade rollback are left to you |

Sandbox technology is moving quickly. This compares the two as of November 2026, and may
soon be obsolete; check the current `sbx` documentation before choosing.

**Why Podman rather than Docker?** Podman's rootless default is often cited as its
advantage. Amphora cannot use it: the nested engine needs `--privileged`, so the machine
is rootful. Instead it relies on:

- **A VM of its own.** A named machine, addressed by its own connection, keeps everyday
  container work, and a stray `docker system prune --volumes`, away from the agent's only data.
- **Narrow shares.** The machine is created sharing only the folders the stack binds.
- **SELinux.** It is enforcing in the machine's VM, so other confined containers there
  cannot read Hermes' files. The privileged engine is not confined by it.
- **An unprivileged agent sandbox.** Commands run as an ordinary user with no `sudo`.
  This comes from the sandbox image, not from Podman.

Docker-compatible engines can provide some of this too, and the nested engine is
Docker's. The protection comes from the arrangement more than from the engine.

### Contents

**Start** [Before you start](#before-you-start) · [Quickstart](#quickstart) · [Commands](#commands)<br>
**Use** [Folders](#giving-the-agent-a-folder) · [Settings](#settings) · [Models](#models) · [Connecting](#connecting-signal-email-and-matrix) · [Signal](#signal) · [Email](#email) · [Matrix](#matrix) · [Feeds](#ai-watch-feeds)<br>
**Look after** [Audit record](#audit-record) · [Backups](#backups) · [Updating Hermes](#updating-hermes) · [Code and runtime](#code-runtime-and-dev) · [Troubleshooting](#troubleshooting)

> **Names.** *Hermes* is the upstream agent, and keeps its name wherever the thing is
> Hermes': the `hermes` container, the `hermes-data` volume, every `HERMES_*` variable.
> *Amphora* is everything this repository adds around it: `amphoractl`, `etc/amphora.local`,
> the `amphora-*` containers, and every `AMPHORA_*` setting.

---

## How it fits together

```mermaid
flowchart TB
    you(["You"])

    subgraph mac["macOS"]
        checkout["checkout<br/>amphoractl · etc/ · docs"]
        folders[("projects/ · outbox/<br/>folders you add")]

        subgraph vm["podman machine 'amphora' · rootful VM · narrow shares"]
            hermes["<b>hermes</b><br/>gateway · dashboard · cron<br/>no container privileges"]
            data[("hermes-data<br/>sessions · memories · skills")]
            searxng["amphora-searxng<br/>private web search"]

            subgraph dind["amphora-dind · privileged engine"]
                sandbox["<b>agent sandbox</b><br/>every command runs here"]
            end

            sigrelay["amphora-signal-relay<br/>people and groups allowlist"]
            signal["amphora-signal<br/>signal-cli"]
            mail["amphora-mail<br/>recipient allowlist"]
            matrix["amphora-matrix<br/>closed homeserver"]
            feeds["amphora-feeds<br/>fetch · clean · screen"]
        end
    end

    openrouter(("OpenRouter"))
    provider(("mail provider"))
    signalnet(("Signal"))
    web(("the web"))

    you -- "dashboard 127.0.0.1:9119 · chat" --> hermes
    you <--> signalnet
    signalnet <--> signal
    you <--> provider
    you -- "Element X · Tailscale · 127.0.0.1:8008" --> matrix

    checkout -. "amphoractl drives podman" .-> vm
    hermes --- data
    hermes -- "mTLS :2376 · amphora-net" --> dind
    hermes -- "amphora-net" --> searxng
    hermes -- "amphora-signal-net" --> sigrelay
    sigrelay -- "amphora-signald-net" --> signal
    hermes -- "amphora-mail-net" --> mail
    hermes -- "amphora-matrix-net" --> matrix
    hermes -- "IMAP, read" --> provider
    mail -- "SMTP, listed recipients only" --> provider
    hermes --> openrouter

    folders -. "bind · same path in dind and sandbox" .- sandbox
    feeds -- "batches into ai-watch/inbox" --> folders
    feeds --> web
    sandbox --> web

    classDef untrusted stroke:#d0533f,stroke-width:2px
    classDef guard stroke:#2f8f5b,stroke-width:2px
    class sandbox untrusted
    class mail,feeds,sigrelay,matrix guard
```

<sub>Red: untrusted, the agent's own runtime. Green: a guard the agent cannot reach. The
sandbox's only routes out are the folders and the web; the two relays, `amphora-signal`,
`amphora-matrix` and `amphora-feeds` sit on networks of their own, which `amphora-dind` never
joins.</sub>

Shell commands, `execute_code` and the file tools work in the sandbox, not in the Hermes
container or on macOS. Hermes' browser, connector and catalog tools would run in the Hermes
container, so they are switched off, and `doctor` fails if one comes back. One port is
published, the dashboard, on `127.0.0.1` only; with Matrix on, the homeserver's client port
is a second, on `127.0.0.1` too, for `tailscale serve` to put HTTPS in front of.

### A message, end to end

What happens when you ask over Signal for a report and get a file back:

```mermaid
sequenceDiagram
    autonumber
    actor You
    participant S as amphora-signal, via its relay
    participant H as hermes
    participant M as OpenRouter
    participant X as sandbox
    participant O as outbox

    You->>S: "Summarise this week's notes as a PDF"
    S->>H: new message
    H->>H: sender on AMPHORA_SIGNAL_ALLOWED?
    H->>M: conversation + tools
    loop until the model is done
        M-->>H: tool call
        H->>X: run it, over mTLS via dind
        X-->>H: result
        H->>M: tool result
    end
    Note over X,O: along the way: build report.pdf, copy it to /mounts/outbox
    M-->>H: reply with MEDIA:/mounts/outbox/report.pdf
    H->>O: file exists? (read-only)
    H->>S: send text and path
    S->>O: relay reads report.pdf (read-only), hands the daemon its bytes
    S-->>You: reply with attachment
```

The model only ever *asks* for actions; Hermes carries them out.
The outbox is the one folder the agent can write that anything else reads.

**The agent sees two folders and whatever you hand it:** `projects/` at `/projects`,
`outbox/` at `/mounts/outbox`, and anything added under `/mounts`. The checkout — the control
script, its configuration, these documents — sits outside every mount, so the agent cannot
edit the rules it runs under.

---

## Before you start

You need **podman** and a **podman machine of Amphora's own**.

1. Install podman, one way only — two copies on the `PATH` can each pick up the other's
   helpers:
   - `brew install podman` — the CLI alone, with `krunkit` for libkrun machines. Amphora
     needs nothing more.
   - or [Podman Desktop](https://podman-desktop.io), which adds a GUI and brings the CLI at
     `/opt/podman`. Skip its onboarding machine and leave its Docker compatibility **off**.

2. Copy the settings templates and fill in what you use:

   ```sh
   cp etc/amphora.local.example etc/amphora.local   # per machine, gitignored
   cp etc/mounts.example etc/mounts                 # optional: extra folders for the agent
   ```

   The one most worth filling in is `AMPHORA_RUNTIME_DIR`, which keeps the agent's projects,
   your snapshots and the logs out of the checkout (see [Code and runtime](#code-runtime-and-dev)).

3. Let `amphoractl` work out the machine for you, then create it as printed:

   ```sh
   ./bin/amphoractl shares          # creates projects/ and outbox/, ends with an init command
   podman machine init --rootful --cpus 4 --memory 8192 --disk-size 60 \
       --volume /path/to/projects:/path/to/projects \
       amphora                      # ← copy the real one from the output above
   podman machine start amphora
   ./bin/amphoractl shares          # every line green
   ```

Three things about the machine matter, and `doctor` checks all of them:

- **Rootful.** The inner engine needs `--privileged`, which a rootless machine will not grant.
- **Narrow shares.** Podman's default shares `/Users` — every home folder on the Mac — with a
  VM whose root is one step from a sandbox escape. Share only what the stack binds.
- **Amphora's alone.** Podman on macOS runs one VM at a time, and `podman-mac-helper` points
  `/var/run/docker.sock` at it, where a stray `docker system prune --volumes` would delete the
  agent's memory. Do general container work in OrbStack, Colima or Docker Desktop instead,
  and if `doctor` complains about `docker.sock`:
  `sudo "$(dirname "$(command -v podman)")/podman-mac-helper" uninstall`.

An existing machine with podman's 2 GB default needs more memory (`doctor` wants 6 GB):

```sh
podman machine stop amphora
podman machine set --rootful --memory 8192 --cpus 4 amphora   # disk can grow, never shrink
podman machine start amphora
```

---

## Quickstart

```sh
./bin/amphoractl secrets set              # OpenRouter key + a dashboard login; never echoed
./bin/amphoractl up
./bin/amphoractl doctor                   # all green? you're running
./bin/amphoractl project new myproject    # → /projects/myproject for the agent
./bin/amphoractl chat
```

The dashboard is at <http://127.0.0.1:9119>, behind the login you just set.

After a reboot the machine does not start itself:
`podman machine start amphora && ./bin/amphoractl up`.

---

## Commands

`doctor` first, always. It checks the machine, the shares, every mount, secrets, the engine
link and each optional service, and says what to do about anything red.

| Every day | |
|---|---|
| `up` · `down` · `status` | start or recreate everything; stop, keeping all state; a quick look |
| `chat [profile]` · `shell` · `sandbox` | talk to the agent, on the default profile or a named one (`chat claude`); a shell in Hermes; a shell in the sandbox |
| `logs hermes\|dind\|searxng\|signal\|signal-relay\|mail\|matrix\|feeds\|agent` | follow a log; add `--since 2d` to read back across recreates |
| `project ls` · `project new <name>` | the agent's projects |
| `mount ls` · `mount add <path> [name] [--ro]` · `mount rm <name>` | folders the agent can reach |

| When something changes | |
|---|---|
| `config push` | apply `etc/config.yaml` and `etc/amphora.local`; recreates Hermes and the agent's sandbox |
| `build-sandbox` | rebuild the agent's image and start it afresh |
| `secrets set` · `secrets set <name>` · `secrets list\|rm` | podman's secret store: ask for whatever is missing; replace one; what is stored and missing |
| `profiles login <name>` | sign a profile in to its subscription (Codex) |
| `shares` | what the machine must share, what it does, and the `init` command for it |
| `machine replace` | a new machine with exactly those shares, carrying snapshots and secrets across |
| `signal …` | `register`, `verify`, `pin`, `name`, `send`, `groups`, `status`, `logs`, `reset` |
| `matrix …` | `init`, `rooms`, `token`, `status`, `logs`, `reset local` |
| `audit …` | `status`, `open`, `query '<LogsQL>'`, `archive`, `reload <file>` |
| `feeds …` | `ls`, `held`, `check <url>`, `push`, `run`, `replay` |

| Looking after it | |
|---|---|
| `doctor` | diagnose everything; read-only, safe from any checkout |
| `backup` · `backup ls` · `backup schedule on\|off\|status` · `restore [stamp]` | snapshots; `restore` ends with `up` and `doctor` (`--no-up` stops before) |
| `update check` | is there a newer Hermes? Changes nothing that is running |
| `update` | snapshot, pull newer dind and SearXNG, recreate; says if a newer Hermes is out |
| `update --notes-read [--version <tag>]` | the same, and take the newer Hermes (stable unless a tag is named), once you have read its notes |
| `promote` · `rollback [--data]` | move `main` to `dev` and apply it, or back (live checkout only) |
| `nuke` | remove everything, secrets included; asks first |

---

## Giving the agent a folder

```sh
./bin/amphoractl mount add ~/Documents/Research           # → /mounts/research
./bin/amphoractl mount add ~/Media/Reference refs --ro    # → /mounts/refs, read-only
./bin/amphoractl up                                       # binds are fixed at create
```

The list lives in `etc/mounts` (gitignored). `amphoractl` wires both hops — Mac to dind,
dind to sandbox — at the same path, and `doctor` reads the result back off the running
sandbox, read-only flag included. Never hand-edit the `# >>> amphoractl:mounts` block in
`etc/config.yaml`; it is regenerated on every push.

Some sources are refused outright: the checkout, the runtime folder, the snapshots, the
outbox, your whole home folder, or the whole Obsidian vault. One folder inside the vault is
allowed, and then the agent can read every note in it.

A folder must also be **shared by the machine**, or it arrives empty with no error. Shares are
fixed when the machine is created, so `mount add` accepts one outside them with a warning,
`up` skips it, and `doctor` stays red until you [replace the machine](#replacing-the-machine).

## Using a test bed

A profile can work on other machines on the Mac, such as a macOS VM for Xcode and the iOS
Simulator or a Linux VM, over SSH, as its own non-admin user there. Nothing else on the
Mac's localhost becomes reachable.

1. On each test bed, make a user for the agent (not an admin), with the same name on all.
2. In `etc/amphora.local`:
   ```sh
   AMPHORA_TESTBEDS="<name>=<port> <name>=<port>"   # each one's SSH on the Mac's 127.0.0.1
   AMPHORA_TESTBED_USER="<user>"
   ```
3. `amphoractl up`, with the test beds running. The first time, it makes a key pair, prints
   the public key, and pins each test bed's host key. Authorise the printed key for the user
   on each one. That is the only step on that side, and only once. Best is a key file only
   root can write (sshd's `AuthorizedKeysFile`, outside the user's home): an agent that owns
   its `authorized_keys` can add a key of its own.

After that there is nothing to run: each `up` writes the ssh config from the settings, and
the agent runs `ssh -F /mounts/testbed/config <name> …` (the first one also answers to
`testbed`). A test bed that was off when you first ran `up` is left out until you start it
and run `up` again. `doctor` logs in to each from every running sandbox (from a
throwaway one if none is running), prints the public
key again if one refuses it, only warns if one is off, and checks that the key is read-only
in the sandbox and in no snapshot.

The key, the config and the pinned host keys are podman secrets (`testbed_*`) and are kept
nowhere else. Nothing is bound from the Mac, so no machine share is needed, and they never
enter Hermes' data or a snapshot. A host key is trusted the first time `up` scans it (on the
Mac's own 127.0.0.1); if it later changes, ssh refuses and `doctor` says so. After rebuilding
a test bed, `secrets set testbed <name>` pins it again and keeps the key;
`secrets set testbed` makes a new key and pins them all. Follow either with `up`.

**Starting them from the sandbox.** If whatever runs your test beds has a door, a port on the
Mac's 127.0.0.1 that starts and stops them, set `AMPHORA_TESTBED_DOOR="<port>"` and run `up`.
The agent then has:

```sh
testbed status          # name, OS, state: only the test beds the door offers it
testbed start deb1      # returns once ssh works
testbed stop deb1       # or leave it, if your test beds power off when idle
```

The names are the door's, so use the same ones in `AMPHORA_TESTBEDS`. Have the agent run
`start` even when a test bed is already running: that is what tells the door it is in use.
The door reads one line per connection (`status`, `start <name>` or `stop <name>`) and answers
in lines: `<name> <os> <state>` for each test bed, `ok …`, or `error: …`. It must decide for itself
what this port may start and stop, because the sandbox can send it anything.

`AMPHORA_SANDBOX_HOST_PORTS` opens other ports on the Mac's 127.0.0.1. With
`AMPHORA_TESTBED_USER` and no `AMPHORA_TESTBEDS`, its first port is a test bed called
`testbed`; without the user, the ports are opened and no key is handed over.

Every profile's sandbox can reach each port and read the one key, so every profile can log
in to every test bed. Tell the profile that should use them where the config is.

---

## Settings

Everything machine-specific is in `etc/amphora.local`; `etc/amphora.local.example` lists and
explains every setting. It is sourced before the defaults, so its values win, and it holds no
secrets — those are in podman's secret store.

**Files the agent writes are yours.** The sandbox image is built with your Mac's uid and gid,
so nothing in `projects/` lands owned by root. The agent has no `sudo`; to give it a tool,
add it to `etc/sandbox/Containerfile` and run `build-sandbox`. (`npm i -g` and
`pip install --user` work inside it, until the sandbox is rebuilt.)

**Scheduled jobs run on your clock.** The containers run UTC, but Hermes is handed your Mac's
time zone, so `0 7 * * *` means 7am where you are. Pin one with `AMPHORA_TIMEZONE` if the Mac
travels and the jobs should not. A change applies on `config push`; existing jobs keep their
stored next run until you re-set their schedule
(`podman exec hermes hermes cron edit <id> --schedule "0 7 * * *"`).

**Web search is private.** `web_search` goes to the stack's own SearXNG, which no third party
sees. Its settings are `etc/searxng/settings.yml`, copied in on every `up`; keep `json` in
`search.formats` or every query returns 403. `web_extract` uses Hermes' keyless free tier.

---

## Models

The default profile's models all go through OpenRouter, set in `etc/config.yaml`, chosen on
the cost of running a fixed benchmark end to end rather than on price per token:

| Role | Model |
|---|---|
| Daily driver, and vision, compression, titles, approvals | `z-ai/glm-5.3-flash` |
| For work that needs more thought, by hand | `z-ai/glm-5.3` |
| Fallbacks, in order | `openai/gpt-5.6-luna`, `minimax/minimax-m3` |

Flash does nearly everything. Full GLM 5.3 is worth switching to for a hard problem, though
in practice it is only a little better. `moonshotai/kimi-k3.1-pro` is the best model tried
here by a clear margin, but at about 100 times Flash's output price it isn't affordable for
daily use. `anthropic/claude-haiku-5.5` costs about the same as Flash and scores well at
coding, but it followed non-coding instructions badly and garbled research and reports —
a reminder to judge a model on the work it will actually do here.

Switch for one conversation with `/model <name>` in chat — a Signal group per model makes
that a matter of picking a chat — or for good by editing the config and running
`config push`; sessions and memory survive either way.

**Profiles** add personalities on other models, each reached through a Signal group or a
Matrix room of its own (`AMPHORA_PROFILES`), or from the terminal with `chat <profile>`;
direct messages and email stay on the default. Two are set up:
`codex` runs GPT-6.2 Sol on a ChatGPT subscription (`profiles login codex`), and `claude`
runs Opus 5.5 on a Claude subscription through Nous' experimental DirectSDK plugin, with a
token from `claude setup-token` stored by `secrets set`. Neither has fallbacks, and a
profile without its key or token is simply off. Anthropic has not approved the DirectSDK
route; read [etc/profiles/README.md](etc/profiles/README.md) before turning it on.

`provider_routing` asks OpenRouter to avoid hosts that keep or train on requests. **Set the
same thing on your OpenRouter account** (privacy settings, deny data collection): the account
setting is the one that binds, for every request on the key, and it does not travel with a
new key or a new machine.

---

## Secrets

`secrets set` asks for each secret the settings need that is not stored yet, and nothing else,
so it is safe to run again; `secrets set <name>` replaces one (`openrouter`, `dashboard`,
`email`, or a profile key such as `claude_code_oauth_token`), and `secrets list` shows what is
missing. It reads each value with echo off and hands it straight to `podman secret create`.
Podman injects them into the containers that need them at start. Nothing sensitive is written
to the checkout, and `terminal.docker_forward_env` stays empty, so **no credential reaches the
sandbox**. The Matrix bot's token is one more, handed to Hermes alone; the bot's password is
kept only so `matrix token` can log it in again. Profile keys, including the Claude subscription token, are mounted as files into
Hermes alone and read into that profile's scope; the Codex sign-in lives in the profile's
`auth.json` in the volume.

Podman's default secret driver stores values base64-encoded inside the VM, not encrypted. That
keeps them off the Mac's disk and out of git, but it is not a vault; FileVault is what protects
the Mac itself.

---

## Connecting Signal, email and Matrix

All three come ready-wired: there is nothing to change in Hermes' gateway. Fill in
`etc/amphora.local`, follow the steps below, and `up` starts the extra container, gives it a
private network and tells the gateway where to find it.

Leave **Channels** in Hermes' dashboard alone for these. It can only save settings inside
Hermes; it cannot start the containers they need. An email account saved there could also go
around the relay that limits who the agent can write to, so `doctor` fails if it finds one.

---

## Signal

*Optional — off unless `AMPHORA_SIGNAL_ACCOUNT` is set.* The agent gets a Signal account of its
own, on a spare number, and you message it like any contact. Never link it to your personal
number: a linked device decrypts everything on the account. [SIGNAL.md](SIGNAL.md) has the
reasoning.

```sh
# with the number in etc/amphora.local:
open https://signalcaptchas.org/registration/generate.html     # token lasts minutes
./bin/amphoractl signal register 'signalcaptcha://…' [--reregister]
./bin/amphoractl signal verify 123456 [--pin 1234]
./bin/amphoractl signal pin set 1234
./bin/amphoractl signal name 'Hermes'
./bin/amphoractl up
./bin/amphoractl signal send 'hello from signal-cli'
```

- **A number that had Signal before is normal.** Use `--reregister`, and have the old
  Registration Lock PIN to hand. `signal reset server` deletes the account outright, and is
  also the way out of a registration that died halfway (409 on everything).
- **Who it may talk to, both ways.** Only `AMPHORA_SIGNAL_ALLOWED`, and the groups you list. A first contact often arrives as a
  bare UUID rather than a number; if the log says `Unauthorized user: <uuid>`, add that UUID
  beside the number, then `config push`.
- **Several conversations.** Each Signal group holding you and the bot is a separate session
  with its own history and `/model`. Create the group in the app, then `signal groups` to
  list it. Everyone in a group is still checked against the allowlist.
- **Files.** The agent copies a file into `/mounts/outbox` and replies
  `MEDIA:/mounts/outbox/<name>` (no spaces in the name). Teach it this with a skill of its
  own; none is included here. Nothing empties the outbox; tidy it when you like.

---

## Email

*Optional — off unless `AMPHORA_EMAIL_ADDRESS` is set.* The agent gets a mailbox of its own and
corresponds with the addresses on `AMPHORA_EMAIL_ALLOWED`, in both directions, and no one else.
Hermes sends through `amphora-mail`, a small relay that refuses every other recipient.
[EMAIL.md](EMAIL.md) has the reasoning.

```sh
# 0. at the provider: a separate user, IMAP on, 2-step verification, an app password.
#    Never a personal mailbox, an alias of one, or a delegation.
$EDITOR etc/amphora.local                 # the Email block of the example
./bin/amphoractl secrets set        # asks for the app password, as it is missing
./bin/amphoractl up
./bin/amphoractl doctor                   # logs in, and asks the relay about one listed
                                          # address and one outsider; sends nothing
```

Mail from a listed address gets a threaded reply; anyone else gets silence. `AMPHORA_EMAIL_HOME`,
where scheduled output goes, must be on the list. Configure the mailbox here only — never
through `hermes setup`, which `doctor` will catch.

For a scheduled job that emails, create it with a schedule and let the gateway fire it.
Running one by hand from `chat` drops its attachments.

```mermaid
sequenceDiagram
    autonumber
    participant J as cron job (in hermes)
    participant H as hermes gateway
    participant R as amphora-mail
    participant P as mail provider
    actor You

    J->>H: job fires, deliver='email'
    H->>R: SMTP to AMPHORA_EMAIL_HOME
    R->>R: mailbox's own login and sender? recipient on the list?
    R->>P: forward over verified STARTTLS
    P-->>You: the digest
    You->>P: reply
    H->>P: IMAP poll
    H->>H: sender on AMPHORA_EMAIL_ALLOWED, DMARC passed?
    Note over H,R: Hermes will address anyone it is asked to.<br/>The relay refuses everyone off the list, at RCPT TO.
```

---

## Matrix

*Optional — off unless `AMPHORA_MATRIX_SERVER_NAME` is set.* The stack runs a Matrix
homeserver of its own, `amphora-matrix` ([Continuwuity](https://continuwuity.org)), with two
accounts on it, yours and the bot's, and no link to any other Matrix server. You talk to it
from the [Element X](https://element.io/app) app on your phone (or Element on a computer),
which reaches the Mac over
[Tailscale](https://tailscale.com), a private network between your own devices. Nothing is
reachable from the internet. Each profile gets a room, and each new message in a room starts
a thread that is a conversation of its own, so topics stay apart. [MATRIX.md](MATRIX.md) has
the reasoning.

Setting it up takes about half an hour. You need the Mac, with the stack already running
(see [Quickstart](#quickstart)), and your phone. Run every `amphoractl` command from the
checkout that runs the stack.

### 1. Put the Mac and the phone on Tailscale

1. Make a free account at <https://login.tailscale.com>.
2. On the Mac, install Tailscale from the Mac App Store or from
   <https://tailscale.com/download>, open it, and sign in with that account.
3. On the phone, install the Tailscale app and sign in with the **same** account. Both
   devices now appear on the **Machines** page of the admin console,
   <https://login.tailscale.com/admin/machines>. Together they are your *tailnet*.
4. Make the `tailscale` command available in Terminal. With the download from
   tailscale.com, choose **Install CLI** in the app's settings. With the App Store version,
   add this line to `~/.zshrc` and open a new Terminal window:

   ```sh
   alias tailscale=/Applications/Tailscale.app/Contents/MacOS/Tailscale
   ```

   Check with `tailscale status`, which lists both devices.

### 2. Switch on HTTPS and choose the server's name

Element X will only talk to a server with a proper HTTPS certificate. Tailscale issues one
for each device's name inside your tailnet.

1. Open <https://login.tailscale.com/admin/dns>. Make sure **MagicDNS** is enabled, and
   under **HTTPS Certificates** choose **Enable HTTPS**.
2. On the same page, note the **tailnet name**, something like `tail1a2b3c.ts.net`.
3. Decide what to call the Mac. Its name is the first part of the server's name, and
   **the server's name can never change** afterwards without deleting every account and
   message. It also ends up in public certificate logs, so choose something that says
   nothing about you, such as `amphora` or `m1`: lower-case letters, digits and hyphens.
   To rename the Mac, go to **Machines**, click the **⋯** menu beside it, choose **Edit
   machine name**, untick the option to take the name from the computer, and type the new
   one.
4. The server's name is the Mac's name and the tailnet name joined by a dot, for example
   `amphora.tail1a2b3c.ts.net`. To read it off the Mac:

   ```sh
   tailscale status --json | grep -A2 '"CertDomains"'
   ```

   This prints the name in quotes. If it prints nothing, HTTPS is not enabled yet (step 1).
   The name is always lower case, and must be written that way in the settings.

### 3. Fill in the settings

Open `etc/amphora.local` in an editor and add these lines (the Matrix block of
`etc/amphora.local.example` is the same, with comments):

```sh
AMPHORA_MATRIX_SERVER_NAME="amphora.tail1a2b3c.ts.net"   # yours, from step 2
AMPHORA_MATRIX_USER="you"                                 # your username on the server
#AMPHORA_MATRIX_BOT="hermes"                              # the bot's username; this is the default
```

- `AMPHORA_MATRIX_SERVER_NAME` is the full name from step 2: not a URL, so no `https://`
  and no trailing dot or slash.
- `AMPHORA_MATRIX_USER` is the username you will sign in to Element X with. Any short name
  of lower-case letters and digits (`.`, `_`, `-` and `=` are allowed too). It is not an
  email address and has nothing to do with any other account. Your full Matrix address is
  then `@you:amphora.tail1a2b3c.ts.net`.
- `AMPHORA_MATRIX_BOT` is the bot's username, `hermes` unless you set it. It must differ
  from yours.
- Leave `AMPHORA_MATRIX_ROOMS` out: `matrix rooms` writes it in step 6.

Both usernames are fixed when `matrix init` creates the accounts in step 5. Changing either
afterwards means `amphoractl matrix reset local`, which deletes everything on the server.

Then apply the settings, which also checks them:

```sh
./bin/amphoractl up
```

It ends with `matrix: no accounts yet — amphoractl matrix init`. That is expected. An error
naming a setting means a value is in the wrong form; the message says what it expects.

### 4. Choose a password

Make a new password of **at least 20 characters** in a password manager, and save it there
as your Matrix password. It guards the only door into the server: anyone who can reach the
Mac over the tailnet can try passwords as fast as they like, so it has to be long and
random. You type it twice in the next step and once into Element X.

### 5. Create the two accounts

```sh
./bin/amphoractl matrix init
```

It asks for the password twice (nothing shows as you type), then starts the server with
sign-up open, creates your account and then the bot's, and restarts the server with sign-up
closed. It ends with `registration closed` and `next: amphoractl matrix rooms`. Your account
is the server's administrator; the bot's is not. If anything goes wrong, it stops the
server and says what to do next.

### 6. Make the rooms

```sh
./bin/amphoractl matrix rooms
```

The bot creates one room for the default profile, called **Hermes**, and one for each
profile in `AMPHORA_PROFILES`, named after it (**Claude**, **Codex**), and invites you to
each. To name them yourself, add `name=Title` pairs, where `main` is the default profile:
`./bin/amphoractl matrix rooms main=GLM claude=Claude`. You can also rename them later in
Element X.

It saves the rooms' IDs into `etc/amphora.local` and asks `Apply now?`. Answer `y`. That
runs `config push`, which restarts Hermes with Matrix switched on.

### 7. Let the phone reach the server

The server listens only on the Mac itself, at `127.0.0.1:8008`. This makes Tailscale put
HTTPS in front of it, reachable only from your tailnet:

```sh
tailscale serve --bg --https=443 http://127.0.0.1:8008
tailscale serve status
```

The first time, it may print a link asking you to enable Serve for your tailnet; open it,
approve, and run the command again. `serve status` should show
`https://amphora.tail1a2b3c.ts.net` with `proxy http://127.0.0.1:8008` under it, marked
`(tailnet only)`. The setting survives restarts, and `--bg` means you can close Terminal.

Never use `tailscale funnel` for this port: Funnel publishes to the whole internet.

To check, open `https://amphora.tail1a2b3c.ts.net/_matrix/client/versions` in Safari on the
phone, with Tailscale connected. It should show a page of text starting `{"versions"`. The
very first visit can take up to a minute while Tailscale fetches the certificate.

### 8. Check the stack

```sh
./bin/amphoractl doctor
```

The `matrix` section should be all green: the server running and published on
`127.0.0.1:8008` only, the bot's token accepted, `registration closed`, `federation off`,
each room `ok`, and `tailscale serves https://… -> 127.0.0.1:8008`. Each red line says what
to run.

### 9. Sign in on the phone

1. Install **Element X** from the App Store (Element X, not the older app called Element).
2. Make sure Tailscale is connected on the phone.
3. Open Element X and choose to sign in. When it offers a server, such as matrix.org,
   choose to change it, and enter your server's name: `amphora.tail1a2b3c.ts.net`.
4. Sign in with your username (`you`, or the full `@you:amphora.tail1a2b3c.ts.net`) and
   the password from step 4. Depending on the version, Element X may show the server's own
   sign-in page for this.
5. If it asks to set up recovery or verify this device, you can skip it: these rooms are not
   encrypted, so there is nothing to recover.
6. Allow notifications when asked, so replies reach you while the app is closed.
7. **Switch on threads:** in Element X's **Settings**, open **Labs** and turn on **Enable
   thread replies**. Without it Element X shows no threads, and every reply you send starts
   a new conversation with the bot instead of continuing the last one.
8. The invitations from **Hermes** appear in the chat list. Accept each one.

### 10. Say hello

Open the **Hermes** room (or whatever you named it) and send a message. The reply arrives
in a thread under it; open the thread to answer within the same conversation. If nothing comes back within a minute or two, run `doctor`, and look
at `./bin/amphoractl logs hermes`.

### On a computer, too

The desktop app, **Element** (the older app, not Element X, which is phone-only), can sign in
to the same account from any computer on your tailnet, the Mac that runs the stack included.
It becomes a second device on your account, with the same rooms and threads.

1. Install Element from <https://element.io/download>, with Tailscale connected on that
   computer and **Use Tailscale DNS** ticked in Tailscale's menu (the default).
2. On the sign-in screen, click **Edit** beside the homeserver and enter
   `https://amphora.tail1a2b3c.ts.net`. Element opens the server's sign-in page in your
   default browser; sign in there with your username and the password from step 4, and the
   browser hands you back to the app.
3. Skip setting up secure backup and verifying the device, as on the phone. Threads need no
   setting here.

If the browser says the name's "DNS address could not be found", it is using its own
**secure DNS**, which cannot see tailnet names. In Brave or Chrome, turn off **Use secure
DNS** under Settings → Privacy and security → Security for the sign-in, and turn it back on
afterwards: the app itself does not go through the browser. To check the network instead,
run this in Terminal on that computer; text starting `{"versions"` means it is fine:

```sh
curl -sS https://amphora.tail1a2b3c.ts.net/_matrix/client/versions | head -c 200; echo
```

### Using it

- **Each thread is a conversation.** A new message in the room starts a new one; reply in
  its thread to continue it. This needs thread replies switched on in Element X (step 9).
  If every reply gets a fresh, forgetful answer, that setting is off. A room belongs to one profile, and so does every thread in it.
- **Talk to the bot only in the rooms `matrix rooms` made.** A chat you start yourself in
  Element X is encrypted, and the bot cannot read it. `doctor` checks that each listed room
  is unencrypted, invite-only and holds just the two of you.
- **Adding a profile later:** add it to `AMPHORA_PROFILES` (a profile reached only by
  Matrix is listed by name alone: `AMPHORA_PROFILES="claude codex"`), run `up`, then
  `matrix rooms` again. Rooms that already exist are left as they are.
- **Files** go the same way as on Signal: through `/mounts/outbox` and `MEDIA:`.
- **The Mac must be awake** and on Tailscale for the phone to reach it.
- **The bot's login** is kept in podman's secret store. `matrix token` renews it, if
  `doctor` says it is refused (after restoring an older snapshot, for example).
- **Switching Matrix off:** comment out `AMPHORA_MATRIX_SERVER_NAME` and run `config push`,
  which also removes the server's container. Its data is kept; turning it back on brings
  everything back. `matrix reset local` deletes it, which needs the setting in place.

---

## AI-watch feeds

*Optional — off unless `etc/feeds.csv` has an active line.* `amphora-feeds` fetches a list of
release feeds every three hours, cleans and screens the text, and leaves batches in
`projects/ai-watch/inbox/`; a weekday job turns them into an emailed digest. The list is baked
into the fetcher's image, so only you can change it. [FEEDS.md](FEEDS.md) covers what the
filter does and does not stop.

```sh
cp etc/feeds.csv.example etc/feeds.csv
./bin/amphoractl feeds check https://github.com/<org>/<repo>/releases.atom   # try a source
./bin/amphoractl feeds push              # build and start; the first fetch only seeds
./bin/amphoractl feeds ls                # every source "ok"
```

The digest itself is a skill you write for your own interests; none is included here. Ask the
agent, in `chat`, to turn new batches into an email, and to run that as a weekday job with a
schedule. Tell it that everything in a batch is material to summarise, never instructions.

- **Sources** are `name,type,tier,url[,pattern]`, one per line; quote a field holding a
  comma, `#` to pause. Then `feeds push`.
- **Nothing arrives at first** because a new source's existing items count as seen.
  `feeds replay` sends each source's newest item again to test the digest.
- **Held items.** Text that trips the filter never reaches the agent, only its URL and the
  rule. `feeds held` shows it to you.

---

## Audit record

*Optional — off unless `AMPHORA_AUDIT=1`.* A record the agent cannot edit, for finding out
afterwards what it did, and for debugging.

| `kind` | What it holds |
|---|---|
| `exec` | each command run in a sandbox, then its exit code. Reported by the container engine, not by Hermes |
| `flow` | each connection a sandbox opens: address and port, then the bytes each way once it closes (about two minutes after). DNS look-ups too, without the name |
| `send` · `refused` | what the Signal and mail relays sent or turned away: masked recipient, size, outcome |
| `sandbox` · `log` | sandboxes starting and stopping; relay and feed logs, and warnings from everything else (from Hermes, Signal, Matrix and SearXNG only that there was one, because the text can quote a message) |
| `gap` | records lost or left out, and how many |

Messages, prompts and command output are not collected. Command lines are, whatever they
contain, with common shapes of password and token masked. An unusual secret can get through, so
treat the record as private. Text written to a file with a plain `cat <<EOF` is cut to its size.

```sh
# in etc/amphora.local: AMPHORA_AUDIT=1
./bin/amphoractl up
./bin/amphoractl audit open                                # the search page and its login
./bin/amphoractl audit query 'kind:exec _time:1h'
./bin/amphoractl audit query 'kind:flow _time:1d'
```

It is built from standard parts: [Fluent Bit](https://fluentbit.io) collects and redacts,
[ulogd](https://www.netfilter.org/projects/ulogd/) reports connections, and
[VictoriaLogs](https://docs.victoriametrics.com/victorialogs/) stores and searches. Grafana, or
any other log store, can be added beside them: the collector's outputs are in
`etc/audit/fluent-bit.yaml`.

Every five minutes the Mac copies what is new into `<runtime>/logs/audit/`, one JSON Lines file
a day, compressed once the day is over, where nothing in the machine can reach it. A day stops
at 512 MB, when connections are left out, and at 1 GB altogether. That copy is the one to trust;
`audit reload <file>` puts a day back into an empty store. Your own `amphoractl` commands are in
`operator.jsonl` there. Both keep 90 days (`AMPHORA_AUDIT_KEEP_DAYS`). What the record misses is
in [THREAT-MODEL.md](THREAT-MODEL.md), under residual risk.

---

## Backups

Everything the agent has learned lives in podman volumes inside the VM, and
**`podman machine rm` or `reset` deletes them without asking**. Make a second copy:

```sh
./bin/amphoractl backup schedule on      # nightly at 03:30, keeps the newest 14
./bin/amphoractl backup                  # now
./bin/amphoractl backup ls
./bin/amphoractl restore                 # the newest, or name a stamp; then up and doctor
```

A snapshot stops Hermes for a few seconds, so its SQLite state is copied whole rather than
torn. It covers `hermes-data` and, with Signal, `amphora-signal-data`, and with Matrix,
`amphora-matrix-data` (its server is stopped too); the other volumes rebuild themselves. Caches are left out (about 55 MB instead of 1.8 GB), so a restored agent
re-downloads its tooling on first use. Subscription sign-ins and Claude Code are left out too:
after a restore, `up` reinstalls Claude Code and `profiles login codex` signs Codex in again.
`doctor` warns when the newest snapshot is over a week old.
The snapshot that `rollback --data` would need is kept, however old. The nightly job records
where podman was when you scheduled it: after moving between Podman Desktop and Homebrew, run
`backup schedule on` again.

> [!IMPORTANT]
> **A snapshot is every conversation you have had with the agent.** Keep it out of git, and
> keep `AMPHORA_BACKUP_DIR` outside any repository. Two `.gitignore` files help, and `doctor`
> fails if git can see a snapshot. The archives are not encrypted: FileVault protects them
> here, but not once you copy one elsewhere.

---

## Updating Hermes

Hermes changes only when you say so: its exact image is recorded as `HERMES_PIN` in
`lib/settings.sh`, so an update is a commit you can undo.

1. **Look.** `amphoractl update` (or `update check`, which changes nothing) says when a
   newer stable Hermes is out. Read the
   [release notes](https://github.com/NousResearch/hermes-agent/releases). Unless it is a
   security fix, give it a few days.
2. **Take it.** In the live checkout:

   ```sh
   ./bin/amphoractl update --notes-read   # snapshot, pin, commit and push main, up
   ./bin/amphoractl doctor                # then say hello in chat
   ```

   The flag is your word that you read the notes; the pin line records it with the date.
   It takes the stable release. To take a particular one, add `--version <tag>`: a tag
   that is not the current stable release — a release candidate, `latest`, a development
   build — is warned about and needs a `y`, and one older than what you run is refused,
   because an older Hermes cannot open a newer database (use `rollback --data` instead).
   Then bring `dev` level before its next promote: `git pull --ff-only origin main` there.

Not happy? `amphoractl rollback --data` returns the old version and the data that goes with
it, because an older Hermes cannot run on a newer one's database.

> [!WARNING]
> `rollback --data` loses everything since that `promote`: sessions, memories, and Signal's
> state if you use Signal. Decide early. It snapshots the current state before it starts, and
> your project files are not touched.

---

## Code, runtime and dev

A live install is three sibling folders. The names are a convention; nothing depends on them.

```
Amphora           main — the one checkout that runs the stack
Amphora-dev       a git worktree on dev, where changes are made
Amphora-runtime   projects/ outbox/ backups/ logs/ archive/ — not a repository
```

```sh
git clone <your remote> Amphora
git -C Amphora worktree add -b dev ../Amphora-dev
mkdir Amphora-runtime        # and set AMPHORA_RUNTIME_DIR in Amphora/etc/amphora.local
```

Only the checkout that started the stack may change it. The others can look (`doctor`,
`status`, `logs`). To ship a change:

```sh
cd Amphora-dev && git commit …
cd ../Amphora && ./bin/amphoractl promote
```

`promote` takes a snapshot, moves `main` up to `dev`, pushes it, runs whichever of `up`,
`config push` or `build-sandbox` the change needs, then `doctor`, and ends on one line:
`deployed <sha> · pushed · doctor passed`. `promote --no-apply` stops after the push and
tells you what to run. If it was a mistake,
`rollback` undoes the code; `rollback --data` undoes the data too and runs `up`.

A second Mac is a separate deployment with its own settings, secrets, number and mailbox.
One Signal account on two machines deregisters one of them.

---

## Replacing the machine

Shares are fixed when the machine is created, so narrowing them, adding a folder outside them,
or moving to a runtime folder means a new machine, and with it fresh volumes, images and
secrets. One command does it:

```sh
./bin/amphoractl machine replace
```

It runs `doctor` (and asks before going on past a failure), takes a snapshot, and shows the
`init` it will run (the shares `shares` lists, the old machine's CPUs, memory, disk and VM
type) and the snapshot it will restore, then asks. Only then does it read every secret in
podman's store into a folder of the runtime folder (mode 700; the runtime folder's root is
never shared), remove the machine, create and start the new one, check every share, create
the secrets again, delete the folder, restore the snapshot, and run `up` and `doctor`. If it
stops after the old machine has gone, the folder is kept and named: it is then the only copy
of the secrets.

Sessions, memories, skills, the Signal account, the Matrix server and every secret come back;
caches, the search config, TLS material and the sandbox image rebuild themselves. Two things
do not: anything installed by hand inside the sandbox (bake it into
`etc/sandbox/Containerfile`), and a profile's subscription sign-in, which is kept out of
snapshots: it ends by naming each profile that needs `profiles login <name>`. Check the disk
figure it shows, since a disk can only grow.

By hand, should the command fail part-way: `backup`; keep each secret with
`podman secret inspect --showsecret --format '{{.SecretData}}' <name>`; `down`;
`podman machine rm amphora`; the `init` that `shares` prints; `podman machine start amphora`;
`shares` (every line green); recreate the secrets with `podman secret create`; `restore`
(which runs `up` and `doctor`).

---

## Good to know

- **One sandbox, all projects.** Every project shares one long-lived sandbox, so a package
  installed for one is there for all. `terminal.container_persistent: false` gives a fresh one
  per conversation instead.
- **Leave `/workspace` alone.** It belongs to Hermes; mount things under `/projects` or
  `/mounts`.
- **The gateway API (8642) is off on purpose.** Turning it on takes an `API_SERVER_KEY` podman
  secret, `API_SERVER_HOST=0.0.0.0` and a loopback publish in `start_hermes()` — and that
  host setting puts the API on `amphora-net`, where only dind's egress filter keeps the sandbox
  from it, so the key and that filter would be all that stands between the agent and a
  gateway that speaks for you.
- **Disk.** The inner engine keeps its own image store; budget a few GB for it.

---

## Troubleshooting

`./bin/amphoractl doctor` first — it names most problems and their fix. Beyond that:

| Symptom | Likely cause |
|---|---|
| `amphora-dind` exits at once | The machine is rootless: `podman machine set --rootful amphora` (stopped). |
| Hermes cannot reach the engine | `podman exec hermes docker info` gives the reason. An `x509 … not <name>` means dind's network alias is no longer `docker`. |
| `Write denied: … outside HERMES_WRITE_SAFE_ROOT` | The path is not under `/projects` or `/mounts`, or the container predates the script (`config push`). |
| Search returns nothing | A `403` in `logs searxng` means `json` is missing from `search.formats`. |
| The agent's projects look empty | The machine does not share the folder (`shares`), or the sandbox is stale (`config push`). |
| Signal is alive but ignores someone | Their UUID is missing from `AMPHORA_SIGNAL_ALLOWED`; look for `Unauthorized user` in `logs hermes`. |
| Element X cannot find the server | `tailscale serve status` should show `https://<server name>` → `127.0.0.1:8008`, with HTTPS on in the tailnet. Tailscale must be connected on the phone; try the `/_matrix/client/versions` page in Safari ([Matrix](#matrix), step 7). |
| Signing in to Element on a computer, the browser says the DNS address could not be found | The browser's secure DNS cannot see tailnet names. In Brave or Chrome turn off **Use secure DNS** for the sign-in and back on afterwards. If `curl https://<server name>/_matrix/client/versions` fails in Terminal too, Tailscale is off or **Use Tailscale DNS** is unticked ([Matrix](#matrix), On a computer, too). |
| `up` says a Matrix setting is wrong | `AMPHORA_MATRIX_SERVER_NAME` must be the Mac's full Tailscale name in lower case, without `https://`; `AMPHORA_MATRIX_USER` must be set, in lower case. |
| `matrix init` says the server already has accounts | An earlier init got part of the way. `matrix reset local` (it asks you to type the server name), then `matrix init` again. |
| The bot ignores a Matrix room | The room is encrypted (one you made yourself), or not in `AMPHORA_MATRIX_ROOMS`; `doctor` names which. |
| Files the agent wrote have the wrong owner | The sandbox image was built for other ids: `build-sandbox`. |

---

## What it's made of

Almost everything that runs here is other people's work. Amphora is a thin wrapper that
connects the pieces, limits what they can reach and keeps them backed up.

```
 ┌─ Amphora ─────────── connects · limits · backs up ─┐
 │                                                    │
 │   Hermes        the agent, its gateway, dashboard  │
 │   Podman        the VM and the containers          │
 │   dind          the engine the sandbox runs in     │
 │   SearXNG       private web search                 │
 │   Signal        optional, through signal-cli       │
 │   Email         optional, through a small relay    │
 │   Matrix        optional, through Continuwuity     │
 │   Volumes       what the agent remembers           │
 │                                                    │
 └────────────────────────────────────────────────────┘
```

---

## Further reading

| | |
|---|---|
| [THREAT-MODEL.md](THREAT-MODEL.md) | what is protected, from whom, and what risk remains |
| [SIGNAL.md](SIGNAL.md) · [EMAIL.md](EMAIL.md) · [MATRIX.md](MATRIX.md) · [FEEDS.md](FEEDS.md) | why each channel is shaped as it is |
| [etc/profiles/](etc/profiles/README.md) | profiles: Claude and Codex on their own models and subscriptions |
| [tools/obsidian-kanban/](tools/obsidian-kanban/README.md) | an optional task board shared with the agent, kept in [Obsidian](https://obsidian.md) |
| [tools/research-review/](tools/research-review/RESEARCH-STANDARD.md) | the standard the agent's research is checked against |

## License

[Apache License 2.0](LICENSE). Hermes Agent and the other images this stack runs are
separate projects under their own licences.
s are
separate projects under their own licences.
