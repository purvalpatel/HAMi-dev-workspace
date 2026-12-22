# Developer guide: inside your workspace

For developers using a workspace: what runs inside it, how to restart a part that misbehaves, how to
use your GPU from Docker containers, and how to keep installed software across restarts. Admins:
see [jupyterhub/SETUP.md](jupyterhub/SETUP.md).

## Contents

1. [What runs inside your workspace](#1-what-runs-inside-your-workspace)
2. [Restarting a service](#2-restarting-a-service)
3. [Your GPU](#3-your-gpu)
4. [GPUs in Docker containers (CDI and the NVIDIA Container Toolkit)](#4-gpus-in-docker-containers-cdi-and-the-nvidia-container-toolkit)
5. [Keeping software across restarts](#5-keeping-software-across-restarts)
6. [Your real CPU, memory and disk](#6-your-real-cpu-memory-and-disk)
7. [Troubleshooting](#7-troubleshooting)

## 1. What runs inside your workspace

Every tool is a service started and watched by **supervisor**; if one crashes, supervisor restarts
it.

| Service | What it is | If it's down |
|---|---|---|
| `sslh` | The workspace's front door (port 8080) | Nothing opens |
| `nginx` | Routes the browser to each tool and checks your login | Nothing opens |
| `jupyter` | JupyterLab | JupyterLab doesn't load |
| `vscode` | VS Code in the browser | VS Code doesn't load |
| `vncserver`, `novnc` | The desktop and its browser viewer | Desktop doesn't load |
| `docker` | Your own Docker | `docker` commands fail |
| `filebrowser`, `netdata`, `glances`, `ungit` | Extra tools | That tool doesn't load |
| `sshd`, `cron`, `rsyslog` | SSH, scheduled jobs, logging | - |

## 2. Restarting a service

`supervisorctl` controls the services. It's installed for root in `/root/.local/bin`, which isn't
on your PATH (even with `sudo`), so call it by its full path. Add a shortcut to your shell once - it
lives in your home, so it survives restarts:

```bash
echo "alias svc='sudo /root/.local/bin/supervisorctl -c /etc/supervisor/supervisord.conf'" >> ~/.zshrc
source ~/.zshrc
```

Then:

```bash
svc status                  # every service and whether it's RUNNING
svc restart docker          # restart one service
svc tail -f docker          # follow a service's log (Ctrl+C to stop); stderr: svc tail -f docker stderr
svc stop vscode             # stop one; 'svc start vscode' to bring it back
```

Logs are also in `/var/log/supervisor/` (e.g. `sudo tail -100 /var/log/supervisor/vscode.log`).

What a restart does:

| Restart | Effect |
|---|---|
| `docker` | Stops every container running in your workspace |
| `jupyter` | Disconnects JupyterLab and **stops all running notebook kernels** - save first |
| `vscode` | Reloads the VS Code tab; unsaved editor changes can be lost |
| `vncserver` | Closes every program open on the desktop |
| `nginx`, `sslh` | The browser loses its connection for a few seconds; reload the page |

If everything is broken, restart the whole workspace instead: **Stop My Server**, then **Start My
Server** on the hub's Home page. Your files in `/home/<you>` and `/workspace` are kept.

## 3. Your GPU

You only see the GPUs an admin assigned to you - not every GPU on the server.

```bash
echo $NVIDIA_VISIBLE_DEVICES     # your GPUs, e.g. 0 or 0,1 ("void" = none assigned)
nvidia-smi -L                    # one line per GPU you can use
nvidia-smi                       # usage and memory
python -c "import torch; print(torch.cuda.device_count(), torch.cuda.get_device_name(0))"
```

If you share a GPU with a colleague, you also share its memory - nothing stops one of you using all
of it. Cap your own process, e.g. `torch.cuda.set_per_process_memory_fraction(0.5)`.

## 4. GPUs in Docker containers (CDI and the NVIDIA Container Toolkit)

Your workspace has its own Docker. To give a container your GPU, that Docker needs the **NVIDIA
Container Toolkit**, which current workspace images don't include yet. Without it you get
`failed to discover GPU vendor from CDI: no known GPU vendor found`.

**CDI** (Container Device Interface) is how Docker learns which GPU devices and driver files to put
into a container: `nvidia-ctk cdi generate` writes a description of *your* GPUs to
`/etc/cdi/nvidia.yaml`, and Docker reads it. Containers only ever get your workspace's GPUs.

### 4.1 Set it up automatically on every start (recommended)

Your workspace runs `/workspace/on_startup.sh` as root at every start, **before Docker starts**, so
Docker comes up with GPU support with nothing else to do. Create it once:

```bash
cat > /workspace/on_startup.sh <<'EOF'
#!/bin/bash
# GPU support for Docker containers in this workspace (NVIDIA Container Toolkit + CDI).
if [ "${NVIDIA_VISIBLE_DEVICES:-void}" != "void" ] && command -v nvidia-smi >/dev/null; then
  if ! command -v nvidia-ctk >/dev/null; then
    curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
      | gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
    curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
      | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
      > /etc/apt/sources.list.d/nvidia-container-toolkit.list
    apt-get update -qq && apt-get install -y -qq nvidia-container-toolkit
  fi
  nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml      # this start's GPUs
  nvidia-ctk runtime configure --runtime=docker              # lets 'docker run --gpus' work
fi
EOF
chmod +x /workspace/on_startup.sh
```

Then **Stop My Server** and **Start My Server** once (the first start takes about a minute longer
while the toolkit installs - it does on every start, since software outside your home is reset).

### 4.2 Set it up now, by hand

Same steps, applied to the running workspace (lost at the next restart):

```bash
sudo bash /workspace/on_startup.sh        # if you created it above - otherwise run its commands with sudo
sudo /root/.local/bin/supervisorctl -c /etc/supervisor/supervisord.conf restart docker   # stops running containers
```

Docker decides at startup which GPU vendor is installed, so it **must be restarted** after the
toolkit is installed - otherwise `--gpus` fails with `AMD CDI spec not found`.

### 4.3 Use it

```bash
docker info | grep -i runtimes                                                        # lists nvidia
docker run --rm --gpus all nvidia/cuda:12.8.1-base-ubuntu24.04 nvidia-smi -L         # the usual way
docker run --rm --device nvidia.com/gpu=all nvidia/cuda:12.8.1-base-ubuntu24.04 nvidia-smi -L   # via CDI directly
nvidia-ctk cdi list                                                                   # the GPU names CDI knows
```

Both show the same GPU(s) as `nvidia-smi -L` in your terminal - `all` means all of *your* GPUs. To
give a container one of them: `--device nvidia.com/gpu=0` (CDI) or `--gpus device=0`.

Use CUDA images **12.8 or older**: the servers' NVIDIA driver (570) supports up to CUDA 12.8; newer
images refuse to start with a "cuda>=..." requirement error.

## 5. Keeping software across restarts

Only `/home/<you>` (which includes `/workspace`), your Docker images and any extra volumes survive a
restart. Everything else - `/usr`, `/etc`, `/opt`, anything installed with `apt` - comes back from
the image.

| To keep | Do this |
|---|---|
| Python packages | `pip install --user <pkg>` (goes to `~/.local`), or a conda env in your home: `conda create -p ~/envs/myenv python=3.12` then `conda activate ~/envs/myenv` |
| System packages | Add `apt-get install -y <pkg>` to `/workspace/on_startup.sh` - it runs as root on every start |
| Settings, shell aliases | Your dotfiles in `~` (`~/.zshrc`, `~/.config/...`) |
| Docker images | Kept automatically |
| Something the whole team needs | Ask for it to be added to the workspace image |

## 6. Your real CPU, memory and disk

`nproc`, `lscpu`, `free` and `htop` show the **whole server**, not your share. Your actual limits:

```bash
cat /sys/fs/cgroup/cpu.max        # "1600000 100000" -> 1600000 / 100000 = 16 CPUs
echo $OMP_NUM_THREADS             # thread count set from your CPU limit
cat /sys/fs/cgroup/memory.max     # memory limit in bytes (34359738368 = 32 GB)
cat /sys/fs/cgroup/memory.current # memory in use now
du -sh ~                          # how much space you use (includes /workspace and Docker data)
df -h ~                           # the disk your files are on
```

`df` shows the size of the **whole disk** your volume lives on, not your own size: with node-local
storage (local-path) your volume is a folder on a disk shared with other users, and its assigned
size isn't enforced. `du -sh ~` is your real usage. `df -h /home` (without your username) shows the
workspace's system disk instead, which isn't where your files are.

Going over the memory limit stops your biggest process (usually the Python job) with no warning
beyond "Killed". Set thread and worker counts (`num_workers`, `-j`) to your CPU limit, not to
`nproc`.

## 7. Troubleshooting

| Message / symptom | Cause | Fix |
|---|---|---|
| `supervisorctl: command not found` | It's in `/root/.local/bin`, not on your PATH | Use the `svc` alias (section 2) |
| `failed to discover GPU vendor from CDI: no known GPU vendor found` | No NVIDIA Container Toolkit in the workspace | Section 4 |
| `AMD CDI spec not found` | Toolkit installed but Docker not restarted since | `svc restart docker` |
| `nvidia-smi: command not found` | No GPU assigned to you (`echo $NVIDIA_VISIBLE_DEVICES` shows `void`) | Ask an admin |
| `CUDA out of memory` | Your process, or someone sharing your GPU, used its memory | Smaller batch, `set_per_process_memory_fraction`, or ask for your own GPU |
| `nvidia-container-cli: requirement error: unsatisfied condition: cuda>=12.9` | Container image needs a newer driver | Use a CUDA 12.8 (or older) image |
| A tool page doesn't load | Its service stopped | `svc status`, then `svc restart <name>`; check `svc tail <name> stderr` |
| The desktop or VS Code keeps redirecting | Not logged in to your server yet | Open JupyterLab (`/user/<you>/lab`) first, then the tool |
| `Killed` with no error | Memory limit reached | Section 6; ask an admin for more RAM |
| Everything is broken | - | Stop and start your server from the hub's Home page |
