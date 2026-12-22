# Architecture

How the ml-workspace platform fits together: the images, what runs inside each developer's
workspace, the JupyterHub that manages them, GPUs, storage, and how it's built and deployed. For
setting it up see [FULL-SETUP.md](FULL-SETUP.md); for day-to-day use see
[jupyterhub/SETUP.md](jupyterhub/SETUP.md).

## Contents

1. [Overview](#1-overview)
2. [Images](#2-images)
3. [Inside a workspace](#3-inside-a-workspace)
4. [JupyterHub](#4-jupyterhub)
5. [What happens when a developer clicks Start](#5-what-happens-when-a-developer-clicks-start)
6. [GPUs](#6-gpus)
7. [Storage](#7-storage)
8. [Security model](#8-security-model)
9. [Build and deployment](#9-build-and-deployment)
10. [Design choices](#10-design-choices)
11. [Where things live in the repo](#11-where-things-live-in-the-repo)

## 1. Overview

```
                         Developer / Admin browser
                                    │  http://<node-ip>:<NodePort>
                                    ▼
┌──────────────────────────── Kubernetes cluster ─────────────────────────────┐
│                                                                             │
│  namespace (Pod Security level: privileged - needed for nested Docker)      │
│                                                                             │
│   ┌──────────────┐        ┌──────────────────────────────────────────┐      │
│   │ proxy (CHP)  │──/hub──▶ hub (JupyterHub 5, z2jh Helm chart 4.x)  │      │
│   │  NodePort    │        │  • sign-up, admin approval, passwords    │      │
│   └──────┬───────┘        │  • "Users & Resources" admin page        │      │
│          │                │  • "Access your server" home page        │      │
│          │                │  • start hook: applies the admin's       │      │
│          │                │    assignment, checks node/GPU/storage   │      │
│          │                │  • hub-db-dir: accounts, passwords,      │      │
│          │                │    user-resources.json                   │      │
│          │ /user/<name>/  └───────────────┬──────────────────────────┘      │
│          │                                │ creates / stops (KubeSpawner)   │
│          ▼                                ▼                                 │
│   ┌──────────────────── jupyter-<user> pod (one per developer) ───────────┐ │
│   │  image: ml-workspace (CPU) or ml-workspace-gpu (CUDA 12)              │ │
│   │  :8080 sslh ─▶ :8092 nginx ─┬▶ :8090 JupyterLab                       │ │
│   │                             ├▶ /tools/vnc     noVNC → VNC desktop     │ │
│   │                             ├▶ /tools/vscode  code-server             │ │
│   │                             └▶ other tools (filebrowser, netdata, …)  │ │
│   │  dockerd (nested Docker)                                              │ │
│   │  limits: CPU / RAM from the assignment · GPUs via NVIDIA_VISIBLE_DEVICES│ │
│   │  volumes: home PVC → /home/<user>, /workspace, /var/lib/docker        │ │
│   │           + extra PVCs (/data, …)                                     │ │
│   └───────────────────────────────────────────────────────────────────────┘ │
│                                                                             │
│  GPU nodes: NVIDIA driver + Container Toolkit as containerd's default       │
│  runtime · GPU count labels (GPU Feature Discovery or by hand)              │
│  Storage: a StorageClass - node-local (local-path) or network (NFS, …)      │
└─────────────────────────────────────────────────────────────────────────────┘

Build:   git repo ──▶ docker build (CPU base ─▶ GPU on top) ──▶ registry
Deploy:  jupyterhub/config.env ──▶ jupyterhub/deploy.sh ──▶ helm upgrade --install
```

| Layer | Component | Role |
|---|---|---|
| Entry | **proxy** (configurable-http-proxy), NodePort | Routes `/hub/…` to the hub and `/user/<name>/…` to that user's pod |
| Control | **hub** (JupyterHub 5) | Accounts, approvals, resource assignments, starting/stopping workspaces |
| Workload | **jupyter-\<user\>** pods | One per developer: JupyterLab, desktop, VS Code, nested Docker |
| Images | **ml-workspace**, **ml-workspace-gpu** | Everything that runs inside a workspace |
| Platform | Kubernetes, NVIDIA runtime, a StorageClass | Scheduling, GPUs, volumes |

## 2. Images

Two images, built from this repo as a pair from the same commit and tagged with it
(`<registry>/ml-workspace:<commit>` and `:<commit>-gpu`):

| Image | Based on | Adds |
|---|---|---|
| CPU (base) | Ubuntu 24.04 | Python 3.12 (Miniforge), JupyterLab 4 / Notebook 7, the ML library stack, code-server (VS Code), TigerVNC + noVNC + XFCE desktop with Chrome/Firefox, Docker Engine, nginx (OpenResty), sslh, supervisor |
| GPU | the CPU image | CUDA 12.6, cuDNN 9, GPU builds of the ML libraries |

Everything the workspace does lives in the CPU image, so a change there means rebuilding both.
Details: [BUILD.md](BUILD.md), [UPDATE.md](UPDATE.md).

## 3. Inside a workspace

All processes are started and restarted by **supervisor**. One port faces the network:

```
:8080  sslh            splits SSH from web traffic on the same port
         ├─ SSH  ─▶ :22    sshd
         └─ HTTP ─▶ :8092  nginx
                      ├─ /user/<name>/            ─▶ :8090  JupyterLab (jupyterhub-singleuser)
                      ├─ /user/<name>/tools/vnc   ─▶ :6901  noVNC ─▶ :5901 TigerVNC (localhost only)
                      ├─ /user/<name>/tools/vscode ─▶ :8054  code-server
                      └─ /user/<name>/tools/<x>   ─▶ filebrowser, netdata, glances, ungit
```

- **Login for the tools:** before serving any `/tools/*` page, nginx asks Jupyter
  (`/tooling/ping`) whether the request carries a valid hub login. JupyterLab, the desktop and VS
  Code therefore all sit behind the same JupyterHub login; the desktop has no separate password.
- **A real user:** the processes run as a Linux user named after the account (with sudo), whose
  home is `/home/<user>`.
- **Nested Docker:** `dockerd` runs inside the workspace with its own bridge network
  (`192.168.200.0/24`, away from the host's `docker0`). Storage driver: `fuse-overlayfs` in the CPU
  image, `vfs` in the GPU image (keeps `docker run --gpus` working). See
  [DOCKER_IN_DOCKER.md](DOCKER_IN_DOCKER.md).
- **Thread count:** at start, `OMP_NUM_THREADS` is set from the container's own CPU limit (cgroup
  v2 `cpu.max`).

## 4. JupyterHub

Installed with the standard [Zero to JupyterHub](https://z2jh.jupyter.org) Helm chart (4.x =
JupyterHub 5). Everything specific to this platform is in
[`jupyterhub/values.yaml`](jupyterhub/values.yaml):

| Part | What it does |
|---|---|
| **NativeAuthenticator** | Sign-up, admin approval, self-service and admin password changes |
| **Users & Resources** page (`/hub/resources`, custom handler) | Admins approve/reject/revoke sign-ups and set each user's node, GPUs, CPU, RAM, image, home volume and extra volumes; shows a GPU map |
| **Access your server** page (custom home template) | Developers: Start/Stop, and tiles for JupyterLab, the desktop and VS Code |
| **Navigation** (custom page template) | Developers only see Home and Change password |
| **Start hook** (`pre_spawn_hook`) | Applies the user's assignment and refuses starts that can't work (section 5) |
| **user-resources.json** | All assignments, on the hub's database volume |

The hub's database volume (`hub-db-dir`) holds the accounts, passwords and assignments. It's marked
to survive `helm uninstall`. With node-local storage the hub is pinned to the node holding it.

## 5. What happens when a developer clicks Start

```
Start ─▶ hub: start hook
          1. read the user's assignment          (none → "ask an admin")
          2. image must exist; GPUs need a GPU image
          3. node: from the assignment, or the node holding the user's node-local volumes;
             must be Ready and not cordoned; its taints (e.g. a control-plane node) are tolerated
          4. GPUs must exist on that node (count from node labels); sharing is allowed and logged
          5. set: image, CPU and memory (guarantee = limit), nodeSelector, tolerations,
             NVIDIA_VISIBLE_DEVICES (GPU list, or "void" for none), home volume size/class,
             extra volumes (created if missing)
       ─▶ KubeSpawner creates the pod jupyter-<user> (and the home PVC on first start)
       ─▶ containerd + NVIDIA runtime start it with only the listed GPUs
       ─▶ postStart hook prepares cgroups for nested Docker; supervisor starts the services
       ─▶ the hub sees JupyterLab answer on :8080, adds the route /user/<name>/ to the proxy
       ─▶ the developer's home page shows the three tiles
```

Stopping deletes the pod; every volume stays. Idle servers are stopped after 4 hours.

## 6. GPUs

- **No GPU scheduler in Kubernetes.** The NVIDIA Container Toolkit is containerd's default runtime;
  it gives each container exactly the GPUs named in `NVIDIA_VISIBLE_DEVICES`. Pods aren't
  privileged, so they can't see any other GPU.
- **The hub keeps the books.** It knows each node's GPU count from its labels
  (`ml-workspace/gpu-count`, or `nvidia.com/gpu.count` from GPU Feature Discovery), which GPUs
  each user is assigned, and which running pods use which (pod annotation `ml-workspace/gpus`).
- **Admins choose exact GPU indices.** Several users can share a GPU; they then share its compute
  and memory, with no per-user memory limit.
- **Nodes:** every node is offered, control-plane nodes included; nodes labelled
  `ml-workspace/hidden=true` are not.

## 7. Storage

| Volume | Mounted at | Created | Kept |
|---|---|---|---|
| Home `claim-<user>` (≥ 200 GB) | `/home/<user>`, and sub-folders as `/workspace` and `/var/lib/docker` | First start | Across restarts and user deletion |
| Extra `claim-<user>-<name>` (any class/size) | Admin-chosen path, e.g. `/data` | Next start after the admin adds it | Across restarts, removal from the page and user deletion |
| Hub `hub-db-dir` | Hub: `/srv/jupyterhub` | Install | Across hub restarts and `helm uninstall` |

- One storage class for home volumes (the cluster default unless set), any class per extra volume.
- Volumes grow from the admin page when their class allows resizing; they never shrink.
- With node-local storage (local-path) each volume lives on one node's disk, so a user stays on that
  node; network storage removes that tie.
- Everything outside these volumes (`/usr`, `/etc`, `/opt`) comes from the image and resets on
  restart.

## 8. Security model

| Boundary | How |
|---|---|
| Who can log in | Sign-up + admin approval (NativeAuthenticator); admins listed in the config |
| What each user gets | Only what an admin assigned; developers make no resource choices |
| Reaching a workspace | Only through the proxy, with the hub login; a NetworkPolicy blocks other inbound traffic; VNC listens on localhost only |
| GPU access | Pods aren't privileged; the NVIDIA runtime exposes only the listed GPUs |
| Hub's permissions | Its own namespace, plus read access to nodes, volumes and storage classes, and resizing PVCs ([`hub-node-reader.yaml`](jupyterhub/hub-node-reader.yaml)) |

**Trade-off:** nested Docker needs `SYS_ADMIN`, `NET_ADMIN` and unconfined seccomp/AppArmor in each
workspace, and developers have sudo. That is acceptable for trusted internal developers but is not a
hard boundary against a hostile user; for untrusted users see [KUBEVIRT.md](KUBEVIRT.md). The site is
plain HTTP on a NodePort - put an HTTPS ingress in front before exposing it beyond the internal
network.

## 9. Build and deployment

```
build machine                         registry                     cluster
─────────────                         ────────                     ───────
git pull                                                            
docker build  CPU image  ──push──▶   ml-workspace:<commit>   ──pull──▶ user pods
docker build  GPU image  ──push──▶   ml-workspace:<commit>-gpu

admin machine
─────────────
jupyterhub/config.env   (images list, namespace, NodePort, admin user)
jupyterhub/deploy.sh    detects: storage class, the hub's node, GPU nodes
                        sets up: namespace + Pod Security label, hub permissions
                        runs:    helm upgrade --install  (values.yaml + detected values)
```

- [`config.env`](jupyterhub/config.env) is the only file with installation-specific values;
  `values.yaml` has none. `deploy.sh` is safe to re-run; `--dry-run` shows the plan.
- New images: build, push, change the tag in `config.env`, run `deploy.sh`; users get them at
  their next start.
- [`user-info.sh`](jupyterhub/user-info.sh) shows any user's assignment, enforced limits, usage and
  where their data physically is.

## 10. Design choices

| Choice | Why | Cost |
|---|---|---|
| Admin-assigned resources, no self-service form | Fair sharing of expensive GPUs on a shared cluster | Admins do the assigning |
| GPUs via `NVIDIA_VISIBLE_DEVICES`, no device plugin | Exact GPU choice, GPU sharing, no extra scheduler | Kubernetes doesn't track GPUs - the hub does, and only for its own users |
| Unprivileged pods with capabilities | Nested Docker without exposing every GPU on the node | `SYS_ADMIN` in every workspace (section 8) |
| One home volume per user, mounted three ways | One thing to size, back up and find | Home, workspace and Docker data share one size |
| Same image for standalone and JupyterHub | One image to build and test | A few hub-specific adjustments in the image (port, login check, link prefix) |
| Containers, not VMs | Fast starts, GPU sharing, little to maintain | Shared kernel - see [KUBEVIRT.md](KUBEVIRT.md) |
| Everything cluster-specific detected by `deploy.sh` | The same files work on any cluster | A script to maintain alongside the chart |

## 11. Where things live in the repo

| Path | What |
|---|---|
| [`Dockerfile`](Dockerfile), [`gpu-flavor/Dockerfile`](gpu-flavor/Dockerfile) | The two images |
| `resources/` | Everything copied into the image: nginx, supervisor programs, startup scripts, Jupyter config, VNC, tool installers |
| [`jupyterhub/values.yaml`](jupyterhub/values.yaml) | Helm values: authenticator, admin page and start hook (`hub.extraConfig.workspace-admin`), page templates (`hub.extraFiles`), workspace pod settings (`singleuser`) |
| [`jupyterhub/config.env`](jupyterhub/config.env), [`deploy.sh`](jupyterhub/deploy.sh) | Installation settings and the deploy script |
| [`jupyterhub/hub-node-reader.yaml`](jupyterhub/hub-node-reader.yaml) | The hub's extra cluster permissions |
| [`jupyterhub/user-info.sh`](jupyterhub/user-info.sh) | Per-user resources and data locations |
| [`FULL-SETUP.md`](FULL-SETUP.md), [`jupyterhub/SETUP.md`](jupyterhub/SETUP.md), [`BUILD.md`](BUILD.md), [`CHANGE.md`](CHANGE.md), [`DOCKER_IN_DOCKER.md`](DOCKER_IN_DOCKER.md), [`KUBEVIRT.md`](KUBEVIRT.md) | The other docs |
