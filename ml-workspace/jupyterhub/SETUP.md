# JupyterHub for the team

Multi-user ml-workspace on Kubernetes, using the official
[Zero to JupyterHub](https://z2jh.jupyter.org) Helm chart with this repo's workspace image as each
developer's server. Everything specific to our setup is in [`values.yaml`](values.yaml) (heavily
commented) and [`hub-node-reader.yaml`](hub-node-reader.yaml).

## How it works

```
browser ──> http://<any-node-ip>:<NODE_PORT> ──> proxy ──> hub (login, admin pages)
                                              └────> jupyter-<user> pod (one per developer)
                                                       :8080 sslh -> :8092 nginx -> :8090 Jupyter
                                                                                 -> VNC, VS Code, ...
```

- **Developers** sign up at `/hub/signup`, wait for an admin to approve them, then log in and land on
  **Access your server**: Start/Stop, and tiles for **JupyterLab** (`/user/<name>/lab`),
  **Desktop (VNC)** (`/user/<name>/tools/vnc/`) and **VS Code** (`/user/<name>/tools/vscode/`).
  They make no resource choices; their menu only has Home and Change password.
- **Admins** use **Users & Resources** (`/hub/resources`) to approve sign-ups, assign each user's
  node, GPUs, CPU, RAM, image and storage, and reset passwords. JupyterHub's own **Admin** page
  (`/hub/admin`) is still there for starting, stopping and deleting servers.
- Each user gets **one pod** (`jupyter-<user>`) with exactly what was assigned, and **one home volume**
  (`claim-<user>`) mounted as `/home/<user>`, `/workspace` (= `~/workspace`) and `/var/lib/docker`
  (nested Docker data, `~/.docker-data`), plus any extra volumes the admin added.
- **GPUs** are handed to the pod with `NVIDIA_VISIBLE_DEVICES` (no device plugin). Kubernetes doesn't
  track them; the hub does, from the assignments and running pods. A GPU can be shared by several
  users.
- Pods are **not privileged** (a privileged pod sees every GPU on the node). Nested Docker gets
  `SYS_ADMIN`/`NET_ADMIN`/`SYS_RESOURCE`, unconfined seccomp/AppArmor and a `postStart` hook instead.

| | Value |
|---|---|
| Helm chart | `jupyterhub/jupyterhub` **4.4.3** (JupyterHub 5.5.3) |
| Namespace / release | `NAMESPACE` / `RELEASE` in [`config.env`](config.env) (default `jhub` / `jhub`) |
| URL | `http://<any-node-ip>:<NODE_PORT>` (default 30085; NodePort, plain HTTP) |
| Images | The `IMAGES` list in [`config.env`](config.env) - any number; see [BUILD.md](../BUILD.md) |

## Install / upgrade

Setting up from scratch on a new cluster - prerequisites, GPU labels, storage, configuration - is
covered step by step in [FULL-SETUP.md](../FULL-SETUP.md). In short:

```bash
vi jupyterhub/config.env              # registry, image tag, namespace, port, admin user
./jupyterhub/deploy.sh --dry-run      # what it detected; changes nothing
./jupyterhub/deploy.sh                # install or upgrade
```

`deploy.sh` detects the storage class, where the hub must run, the GPU nodes, and sets up the
namespace and permissions ([`hub-node-reader.yaml`](hub-node-reader.yaml)) - `values.yaml` holds no
cluster-specific values. Re-run it after any change. A hub restart keeps all accounts, passwords and
resource assignments (they're on the hub's volume); running user servers keep running.

## First login

1. **Straight away**, open `http://<node-ip>:<NODE_PORT>/hub/signup` and sign up as **`ADMIN_USER`**
   from `config.env` (default `admin`). Whoever registers that name first is the admin - do it before sharing the URL.
   Passwords need at least 10 characters.
2. Open **Users & Resources** and assign yourself resources - nobody, admins included, can start a
   server without an assignment.

## Admin guide - Users & Resources (`/hub/resources`)

**GPU map** (top): every GPU on every node - green: in use by a running server, grey: assigned but
server stopped, white: free; names show who.

**Users table** - pending sign-ups are listed first, highlighted:

| Column | What it does |
|---|---|
| Login | **Approve** / **Reject** (deletes the sign-up) for new users; **Revoke** stops an approved user logging in |
| Node | Node the server runs on. Required with GPUs. With node-local storage, set it - the user's files live on that node |
| GPUs | GPU indices on that node: `0`, `0,1`; empty for none. Can be the same GPU as another user (shared) |
| CPU cores, RAM (GB) | − / + buttons; guaranteed reservation and hard limit |
| Image | `ml-workspace-gpu-<tag>` or `ml-workspace-cpu-<tag>` |
| Save / Clear / Password | Save the row; Clear removes the assignment (user can't start); Password resets theirs |

**Storage** (the line under each user):

- **Home volume** - `/home/<user>`, `/workspace` and nested Docker data. Minimum 200 GB. Its storage
  class can only be chosen **before the user's first start** - a volume's class can't change
  afterwards. Its size can be increased later if the class supports resizing (shown as "fixed size"
  otherwise).
- **+ Add volume** - any number of extra volumes, each with its own mount path (e.g. `/data`,
  `/mnt/datasets`), storage class and size. Created and mounted at the user's **next server start**.
  **Resize** grows one; **Remove** stops mounting it but keeps its data (the message gives the
  `kubectl delete pvc` command to delete it for good).

Storage class labels: **node-local** (lives on one node's disk, e.g. local-path), **resizable**
(`allowVolumeExpansion: true`), **(default)**. local-path volumes can't be resized and don't enforce
their size - a volume can use the node's whole free disk. Volumes never shrink.

**Changes apply at the user's next server start.** If their server is running, stop and start it
(from `/hub/admin`, or ask them).

What the page and the server start refuse, with a message: a GPU index the node doesn't have, GPUs
with the CPU image, GPUs without a node, a node other than the one holding the user's node-local
volumes, a home volume under 200 GB, changing an existing volume's class, shrinking, and extra
volumes on system or workspace paths (`/etc`, `/usr`, `/workspace`, `/home/<user>`, ...).

**Sharing a GPU** means the users take turns on its compute and share its memory with **no
per-user limit** - one user loading a big model can make the other's job fail with
`CUDA out of memory`. Ask shared users to cap themselves, e.g.
`torch.cuda.set_per_process_memory_fraction(0.5)`, or give heavy users their own GPU.

## Developer guide

The full guide for developers - restarting a service, using the GPU from Docker containers, keeping
installed software, real resource limits - is [DEVELOPER.md](../DEVELOPER.md). In short:

1. Sign up at `/hub/signup`, ask an admin to approve you and assign resources.
2. Log in, click **Start My Server** (the first start on a node pulls a large image - a few minutes).
3. Open **JupyterLab**, **Desktop** or **VS Code** from the home page. JupyterLab's launcher has the
   same tools under **Workspace Tools**.
4. **Stop My Server** when you're done for the day. Idle servers are stopped automatically after
   4 hours. Your files are kept either way.

What survives a server restart: everything under `/home/<you>` (incl. `/workspace`), nested Docker
images, and extra volumes. Everything else is reset to the image. To keep installed software:

- Python: `pip install --user <pkg>` (goes to `~/.local`), or a conda env in your home:
  `conda create -p ~/envs/myenv python=3.12`.
- System packages: put the `apt-get install -y ...` lines in `/workspace/on_startup.sh` - it runs as
  root on every start.
- Packages the whole team needs: ask for them to be added to the image.

Nested Docker: `docker run`, `docker build` and `docker compose` (plugin syntax, with a space) work
inside the workspace; GPU containers with `docker run --gpus all ...` on the GPU image.

### What users see vs. what they get

`nproc`, `lscpu`, `free`, `htop` and JupyterLab's memory display show the **whole node** (e.g. 128
CPUs, 1 TB RAM), not your share. Your real limits:

```bash
cat /sys/fs/cgroup/cpu.max      # "1600000 100000" -> 1600000/100000 = 16 CPUs
cat /sys/fs/cgroup/memory.max   # bytes, e.g. 34359738368 = 32 GB - exceed it and the biggest process is killed
echo $NVIDIA_VISIBLE_DEVICES    # your GPUs ("void" = none); nvidia-smi shows only these
```

`OMP_NUM_THREADS` is set from your CPU limit at start (images `b36e5d8`+), which is also what `nproc`
reports. Tools that size themselves from the node's CPU count may still oversubscribe - set their
thread/worker counts to your limit.

## Operations

```bash
kubectl -n jhub get pods -o wide                                     # hub, proxy, jupyter-<user>
kubectl -n jhub logs deploy/hub --tail=100                           # hub errors, resource decisions
kubectl -n jhub logs jupyter-<user> --tail=100                       # a workspace's startup
kubectl -n jhub exec deploy/hub -- cat /srv/jupyterhub/user-resources.json   # all assignments
kubectl -n jhub get pods -l component=singleuser-server \
  -o custom-columns=USER:.metadata.annotations.hub\\.jupyter\\.org/username,CPU:.spec.containers[0].resources.limits.cpu,MEM:.spec.containers[0].resources.limits.memory,GPUS:.metadata.annotations.ml-workspace/gpus
kubectl describe node <node> | sed -n '/Allocated resources:/,/Events:/p'   # CPU/RAM left on a node
```

**Backup.** Accounts, passwords and resource assignments live on the hub's volume (`hub-db-dir`,
mounted at `/srv/jupyterhub`). It's node-local, so back it up:

```bash
kubectl -n jhub cp "$(kubectl -n jhub get pod -l component=hub -o jsonpath='{.items[0].metadata.name}')":/srv/jupyterhub ./hub-backup-$(date +%F)
```

Never move the hub to another node or delete `hub-db-dir` to get it running - it would start with an
empty database (no accounts).

**Updating images:** see [BUILD.md](../BUILD.md#5-roll-it-out).

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Hub pod `Pending`, `hub-db-dir` `Pending`, event "config doesn't contain node X" | local-path can't provision on that node | Keep `hub.nodeSelector` on a supported node; delete the empty `hub-db-dir` PVC and upgrade again |
| Hub pod stuck `Terminating`, new one `Pending` | Its node is `NotReady` | Fix the node (`kubectl get nodes`); the hub returns on its own. Don't force-move it |
| "No resources are assigned to your account yet" | No assignment | Admin assigns on Users & Resources |
| Server start times out ("didn't respond in 300 seconds") | Image older than `f8f92b6` (Jupyter on port 8080) | Use a current image (`IMAGES` in `config.env`) |
| "The page isn't redirecting properly" on `/tools/vnc/` or `/tools/vscode/` | Image older than `f8f92b6` | Rebuild/redeploy; meanwhile open `/user/<name>/lab` first |
| Launcher tool links go to `/hub/tools/...` (404) | Image older than `f8f92b6` | Same |
| "Spawn failed: No such profile" | Saved options from the old start form | Fixed in the current `values.yaml` (`helm upgrade`) |
| `API request failed (500)` when clicking Stop | The server was still starting | Wait, or `kubectl -n jhub delete pod jupyter-<user>` |
| User pod `Pending`: "Insufficient cpu/memory" | Node's CPU/RAM already reserved | Lower assignments or use another node |
| `docker pull` inside a workspace: "server misbehaving" / "connection refused" on `10.96.0.10` | Cluster DNS (CoreDNS) broken | `kubectl -n kube-system logs -l k8s-app=kube-dns`; check the server block listens on `.:53` and the upstream `forward` is reachable from pods |
| `CUDA out of memory` on a shared GPU | Another user on the same GPU | Cap memory per process, or reassign GPUs |
| `/data` (extra volume): "permission denied" | That storage class creates root-only folders | `sudo chown $USER /data` inside the workspace; report it so it can be automated |

## Known limitations

- **One node for local-path users.** With node-local storage, a user is tied to the node of their
  first start; if its GPUs are busy they wait. Network storage (NFS, Longhorn, Ceph) removes this.
- **The hub is a single point of failure** on its node while its database is node-local.
- **GPUs outside the hub are invisible to it.** Pods scheduled by HAMi or other teams on the same
  GPUs aren't seen - keep them off the GPUs you assign here.
- **Plain HTTP.** Logins go unencrypted; put an HTTPS ingress in front before exposing it beyond the
  internal network.
- **VS Code under `/user/<name>/`** loads some assets from `/stable-<hash>/` at the site root, which
  belongs to the hub. If VS Code shows a blank page or broken panels, collect the browser console
  errors.

## Files

| File | Purpose |
|---|---|
| [`values.yaml`](values.yaml) | Chart values: auth, admin page + resource logic (`hub.extraConfig.workspace-admin`), page templates (`hub.extraFiles`), user pod settings (`singleuser`) |
| [`hub-node-reader.yaml`](hub-node-reader.yaml) | Extra hub permissions: read nodes, PVs, storage classes; patch PVCs |
