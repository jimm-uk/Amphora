# Changelog

Changes to `amphoractl` that alter what you type. Newest first.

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
