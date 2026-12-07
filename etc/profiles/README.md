# Profiles

One folder per profile named in `AMPHORA_PROFILES` (`etc/amphora.local`). Each profile is
a Hermes profile served by the one gateway (`multiplex_profiles`), reached through a
Signal group of its own; direct messages and email stay on the default. `lib/profiles.sh`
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
variable, lower-cased: `openrouter_api_key`, `anthropic_api_key`, or a custom provider's
`key_env`. `amphoractl secrets set profiles` asks for each missing one, and Enter skips
it. Every profile key is optional: a profile whose keys are not all stored is off. It is
not created, routed or given a key, its group's messages go to the default profile, and
`up`, `doctor` and `config push` say so and carry on. Store the key and run `up` to turn
it on; enter `-` for a stored key to remove it, and run `up` to turn the profile off. A
placeholder such as `n/a` is refused, because it would turn the profile on with a key its
provider rejects. OpenRouter's key is the default profile's own, so `secrets set` still requires it.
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
holds such a login, since every profile can fall back to the default's. A Claude
subscription is not offered: Anthropic's terms do not allow one in a third-party agent,
so `claude` uses an API key.

Adding a profile: create its group in Signal with the bot, `amphoractl signal groups` to
add the group, add `name=<group id>` to `AMPHORA_PROFILES`, write
`etc/profiles/<name>/config.yaml`, `amphoractl secrets set profiles`, then `amphoractl up`,
then `amphoractl profiles login <name>` if it uses a subscription. `up` creates the
profile, because the inner engine has to share its folders from the start. A change to a profile's config afterwards needs only `amphoractl config push`.
