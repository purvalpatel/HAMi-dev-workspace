# Changes in this fork

Everything changed in this fork compared with upstream
[ml-tooling/ml-workspace](https://github.com/ml-tooling/ml-workspace), oldest first, grouped by the
image tag (commit) that first contains it. Image tags are short commit IDs - see
[BUILD.md](BUILD.md). For the details of any entry, `git show <commit>`; the commit messages explain
the why.

Two kinds of change are mixed here, marked in each section:

- **image** - inside the workspace image; needs a rebuild of both images ([BUILD.md](BUILD.md)).
- **hub** - JupyterHub configuration in [`jupyterhub/`](jupyterhub/); needs `helm upgrade`
  ([jupyterhub/SETUP.md](jupyterhub/SETUP.md)).

## Image tags at a glance

| Tag | Date | What it adds | Use it? |
|---|---|---|---|
| `b36e5d8` | 2026-10-22 | Thread count follows the CPU limit | **Current** - everything below included |
| `f8f92b6` | 2026-10-21 | Works under JupyterHub (Jupyter port, VNC/VS Code login, launcher links), nested Docker flag fix | Works; lacks the thread fix |
| `e2dce20` | 2026-10-17 | Passwordless VNC, JupyterHub 5.x client | No - VNC/VS Code broken under JupyterHub (its `HOTFIX` workarounds were removed from `values.yaml` on 2026-10-23) |
| `5f3da27` | 2026-09-08 | Nested Docker works | Single-user deployments only |
| older | 2026-08/09 | Modernization and fixes | No |

---

## 2026-08-20 - Modernization (`af002a7`, `4e0a670`) - image

Ubuntu 20.04 → 24.04, Python 3.8 → 3.12 (Miniforge), JupyterLab 3 → 4, Notebook 6 → 7,
CUDA 11.2 → 12.6, and current versions of the whole ML stack and every bundled tool.
[UPDATE.md](UPDATE.md) has the full version table and the build bugs found along the way.

## 2026-08-21 - Make the modernized image actually work - image

- **Jupyter tooling extension ported to Notebook 7 / jupyter_server APIs** (`cf4ab70`). Restores
  `/tooling/ping`, which nginx calls to check the login before serving any `/tools/*` page.
- **VS Code behind the `/tools/vscode/` proxy** (`f9de387`, `2a4c35b`, `9786593`): route
  code-server's `/stable-<hash>` assets, and keep the port in the `Host` header - both caused
  WebSocket 403s that broke the editor and file saving.
- **Launcher tiles for the workspace tools** via `jupyter_app_launcher` (`fd6df67`) - VS Code, VNC,
  Ungit, Filebrowser, Netdata, Glances - replacing the old Notebook 6 "Open Tools" widget.
- **Run as a real Linux user** named after `WORKSPACE_AUTH_USER` (`5349ac8`), with sudo; Jupyter and
  VS Code run as that user instead of root.
- Shell fixes: oh-my-zsh actually installed, clean prompt (`3fd5e67`); pyenv working under
  `sudo su` (`8c06944`).
- **GPU flavor builds again** (`b69eb3b`): `cudnn9-cuda-12`, `libopenblas` package changes.

## 2026-08-22 → 09-03 - Docker-in-Docker, desktop - image

- **Nested Docker** (`7c71e7c`): full Docker Engine inside the workspace, `dockerd` under
  supervisor. See [DOCKER_IN_DOCKER.md](DOCKER_IN_DOCKER.md).
- **noVNC fixes** (`e86b1a4`, `e17c265`): page-load crash on noVNC 1.7, and a build step that
  silently shipped broken noVNC/websockify downloads.
- **VNC desktop as the landing page** (`1ff2703`): `/` opens the desktop; Google Chrome and desktop
  shortcuts added.

## 2026-09-07 - Auditing - image

- `login.log` and `history_audit.log` (`2d06e19`): who logged in when, and every shell command.
- nginx no longer refuses to start when `/workspace` has bad permissions (`b1dd1cc`).

## 2026-09-08 → 09-10 - Nested Docker on real hosts, first Kubernetes manifest (`5f3da27`) - image

- **`docker run` inside the workspace works** (`5f3da27`): nested `dockerd` uses `fuse-overlayfs`
  (overlay2 can't mount on top of overlay2).
- **GPU flavor uses `vfs`** for nested Docker (`6b823dd`, `8aa45eb`): fuse-overlayfs breaks
  `docker run --gpus` inside the workspace.
- **Nested Docker's bridge moved to `192.168.200.0/24`** (pool `192.168.208.0/20`) (`5d9961b`): the
  default `172.17.0.1` collided with the host's own `docker0`, so host-to-pod traffic (kubelet
  probes, NodePorts) was swallowed.
- Per-developer Kubernetes manifest `user-new.yaml` (`98ff35c`), first with HAMi GPU slicing.

## 2026-10-15 → 10-19 - Kubernetes hardening, VNC, JupyterHub groundwork (`e2dce20`) - image, hub

- **Pods no longer `privileged: true`** (`user-new.yaml` in `0fcdb2f`/`e593003`, and the hub): a privileged pod
  sees every GPU on the node regardless of its allocation. Instead: `SYS_ADMIN`, `NET_ADMIN`,
  `SYS_RESOURCE`, unconfined seccomp/AppArmor, and a `postStart` hook that remounts
  `/sys/fs/cgroup` and `/proc/sys` read-write and sets up cgroup v2 for nested Docker.
- **HAMi removed** from the manifests; GPUs are chosen with `NVIDIA_VISIBLE_DEVICES` (via a ConfigMap
  in the single-user manifests). Home and `/workspace` share one PVC (`/workspace` = `~/workspace`).
- **VNC** (`e2dce20`): `VNC_PW=""` now means no VNC password (it used to fall back to
  `vncpassword`); the password file is overwritten instead of appended to (with home on a PVC, the
  first password ever set stuck forever); VNC and noVNC listen on localhost only.
- **JupyterHub client pinned to 5.x** in the image, matching the z2jh 4.x chart.
- First `jupyterhub/values.yaml` (Zero to JupyterHub, `e2dce20`) and the hub's node-reader
  permissions (`e593003`).

## 2026-10-21 - Workspace runs under JupyterHub (`f8f92b6`) - image, hub

- **Jupyter's port** (image, `start-singleuser.sh`): under JupyterHub, `jupyterhub-singleuser`
  listened on 8080 - which belongs to sslh inside the image (8080 sslh → 8092 nginx → 8090 Jupyter)
  - so it crashed and every server start timed out. It now listens on 8090.
- **Nested Docker flag** (image, `docker.conf`): `--default-address-pools` → `--default-address-pool`.
  The plural is only valid in `daemon.json`; dockerd refused to start, so nested Docker was broken in
  every image since `5d9961b`.
- **VNC / VS Code login check** (image, `nginx.conf`): JupyterHub ≥ 4.1 ignores the login cookie
  on requests not marked as a navigation; nginx's own `/tooling/ping` check now passes
  `Sec-Fetch-Mode: navigate` for same-site requests. A failed check redirects to `/lab` (which logs
  you in) instead of `/`, which looped back to `/tools/vnc/` forever.
- **Launcher links** (image, `run_workspace.py`): the Workspace Tools tiles linked to `/tools/...`
  at the site root, which is the hub's, not the user's server - they're now rewritten with the
  server's prefix (`/user/<name>/tools/...`) on every start.
- **Hub:** node list built from the live cluster, GPU picker → `NVIDIA_VISIBLE_DEVICES`, landing on
  `/lab`, `jupyter_server_config.py` for the tooling extension, temporary `HOTFIX` entries for the
  `e2dce20` images.

## 2026-10-21 - Admin-managed resources (`7bf0615`, `02cf31d`) - hub

- **Developers get no choices.** Sign up, wait for approval, log in, land on **Access your
  server**: Start/Stop plus JupyterLab, Desktop (VNC) and VS Code tiles. Nav bar trimmed to Home
  and Change password.
- **Admin page "Users & Resources"** (`/hub/resources`): approve / reject / revoke sign-ups, reset
  passwords, and set each user's node, GPUs, CPU and RAM (− / + buttons) and image. Stored per user
  in `/srv/jupyterhub/user-resources.json` on the hub's volume and applied on every server start.
- **GPUs can be shared** between users (no per-user GPU memory limit); the GPU map shows who's on
  what.
- Fixed "No such profile: ml-workspace" for users who had used the earlier start form.
- Image dropdown shows `ml-workspace-gpu-<tag>` / `ml-workspace-cpu-<tag>`.

## 2026-10-22 - Thread count follows the CPU limit (`b36e5d8`) - image

`OMP_NUM_THREADS` (and so `nproc`) was always 32: the entrypoint only read the cgroup v1 CPU quota,
which doesn't exist on cgroup v2 nodes. It now reads `cpu.max`, so a 16-CPU workspace gets 15
threads, a 4-CPU one 4. `nproc` / `lscpu` / `free` still show the whole node otherwise - see
[jupyterhub/SETUP.md](jupyterhub/SETUP.md#what-users-see-vs-what-they-get).

## 2026-10-22 - Storage management (`cbb6728`) - hub

On Users & Resources, per user:

- **Home volume** (`/home/<user>`, `/workspace`, Docker data): at least 200 GB; storage class
  chosen before the first start; can grow if the class supports resizing.
- **Extra volumes**: any number, each with its own storage class, size and mount path (e.g.
  `/data`), addable any time, mounted from the next start; resizable; removing one keeps its data.
- Hub permissions extended in `jupyterhub/hub-node-reader.yaml` (storage classes, PVC patch).

## 2026-10-23 - Deploy on any cluster - hub

- **`jupyterhub/config.env` + `jupyterhub/deploy.sh`:** the only settings are registry, image tag,
  namespace, release, chart version, NodePort and admin user; the script detects the storage class,
  where the hub runs (following its database volume on upgrades), the GPU nodes, and sets up the
  namespace and permissions. `values.yaml` has no cluster-specific values left: images come from the
  hub's environment, the hub's node and storage from the script.
- Images moved to `b36e5d8`; the two `HOTFIX` workarounds for `e2dce20` removed.
- **Any number of images:** `IMAGES` in `config.env` lists them (`<name> <image> [gpu]`); admins pick
  one per user, and only `gpu` images can be given GPUs.
- **Every node is listed** on Users & Resources, masters included (marked, as are cordoned and
  not-ready nodes); assigning a master or tainted node adds the matching tolerations to that user's
  server. `ml-workspace/hidden=true` still keeps a node out.
- `hub-db-dir` marked `helm.sh/resource-policy: keep` - `helm uninstall` no longer deletes all
  accounts and assignments.
- `jupyterhub/user-info.sh`: a developer's assignment, enforced limits, live usage, volumes and where
  their data is on the servers (`--all` for everyone).
- [FULL-SETUP.md](FULL-SETUP.md): new-cluster setup, resource checks, finding user data,
  troubleshooting.

---

## Cluster changes made outside this repo

Not code, but part of how the deployment works today:

- **CoreDNS** (`kube-system/coredns` ConfigMap): forwards to `8.8.8.8 1.1.1.1` instead of each node's
  `/etc/resolv.conf` (the nodes' upstreams timed out from pods). During that change the server block
  briefly became `.:52`, which took down all cluster DNS until it was set back to `.:53`.
  Company-internal hostnames won't resolve through public DNS - add a `forward` block for the
  internal domain if pods need them.
- **local-path-worker** only provisions on nodes listed in its `nodePathMap`; the hub is pinned to
  `mhgpd010-50` for that reason (see [jupyterhub/SETUP.md](jupyterhub/SETUP.md)).
