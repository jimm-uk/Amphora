# Changelog

Changes to `amphoractl` that alter what you type. Newest first.

## 2026-12-14

- **`machine replace`**: a new podman machine with exactly the shares `shares` lists, in one
  command. It runs doctor, takes a snapshot, carries every podman secret across (the Matrix
  token and bot password included, which the manual procedure lost), restores, and runs `up`
  and `doctor`. README's "Replacing the machine" keeps the manual steps as a fallback.
- **Test-bed key**: with `AMPHORA_SANDBOX_HOST_PORTS` set, the files in `<runtime>/testbed`
  reach the sandbox read-only at `/mounts/testbed` as podman secrets, with no new machine
  share.
