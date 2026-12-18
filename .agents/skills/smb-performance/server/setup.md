# Disposable Samba server

Use a trusted local Podman machine, macOS `mount_smbfs` and `expect`. Check `podman machine list` first. If a machine is needed and provisioning is in scope, use `podman machine init` with defaults and `podman machine start`. Verify the active Podman connection is local.

Reuse the matching development container when available. Check `podman ps -a`, `podman port pickture-smb 445/tcp` and `podman exec -u pickture pickture-smb du -sk /photos`. Expect only `127.0.0.1:1445`, a dedicated test volume and the secret below. Start an existing stopped development container with `podman start pickture-smb`. Leave unrelated containers, volumes and credentials alone.

For a new server with unused names and port, run from the repo root. Keep credentials out of arguments, logs and Git.

```sh
(
  set -eo pipefail
  podman build -t localhost/pickture-smb:dev .agents/skills/smb-performance/server
  openssl rand -hex 24 | podman secret create pickture-smb-password -
  podman volume create pickture-photos
  podman run -d --name pickture-smb --secret pickture-smb-password \
    -v pickture-photos:/photos -p 127.0.0.1:1445:445 localhost/pickture-smb:dev
)
```

The runner uploads only generated files into a newly created `/photos/SMB-Bench-<uuid>`. It mounts `photos` via an ephemeral loopback port, edits only the fixture and removes its files on exit. If interrupted, check `mount` for the exact results directory and unmount it before cleaning any local paths. Verify the printed server directory against the run before removing leftover fixtures. Never delete the share root. Leave an existing server running. For a server started only for this test, `podman stop pickture-smb` retains the volume and secret for reuse.
