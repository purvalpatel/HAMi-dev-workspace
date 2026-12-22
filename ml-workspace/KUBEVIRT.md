# Containers or KubeVirt VMs for developer workspaces

Our JupyterHub gives every developer a **container** (a pod running the ml-workspace image). This
document compares that with giving each developer a **virtual machine** through
[KubeVirt](https://kubevirt.io), says which to use when, and describes how a KubeVirt setup would be
built.

**Status:** the container setup is built and in use ([FULL-SETUP.md](FULL-SETUP.md)). The KubeVirt
setup described here is a **design** - none of it has been built or tested yet. Commands and
manifests below are starting points; check them against the KubeVirt, CDI and NVIDIA GPU Operator
versions you install.

## Contents

1. [The short answer](#1-the-short-answer)
2. [How they differ](#2-how-they-differ)
3. [When to use which](#3-when-to-use-which)
4. [Running both side by side](#4-running-both-side-by-side)
5. [KubeVirt per user: the design](#5-kubevirt-per-user-the-design)
6. [Step 1 - Prepare the cluster](#6-step-1---prepare-the-cluster)
7. [Step 2 - Build a golden VM image](#7-step-2---build-a-golden-vm-image)
8. [Step 3 - One VM by hand](#8-step-3---one-vm-by-hand)
9. [Step 4 - Connect it to JupyterHub](#9-step-4---connect-it-to-jupyterhub)
10. [Effort and risks](#10-effort-and-risks)

## 1. The short answer

**Use containers** for a team of trusted developers who need GPUs - that's what's built. Add KubeVirt
VMs **only for users who need what a container can't give**: a hard security boundary, or a full
operating system of their own.

## 2. How they differ

| | Containers (current) | KubeVirt VM per user |
|---|---|---|
| **What a developer gets** | A pod: shares the node's Linux kernel | A full VM: own kernel, own OS |
| **Isolation** | Process-level. Nested Docker needs `SYS_ADMIN` and unconfined seccomp/AppArmor - a determined user can likely reach the node | Hardware virtualization - a real security boundary |
| **GPUs** | Any GPU, chosen per user, **shareable** between users (`NVIDIA_VISIBLE_DEVICES`) | **Whole GPUs only** (PCI passthrough). Sharing needs NVIDIA vGPU, which is licensed |
| **GPU nodes** | Every GPU usable by any workspace | A node's GPUs in passthrough mode serve **VMs only** - not containers, HAMi or other GPU pods |
| **Nested Docker** | Works, with extra privileges and a `postStart` hook | Ordinary Docker inside the VM - no special setup |
| **systemd, kernel modules, own drivers** | No | Yes |
| **Start time** | Seconds (after the first image pull on a node) | Minutes (VM boot) |
| **Overhead** | Low | A guest OS per user: extra RAM, CPU, and a 100+ GB root disk |
| **Image to maintain** | The ml-workspace image | The ml-workspace image **plus** a VM image with its own NVIDIA driver, kept in step with the hosts' driver |
| **JupyterHub support** | Built in (KubeSpawner) | No maintained spawner - needs custom code ([step 4](#9-step-4---connect-it-to-jupyterhub)) |
| **Storage** | User volume mounted directly | User volume attached as a VM disk |
| **Status here** | Built, in use | Design only |

## 3. When to use which

**Containers** - the default:
- trusted, internal developers;
- GPU-heavy work where sharing GPUs and fast starts matter;
- the least to build and maintain.

**KubeVirt VMs** - only when at least one applies:
- **untrusted or external users** (contractors, students, other companies) - a container with
  `SYS_ADMIN` is not a safe boundary for them;
- **things containers can't do**: loading kernel modules, a different kernel or NVIDIA driver,
  systemd services, running Kubernetes or VMs themselves;
- **policy** requires VM-level separation.

## 4. Running both side by side

Most teams that need VMs only need them for a few users. Both can run in one cluster:

- **KubeVirt itself coexists** with the current setup: it only adds VMs alongside pods.
- **Dedicate GPU nodes per mode.** A GPU node is either in container mode (today's setup) or in
  passthrough mode (VMs). Hide passthrough nodes from the container workspaces with
  `kubectl label node <node> ml-workspace/hidden=true`, and keep HAMi / other GPU device plugins off
  them.
- **CPU and RAM are shared.** VMs reserve node CPU and memory like pods do, so assignments on Users &
  Resources compete with them - `kubectl describe node` shows what's left.
- With step 4 built, Users & Resources would get a per-user **Type: Container / VM** choice.

## 5. KubeVirt per user: the design

```
JupyterHub (same login, approvals, Users & Resources)
   └─ KubeVirt spawner ── on Start, per user ──>
        VirtualMachine  ws-<user>          CPU / RAM from the user's assignment
          ├─ root disk   clone of the golden image (NVIDIA driver, Docker, ml-workspace pre-pulled)
          ├─ home disk   the user's own volume, kept between starts
          ├─ GPUs        whole GPUs, passed through
          └─ cloud-init  docker run <ml-workspace image> with the hub's settings for this start
        Service  ws-<user>:8080  <── the hub's proxy sends /user/<user>/ here
```

Inside the VM the **same ml-workspace image** runs as an ordinary Docker container with
`--gpus all`, so the image, nginx, JupyterLab, VNC, VS Code and all their fixes are reused - only the
thing around the container changes.

## 6. Step 1 - Prepare the cluster

### 6.1 Check the nodes can run VMs

```bash
# on each node meant for VMs
lscpu | grep -i virtualization          # AMD-V or VT-x (our EPYC nodes show AMD-V)
ls -l /dev/kvm                          # must exist
```

### 6.2 Install KubeVirt and CDI

CDI (Containerized Data Importer) imports and clones VM disks.

```bash
V=$(curl -s https://storage.googleapis.com/kubevirt-prow/release/kubevirt/kubevirt/stable.txt)
kubectl create -f https://github.com/kubevirt/kubevirt/releases/download/$V/kubevirt-operator.yaml
kubectl create -f https://github.com/kubevirt/kubevirt/releases/download/$V/kubevirt-cr.yaml
kubectl -n kubevirt wait kv kubevirt --for condition=Available --timeout=10m

C=$(basename "$(curl -s -w '%{redirect_url}' https://github.com/kubevirt/containerized-data-importer/releases/latest)")
kubectl create -f https://github.com/kubevirt/containerized-data-importer/releases/download/$C/cdi-operator.yaml
kubectl create -f https://github.com/kubevirt/containerized-data-importer/releases/download/$C/cdi-cr.yaml

# virtctl: console / start / stop VMs from your machine
curl -L -o virtctl https://github.com/kubevirt/kubevirt/releases/download/$V/virtctl-$V-linux-amd64
chmod +x virtctl && sudo mv virtctl /usr/local/bin/
```

### 6.3 GPU passthrough (only on nodes dedicated to VMs)

1. **Enable IOMMU.** In `/etc/default/grub` add `amd_iommu=on iommu=pt` to
   `GRUB_CMDLINE_LINUX_DEFAULT` (Intel: `intel_iommu=on iommu=pt`), then `sudo update-grub && sudo
   reboot`. Check: `dmesg | grep -i -e iommu -e AMD-Vi` shows it enabled.
2. **Hand the GPUs to `vfio-pci`.** The NVIDIA GPU Operator does this in *sandbox workloads* mode:
   install it with `sandboxWorkloads.enabled=true` and label each VM node:
   ```bash
   kubectl label node <node> nvidia.com/gpu.workload.config=vm-passthrough
   kubectl get node <node> -o jsonpath='{.status.allocatable}'   # shows a GPU resource, e.g. nvidia.com/AD102GL_L40S
   ```
   The node's GPUs are now unavailable to containers.
3. **Allow the GPU in KubeVirt.** Find its PCI vendor:device ID (`lspci -nn | grep -i nvidia` - for
   the L40S expect `10de:26b9`) and add it to the KubeVirt CR:
   ```yaml
   # kubectl -n kubevirt edit kubevirt kubevirt
   spec:
     configuration:
       permittedHostDevices:
         pciHostDevices:
           - pciVendorSelector: "10DE:26B9"
             resourceName: "nvidia.com/AD102GL_L40S"   # the name from the allocatable output above
             externalResourceProvider: true            # the GPU Operator provides the device plugin
   ```

## 7. Step 2 - Build a golden VM image

Every VM clones one prepared disk instead of installing a driver and pulling a 58 GB image at each
start. Build it once with a temporary "builder" VM, then keep its disk:

1. **Import Ubuntu 24.04** into a PVC sized for the image (the GPU workspace image is ~58 GB):
   ```yaml
   apiVersion: cdi.kubevirt.io/v1beta1
   kind: DataVolume
   metadata: {name: ml-workspace-golden, namespace: vms}
   spec:
     source:
       http: {url: "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"}
     storage:
       resources: {requests: {storage: 150Gi}}
   ```
2. **Boot a builder VM** from that PVC (with a GPU, so the driver can be checked) and let cloud-init
   install:
   - the NVIDIA driver matching the hosts' branch (e.g. `nvidia-driver-570-server`);
   - Docker and the NVIDIA Container Toolkit (`nvidia-ctk runtime configure --runtime=docker`);
   - `docker pull <registry>/ml-workspace:<tag>-gpu`;
   - then `cloud-init clean` and power off.
3. **Keep the PVC** `ml-workspace-golden` - it's the clone source for every user VM. Rebuild it when
   the ml-workspace image or the host driver changes.

## 8. Step 3 - One VM by hand

Before writing any JupyterHub code, prove one VM works end to end. A sketch - fill in the
placeholders:

```yaml
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata: {name: ws-test, namespace: vms}
spec:
  runStrategy: Always
  dataVolumeTemplates:
    - metadata: {name: ws-test-root}
      spec:
        source: {pvc: {namespace: vms, name: ml-workspace-golden}}   # clone of the golden disk
        storage: {resources: {requests: {storage: 150Gi}}}
    - metadata: {name: ws-test-home}
      spec:
        source: {blank: {}}                                          # the user's home, kept
        storage: {resources: {requests: {storage: 200Gi}}}
  template:
    metadata:
      labels: {ml-workspace/vm: ws-test}                             # the Service selects this
    spec:
      nodeSelector: {kubernetes.io/hostname: <vm-node>}
      domain:
        cpu: {cores: 8}
        memory: {guest: 32Gi}
        devices:
          disks:
            - {name: root, disk: {bus: virtio}}
            - {name: home, disk: {bus: virtio}, serial: home}        # appears as /dev/disk/by-id/virtio-home
            - {name: cloudinit, disk: {bus: virtio}}
          gpus:
            - {name: gpu1, deviceName: nvidia.com/AD102GL_L40S}
      volumes:
        - {name: root, dataVolume: {name: ws-test-root}}
        - {name: home, dataVolume: {name: ws-test-home}}
        - name: cloudinit
          cloudInitNoCloud:
            userData: |
              #cloud-config
              runcmd:
                - [sh, -c, "blkid /dev/disk/by-id/virtio-home || mkfs.ext4 /dev/disk/by-id/virtio-home"]
                - [sh, -c, "mkdir -p /data && mount /dev/disk/by-id/virtio-home /data"]
                - [sh, -c, "mkdir -p /data/home /data/workspace"]
                - [sh, -c, "docker rm -f workspace; docker run -d --name workspace --restart unless-stopped --gpus all --privileged -p 8080:8080 -e WORKSPACE_AUTH_USER=test -e WORKSPACE_AUTH_PASSWORD=<password> -v /data/home:/home/test -v /data/workspace:/workspace <registry>/ml-workspace:<tag>-gpu"]
---
apiVersion: v1
kind: Service
metadata: {name: ws-test, namespace: vms}
spec:
  selector: {ml-workspace/vm: ws-test}
  ports: [{port: 8080, targetPort: 8080}]
```

`--privileged` is fine here: the container is inside the user's own VM, so the VM is the security
boundary, not the container.

Checklist:

```bash
kubectl -n vms get vm,vmi,dv,pvc                 # VM Running, disks Succeeded/Bound
virtctl -n vms console ws-test                   # log in; then inside the VM:
nvidia-smi                                       #   the passed-through GPU
docker ps                                        #   the workspace container running
kubectl -n vms port-forward svc/ws-test 8080     # open http://localhost:8080 - JupyterLab, VNC, VS Code
```

Also time a stop / start (`virtctl stop/start`) - that's what a developer will wait for.

## 9. Step 4 - Connect it to JupyterHub

Once one VM works, make the hub create them. A **KubeVirt spawner** (custom code, like the existing
`workspace-admin` in [`jupyterhub/values.yaml`](jupyterhub/values.yaml)):

| Hub action | What the spawner does |
|---|---|
| **Start** | Builds the step 3 manifest from the user's assignment (CPU, RAM, GPUs, node, home disk size); puts JupyterHub's per-start settings (`JUPYTERHUB_API_TOKEN`, `JUPYTERHUB_SERVICE_PREFIX`, ... from the spawner's environment) into a cloud-init Secret, so the container inside the VM runs exactly as it does in a pod today; creates the VM and the Service; returns `ws-<user>.<namespace>.svc:8080` to the hub |
| **Status** | Reads the VirtualMachineInstance phase |
| **Stop** | Sets `runStrategy: Halted` - the VM powers off, its disks stay |
| **Delete user** | Leaves the disks (same rule as today: data is never deleted with the user) |

Also needed:

- **Users & Resources:** a per-user **Type: Container / VM**; for VMs the GPU column becomes a GPU
  count (passthrough gives whole devices, not chosen indices) and the node list shows only VM nodes.
- **Permissions:** the hub's service account may create/delete `VirtualMachine`s and
  `DataVolume`s, and read `VirtualMachineInstance`s, in the VM namespace.
- **Images:** the `IMAGES` list in `config.env` gets a "VM golden image" entry per image.

## 10. Effort and risks

| Step | Effort | Main risk |
|---|---|---|
| 1. Cluster preparation | 1-2 days | GPU passthrough on these servers: IOMMU groups, BIOS settings, driver binding |
| 2. Golden image | 1-2 days | Keeping the VM's NVIDIA driver in step with the hosts |
| 3. One VM by hand | 1 day | Boot time; disk clone speed on our storage |
| 4. JupyterHub spawner + page changes | 3-5 days | Custom code to maintain |

Every step needs testing on the real cluster. Do step 3 first and decide from the result - boot
times and passthrough behaviour on our hardware - whether steps 4 and onward are worth it.
