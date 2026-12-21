# Changelog

Changes to `amphoractl` that alter what you type. Newest first.

## 2026-12-21

- **Ready for Hermes 1.0**: `etc/config.yaml` keeps v0.23.6's behaviour where 1.0 changed a
  default (compaction, subagent step cap, plugin updates) and turns off the Hermes Mobile
  plugin. DirectSDK is 0.5.6. `doctor` also lists plugins found in a profile.
- After the Hermes update, in chat: `/reload-mcp` is `/reload mcp`, `/reload-skills` is
  `/reload skills`.

## 2026-12-19

- **`AMPHORA_TESTBED_DOOR`**: the port of a door on the Mac that starts and stops test beds.
  The agent runs `testbed status`, `testbed start <name>` and `testbed stop <name>`; `doctor`
  lists what the door offers each sandbox. Run `up` once after setting it.

## 2026-12-16

- **Several test beds**: `AMPHORA_TESTBEDS="<name>=<port> ..."`, reached by name with one key.
  Their ports are opened without listing them in `AMPHORA_SANDBOX_HOST_PORTS`. The old
  settings keep working, as one test bed called `testbed`.
- **`secrets set testbed <name>`** pins one rebuilt test bed's host key again and keeps the key.
- **`doctor`** tries the test-bed logins from a throwaway sandbox when none is running, so
  `promote` checks them without asking the agent for a command first.
- **`audit`**: set `AMPHORA_AUDIT=1`, and `up` records what the agent ran, where its sandbox
  connected and what the relays sent or refused, with Fluent Bit, ulogd2 and VictoriaLogs.
  Off by default. `audit open` gives the search page, `audit query` searches from the
  terminal, and a copy is kept on the Mac in `<runtime>/logs/audit`. `doctor` reports lost
  records, and a store holding fewer than were copied from it.
- **`logs <name> --since <time>`** reads the machine's journal, so it also shows what a
  container said before the last `up` replaced it.

## 2026-12-14

- **Removed `restart`** (it was `up`) and **`reset-sandbox`**: `up`, `build-sandbox` and now
  `config push` each end with a fresh sandbox.
- **`promote`** applies by default: what was `promote --apply` (restart what the change
  needs, copy CLAUDE.md, doctor). `promote --no-apply` is the old plain promote;
  `--apply` is still accepted.
- **`restore`** ends with `up` and `doctor`; `restore --no-up` stops after the volumes.
- **`secrets set`** asks only for what is missing, so it is safe to run any time.
  `secrets set <name>` replaces one: `openrouter`, `dashboard`, `email`, or a profile key's
  name (`claude_code_oauth_token`, say). `secrets list` also names what is missing.
  `secrets set email` still works (it is now a name); `secrets set profiles`, which re-asks
  every profile key, is kept for this release only.
- **`machine replace`**: a new podman machine with exactly the shares `shares` lists, in one
  command. It runs doctor, takes a snapshot, carries every podman secret across (the Matrix
  token and bot password included, which the manual procedure lost), restores, and runs `up`
  and `doctor`. README's "Replacing the machine" keeps the manual steps as a fallback.
- **Test bed**: set `AMPHORA_SANDBOX_HOST_PORTS` and `AMPHORA_TESTBED_USER`, and `up` makes
  an SSH key once (printing the public half to install on the test bed), writes the ssh
  config and pins the test bed's host key, all as podman secrets the sandbox reads at
  `/mounts/testbed`, with no machine share. `doctor` tries a real login.
  `secrets set testbed` makes a new key.
