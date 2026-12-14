# Profiles

One folder per profile named in `AMPHORA_PROFILES` (`etc/amphora.local`). Each profile is
a Hermes profile served by the one gateway (`multiplex_profiles`), reached through a
Signal group of its own, a Matrix room of its own ([MATRIX.md](../../MATRIX.md)), or both;
direct messages, email and the main Matrix room stay on the default. A profile reached only
by Matrix is listed by name alone in `AMPHORA_PROFILES`, and `amphoractl matrix rooms`
makes its room. `lib/profiles.sh`
has the mechanics, `THREAT-MODEL.md` the boundary. This is what goes in a folder.

- `config.yaml`, tracked. **Overrides only**, and only the top-level blocks `model`,
  `fallback_providers`, `auxiliary` and `provider_routing`. The shipped profiles set
  `fallback_providers: []`, so a failed turn fails rather than passing to a weaker
  model, and compress their sessions on their own model rather than GLM Flash.
  `config push` builds the profile's config from `etc/config.yaml` with those
  blocks replaced, so the profile inherits everything that keeps the stack safe:
  disabled toolsets, disabled skills, no credentials forwarded to the sandbox, the
  mounts. Any other key is refused. So is a credential (`api_key`, `key_cmd`, `token`)
  and a `SET-ME` placeholder.
- `SOUL.md`, optional and gitignored: the profile's personality. Pushed when present.
  Absent, the profile keeps the SOUL.md Hermes gave it when it was created.

Keys are never written here. Each provider a profile names, including those it inherits
for fallbacks and auxiliary tasks, needs its key as a podman secret named after the
variable, lower-cased: `openrouter_api_key`, `anthropic_api_key`,
`claude_code_oauth_token`, or a custom provider's `key_env`. `amphoractl secrets set` asks for each missing one, and Enter skips
it; `amphoractl secrets set <name>` replaces a stored one. Every profile key is optional: a profile whose keys are not all stored is off. It is
not created, routed or given a key, its group's messages go to the default profile, and
`up`, `doctor` and `config push` say so and carry on. Store the key and run `up` to turn
it on; enter `-` at `secrets set <name>` for a stored key to remove it, and run `up` to turn the profile off. A
placeholder such as `n/a` is refused, because it would turn the profile on with a key its
provider rejects. OpenRouter's key is the default profile's own, so `up` still requires it.
Hermes reads the keys from files under `/run/secrets` in its container, through a
`secrets.command` helper that `config push` generates into the profile's config.

A provider amphoractl has no key for is refused: `PROFILE_PROVIDER_KEYS` in
`lib/profiles.sh` is the list, and `custom` names its own with `key_env`, which must be an
upper-case `*_API_KEY`.

A subscription provider (`PROFILE_OAUTH_PROVIDERS`: `openai-codex`, which `codex` uses)
takes no key. Sign the profile in once, after `up` has created it, with
`amphoractl profiles login <name>`: it prints a URL and a code to enter in a browser.
Hermes keeps the login in that profile's own `auth.json` and refreshes it there. It is a
live credential in the volume, so snapshots leave it out, and after a `restore` you sign
in again. `doctor` fails while a profile is not signed in, and if the default profile
holds such a login, since every profile can fall back to the default's.

A Claude subscription goes through Nous' DirectSDK plugin
(`claude-subscription-directsdk-experimental`), which `claude` uses. The plugin drives the
official Claude Code CLI inside the `hermes` container as a model client only: it runs no
tools of its own and keeps no session files, so every tool still runs in the sandbox. Its
login is a token, not a sign-in:

1. On any machine where you use Claude Code, run `claude setup-token`, sign in with the
   subscription, and copy the token it prints (it lasts a year).
2. `amphoractl secrets set`, and paste it at `CLAUDE_CODE_OAUTH_TOKEN` (to replace a stored
   one: `amphoractl secrets set claude_code_oauth_token`). An API
   key (`sk-ant-api…`) is refused: it would bill the API, not the plan.
3. `amphoractl up`. It fetches the plugin at one pinned commit and Claude Code's native
   binary at one pinned version (the npm registry's Linux tarball for the VM's CPU),
   checks every file against a hash recorded in `lib/profiles.sh` on the Mac, and copies
   them into the data volume from a container with no network, where no sandbox reaches.
   No package manager or install script runs. `up` and `doctor` re-check the hashes, and
   any extra file in the plugin's folder counts as tampering. Snapshots leave Claude Code
   out, and the next `up` puts it back. An upgrade of either is a commit.

The plugin's settings are in `etc/config.yaml`, which every profile inherits and none may
override (`plugins` is not in `PROFILE_OVERRIDES`):
`extra_usage: notify`, which warns once if the account starts drawing extra usage;
`isolate_profile_logins`, so no profile without its own token can use the
subscription; and at most two Claude Code processes at once, about 250 MB each. Without
the token the profile is off, as with any missing key.

**Switch extra usage off on your Claude account** (claude.ai settings). That, not the
plugin, is what stops a charge: Anthropic then refuses past the plan limit. The plugin's
`stop` mode would refuse instead, but it checks usage before every turn, and Claude Code
reports none for a `setup-token` login, so under `stop` every turn is refused.

Know what this is before turning it on. Anthropic has not approved this route: its terms
restrict a subscription's credentials in third-party tools, and it may bill a third-party
app's use as extra usage rather than plan usage (the plugin then reports "Third-party apps
now draw from your extra usage"; with extra usage off on the account that is a refusal,
not a charge).
The account is at stake, not only the money. The plugin is marked experimental, and
`doctor` checks only that the pinned versions are in place, not that a turn succeeds.

Adding a profile: create its group in Signal with the bot, `amphoractl signal groups` to
add the group, add `name=<group id>` to `AMPHORA_PROFILES`, write
`etc/profiles/<name>/config.yaml`, `amphoractl secrets set`, then `amphoractl up`,
then `amphoractl profiles login <name>` if it uses a sign-in provider. `up` creates the
profile, because the inner engine has to share its folders from the start. A change to a profile's config afterwards needs only `amphoractl config push`.
