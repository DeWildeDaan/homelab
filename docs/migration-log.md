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

#### Client credentials for `talosctl` and `kubectl`

Replaced the manual `tofu output` / `export KUBECONFIG` steps (they only lasted one shell) with `tofu/login.sh` (claude, 2027-01-01). Run `./tofu/login.sh` after every cluster create or rebuild. It needs the state passphrase (`TF_ENCRYPTION`, sourced from `~/.config/homelab/tofu.env` if present).
- `talosctl`: writes `~/.talos/config` (default location, all node endpoints included).
- `kubectl`/k9s: merges the fresh Talos entries into `~/.kube/config` (default location), so no `KUBECONFIG` or `TALOSCONFIG` exports are needed. The new cluster is context `admin@homelab`; the old k3s cluster stays as `default`. Switch with `kubectl config use-context` or `:ctx` in k9s.
- Safety: timestamped backups of both files on every run, and it aborts without writing if any existing context would disappear.
- Incident: the first version deleted same-named entries before merging and the owner lost access to the old cluster's context (restored from `~/.kube/config.bak`). The rewrite no longer deletes anything.
- Keep `KUBECONFIG` and `TALOSCONFIG` unset (remove them from `~/.zshrc`): a `KUBECONFIG` pointing at `~/.kube/talos.yaml` hides every other context.
- `tofu/bootstrap` reads `~/.kube/talos.yaml` by default (`var.kubeconfig_path`); set `TF_VAR_kubeconfig_path` if that file is not kept up to date.
- These files are cluster admin credentials (R1): never copy them into the repo or a synced folder.

### `tofu/bootstrap` and `gitops/` written, not yet applied (claude)

Decision (owner): tofu installs Cilium and ArgoCD once with `lifecycle { ignore_changes = all }`; the full definitions live in `gitops/` and ArgoCD takes over the same Helm releases (names/namespaces must match: `cilium` in `kube-system`, `argocd` in `argocd`). Nothing from the old `apps/`, `applicationset/` or `argocd-bootstrap/` is reused; `gitops/` is new.

- `tofu/bootstrap/`: `versions.tf` (helm provider `~> 3.0`, encrypted local state in `homelab-state/bootstrap/`), `main.tf` (Cilium 1.20.6, Argo CD chart 10.20.14), `values/cilium.yaml` and `values/argocd.yaml` (minimal; the latter creates a `root` Application for `gitops/root`).
- `gitops/root/`: `appset.yaml` (ApplicationSet, git files generator on `gitops/*/*/app.yaml`, RollingSync; waves reworked below) and `argocd.yaml` (ArgoCD self-management, outside the ApplicationSet per docs 8.3).
- `gitops/infra/cilium`: full values, plus `CiliumLoadBalancerIPPool` (`.60-.70`, rehearsal) and `CiliumL2AnnouncementPolicy` (interface pattern is a placeholder `^e.*`).
- `gitops/infra/argocd`: every option of the old `apps/argocd` kept (checked key by key), plus progressive syncs and the `root` Application. IngressRoute gated by `ingress.enabled: false`. `admin.enabled: false` means no UI login until Pocket ID works.

Checked: `helm template` renders both charts, `tofu fmt` clean. NOT checked: `tofu init/plan/apply` for bootstrap, the appset's `{{ .path.path }}` on a live ArgoCD, the pod CIDR `10.244.0.0/16`.
Requires `gitops/` and `tofu/bootstrap/` pushed to `main` first (ArgoCD reads GitHub).

### Bootstrap apply: CRD ordering (2027-01-01)

`tofu apply` in `tofu/bootstrap`: first run failed on the kubeconfig path (default was `.generated/`, now `~/.kube/talos.yaml`). Cilium then installed. The ArgoCD release failed with `no matches for kind "Application"`, because the `root` Application was in the chart's `extraObjects` and the CRD did not exist yet. Fix (claude): `root` moved out of `values/argocd.yaml` into `tofu/bootstrap/root-app.yaml`, applied once with `kubectl apply -f` after the install.

### Root Application applied by tofu (2027-01-01)

The manual `kubectl apply -f root-app.yaml` step was dropped (owner: tofu must apply it). `tofu/bootstrap/main.tf` now has a third release, `helm_release.root` (chart `argocd-apps` 2.0.10, `values/root.yaml`), with `depends_on` the argocd release so the Application CRD exists. Found earlier: `helm -n argocd list` showed cilium and argocd deployed but `get applications` empty, because the root step had never run. Run `tofu apply` in `tofu/bootstrap` again; it only creates `root`.

### Waves reworked, Traefik added (2027-01-01, claude)

Owner: Traefik belongs in wave 0, and the waves did not account for ArgoCD depending on Pocket ID. New waves (doc 8.3): 0 cilium, sealed-secrets, cert-manager, traefik-crds, traefik-public, traefik-admin; 1 longhorn, nfs-storage, issuers/wildcards; 2 network + admission policies, crowdsec, cnpg, redis-operator; 3 pocketid; 4 workloads. `appset.yaml` has five steps. `gitops/infra/traefik-{crds,public,admin}` added (chart 43.4.0, CRDs chart 1.18.0): public door has `sniStrict`, admin door has the syslog 514 UDP/TCP ports, both use a Cilium LB IP annotation (rehearsal `.60`/`.61`, final `.30`/`.31`) and `externalTrafficPolicy: Local`. The ApplicationSet now reads an optional `skipCrds` field from `app.yaml`.
Not done: the certificates (`*.home`, `*.adm.home`) that the two doors reference by secret name, the `crowdsec-bouncer` middleware, and the `[verify]` items in doc 6.5/6.6 (ingress class mechanism, per-instance RBAC). Checked: `helm template` renders all three charts; nothing applied.

### Cilium L2 interface (2027-01-01, claude)

`talosctl get links` on the node shows the LAN NIC is `eth0` (the rest are Cilium veth pairs, Talos tunnels, `lo`). `gitops/infra/cilium/values.yaml`: L2 announcement interface changed from the `^e.*` placeholder to `^eth0$`. Widen if a node has a different NIC name.

### Wave 0 charts completed, old config ported (2027-01-01, claude)

Owner: do not commit or push anything (nothing was; all of this is local, ArgoCD does not see it yet). Added `gitops/infra/sealed-secrets` (chart 2.22.0, repo `https://bitnami.github.io/sealed-secrets`, the old bitnami-labs URL is 404; `fullnameOverride: sealed-secrets-controller` so the documented kubeseal commands work) and `gitops/infra/cert-manager` (v1.22.0, CRDs kept on uninstall). Read `apps/cert-manager` and `apps/traefik-config` as reference (not modified, not reused as folders) and ported into `gitops/`:
- Traefik doors: CrowdSec bouncer plugin v1.4.5 and traefik-oidc-auth v0.20.0 via `experimental.plugins`, JSON access logs, middlewares `crowdsec-bouncer`, `pocket-id-admins`, `pocket-id-users` in each door's namespace (templates/middlewares.yaml), bouncer key mounted from an optional Secret, trusted proxies reduced to private ranges (Cloudflare ranges dropped, docs 6.1). Not ported: the Longhorn plugin PVC (chart manages plugin storage; Traefik is wave 0, before Longhorn).
- `gitops/infra/issuers` (wave 1): `letsencrypt-staging` and `letsencrypt-prod` ClusterIssuers (email and Cloudflare DNS-01 as before) and two wildcard Certificates (`*.home` in `traefik-public`, `*.adm.home` in `traefik-admin`). `issuerName` is staging for the rehearsal.
Still to create by hand (SealedSecrets are bound to namespace and name, so the old ones cannot be copied): `cloudflare-api-token` (ns `cert-manager`, key `api-token`; the old one is valid unchanged once the old sealing key is restored), `crowdsec-bouncer-key` and `oidc-secret` in both `traefik-public` and `traefik-admin`. Checked: all charts render with `helm template`; plugin download egress and the bouncer fail-closed behaviour are still rehearsal items (docs 6.6).

### Audit of `gitops/infra` against the docs and the old `apps/` config (2027-01-01, claude)

Checked each infra app against `docs/talos-architecture.md` and the old `apps/` equivalents. Fixed (all local, nothing committed or pushed):
- **ApplicationSet** (`gitops/root/appset.yaml`): project per app from `app.yaml` (docs 8.4); Pod Security labels via `managedNamespaceMetadata` (warn + audit `restricted` everywhere, enforce from `enforce:` in `app.yaml`, default `baseline`; `restricted` for sealed-secrets, cert-manager, traefik x3, issuers, verified with a securityContext check of the rendered charts; `privileged` for cilium in `kube-system`); PVC and VPA `ignoreDifferences` plus `RespectIgnoreDifferences` (parity with the old ApplicationSet, needed for restored Longhorn PVCs).
- **AppProjects** (`gitops/root/projects.yaml`): `infra` and `workloads` (no cluster-scoped kinds, no Cilium network policies), pinned to this repo and cluster. `root` stays in `default` (tofu creates it before the projects exist); the `argocd` Application uses `infra`.
- **Cilium**: requests and memory limits on every container (R3 gate); Hubble UI IngressRoute on the admin door (`hubble.adm.home...`, crowdsec-bouncer + pocket-id-admins).
- **Traefik doors**: `security-headers` (HSTS etc.) and `rate-limit` middlewares applied at the `websecure` entrypoint so no route can omit them (docs 6.3); trusted proxies also on `web`. Rate limit 100/s burst 200 is a starting value, tune in the rehearsal.
- **ArgoCD**: host moved to `argocd.adm.home...` and the IngressRoute enabled on the admin class (docs 6.5); requests and memory limits on all components. Everything else matches `apps/argocd` (checked earlier).
- **issuers**: the Cloudflare token SealedSecret copied (same name and namespace, decrypts once the old sealing key is restored).
Deliberately not ported: the `selfsigned` ClusterIssuer (nothing references it), MetalLB (replaced by the Cilium pool, same `.30-.50` range at cutover), the Longhorn plugin PVC (Traefik is wave 0; plugins now live on an emptyDir and are re-downloaded on every pod start, which needs egress to GitHub, docs 6.6 `[verify]`).

**Still open (not implemented):**
- ArgoCD signed-commit verification (`sourceIntegrity`, docs 8.4) needs the owner's GPG public key.
- Wave 2 apps do not exist yet: default-deny and per-app network policies, ValidatingAdmissionPolicies (crowdsec-bouncer on every IngressRoute, ingress class matches host, block `latest`), crowdsec, cnpg, redis-operator.
- SealedSecrets to create for both `traefik-public` and `traefik-admin`: `crowdsec-bouncer-key` and `oidc-secret` (bound to namespace and name, the `kube-system` ones cannot be copied). Pocket ID clients need the new `*.adm.home` redirect URIs (ArgoCD, Hubble).
- Bouncer behaviour when the key Secret is missing (mounted `optional: true`) is unverified; per-instance Traefik RBAC (docs 6.6) is unverified.
- ArgoCD keeps `admin.enabled: false` (lockout until Pocket ID works, owner decision pending); the trivy-insights extension URLs point at `releases/latest`, which conflicts with the no-`latest` rule.
- `renovate.json` still not updated (9.1).

### argocd-secret collision fixed at the source (2027-01-01, claude)

The tofu ArgoCD install created its own `argocd-secret`; the SealedSecret of the same name (gitops/infra/argocd) then failed with "already exists and is not managed by SealedSecret" and the controller gave up until restarted. Fix: `createSecret: false` in `tofu/bootstrap/values/argocd.yaml` (only affects a fresh bootstrap; the existing release has `ignore_changes = all`), plus the `sealedsecrets.bitnami.com/managed: "true"` annotation on the SealedSecret so it adopts an `argocd-secret` that ArgoCD's server creates itself when none exists. Also `hubble.tls.auto.method: cronJob` in `gitops/infra/cilium/values.yaml` (Helm-generated Hubble certs were permanent OutOfSync drift).

### Wave 1 issuance stalled on DNS-01 self-check (2027-01-01, claude)

After the restored sealing key decrypted `cloudflare-api-token`, both issuers were Ready and Cloudflare TXT records were created (visible at 1.1.1.1 and 9.9.9.9), but the Certificates stayed "DNS record not yet propagated" for 5+ minutes: cert-manager's self-check used the cluster DNS (`10.96.0.10`, forwards to the Talos host resolver), which likely cached a negative answer. Fix: `--dns01-recursive-nameservers-only` with `1.1.1.1:53,9.9.9.9:53` in `gitops/infra/cert-manager/values.yaml`. Needs a push and a cert-manager pod restart to take effect. Not verified that it resolves the stall.

### Traefik doors served the built-in certificate (2027-01-01, claude)

Wildcard certificates were issued (staging) and Synced/Healthy everywhere, but both doors answered with `CN=TRAEFIK DEFAULT CERT` for every name and bare-IP requests got a 404 instead of a handshake failure (`sniStrict` not applied). Traefik logs: "Default TLS Stores defined in multiple namespaces: [traefik-admin traefik-public]" (same for TLS Options): each instance read the CRs of both doors. Fix: each door sets `providers.kubernetesCRD.labelSelector=homelab.io/door=<door>`; TLSOption/TLSStore moved from chart values into `templates/tls.yaml` of each door so they carry the label; middlewares and the ArgoCD and Hubble IngressRoutes are labelled too. Every future IngressRoute needs the label of its door. Not verified until pushed and re-tested with `curl --resolve` and a bare-IP request. Also seen: `oidc-secret` missing in both Traefik namespaces (plugin middlewares log errors until it is sealed and applied); the `kubernetes.io/ingress.class` annotation is deprecated in Traefik (`spec.ingressClassName` is the replacement).

### sniStrict rejected the wildcard names (2027-01-01, claude)

After the door labels were live, a bare IP request failed the handshake (good) but so did `test.home.daandewilde.be` on the public door (`unrecognized name`). Cause: with `sniStrict` Traefik serves only certificates it can match by SNI, and `TLSStore.defaultCertificate` is only the fallback. Fix: the wildcard secret is also listed under `TLSStore.spec.certificates` in each door's `templates/tls.yaml`. Secrets `oidc-secret`, `crowdsec-bouncer-key` (both doors) and `cloudflare-api-token` now decrypt on the new cluster (synced). Not verified until pushed.

### Wave 1 storage charts: longhorn and nfs-storage (2027-01-01, claude)

Created `gitops/infra/longhorn` (wave 1, chart 1.13.1, namespace `longhorn`, `enforce: privileged`) and `gitops/infra/nfs-storage` (wave 1, chart 4.0.18, namespace `nfs-storage`, `enforce: restricted`). Nothing applied, nothing pushed. Parity with `apps/longhorn` and `apps/nfs-storage`: replicas 3, minimal available 10%, node-down pod deletion policy, NAS backup target `nfs://192.168.4.10:/volume1/Backups-Longhorn`, `daily-backup` RecurringJob (02:00, retain 5, concurrency 5), no pre-upgrade checker; NFS server `.10`, `/volume1/k8s-storage`, `nfsvers=4.1,hard`, `nfs-nas` RWX, `Retain`, `pathPattern`. The chart's six internal NetworkPolicies render as on the old cluster and are kept.
Deliberate differences: Longhorn `defaultClass: false` (the old cluster had two default StorageClasses; docs 1 and prompt.md make `nfs-nas` the default); Longhorn data path `/var/mnt/longhorn` (docs 3.3); the UI moved to the admin door (`longhorn.adm.home.daandewilde.be`, crowdsec-bouncer + pocket-id-admins, door label); requests and memory limits for the Longhorn manager and UI and the NFS provisioner; the provisioner runs non-root with dropped capabilities (passes `restricted`).
tofu/cluster: NO change needed (see the correction below). The data disk itself is already mounted by Talos (`u-longhorn`, `/dev/sdb1`, xfs). Apply with `tofu apply` in `tofu/cluster` (kubelet mount change, may restart the kubelet; use a plan review first). Longhorn's engine and CSI pods will not mount volumes until it is applied.
Open: CSI sidecars and the driver deployer have no chart values for resources (R3 gate, measure in the rehearsal); NFS 4.1 on Talos and Longhorn under workload isolation are rehearsal gates (docs 10); the NAS export must allow `192.168.4.23` (already allows `.21-.23`); restoring volumes needs `scripts/gen-longhorn-restore.sh` from the old cluster; the Longhorn UI IngressRoute 403s until CrowdSec exists (wave 2).

### Correction: no kubelet extraMounts on Talos 1.15 (2027-01-01, claude)

`tofu apply` in `tofu/cluster` failed: `kubelet config is already set in v1alpha1 config (.machine.kubelet)`. The live config already has a `KubeletConfig` document (image, `defaultRuntimeSeccompProfileEnabled`), and mixing it with a legacy `.machine.kubelet` block is rejected. I had followed doc 3.3 (written against Talos 1.10 to 1.14 Longhorn guidance) and never re-checked it against 1.15. Checked now: `KubeletConfig` fields are `image`, `config`, `extraArgs`, `clusterDNS`, `defaultRuntimeSeccompProfileEnabled`, no `extraMounts`; the 1.15 user-volume page says the `/var/mnt/<name>` mount "gets automatically propagated into the `kubelet` container". Removed the patch from `tofu/cluster` (back to the applied state, nothing else changed) and corrected docs 3.3. Unverified: that Longhorn attaches and mounts volumes without the `rshared` bind mount (the Longhorn Talos guide still asks for it); test in the rehearsal, and if it fails look for a Talos 1.15 equivalent before reaching for `machine.kubelet`. The failed apply changed nothing on the node.

### Wave 1 storage verified on the rehearsal node (2027-01-01, claude)

After the push: `longhorn` and `nfs-storage` Synced and Healthy. StorageClasses: `nfs-nas` (default), `longhorn`, `longhorn-static`. Longhorn registered the data disk `/var/mnt/longhorn` (68.6 GB, schedulable), `default-data-path` and the `daily-backup` job as configured.
Smoke test (throwaway namespace `smoke-test`, restricted pod, run by claude, cleaned up): a Longhorn RWO PVC and an `nfs-nas` RWX PVC both bound, mounted and accepted writes. This closes two rehearsal gates from docs 10/11.3: NFS with `nfsvers=4.1,hard` works on Talos without rpc.statd (PV mount options confirmed), and Longhorn attaches and mounts volumes under Talos 1.15 WITHOUT the kubelet `rshared` extra mount. Not covered: Longhorn under multi-node operation, RWX Longhorn volumes, locking-heavy NFS workloads (SQLite), and restoring from backup.
Observed: the Longhorn volume is `degraded` (3 replicas on a single node, expected until nodes 2 and 3 exist). Cleanup: namespace deleted, the retained NFS PV deleted by hand; the NAS still holds `/volume1/k8s-storage/archived-smoke-test-nfs` (archiveOnDelete), remove it on the NAS when convenient.

### Wave 2 charts: security and policies (2027-01-01, claude)

Created in `gitops/infra/` (all `wave: 2`, project `infra`): `crowdsec`, `crowdsec-ui`, `cloudnative-pg`, `redis-operator`, `admission-policies`, `network-policies`. Not committed or pushed. Checked with `helm lint` and `kubectl apply --dry-run=server` against the rehearsal cluster only (nothing applied; the policies were not exercised against live traffic).
- **crowdsec** (chart 0.24.3, ns `crowdsec`, `enforce: privileged` for the `/var/log/pods` hostPath and root agent, docs 9.2): same LAPI x2 / AppSec x2 / agent DaemonSet, PDBs, custom AppSec exceptions, `crowdsec-keys` SealedSecret (same ns and name, so the restored key decrypts it as-is), PVCs `crowdsec-db-pvc` 1Gi and `crowdsec-config-pvc` 100Mi on `longhorn` (RWX). Dropped per docs 12: `auth.log`/`sshd.log` acquisition, `crowdsecurity/sshd` collection, `rsync-shim`. Traefik log paths now `traefik-public_traefik-public-*` and `traefik-admin_traefik-admin-*` (two acquisitions). Added: an enrich whitelist for private ranges (LAN, router hairpin source, VPN; docs 6.3 "LAN/router in the allowlist").
- **crowdsec-ui** (ns `crowdsec-ui`, `door: admin`, host `crowdsec.adm.home...`): image pinned `2026.11.14@sha256:d2b8...` (old chart used `latest`, which the new admission policy blocks), OIDC scope typo `emai` fixed. `replicaCount` stays **0** as in the old chart, and on purpose: OIDC discovery needs Pocket ID (wave 3) and a crash-looping UI would keep wave 2 unhealthy. Set it to 1 after Pocket ID works. Its `crowdsec-lapi-key` is the password of a LAPI *machine* named `crowdsec-web-ui`; the fresh LAPI does not know it, so run `cscli machines add crowdsec-web-ui --password <key> -f /dev/null` once in a LAPI pod before scaling up (**not verified**).
- **cloudnative-pg** (ns `cnpg-system`, restricted) and **redis-operator** (ns `redis-operator`, baseline, partial securityContext): operators only. The `Cluster`/`Redis` instances (immich, paperless, wardrowbe, ballast) move with their workload in wave 4 because they need the `dump-dbs.sh` import.
- **admission-policies** (native ValidatingAdmissionPolicy, **no Kyverno**: nothing here needs `verifyImages`; old Kyverno audit policies are replaced by PSA, `ballast-opt-in` goes with the ballast workload): `ingressroute-door` (door label, ingress class `traefik-<door>`, `*.adm.home` hosts only on admin, every route has `crowdsec-bouncer` from `traefik-<door>`), `traefik-cr-door-label`, `images-tagged` (deny `latest`/untagged, no exceptions), `images-digest` (warn+audit only: most upstream charts do not pin digests yet), `privileged-namespaces` (only kube-system, longhorn, crowdsec, servarr). Checked: the three live IngressRoutes and every running image already satisfy them.
- **network-policies** (CiliumClusterwideNetworkPolicy `default-deny` + `allow-internet-egress` excluding RFC1918/link-local/CGNAT/loopback, plus one CiliumNetworkPolicy file per app, docs 4.1/6.6). `values.yaml: enforcedNamespaces` decides which namespaces are enforced: cert-manager, sealed-secrets, nfs-storage, both Traefiks, crowdsec, crowdsec-ui, cnpg-system, redis-operator. **argocd and longhorn have policies written but are not enforced yet** (a mistake there breaks the GitOps loop or storage); kube-system is never enforced. Traefik doors: egress only to their door's namespaces, CrowdSec 8080/7422, Pocket ID, the API server and 443 to the internet (plugin download at startup and the public OIDC issuer; docs 6.6 item 4 **[verify]** answered: the plugins are downloaded at startup, so that one egress stays until they are shipped as local plugins).
- **appset** changes: namespaces get `homelab.io/door` from `app.yaml` (`door:` key, used by the Traefik policies), `helm.skipTests: true` (crowdsec's chart ships untagged `curlimages/curl` test pods), and a sync `retry` (network-policies needs namespaces created by other wave 2 apps).
- **Rollout check (user):** after wave 2 is Healthy run `hubble observe --verdict DROPPED -f` and exercise Traefik->CrowdSec, cert renewal and the sealed-secrets controller; remove a namespace from `enforcedNamespaces` if something legitimate is dropped. Then add `argocd` and `longhorn`.

### crowdsec-ui decommissioned (2027-01-01, claude)

Owner decision: the CrowdSec web UI is not migrated. Removed `gitops/infra/crowdsec-ui` and its network policy, and the UI ingress rule in the `crowdsec` policy; `crowdsec-ui` left `enforcedNamespaces`. CrowdSec is managed with `cscli` (`kubectl -n crowdsec exec deploy/crowdsec-lapi -- cscli ...`). The admin-door list in docs 6.5 still names the CrowdSec UI and should be updated, as should the `*.adm.home` Cloudflare/Pocket ID client for `crowdsec.adm.home`. The old `apps/crowdsec-ui` stays until cutover cleanup. If the UI app was already synced: check the Application is gone and delete the leftover namespace (`kubectl delete ns crowdsec-ui`; it only held an empty PVC).

### Wave 3: pocketid chart (2027-01-01, claude)

Created `gitops/infra/pocketid` (wave 3, ns `pocketid`, `door: public`, chart `pocket-id` 2.3.1 from anza-labs, image `v2.19.3`, baseline enforce). Same features as `apps/pocketid`: sqlite on a 5Gi `longhorn` PVC (StatefulSet claim `pocketid-pocket-id-data-pocketid-pocket-id-0`, the name the restore script reserves), Europe/Brussels, `trustProxy`, analytics off, JSON logs, `internalAppUrl`, the `pocket-id-secret` SealedSecret (same ns and name as the old one, so the restored key decrypts it). Differences: Service is ClusterIP (the `.36` LoadBalancer is gone, docs 4/7), added resources and a partial securityContext (no `runAsNonRoot`, the image user is unverified), route moved to the public door with `crowdsec-bouncer` from `traefik-public`.
- **Restore-before-route:** the IngressRoute is behind `publicRoute.enabled`, default **false**. Apply the Longhorn restore first, check the data with `kubectl -n pocketid port-forward svc/pocketid-pocket-id 8080:80`, then set it to true in a later commit. Caveat: passkeys are bound to the host in `APP_URL`/`host` (`auth.home...`), so login only works on that name, not through the port-forward; the port-forward only proves the data (users/clients exist).
- `network-policies`: `pocketid` added to `enforcedNamespaces` with an allow policy (ingress 1411 from both Traefik doors only).
- Not verified: chart render and server dry run only. If the restore was not applied before the first sync, the PVC is provisioned empty and Pocket ID shows first-run setup (nothing is routed, so nobody can reach it).

### Deadlock: pocketid policy in wave 2 (2027-01-01, claude)

Adding `pocketid` to `network-policies` (wave 2) made that app OutOfSync: its `CiliumNetworkPolicy` needs namespace `pocketid`, which the wave 3 app creates. Wave 2 never finished, wave 3 never started, `root` stayed Progressing. Fix: `pocketid` removed from `enforcedNamespaces` (policy file kept). Rule: a namespace can only be enforced by a wave 2 policy if an app of wave 2 or earlier creates it; for wave 3/4 namespaces, enforce after the app exists (or move the policy into the app's own wave, which docs 4.1 forbids for workloads).

### pocketid crash: capabilities (2027-01-01, claude)

After the restore bound, the pod failed with `find: /app/data/...: Permission denied` and `su-exec: setgroups(1000): Operation not permitted`. Cause: my securityContext `drop: [ALL]`; the image entrypoint runs as root, chowns `/app/data` and drops to uid 1000 with su-exec. Fix: `add: [CHOWN, DAC_OVERRIDE, SETUID, SETGID]` (not verified on the cluster until pushed; if `find` still fails, FOWNER may also be needed). Same trap applies to other images with a root entrypoint: check the entrypoint before dropping ALL.

### Networking cutover edits (2027-01-01, claude)

Old cluster VMs are shut down (`.30`-`.37` free). Changed, not committed: Cilium LB-IPAM pool `.60-.70` -> `.30-.50`; `traefik-public` LB IP `.60` -> `.30`; `traefik-admin` `.61` -> `.31`; issuers `issuerName` `letsencrypt-staging` -> `letsencrypt-prod` (both wildcard Certificates re-issue). Outside git (owner): Cloudflare `*.adm.home` A record `.61` -> `.31`; router port-forward 443 stays -> `.30`; UniFi syslog target `.37` -> `.31`. Rollback: revert these four values (staging certs are not rate limited).
