# Building and pushing the workspace images

Two images are built from this repo, always as a pair from the same commit:

| Image | Built from | Tag | Size |
|---|---|---|---|
| CPU (base) | [`Dockerfile`](Dockerfile) | `ml-workspace:<commit>` | ~30 GB |
| GPU | [`gpu-flavor/Dockerfile`](gpu-flavor/Dockerfile), on top of the CPU image | `ml-workspace:<commit>-gpu` | ~58 GB |

Registry: `docker-dmz.registry.io/ap57438v/ml-workspace`. The tag is the short git commit ID of the
code the image was built from, so every image can be traced back to its source.

The GPU image is built **on top of** the CPU image (`ARG_WORKSPACE_BASE_IMAGE`). Almost everything
the workspace does - nginx, Jupyter, VNC, VS Code, nested Docker, startup scripts - lives in the
CPU image. So **any change under `resources/` or in the root `Dockerfile` needs both images
rebuilt**, CPU first.

## Requirements

- An **x86_64** Linux build machine (the GPU nodes are amd64) with Docker (BuildKit is the default).
- About **120 GB free** under `/var/lib/docker` for a full build of both images: ~30 GB CPU image,
  ~58 GB GPU image, plus build cache. See [Running out of disk](#running-out-of-disk).
- Network access to Ubuntu, conda-forge, PyPI, NVIDIA's CUDA repo, GitHub and SourceForge.
- Push access to `docker-dmz.registry.io` (`docker login docker-dmz.registry.io`).
- A checkout of this repo. Our fork is the `myfork` remote; `origin` is the upstream
  `ml-tooling/ml-workspace`, which doesn't have our changes.

## 1. Get the code

```bash
cd /home/xxxx/ml-workspace                       # the checkout on the build server
git config --global --add safe.directory "$PWD"   # only needed when building as root in another user's checkout
git pull myfork main
git status -s                                     # must print nothing - build only committed code
git log --oneline -1                              # the commit you're about to build
```

Never build from uncommitted changes: the tag would name a commit that doesn't contain them.

## 2. Build

Run the builds inside `tmux` or `screen` - they take a long time, and a dropped SSH connection
otherwise kills them.

```bash
REG=docker-dmz.registry.io/ap57438v/ml-workspace
TAG=$(git rev-parse --short HEAD)

# CPU (base) image
docker build -t $REG:$TAG . 2>&1 | tee build-base.log

# GPU image, on top of the CPU image just built
docker build -t $REG:$TAG-gpu \
  --build-arg ARG_WORKSPACE_BASE_IMAGE=$REG:$TAG \
  --build-arg ARG_WORKSPACE_FLAVOR=gpu \
  --build-arg ARG_VCS_REF=$TAG \
  gpu-flavor/ 2>&1 | tee build-gpu.log
```

Docker only tags an image when its build finishes, so if `docker images` lists `$REG:$TAG`, that
build completed. If a build fails, `tail -40 build-base.log` (or `build-gpu.log`) shows why.

`python build.py --make` (upstream's [universal-build](https://github.com/ml-tooling/universal-build)
wrapper) also works, but it tags images its own way; the commands above produce the tags the
JupyterHub setup expects.

## 3. Check the images before pushing

```bash
# JupyterHub client must match the hub's major version (5.x for chart 4.x) - see jupyterhub/SETUP.md
docker run --rm --entrypoint pip $REG:$TAG-gpu show jupyterhub | grep Version

# Fixes that the JupyterHub setup depends on (see CHANGE.md)
docker run --rm --entrypoint grep $REG:$TAG -c "127.0.0.1:8090" /usr/local/bin/start-singleuser.sh   # 1
docker run --rm --entrypoint grep $REG:$TAG -c "Sec-Fetch-Mode" /etc/nginx/nginx.conf               # 4 or more
docker run --rm --entrypoint grep $REG:$TAG -c "default-address-pool " /etc/supervisor/conf.d/docker.conf  # 1

# Nested Docker storage driver: fuse-overlayfs on CPU, vfs on GPU (see DOCKER_IN_DOCKER.md)
docker run --rm --entrypoint grep $REG:$TAG     -o -- "--storage-driver=[a-z-]*" /etc/supervisor/conf.d/docker.conf
docker run --rm --entrypoint grep $REG:$TAG-gpu -o -- "--storage-driver=[a-z-]*" /etc/supervisor/conf.d/docker.conf
```

## 4. Push

```bash
docker login docker-dmz.registry.io
docker push $REG:$TAG
docker push $REG:$TAG-gpu
```

Pushing the CPU image right after it's built (before building the GPU image) is safe and frees you
to clear the build cache if disk gets tight.

## 5. Roll it out

Put the new tag on the image lines in `IMAGES` in [`jupyterhub/config.env`](jupyterhub/config.env)
(keep the names `gpu` / `cpu` - users' assignments refer to them) and run the deploy script:

```bash
sed -i 's/ml-workspace:<old-tag>/ml-workspace:<new-tag>/' jupyterhub/config.env
./jupyterhub/deploy.sh
```

Running servers keep their old image. Each user (or an admin, from `/hub/admin`) stops and starts
the server to get the new one. The first start on a node pulls the image (~58 GB for GPU), which
takes several minutes. The Users & Resources page shows the image names from these tags
(`ml-workspace-gpu-<tag>`), so you can see which image each user will get.

**Rollback:** put the previous tag back in `IMAGES` and run `deploy.sh` again - keep the previous
pair in the registry until the new one is proven.

## Running out of disk

```bash
docker system df                         # what's using space - build cache is usually the biggest
docker builder prune -af                 # build cache (often 50-100+ GB)
docker image prune -f                    # dangling layers, e.g. from a failed build
docker rmi $REG:<old-tag> $REG:<old-tag>-gpu   # old pairs you no longer need (keep the last good one)
df -h /var/lib/docker
```

If only the GPU build failed, you don't need to rebuild the CPU image: push it, clean up, and run
just the GPU `docker build` command again.

## Using the images outside JupyterHub

The same images run standalone, e.g. with [`docker-compose.yml`](docker-compose.yml) /
[`docker-compose.gpu.yml`](docker-compose.gpu.yml) on a single host, or with the single-user
Kubernetes manifest `user-new.yaml`. See [`DOCKER_IN_DOCKER.md`](DOCKER_IN_DOCKER.md) for nested
Docker in those setups.
