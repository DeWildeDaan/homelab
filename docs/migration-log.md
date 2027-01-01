# Migration log (k3s to Talos)

Chronological record of what has been done and the commands used. Append new entries at the bottom.
Plan: `docs/talos-architecture.md` (section 12 is the path). Inventory: `docs/workload-inventory.md`.
Commands run by the owner are marked **(owner)**, commands run by Claude Code are marked **(claude)**.

Not recorded here: work done before 2026-12-27 (architecture doc, security review, workload inventory, earlier disk reclaim, `scripts/dump-dbs.sh` rewrite). Add details if wanted.

---

## 2026-12-27

### Step 0: repo hygiene for the private state repo (R1) (claude)

Context: `homelab-state` (private) is cloned at `../homelab-state` (next to this repo). It holds the OpenTofu-encrypted state; this public repo must never hold state.

1. `homelab/.gitignore`: removed the "Encrypted state IS committed" comment, added `*.tfstate`, `*.tfstate.*`, `*.tfplan`.
2. `homelab-state/.gitignore` was the stock Terraform template, which ignores `*.tfstate*` (state could never be committed). Removed those lines, kept `*.tfplan` ignored.
3. Added `homelab/.githooks/pre-commit`: rejects any `*.tfstate*` / `*.tfplan` file.
4. Added `homelab-state/.githooks/pre-commit`: rejects any state/plan file whose staged content lacks `"encrypted_data"`.
5. Enabled the hooks in both clones (local git config, not versioned, so repeat on any fresh clone):
   ```
   git -C homelab config core.hooksPath .githooks
   git -C homelab-state config core.hooksPath .githooks
   ```
6. Self-test of the state hook in a throwaway repo: plaintext `{"x":1}` as `a.tfstate` was refused; `{"encrypted_data":"x"}` was accepted. (A first attempt that also ran `git reset --hard` in `homelab-state` was blocked by auto mode and never ran.)
7. `docs/talos-architecture.md`: marked the R1 to-dos done (sections 2.2 and 11.3).

Nothing is committed or pushed in either repo yet. Still to do: gitleaks in both repos.

### Step 1: reclaim disk space on `k3s-c3`

Goal: shrink what `vzdump` will copy (section 12, step 1) before dumping `c3`'s VM.

Diagnosis (claude, read-only, via `kubectl` because the Kubernetes MCP server timed out reaching `192.168.4.21:6443`):
```
kubectl get nodes -o wide
kubectl -n longhorn get nodes.longhorn.io -o json | jq ...        # Longhorn disk max/avail/scheduled per node
kubectl -n longhorn get volumes.longhorn.io -o json | jq ...      # actual size per volume (~10 GB total, small)
kubectl get --raw "/api/v1/nodes/k3s-c3/proxy/stats/summary"      # kubelet stats: fs and imageFs usage
kubectl get node k3s-c3 -o json | jq '.status.images ...'         # image list (kubelet reports only 50)
kubectl get pods -A --field-selector spec.nodeName=k3s-c3 -o json | jq ...   # images in use
```
Findings before cleanup: filesystem 631 GB, 181 GB used; container image filesystem 110 GB; of the 50 largest images, 47 were unused old versions (ollama x3, paperless-ngx x6, gotenberg, immich) from Renovate bumps. Kubelet image GC only starts at 85% usage, so it never ran. SSH to `192.168.4.23` is not available to Claude (no key).

Cleanup (owner, on `k3s-c3`):
```
sudo k3s crictl rmi --prune     # removes only images no container uses
df -h /
sudo fstrim -av                 # return freed blocks to the Proxmox host
```

Result (claude, same kubelet stats call): filesystem used 181 GB to **39 GB**, free 565 GB, image filesystem 110 GB to **8 GB**. Node `k3s-c3` still `Ready`.

Not yet verified: that `fstrim` actually shrank the VM disk allocation on the Proxmox side (check the disk's real usage in the Proxmox UI or `pvesm list <storage>`; needs `discard=on` and thin-provisioned storage).

### Step 2 (started): `tofu/cluster` written, not yet run (claude)

Owner confirmed a backup (vzdump) of the `c3` VM is running/done before this started.

Files in `tofu/cluster/`: `versions.tf` (providers, local backend into `../../../homelab-state/cluster.tfstate`, `encryption { enforced }`), `variables.tf`, `vm.tf` (Image Factory schematic, ISO download, Proxmox VM), `talos.tf` (secrets, machine config, apply, bootstrap, kubeconfig), `outputs.tf`, `terraform.tfvars.example`.

Verified here: with `enforced = true` in code and no method, tofu refuses to run without `TF_ENCRYPTION` (nothing written); with it, the state file contains `encrypted_data` (tested in a throwaway dir with `terraform_data`, OpenTofu 1.11.7).

`tofu init` and `tofu validate` pass (owner, 2026-12-27; resource renamed to `proxmox_download_file` after a deprecation warning). Fixes needed to get there: WSL's DNS resolver never answers AAAA queries (breaks Go's resolver, so tofu timed out downloading providers); fixed by pointing `/etc/resolv.conf` at 1.1.1.1/9.9.9.9. NOT yet verified: `tofu plan`/`apply`.

Commands for a fresh machine (the sandbox Claude ran in cannot download providers for the same DNS reason, so only the owner's shell runs `init`):
```
cd tofu/cluster && cp terraform.tfvars.example terraform.tfvars   # fill in
export PROXMOX_VE_ENDPOINT=... PROXMOX_VE_API_TOKEN=... PROXMOX_VE_SSH_USERNAME=... PROXMOX_VE_SSH_AGENT=true
export TF_ENCRYPTION='<hcl from architecture doc 2.2, long random passphrase, kept outside the repo>'
tofu init && tofu validate && tofu plan
```
Commit the generated `.terraform.lock.hcl`.

Prerequisites before `apply`: old `k3s-c3` VM powered off (same IP `.23`); router DHCP reservation `.23` for the new VM's MAC (the node boots in maintenance mode on DHCP, config is applied to its final IP); Proxmox API token with the needed privileges and SSH access for the provider (exact privileges to be found by trial).

Deliberate deviations / assumptions to re-check at first run:
- NIC is matched by MAC with the legacy `machine.network.interfaces[].deviceSelector` plus `vip`, not `LinkConfig`/`Layer2VIPConfig` (the new `LinkConfig` matches by interface name only, which is unknown until the firmware/machine type is chosen). Talos 1.15 may deprecate the legacy block.
- `KubeNodeConfig` taint removal and the `UserVolumeConfig` CEL selector `!system_disk` come from the architecture doc / memory, not re-checked against 1.15.
- Defaults chosen by me: 4 cores, 14336 MB RAM (owner: 14 GB per node), 30 GB OS + 64 GB data disk, `seabios`/`pc`, Talos `v1.15.0`, /24, nameservers 1.1.1.1 and 9.9.9.9.
- Not in this first version: Talos ingress firewall (apply later with `--mode=try`), iGPU `hostpci` mapping, `tofu/bootstrap` (Cilium, ArgoCD).
- Cilium is not installed, so the node will stay NotReady after bootstrap; that is expected until `tofu/bootstrap` exists.

### `tofu/cluster` restructured into modules (claude, 2026-12-27)

State was still empty, so no `moved` blocks were needed. Layout: root `main.tf` (module calls only), `locals.tf` (all root locals), `variables.tf`, `outputs.tf`, `versions.tf`; `modules/talos-image` (schematic + ISO), `modules/proxmox-vm` (one VM, `for_each` from root), `modules/talos-cluster` (secrets, config, apply, bootstrap, kubeconfig). Modules declare provider sources and version constraints but never configure providers; every variable and output has a description; input validation on `nodes` (MAC, IPv4), versions, `bios`/`machine`. Provider versions constrained to `~> 0.127` (proxmox) and `~> 0.12` (talos), matching the lock file. `tofu fmt -recursive` clean, `tofu validate` passes. After pulling this, run `tofu init` again (it registers the modules).

### iGPU passthrough prepared on pve3 (owner, 2026-12-27)

Facts from pve3: Intel HD Graphics 630 `[8086:5912]`, subsystem `[103c:82a5]` (HP), PCI `0000:00:02.0`, IOMMU group 0. Booted UEFI with GRUB, root on LVM, kernel 7.0.14-6-pve, cmdline `quiet pci=noaer` (no `intel_iommu=on` needed, IOMMU already active).

Commands run in the Proxmox web Shell on pve3 (owner):
```
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"/GRUB_CMDLINE_LINUX_DEFAULT="\1 video=efifb:off"/' /etc/default/grub
update-grub
printf 'vfio\nvfio_iommu_type1\nvfio_pci\n' > /etc/modules-load.d/vfio.conf
printf 'options vfio-pci ids=8086:5912 disable_vga=1\nsoftdep i915 pre: vfio-pci\n' > /etc/modprobe.d/vfio-igpu.conf
update-initramfs -u -k all
```
then rebooted pve3. Result: `lspci -nnk -s 00:02.0` shows `Kernel driver in use: vfio-pci`. pve3's console is now dark (the iGPU belongs to vfio).

Undo: remove `video=efifb:off` from `/etc/default/grub`, delete `/etc/modules-load.d/vfio.conf` and `/etc/modprobe.d/vfio-igpu.conf`, then `update-grub && update-initramfs -u -k all && reboot`.

`tofu/cluster`: added `modules/proxmox-igpu-mapping` and an optional `hostpci0` on the VM; `terraform.tfvars` sets `igpu` and `igpu_nodes = ["c3"]`. Also fixed `cdrom.enabled` (the plan showed `false`, so no ISO would have been attached). Firmware/machine type still the default `seabios`/`pc`; the doc's gate says try OVMF + q35 first (`bios = "ovmf"`, `machine = "q35"` in tfvars). Not yet planned or applied with the iGPU.

### Proxmox TLS (2026-12-27)

`tofu apply` failed with `x509: cannot validate certificate for 192.168.4.13 because it doesn't contain any IP SANs`. The hosts serve Let's Encrypt certs for hostnames only (pve1/pve2: `pveN.proxmox.daandewilde.be`, pve3: `pve3.proxmox.home.daandewilde.be`), none of which resolve to the LAN. Owner chose to connect by IP with verification off, via environment only: `PROXMOX_VE_ENDPOINT=https://192.168.4.13:8006/` and `PROXMOX_VE_INSECURE=true`. Recorded as a deviation in architecture doc 2.3. Alternative kept in reserve: hosts-file entry mapping the certificate name to the LAN IP.

### Static IP from code, no DHCP reservation (2026-12-27)

The VM gets its IP through a Proxmox cloud-init drive (`initialization` block in `modules/proxmox-vm`); Talos' nocloud image reads it, so the node boots directly on `.23`. The DHCP reservation prerequisite is dropped. Needs the `VM.Config.Cloudinit` privilege on the `opentofu` role. Also: removed my earlier `cdrom.enabled = true` (deprecated, unused). First apply: VM created but QEMU failed to start (exit code 1); cause not yet known (suspect iGPU passthrough; get the message with `qm start 123` on pve3).

### Open items from this session

- Verify the `fstrim` effect on the Proxmox side, then `vzdump` `c3` (c3 first) to the NAS.
- `c1` and `c2` have the same stale-image problem; the same three commands apply before their dumps.
- Kubernetes MCP server cannot reach the API (`i/o timeout`); `kubectl` from the shell works. Cause not investigated.
- Run `tofu init/validate/plan` for `tofu/cluster` (see above), then apply for one node on `c3`'s host.
- gitleaks in both repos; commit the uncommitted changes (`.gitignore`, `.githooks/`, `docs/`, `scripts/dump-dbs.sh`).

## 2027-01-01

### `tofu/cluster` applied (owner)

Owner ran `tofu apply` in `tofu/cluster`. Claude did not see the output, so the result (VM boots, Talos reachable, node state) is **not verified here**; record it below once checked.

#### Client credentials for `talosctl` and `kubectl` (owner)

Run in `tofu/cluster` (needs `TF_ENCRYPTION` and the Proxmox variables set, as for `plan`). Outputs are written outside the repo, with `umask 077` so only the owner can read them:
```
umask 077
mkdir -p ~/.talos ~/.kube
tofu output -raw talosconfig > ~/.talos/config
tofu output -raw kubeconfig  > ~/.kube/talos.yaml

export TALOSCONFIG="$HOME/.talos/config"
export KUBECONFIG="$HOME/.kube/talos.yaml"

# CP1..CP3 = the control-plane node IPs (192.168.4.21-.23; only .23 exists so far)
talosctl config endpoint "$CP1" "$CP2" "$CP3"
talosctl config node "$CP1"
```
Notes:
- `CP1`..`CP3` are not defined anywhere in the repo; set them in the shell first. While only `c3` exists, use `.23` only.
- `tofu/bootstrap` reads its kubeconfig from `var.kubeconfig_path` (default `../../.generated/kubeconfig`). Either pass `-var kubeconfig_path=$HOME/.kube/talos.yaml` or set `TF_VAR_kubeconfig_path`. This replaces the `.generated/` path used in earlier notes.
- These files hold the cluster admin credentials (R1): never copy them into the repo or a synced folder.

### `tofu/bootstrap` and `gitops/` written, not yet applied (claude)

Decision (owner): tofu installs Cilium and ArgoCD once with `lifecycle { ignore_changes = all }`; the full definitions live in `gitops/` and ArgoCD takes over the same Helm releases (names/namespaces must match: `cilium` in `kube-system`, `argocd` in `argocd`). Nothing from the old `apps/`, `applicationset/` or `argocd-bootstrap/` is reused; `gitops/` is new.

- `tofu/bootstrap/`: `versions.tf` (helm provider `~> 3.0`, encrypted local state in `homelab-state/bootstrap/`), `main.tf` (Cilium 1.20.6, Argo CD chart 10.20.14), `values/cilium.yaml` and `values/argocd.yaml` (minimal; the latter creates a `root` Application for `gitops/root`).
- `gitops/root/`: `appset.yaml` (ApplicationSet, git files generator on `gitops/*/*/app.yaml`, RollingSync waves 0 to 4) and `argocd.yaml` (ArgoCD self-management, outside the ApplicationSet per docs 8.3).
- `gitops/infra/cilium`: full values, plus `CiliumLoadBalancerIPPool` (`.60-.70`, rehearsal) and `CiliumL2AnnouncementPolicy` (interface pattern is a placeholder `^e.*`).
- `gitops/infra/argocd`: every option of the old `apps/argocd` kept (checked key by key), plus progressive syncs and the `root` Application. IngressRoute gated by `ingress.enabled: false`. `admin.enabled: false` means no UI login until Pocket ID works.

Checked: `helm template` renders both charts, `tofu fmt` clean. NOT checked: `tofu init/plan/apply` for bootstrap, the appset's `{{ .path.path }}` on a live ArgoCD, the pod CIDR `10.244.0.0/16`.
Requires `gitops/` and `tofu/bootstrap/` pushed to `main` first (ArgoCD reads GitHub).

### Bootstrap apply: CRD ordering (2027-01-01)

`tofu apply` in `tofu/bootstrap`: first run failed on the kubeconfig path (default was `.generated/`, now `~/.kube/talos.yaml`). Cilium then installed. The ArgoCD release failed with `no matches for kind "Application"`, because the `root` Application was in the chart's `extraObjects` and the CRD did not exist yet. Fix (claude): `root` moved out of `values/argocd.yaml` into `tofu/bootstrap/root-app.yaml`, applied once with `kubectl apply -f` after the install.
