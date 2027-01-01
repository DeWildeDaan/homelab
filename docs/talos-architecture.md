# Talos architecture (target state)

Status: **draft, started 2026-12-26; security review applied 2026-12-27 (section 11.4).** This is a living document. It describes where the cluster is going and
what must be true before each step. It is not the migration runbook (that comes later, replacing `setup.md`).

Legend: **[decided]** owner decision, **[verified]** checked against upstream docs on 2026-12-26,
**[proposed]** my recommendation, needs owner OK, **[open]** unknown / needs a check on real hardware.

---

## 0. Principles

1. **Security is the baseline, not a phase.** Every section below has a "Security" note. If a choice weakens
   security it is written down as an accepted risk with an owner, not silently taken. **[decided]**
2. **No data loss.** Old k3s VMs are powered off, never deleted, until the soak period ends. **[decided]**
3. **Everything declarative.** Hosts/VMs/Talos/bootstrap = OpenTofu. Everything inside the cluster = this repo via ArgoCD.
4. **Public repo.** Nothing in this repo may be useful to an attacker without a secret that lives outside it. The OpenTofu state is the one artefact that is **not** in this repo: it lives in a separate private repo (R1, decided 2026-12-27). The public repo still discloses topology, which apps are public and exact versions; accepted (R7).

## 1. Decisions at a glance

| Area | Decision | State |
|---|---|---|
| OS | Talos Linux, immutable, no SSH, API-only (mTLS) | decided |
| Provisioning | **OpenTofu** (not Terraform), providers: Proxmox + Talos + Helm/Kubernetes | decided |
| State | Local file, **OpenTofu-encrypted (AES-GCM), committed to a separate PRIVATE repo, never to this public one** | decided 2026-12-27, see risk R1 |
| Topology | 3 control-plane nodes that also run workloads, one Talos VIP | decided |
| VM layout | VirtIO SCSI (not "Single"), CPU `host`, 14 GB RAM (owner, 2026-12-27), ballooning off, ~30G OS disk + ~64G Longhorn data disk; firmware/machine type (OVMF+q35 or SeaBIOS+i440fx) chosen by the iGPU test | decided, firmware pending test |
| Boot/disk security | **No SecureBoot, no TPM, no Talos disk encryption** (accepted risk R2, section 3) | decided 2026-12-26 |
| iGPU | Map the Intel iGPU (HD Graphics 630) into the VMs **if feasible** | open, test on `c3` (section 5) |
| CNI | **Cilium**, native routing, kube-proxy replacement, replaces Flannel and MetalLB; WireGuard off at first (switchable later); default-deny from day one; Hubble on | decided |
| Addressing | Proxmox hosts `.11-.13`, Talos VMs reuse `.21-.23`, VIP `.20`, public door `.30`, admin door `.31`; per-app LoadBalancer IPs removed; rehearsal pool `.60-.70`, final pool `.30-.50` | decided |
| Ingress | **Two Traefik Deployments** (public `.30`, admin `.31`) + CrowdSec bouncer/AppSec; `sniStrict` on the public one | decided 2026-12-27 (6.5, 6.6) |
| Storage | NFS (`nfs-nas`) default, Longhorn for latency-sensitive data | decided |
| Secrets/backups | Sealed Secrets, Longhorn backups to NAS, DB dumps (as today) | decided |
| DNS | AdGuard removed, no local DNS server, no split DNS | decided |
| Admin surfaces | A separate admin Traefik on its own LAN-only IP (`192.168.4.31`), never port-forwarded; admin hostnames live under `*.adm.home.daandewilde.be` (one DNS-only wildcard record, own certificate); remote access via VPN | decided (sections 6.5, 6.6) |
| Bootstrap | OpenTofu installs Cilium + ArgoCD + one root ApplicationSet; ArgoCD then manages itself and the rest | decided |
| App layout | `infra` and `workloads` split, deployed in ordered waves with ApplicationSet **RollingSync** | decided (section 8) |
| Pod Security | `restricted` is the default target; enforced per app once it passes (section 9.2) | decided |
| Exposure | Port-forward 443 stays (a Cloudflare Tunnel would break the ToS for streaming); records are DNS-only | decided |
| etcd backup | **Deferred** (owner, 2026-12-26). Recovery = rebuild from Git, restore Longhorn volumes and DB dumps (section 9.3) | deferred |
| Talos version | Latest at the time the code is written | decided |
| Observability | None for now, and no alerting either, so detection is limited (accepted, R8; revisit later) | decided 2026-12-27 |
| Public / admin split | Admin door only: Vaultwarden admin, Longhorn, ArgoCD, CrowdSec UI, syslog, Hubble, and the arr stack except Jellyfin and Seerr. Everything else is public (6.3) | decided 2026-12-27 |
| Ownership | Namespaces and per-app network policies are created by the infra side (ApplicationSet / infra policy app), never by workload charts | decided 2026-12-27 (4.1, 8.2, 8.4) |
| Admission | PSA plus native ValidatingAdmissionPolicy for simple rules; Kyverno only where VAP cannot (`verifyImages`) | decided 2026-12-27 |
| Backups | Immutable NAS snapshots (already in place); no offsite copy (R4) | decided 2026-12-27 |

## 2. Provisioning with OpenTofu

### 2.1 Two stacks, not one
Provider configuration cannot reliably depend on values that do not exist yet at plan time (the kubeconfig
only exists after the cluster is up). So:

```
tofu/
  cluster/     # Proxmox VMs, Talos image, machine configs, bootstrap, kubeconfig/talosconfig outputs
  bootstrap/   # reads cluster outputs; Cilium, ArgoCD, root ApplicationSet
```

### 2.2 Encrypted state in a separate private repo **[verified syntax; location decided 2026-12-27]**
OpenTofu natively encrypts state and plan files (`aes_gcm` method, `pbkdf2` key provider, `enforced = true`).
The passphrase is supplied through the `TF_ENCRYPTION` environment variable (HCL/JSON that overrides the
`encryption {}` block), never through a file in the repo. The existing `.gitignore` already tracks
`terraform.tfstate` on the earlier plan (state inside this repo). **That was wrong (R1) and is fixed (2026-12-27):** this public repo ignores all state and plan files (`*.tfstate*`, `*.tfplan`) and `.githooks/pre-commit` rejects them; the private `homelab-state` repo no longer ignores state and its hook rejects any state file without `encrypted_data`. Enable with `git config core.hooksPath .githooks` (already set locally in both). It also ignores `.env`, `*.tfvars`, `.generated/` and `*.kubeconfig`.

Shape of what goes into `TF_ENCRYPTION` (kept outside the repo):

```hcl
key_provider "pbkdf2" "main" {
  passphrase    = "<long random passphrase>"
  key_length    = 32
  iterations    = 600000
  hash_function = "sha512"
  salt_length   = 32
}
method "aes_gcm" "main" { keys = key_provider.pbkdf2.main }
state { method = method.aes_gcm.main  enforced = true }
plan  { method = method.aes_gcm.main  enforced = true }
```

To verify on first run: that running without `TF_ENCRYPTION` fails instead of writing plaintext state.

**R1 (owner decision, revised 2026-12-27): the encrypted state lives in a separate PRIVATE repo, never in this public one.** The state contains the Talos
machine secrets (cluster CA, admin client certificate, etcd and secretbox keys) and the generated kubeconfig/talosconfig.
Decided: the state is not in this public repo, so nobody can clone it and attack the passphrase offline. Git history keeps every old version, so if the private repo is ever exposed, treat the exposure as permanent.
Security therefore equals passphrase strength plus access control on the private repo. Mitigations, **[proposed]** unless marked:
- Passphrase: at least 8 random diceware words or 25+ random characters, generated, never reused, stored in a
  password manager **outside the cluster** (Vaultwarden runs in the cluster, so it cannot hold the key that rebuilds it).
- Defence in depth so a leaked state is not enough: Talos API (50000) and kube-apiserver (6443) are never
  reachable from the internet (section 6), so stolen credentials need LAN access as well.
- Never let a plaintext state touch git: `enforced = true`, plus a pre-commit hook and CI check that fail if any
  committed `*.tfstate*` lacks `encrypted_data`, plus gitleaks in CI.
- Rotation plan: if the passphrase is ever exposed, treat the cluster PKI as compromised and rotate it (Talos secret rotation / rebuild).
- **[decided 2026-12-27]** The state lives in a separate private GitHub repo, cloned next to this one into a path that this repo's `.gitignore` ignores; the OpenTofu `local` backend `path` points into it. The mechanism is **[proposed]** (a submodule is the alternative). The pre-commit hook and gitleaks run in **both** repos. This public repo holds OpenTofu code only.

### 2.3 Proxmox access
A dedicated Proxmox API token with a custom role holding only the privileges the provider needs. The token lives in
`.env` / environment, never in state-visible variables where avoidable, never in the repo. **[decided]**
Provider facts **[verified]**: `bpg/proxmox` targets Proxmox VE 9.x and prefers API-token auth; some operations also need an `ssh` block (use a key, never a password). Raw PCI passthrough by device ID (`hostpci.id`) is **not compatible with an API token** and needs root credentials.
So the iGPU uses a **PCI resource mapping** (`proxmox_virtual_environment_hardware_mapping_pci`, fields `id`, `path`, `node`, `iommu_group`, `subsystem_id`) referenced by `hostpci.mapping`, which a token can use. The alternative, `ssh.root_ticket`, makes calls run as `root@pam` and bypasses the token's limits, so it is not used.
Not copied from the community starter repo (section 13): `insecure = true` in code and SSH password auth. **Deviation (owner, 2026-12-27):** the hosts present Let's Encrypt certificates for hostnames only (no IP SAN), and the owner wants to reach them by IP, so the admin PC sets `PROXMOX_VE_INSECURE=true` in its environment (never in code). Risk: a MITM on the LAN could capture the API token; accepted because the hosts are on an isolated VLAN. Revisit by using a hostname plus a hosts-file entry. The exact token privileges are determined at build time.

### 2.4 Talos
- Image built from Image Factory, pinned **by schematic ID and version**. The `siderolabs/talos` provider can create the schematic from code (`talos_image_factory_schematic`) **[verified]**, so there is no manual web step. **[proposed]**
- Version: the latest Talos (and its matching Kubernetes) at the moment the code is written. Pin it in code and let Renovate propose bumps. **[decided]** Image Factory lists **v1.15.0** as the latest stable on 2026-12-27; **everything marked [verified] in this document was checked against the Talos 1.14 docs**, so re-check the Talos-specific items (document kinds, `KubeNodeConfig`, `SecurityProfileConfig`, firewall) against 1.15 at build time. Set `talos_version` on the provider's `talos_machine_configuration` (recommended by its docs) so a provider upgrade does not change the config silently.
- Extensions in the schematic **[verified: all four exist in Image Factory, and the first three match Longhorn's Talos guide and the community starter]**: `siderolabs/qemu-guest-agent` (clean Proxmox shutdowns; enable the agent in Proxmox only if it is in the image), `siderolabs/iscsi-tools` and `siderolabs/util-linux-tools` (Longhorn), `siderolabs/i915` (Intel GPU kernel modules and firmware, section 5).
  Deliberately **not** included: `siderolabs/nfsd` (that is the NFS **server** kernel module; the starter repo includes it but we only mount NFS from the NAS), `intel-ucode` (microcode comes from the Proxmox host), `mei` and Intel audio/NPU extensions. Cryptsetup for Longhorn encryption: **[unverified]**, see 3.2.
- Control-plane scheduling: Talos taints control-plane nodes by default; to run workloads on them, delete the taint in the `KubeNodeConfig` document (`taints: {node-role.kubernetes.io/control-plane: {$patch: delete}}`) **[verified, 1.14 docs]**.
- Per-node static IP in the machine config (match the NIC by MAC with `deviceSelector.hardwareAddr`), `.21-.23`, gateway `192.168.4.1`. The provider accepts **multi-document patches** (`UserVolumeConfig`, `Layer2VIPConfig`, `NetworkRuleConfig`, ...) in `config_patches` **[verified]**.
- Machine config values: `cluster.network.cni.name: none`, `cluster.proxy.disabled: true`, `KubePrismConfig` left at its default (7445), explicit nameservers (section 7). **[proposed, standard Talos pattern, re-check at build]**
- VIP: `Layer2VIPConfig` (`name: 192.168.4.20`, `link: <the node's NIC name>`; the link must match exactly one existing link **[verified]**; read the real name with `talosctl get links`), control-plane nodes only, `192.168.4.20`. Nothing in this repo references `.20` (checked 2026-12-26). The router's DHCP pool is `.6-.254`, so `.20` (and `.21-.23`, `.30-.50`) must be excluded from the pool or reserved, otherwise a lease can collide. **[decided, router change needed]**

## 3. VM layout and disk encryption

Layout: VirtIO SCSI (not "VirtIO SCSI Single", it hangs the bootstrap, siderolabs/talos#11173), CPU type `host` (Talos needs x86-64-v2),
ballooning off, discard on, separate OS and Longhorn data disks, 14 GB RAM per VM (owner decision 2026-12-27; hosts have 16 GB, so only about 2 GB stay for Proxmox itself).
Firmware and machine type are chosen by the iGPU test (section 5): OVMF (UEFI) + q35 if passthrough works that way, otherwise SeaBIOS + i440fx. All three nodes use the same mode. Talos itself runs fine under SeaBIOS: the community starter repo (section 13) runs every Talos VM, including its GPU node, on `seabios` with the default machine type.
Disks: `scsi0` = OS (Talos installs to `/dev/sda`), `scsi1` = Longhorn data disk (`/dev/sdb`), both VirtIO SCSI, `cache=none`, `discard=on`.

### 3.1 No SecureBoot, no TPM, no disk encryption **[decided 2026-12-26, accepted risk R2]**
Considered and rejected: Talos LUKS2 on `STATE`/`EPHEMERAL` with a TPM-sealed key and SecureBoot (all documented and workable in Proxmox with a vTPM).
Why it was dropped: the only TPM available to a VM is a **virtual** one, whose state is a disk on the same Proxmox host. A thief of a mini PC gets the VM disk and the vTPM state together, and a `vzdump` on the NAS contains both.
So it protects almost nothing in this topology, while adding a failure mode (a node that cannot unlock must be wiped and rebuilt) and forcing UEFI, which conflicts with Intel's legacy iGPU passthrough.

**R2 (accepted risk, owner decision): node disks are unencrypted at rest.** Anyone with physical access to a Proxmox host can read everything on its VMs, including etcd (and therefore Kubernetes Secrets).
Mitigations: the hosts are in the owner's home; Sealed Secrets keep secrets out of Git; Longhorn backups on the NAS get encrypted later (below); Talos has no SSH or shell. Revisit if the hosts ever leave the home, or by encrypting the Proxmox host disks (needs an unlock at every host boot, so not now).
What stays: immutable Talos, mTLS API, ingress firewall (6.4), Cilium default-deny, PSA, admission policies.
R2 extends to the NAS: `vzdump` files contain unencrypted etcd and Secrets (including the Sealed Secrets private key). Restricting read access to the vzdump share to the Proxmox hosts and the owner is **[proposed]**, not yet answered by the owner. The NAS also takes immutable snapshots (owner, already in place).

### 3.2 Longhorn volume encryption (later)
Decided: restore plain first, encrypt later. What the docs say **[verified]**: Longhorn encryption uses `dm_crypt`, `cryptsetup` and Kubernetes Secrets, a StorageClass with `encrypted: "true"` and node-stage/publish/expand secret references (one global Secret or one per PVC), and **backups of encrypted volumes are encrypted too**.
Consequences: (1) a volume restored from today's unencrypted backups is unencrypted, so a later step copies each volume into a new encrypted one; (2) the key Secrets live in etcd, i.e. on the unencrypted node disks (R2), so the real benefit is that the **copies on the NAS** are encrypted; (3) the keys must be Sealed Secrets and backed up off-cluster, because losing them loses the volumes and their backups; (4) whether `cryptsetup` is available to Longhorn on Talos is **unverified**; (5) `scripts/gen-longhorn-restore.sh` needs an encrypted variant for those volumes.

### 3.3 Longhorn data disk on Talos **[verified, Longhorn docs for Talos 1.10+]**
`machine.disks` is deprecated; the data disk is a `UserVolumeConfig` named `longhorn` (mounted at `/var/mnt/longhorn`, disk chosen with a CEL `diskSelector`, `grow: false` or a `maxSize`). Longhorn's default data path is changed from `/var/lib/longhorn` to `/var/mnt/longhorn`, and the kubelet gets an `extraMounts` entry with source and destination `/var/mnt/longhorn`, type `bind`, options `bind`, `rshared`, `rw`.
A `VolumeConfig` that caps the Talos system volumes is recommended by Longhorn (it avoids tuning `storageReservedPercentageForDefaultDisk`). On Talos 1.8+ upgrades preserve the Longhorn path automatically. The Longhorn namespace needs `pod-security.kubernetes.io/enforce: privileged` (Talos applies `baseline` otherwise). **Corrected 2027-01-01 (Talos 1.15):** the kubelet `extraMounts` step above does NOT work any more. The base config already contains a `KubeletConfig` document (`.machine.kubelet` is "moved out" since 1.14) and adding a legacy `.machine.kubelet` block is rejected ("kubelet config is already set in v1alpha1 config"). `KubeletConfig` has no `extraMounts` field, and the 1.15 user-volume docs say a `UserVolumeConfig` mount at `/var/mnt/<name>` is "automatically propagated into the kubelet container". So only the `UserVolumeConfig` is needed (`tofu/cluster/modules/talos-cluster/main.tf`); whether Longhorn volumes then attach and mount correctly is **unverified**, a rehearsal gate. Implemented: `defaultSettings.defaultDataPath: /var/mnt/longhorn` and `enforce: privileged` in `gitops/infra/longhorn`. The node already mounts the data disk at `/var/mnt/longhorn` (xfs, 69 GB); the `VolumeConfig` cap is not needed because the data disk is a separate disk from the OS disk.
The starter repo still uses `/var/lib/longhorn` and `machine.disks` (the pre-1.10 recipe); we follow the current Longhorn guide instead.

## 4. Networking: Cilium

**Verified install shape for Talos** (Cilium docs, Talos section):

```
ipam.mode=kubernetes
kubeProxyReplacement=true
k8sServiceHost=localhost        # KubePrism
k8sServicePort=7445
cgroup.autoMount.enabled=false
cgroup.hostRoot=/sys/fs/cgroup
securityContext.capabilities.ciliumAgent={CHOWN,KILL,NET_ADMIN,NET_RAW,IPC_LOCK,SYS_ADMIN,SYS_RESOURCE,DAC_OVERRIDE,FOWNER,SETGID,SETUID}
securityContext.capabilities.cleanCiliumState={NET_ADMIN,SYS_ADMIN,SYS_RESOURCE}
bpf.hostLegacyRouting=true      # required: Talos host-DNS forwarding breaks with eBPF host routing
```

"All its advantages", and what each costs:

| Feature | Plan | Notes |
|---|---|---|
| Kube-proxy replacement | on | Talos: `cluster.proxy.disabled: true` |
| Replaces MetalLB | **LB-IPAM + L2 announcements** | Verified requirement: kube-proxy replacement on; raise `k8sClientRateLimit` qps/burst because L2 announcements use more API calls. Only two LoadBalancers remain: `.30` (public) and `.31` (admin); the per-app IPs (`.32`, `.33`, `.35`, `.36/.34`, `.37`) are removed. Rehearsal pool `192.168.4.60-70`, switched back to `.30-50` when the old cluster is gone. Set `externalTrafficPolicy: Local` on both Services so CrowdSec sees real client IPs (otherwise it sees node IPs). |
| Transparent encryption | WireGuard, `encryption.enabled=true`, `encryption.type=wireguard`, `encryption.nodeEncryption=true` | **Off at first, switchable later** (owner decision). Verified helm values. Nodes share one L2 VLAN, so the main benefit is against a rogue device on that VLAN. Needs the checksum/MTU load test before it is turned on. |
| Network policy | **default-deny from day one** + explicit allows (CiliumNetworkPolicy), see 4.1 | The main security win. Built in from the first app, not added later. |
| Routing | **native routing** (all nodes share one L2) | Decided. Avoids tunnel overhead and the VXLAN checksum bug. Values to add: `routingMode=native`, `ipv4NativeRoutingCIDR=<podCIDR>`, `autoDirectNodeRoutes=true` (check names against the chart at build time). Prove in rehearsal. |
| Hubble | **on** (relay + UI) | Needed to write and debug default-deny policies. The UI has no login of its own, so it is exposed only on the admin door (`hubble.home...` -> `.31`) behind OIDC. No metrics/dashboards (observability stays off). |
| Tetragon (runtime enforcement) | later | Powerful, but a separate component; revisit after the base is stable. |

Cross-check with the community starter's Cilium values (section 13): same `kubeProxyReplacement`, cgroup, capability and `ipam.mode=kubernetes` settings, L2 announcements and Hubble enabled. Differences, deliberate:
- It points `k8sServiceHost` at a control-plane IP; we use KubePrism (`localhost:7445`), which is what the Talos and Cilium docs recommend.
- It does not set `bpf.hostLegacyRouting`; the Cilium docs say DNS breaks on Talos 1.8+ without it, so we set it and test DNS in the rehearsal.
- The L2 announcement policy must list the real interface name pattern (the starter uses `eth.*`, `enp.*`, `ens.*`); use `talosctl get links` and match only the LAN NIC.
- The IP pool is a range (`blocks` with `start`/`stop`) rather than a CIDR: `.60-.70` first, `.30-.50` later. Check the exact CRD fields at build time.
- Not adopted: Cilium Gateway API (we keep Traefik), Maglev, XDP acceleration, `externalIPs`.

Flannel's `tx-checksum-ip-generic` workaround is not carried over; the rehearsal includes a cross-node throughput
and MTU test (native routing first, then with WireGuard on before it is ever enabled for real).

### 4.1 Network policy model (default-deny from day one) **[decided]**
- Cluster-wide baseline (`CiliumClusterwideNetworkPolicy`): default deny for ingress and egress, except DNS to kube-dns, and kubelet/health traffic Cilium needs.
- Ingress: each Traefik may reach only the pods of its own door (the public Traefik only public apps, the admin Traefik only admin apps, 6.6); everything else must be allowed by an explicit per-app policy.
- Egress compromise so users notice nothing: pods may reach the **internet** (everything except private ranges), but **not** RFC1918, link-local, the node IPs, the Proxmox hosts, the NAS (except where an app needs it) or the Kubernetes API. Apps that need the LAN (NAS, other namespaces) list it explicitly. This stops lateral movement without breaking apps that call external APIs. Per-app FQDN egress allowlists can follow later.
  **Implementation (decided 2026-12-27):** in Cilium, LAN hosts such as the NAS, router and Proxmox count as the `world` entity, so a `toEntities: world` rule would allow them. Write the internet rule as `toCIDRSet` `0.0.0.0/0` with `except` for RFC1918, link-local and the VIP/node ranges, and prove with Hubble in the rehearsal that a pod cannot reach Proxmox `:8006`, the router, `.20`, or a node's Talos API. The Kubernetes API is reached only through the `kube-apiserver` entity, only by pods that need it.
- Rollout with Hubble: run each app with policies in observation (Hubble drops) during the rehearsal, then enforce.
- **Policy ownership (decided 2026-12-27):** per-app `CiliumNetworkPolicy` objects are owned by the infra side (a policy app under `apps/infra/`, one directory per app), **not** by the workload's own chart. Network policies are allow-lists, so a chart that shipped its own policy could open its own cage (for example after a compromised Renovate update). The `workloads` AppProject therefore may not create `CiliumNetworkPolicy` or `CiliumClusterwideNetworkPolicy` (8.4). The diff-preview workflow still shows the policy changes because they are in the same repo. Cost: the policy is no longer next to the app.

## 5. Intel iGPU **[open: hardware looks fine, VM-mode test pending]**

Goal: hardware transcoding (Jellyfin QSV/VAAPI) and possibly Immich ML/OpenVINO inside the Talos VMs.

**Hardware check on pve3 (2026-12-26):** `Intel HD Graphics 630` (Kaby Lake, 7th gen) on a 200-series (H270) chipset. VT-d is enabled and active (`DMAR: Intel(R) Virtualization Technology for Directed I/O`, interrupt remapping on),
and the iGPU `0000:00:02.0` is **alone in IOMMU group 0**, the clean case for passthrough. `swtpm` is installed but no longer needed (3.1). pve1 and pve2 are the same hardware per the owner.

What is known and unknown:
- GVT-g (sharing the iGPU with the host) existed for this generation; I only found a 2022 guide ([3os.org](https://3os.org/infrastructure/proxmox/gpu-passthrough/igpu-split-passthrough/)) and no confirmation for Proxmox 9.1 (kernel 6.14+). I understand it to be deprecated upstream, **unverified**, so it is not the plan.
- Image Factory lists `siderolabs/i915` as a core extension ("Intel GPU microcode binaries and kernel modules") **[verified]**. The community starter repo's GPU worker is an **Nvidia** card, not Intel, but it passes the card through to a Talos VM on **SeaBIOS** ("SeaBIOS works fine for GPU; configure passthrough in the Proxmox UI"), which is evidence that the legacy mode is workable. The Kueber article (below) is the Intel evidence.
- Plan: **full passthrough** of the whole iGPU to the VM on each host. The Proxmox host loses its console (fine, headless) and only one VM per host can use it.
- Intel "legacy" IGD passthrough usually wants i440fx + SeaBIOS (**unverified** for this setup), but the report above uses `pcie=1`/q35. Both modes stay open; SecureBoot/TPM were dropped (3.1), so nothing forces either.
- **Third-party report that it works ([Johannes Kueber, 2025-10-11](https://johanneskueber.com/posts/2025-10-11-proxmox-passthrough-talos/)):** Proxmox to Talos with an Intel iGPU (an Intel NUC 12, Alder Lake, not Kaby Lake). Host: `intel_iommu=on iommu=pt video=efifb:off` on the kernel command line, `vfio`, `vfio_iommu_type1`, `vfio_pci` loaded at boot, the iGPU bound to `vfio-pci` by vendor:device ID with `disable_vga=1`, initramfs rebuilt, host rebooted. VM: `hostpci0: <pci-id>,pcie=1,x-vga=1`.
  Talos image: `siderolabs/i915` and `siderolabs/intel-ucode`. Kubernetes: the Intel GPU device plugin as a DaemonSet; workloads request `gpu.intel.com/i915: 1` and need not be privileged. Verified in a pod with `vainfo` (iHD driver, H.264/HEVC/VP9/AV1 profiles). Source is one blog post, so treat it as a recipe to test, not a guarantee.
  What the article does not say: Proxmox version, BIOS (OVMF vs SeaBIOS) and machine type, and it uses a different iGPU generation. `pcie=1` implies q35, so it likely works with UEFI/q35, which would remove the i440fx concern; **to confirm on `c3`**. `vfio_virqfd` is merged into `vfio` on newer kernels, so skip it on Proxmox 9.
- Extensions for the schematic (from that report, to re-check at build): `siderolabs/i915`; `intel-ucode` is not needed in a VM (see 2.4).
- With one iGPU per node, GPU pods must be scheduled only on nodes that advertise the device (device plugin resource).

Proxmox side in code: a PCI resource mapping for `0000:00:02.0` per host plus `hostpci { mapping = ... }` on the VM (2.3); `pcie = true` needs the q35 machine type **[verified]**.

Security note: passthrough extends the VM's trust boundary to a DMA-capable device. It relies on IOMMU enforcement, and only the pods that need `/dev/dri` get it (namespace-scoped PSA exception, not cluster-wide).

Decision gate, on `c3`'s host, in order: (1) passthrough to a plain Linux VM works and `/dev/dri/renderD128` exists; try OVMF+q35 first, then SeaBIOS+i440fx legacy mode and note which works;
(2) the same mode with the Talos image, with the i915 extension, and a VA-API test pod; (3) repeat on the other hosts. If it fails, the iGPU is dropped and the VMs use the default UEFI/q35 layout.

## 6. Exposure, ingress and node firewall

### 6.1 What is true today
The README says "internal-only", but Traefik and the CrowdSec middleware trust Cloudflare's IP ranges, so
traffic reaches the cluster via Cloudflare. Owner confirmed (2026-12-26): the Cloudflare wildcard points at the
router, which forwards to the cluster, so **every Traefik IngressRoute is on the public internet today**.
Facts from the owner (2026-12-26): Cloudflare forwards `*.home.daandewilde.be` as a **DNS-only** record (a CNAME to `publicip.daandewilde.be`, kept current by the UniFi router's DDNS); the router forwards **443 and 80**; there is no IPv6 in the homelab VLAN.
So **Cloudflare is not in the traffic path**: clients connect straight to your home IP. There is no Cloudflare WAF or DDoS shield, and CrowdSec + AppSec is the only application-level protection. The Cloudflare IP ranges that Traefik and the CrowdSec middleware trust are therefore unused today; remove them in the new config unless a hostname is later proxied.

### 6.2 Ingress (kept)
Traefik + CrowdSec bouncer (stream mode) + AppSec WAF, wildcard cert from cert-manager (Cloudflare DNS-01),
Pocket ID OIDC middlewares. Traefik moves from the k3s `HelmChartConfig` to its own chart under `apps/`.

### 6.3 Hardening for a public edge **[proposed]**
- Port-forward stays (owner decision: tunnelling streaming traffic through Cloudflare breaks their terms). Records are DNS-only, so "only Cloudflare may connect" and Authenticated Origin Pulls do not apply.
  Optional, per hostname: a proxied (orange cloud) record for non-streaming apps hides the origin IP and adds DDoS/WAF; only worth it for apps that never serve large media or uploads. **[open]**
- Port 80: Traefik's `web` entrypoint only redirects to HTTPS and certificates use DNS-01, so port 80 is not needed. Port 80 forward is removed; HSTS covers HTTPS-only clients. **[decided]**
- Router (owner confirms 2026-12-27: already in place): only 443 forwarded to `.30`, UPnP off, IDS/IPS on, geo restriction where applicable. Re-check after the cutover moves the pool from `.60-.70` to `.30-.50`.
- Security headers + rate-limit middlewares on every route; TLS 1.2+ only; HSTS.
- Every IngressRoute must carry `crowdsec-bouncer`. A native ValidatingAdmissionPolicy enforces this so a forgotten middleware fails admission.
- CrowdSec behaviour: the owner states the bouncer default is **fail-closed** (a CrowdSec outage then takes the public door down); confirm in the rehearsal. Because there is no split DNS, LAN clients reach public apps by hairpin NAT and CrowdSec may see only the router IP; the LAN and router IP must be in the CrowdSec allowlist (owner believes it already is; confirm), otherwise one ban locks out the whole LAN.
- **Admin surfaces are not public**: see 6.5. **[decided]**
- **Public / admin set (owner, 2026-12-27).** Admin door only: Vaultwarden `/admin`, Longhorn UI, ArgoCD, CrowdSec UI, syslog, Hubble UI, and the arr stack **except Jellyfin and Seerr** (sonarr, radarr, prowlarr, bazarr, qbittorrent, flaresolverr, maintainerr). **Public**: everything else, namely homepage, Pocket ID, Jellyfin, Seerr, Immich, Paperless, Vaultwarden (vault only), bentopdf and printcost. Immich, Paperless and Vaultwarden are public by deliberate owner choice (the reviewer flagged that a pre-auth bug in Paperless exposes documents); the compensating controls are CrowdSec/AppSec, per-app network policies, and restore-before-route (8.3). The set is recorded as `door: public|admin` per app in `app.yaml` (8.2).
- Pocket ID (public; public apps redirect to it for sign-in) is a single point of failure for every `pocket-id-users/admins` route, so it gets the strictest policy and a tested restore.

### 6.4 Node firewall **[verified]**
Talos ingress firewall: `NetworkDefaultActionConfig` with `ingress: block` plus `NetworkRuleConfig` allowing only:
Talos API 50000 and kube-apiserver 6443 only from the admin PC, the VPN range and the nodes (**not** the whole LAN, so the NAS and any other VLAN device cannot reach them; decided 2026-12-27, see 9.5), etcd 2379-2380 and kubelet 10250 between
nodes, Cilium ports between nodes (health 4240, Hubble relay 4245, WireGuard UDP 51871 only once enabled), Talos trustd 50001 between nodes (confirm the full port list against the Talos networking docs at build time; it was not re-verified here). Port 80 is closed (6.3); 443 and the admin entrypoint port depend on the open question below. Always apply with
`talosctl apply-config --mode=try` so a mistake reverts. In block mode, ICMP is rate-limited and pod/service
subnets are allowed.
**Unverified:** whether the Talos ingress firewall sees traffic to the LoadBalancer IPs `.30`/`.31` (Cilium's eBPF may handle it before the host firewall) or needs explicit 443 rules. Rehearsal gate: test with default-block before opening anything.

### 6.5 Two doors: public entrypoint and admin entrypoint **[decided]**
Today there is one door: router forwards 443 to Traefik on `.30`, and Traefik picks the route by hostname, so
anyone who sends `Host: argocd.home...` to the public IP reaches ArgoCD. New design:

| | Public door | Admin door |
|---|---|---|
| Traefik | public Deployment (`traefik-public`), entrypoint `websecure` | **separate admin Deployment** (`traefik-admin`): own Service, ServiceAccount, certificate, ingress class and network policy (6.6) |
| LB IP (Cilium LB-IPAM + L2) | `192.168.4.30` | `192.168.4.31` (freed by AdGuard) |
| Router port-forward | yes (443) | **never** |
| Routes | the public set (6.3) | argocd, longhorn, crowdsec UI, syslog, Vaultwarden admin, Hubble UI, the arr stack except Jellyfin/Seerr, Traefik dashboard (if ever enabled) |

A request for an admin hostname at the public door finds no route and gets a 404. The protection is the network
(`192.168.4.x` is not routable from the internet), so a Traefik, middleware or OIDC bug cannot expose these pages.
Pocket ID OIDC with passkeys and the CrowdSec middleware stay on top as additional layers.

DNS (no DNS server needed): **one** explicit Cloudflare wildcard record for the admin subtree overrides the `*.home` wildcard, **DNS-only (not proxied)**, because a
proxied record cannot point at a private IP:

```
*.adm.home.daandewilde.be             A 192.168.4.31
```

Admin hostnames follow `<app>.adm.home.daandewilde.be` (`argocd.adm.home...`, `longhorn.adm.home...`, `crowdsec.adm.home...`, `syslog.adm.home...`, `vaultwarden-admin.adm.home...`, `hubble.adm.home...`, and the admin arr apps). A `*.home` wildcard certificate does **not** cover a name two labels deep, so the admin door gets its **own** certificate for `*.adm.home.daandewilde.be` (cert-manager, DNS-01 against Cloudflare as today), served only by the admin Traefik. The public Traefik never holds the admin key, and the public key cannot impersonate an admin host. Nothing here needs a DNS server: the `*.adm.home` record is the closest match for every name under `adm.home`, so it wins over the `*.home` wildcard. Consequences:
- Vaultwarden's normal vault stays on the public door; only `/admin` moves, to its own hostname, because DNS cannot split one hostname by path.
- From outside the LAN these pages are unreachable. Remote management uses the VPN already configured on the router. `kubectl`/`talosctl` are LAN-only already.
- Syslog (UniFi sends UDP/TCP 514 today to `.37`): the per-app LoadBalancer IPs are being removed, so syslog ingestion needs a non-HTTP listener. Proposal: a Traefik UDP/TCP entrypoint on the admin IP `.31`, LAN-only. UniFi currently sends to `192.168.4.37`; it is repointed to `.31` after cutover, and a gap in syslog during the migration is accepted. **[decided]**
- Public DNS shows only the wildcard `*.adm.home` pointing at `192.168.4.31` (certificate transparency logs show only the wildcard name), so the individual admin tool names are no longer published. Accepted: it is not routable. Owner confirms DNS-rebind protection is already handled (private answers in public DNS work on the LAN and the VPN).
- Moving admin hosts from `*.home` to `*.adm.home` changes their OIDC redirect URIs (ArgoCD, Hubble, others) and bookmarks; update the Pocket ID clients at cutover.
- Enforce it: a ValidatingAdmissionPolicy (CEL) rejects any IngressRoute whose Traefik ingress class (one class per Traefik instance, **[verify]** the annotation/`ingressClass` mechanism of the CRD provider) does not match its host (`*.adm.home` means admin class, anything else means public class), so a copy-paste cannot expose an admin route.

### 6.6 Containing the public Traefik **[decided 2026-12-27]**
The public Traefik is the one pod the whole internet talks to. If a bug in it is exploited, the attacker gets what the pod has. Four measures, none of which needs a DNS server or changes the no-local-DNS design:
1. **`sniStrict: true`** in the default TLS options of the public Traefik. A client connecting by IP or with an unknown name gets a handshake failure instead of a certificate. LAN clients use hostnames (hairpin) and are not affected. Test with `curl --resolve host:443:IP`, which still sends the SNI; `curl https://192.168.4.30` is expected to fail.
2. **Separate admin certificate** (6.5): the public Traefik holds only the `*.home` wildcard.
3. **Two Traefik Deployments** (`traefik-public` on `.30`, `traefik-admin` on `.31`, plus the syslog UDP/TCP listener on the admin one), each with its own ServiceAccount and ingress class. Both are LoadBalancer Services through Cilium LB-IPAM and L2 announcements, which already supports two IPs. Each instance loads only CRs labelled for its door (`providers.kubernetesCRD.labelSelector=homelab.io/door=<door>`); **every Traefik CR (IngressRoute, Middleware, TLSStore, TLSOption) must carry that label** (to be enforced by the admission policy). Found 2027-01-01: without it both instances see both `default` TLSStores/TLSOptions, reject them as a collision and serve Traefik's built-in certificate with `sniStrict` off. RBAC is still cluster-wide for CRs (a public Traefik could read admin Secrets by RBAC) **[verify]**.
4. **Egress allow-list for the public Traefik** (Cilium policy): only the public apps' namespaces, kube-dns, the CrowdSec LAPI and the Pocket ID forward-auth endpoint; nothing toward admin namespaces, the LAN or the internet. **[verify]** whether the CrowdSec bouncer plugin is downloaded at Traefik startup; if so, ship it as a `localPlugin` (or allow that single egress at startup) so the allow-list does not break the pod.
Both Traefiks are deployed in wave 0 (8.3), with the CRDs in their own `traefik-crds` app.

## 7. DNS

AdGuard is removed; its pinned IP `192.168.4.31` is reused for the admin entrypoint (6.5). There is no DNS server and no
split DNS: public names resolve to the public records, and the admin names are one explicit wildcard Cloudflare record (`*.adm.home`) pointing
at the private admin IP. Consequences to handle:
- Public names resolve to your public IP, so LAN clients reach public apps through the router (hairpin). Works only if the router supports NAT loopback. Check on the first rehearsal. **[open]**
- The old nodes use `nameservers: 192.168.4.31, 1.1.1.1` (netplan, verified 2026-12-26): AdGuard is still the primary resolver on the **old** VMs. This does not matter once they are off; the new `.31` is the admin door, not a DNS server.
- `publicip.daandewilde.be` must have no AAAA record (no IPv6 in the VLAN); check once.
- Talos gets explicit nameservers in machine config, so nothing depends on whatever the old VMs used.
  AdGuard is not handed out by DHCP any more (owner, 2026-12-26).
- Talos nameservers: pick resolvers with TLS support later (e.g. 1.1.1.1 / 9.9.9.9); plain DNS to the router is also an option.
- cert-manager keeps DNS-01 against Cloudflare, so certificates do not depend on any internal DNS. Two certificates: `*.home` (public Traefik) and `*.adm.home` (admin Traefik). The Cloudflare token stays zone-wide (R5, the CNAME-delegation alternative was declined). Rehearsals use the Let's Encrypt **staging** issuer, so repeated rebuilds do not hit the duplicate-certificate rate limit.

## 8. GitOps bootstrap and waves

### 8.1 Bootstrap order
1. `tofu/cluster`: VMs, Talos config, bootstrap, kubeconfig. Nodes are NotReady until a CNI exists.
2. `tofu/bootstrap`: Helm-install **Cilium** (required for nodes to become Ready), then **ArgoCD**, then one root
   Application/ApplicationSet pointing at this repo.
3. ArgoCD takes over: it syncs `apps/infra/cilium` and `apps/infra/argocd` (same values as tofu used) and then everything else.
4. **Hand-off (decided 2027-01-01):** the Cilium, ArgoCD and `root` `helm_release` resources use `lifecycle { ignore_changes = all }` and stay in tofu state. Tofu installs a minimal Cilium and ArgoCD once (`tofu/bootstrap/values/`); the full definitions live in `gitops/infra/{cilium,argocd}` and ArgoCD applies them over the same releases.

### 8.2 Layout **[proposed]**
```
gitops/             # (was `apps/`: the k3s-era `apps/` folder is left untouched until cutover)
  root/             # ApplicationSet, AppProjects, ArgoCD self-management (applied by tofu/bootstrap's root Application)
  infra/<name>/       # platform: cilium, argocd, sealed-secrets, cert-manager, longhorn, nfs-storage,
                      #           kyverno, traefik, crowdsec, cnpg, redis-operator, ...
  workloads/<name>/   # user-facing: immich, paperless, servarr, vaultwarden, ...
```
A small `app.yaml` per app (name, namespace, wave, project, `door: public|admin`, Pod Security level) read by the ApplicationSet
git *files* generator. This replaces name-from-directory guessing and lets each app declare its namespace PSA labels.
**Namespaces are created by the ApplicationSet** from `app.yaml` (`CreateNamespace=true` with `managedNamespaceMetadata` for the PSA labels), never by a workload chart (8.4). Per-app network policies live in an infra-owned policy app (4.1).

### 8.3 Waves **[decided: RollingSync accepted]**
Sync waves only order resources *inside* one Application. They do not order separate Applications created by an
ApplicationSet. The mechanism that does is **Progressive Syncs (`RollingSync`)**: Applications are grouped by label, every Application in a step must be
Healthy before the next step starts. Verified facts and their cost:
- Must be enabled on the ApplicationSet controller (`applicationsetcontroller.enable.progressive.syncs: "true"`).
- RollingSync forces auto-sync **off** on generated Applications; the controller triggers syncs itself and still
  reacts to OutOfSync drift. Prune then follows `syncPolicy.manualDefaults.prune`. Re-verify self-heal behaviour in the rehearsal.
- An Application not matched by any step is never synced automatically. Every app needs a `wave` label.
- ArgoCD syncing its own Deployment inside a rolling step is a hazard, so the `argocd` app stays outside the AppSet and is owned by the root Application. **[proposed]**

Proposed waves:

| Wave | Contents |
|---|---|
| 0 foundation + edge | cilium, sealed-secrets, cert-manager, traefik-crds, traefik-public, traefik-admin. The doors come up first: every UI and OIDC login path (ArgoCD, Hubble, Longhorn) goes through them. Traefik starts on its default certificate and picks up the wildcards once wave 1 issues them. |
| 1 storage + issuers | longhorn, nfs-storage, cert-manager issuers/wildcards (`*.home` in `traefik-public`, `*.adm.home` in `traefik-admin`) |
| 2 policies + security | infra-owned network policies (default-deny plus per-app allows, 4.1), admission policies (ValidatingAdmissionPolicy; Kyverno only for what VAP cannot do, e.g. `verifyImages`, with its own namespace excluded so a down Kyverno cannot block its own recovery), crowdsec (the bouncer is fail-closed, so the LAPI must be up before any route is used), cnpg, redis-operator |
| 3 identity | pocketid (admin door only until its data is restored, see restore-before-route below). Needs storage (wave 1), Traefik (0) and crowdsec (2). |
| 4 workloads | everything in `gitops/workloads`. A stuck app here blocks no other wave. |

Order rationale (2027-01-01): waves only order *syncing* of apps in the ApplicationSet. ArgoCD itself is outside it (root Application), so its UI login depends at runtime on the whole chain Traefik admin, crowdsec, storage, Pocket ID (waves 0 to 3) and on the restored Sealed Secrets key. Until wave 3 is Healthy there is no OIDC login: use `kubectl` (break-glass, 8.4), or keep `admin.enabled: true` during the migration and turn it off in git afterwards. cert-manager needs the Cloudflare token from a SealedSecret (same wave, SealedSecret is applied as soon as its controller runs). Two Traefik releases cannot both own the CRDs, so `traefik-crds` is its own app and the two doors set `skipCrds: true` in `app.yaml`. The network policy app comes after storage so it cannot block Longhorn's start, and before identity and workloads.

Stateful apps that need a Longhorn restore stay excluded until their restored PV exists (restore script
`scripts/gen-longhorn-restore.sh`, DB imports from `dump-dbs.sh` output).

**Restore-before-route (decided 2026-12-27).** A fresh install of Pocket ID, Jellyfin, Immich, Vaultwarden and similar apps offers a first-run setup in which whoever connects first becomes admin **[verify per app]**. With the public door live that is a takeover race. Rule: no public IngressRoute exists for an app until its data is restored and the first-run state is gone. Apps with first-run setup are brought up on the admin door (or with no route) first; Pocket ID is therefore restored before it is exposed, and the public IngressRoute is added in a later commit.

### 8.4 ArgoCD security **[verified features]**
- Separate AppProjects `infra` and `workloads` instead of `default`. Namespaced resources are allowed by default;
  **cluster-scoped resources are denied unless whitelisted**, so `workloads` gets **no cluster-scoped kinds at all** (not even `Namespace`: a chart that can create a namespace can label it `enforce: privileged`; namespaces come from the ApplicationSet, 8.2), blacklists `CiliumNetworkPolicy` and `CiliumClusterwideNetworkPolicy` (policy ownership, 4.1), and `sourceRepos`/`destinations` are pinned to this repo and this cluster.
- **Commit signature verification.** ArgoCD can refuse to deploy unsigned commits. In ArgoCD 3.5+ this is
  `sourceIntegrity.git.policies` with GPG keys (older: `signatureKeys`; the two cannot be mixed). The cluster runs ArgoCD 3.6.7, so `sourceIntegrity` is available **[verified]**.
  See 9.1 for what signature checks do and do not protect against when Renovate auto-merges.
- `admin.enabled: false` (already), OIDC only, RBAC mapped to Pocket ID groups.
- **Break-glass (decided 2026-12-27):** ArgoCD logs in through Pocket ID, which runs on the cluster being recovered. If either is down, use `kubectl`/`talosctl` directly with the credentials from the state (9.5). Document the exact steps in the runbook that replaces `setup.md`.

## 9. Security baseline by layer

| Layer | Measure | State |
|---|---|---|
| Hardware/host | Proxmox 9.1.9 patched, **2FA (not enabled today)**, a dedicated least-privilege API token for OpenTofu (none today), Proxmox datacenter firewall, default-deny inbound, 8006/22 only from the admin PC and the router VPN range (checklist in 9.4), a vzdump schedule. No separate VLAN: the homelab already has its own isolated VLAN and the hosts have no management ports | decided: no VLAN; rest proposed |
| Boot/disk | No SecureBoot/TPM/disk encryption (accepted risk R2, 3.1); Longhorn backups encrypted later (3.2) | decided |
| OS | Talos: no SSH, no shell, mTLS API, immutable | verified |
| Node network | Talos ingress firewall default-block | verified |
| Kubernetes API | reachable from LAN/mgmt only; Talos defaults **[verified]**: anonymous auth off, RBAC always on, Metadata-level audit policy, secrets encrypted at rest with a `secretbox` key created at cluster creation, mTLS to etcd, profiling off, scheduler/controller-manager bound to localhost | decided (defaults) |
| Pod network | Cilium default-deny from day one; WireGuard available but off at first | decided |
| Admission | PSA `restricted` as the target, rolled out per app (9.2); documented exceptions (Longhorn privileged, qBittorrent/Gluetun NET_ADMIN, CrowdSec hostPath `/var/log`); native ValidatingAdmissionPolicy for simple rules, Kyverno only where VAP cannot; namespaces only from the ApplicationSet | decided |
| Supply chain | Pin images by digest and block `latest` (**no exceptions**, printcost included), Renovate cooldowns and required checks (9.1), `verifyImages` only where upstream signs | decided (Renovate config applied later) |
| GitOps | AppProjects (`workloads`: no cluster-scoped kinds, no network policies), signed commits, protected `main`, required status checks; no required human review (solo maintainer, R6) | verified features |
| CI | `argocd-diff-preview` job runs on **GitHub-hosted runners** (owner, 2026-12-27) with a container and the Docker socket on PR code. Still required: `pull_request` trigger only (never `pull_request_target`), approval required for outside contributors, pin actions by SHA, no secrets, `pull-requests: write` only. Never move it to a self-hosted runner on the LAN | decided; job review still to be done before cutover |
| Secrets | Sealed Secrets (unchanged), controller key backed up off-cluster (owner: done; restore tested in the rehearsal), rotate all credentials after cutover | decided / owner done |
| Edge | Direct port-forward (DNS-only records), CrowdSec + AppSec (fail-closed), headers, rate limits, `externalTrafficPolicy: Local`, `sniStrict`, two Traefiks and a separate admin certificate (6.5, 6.6), admin UIs on a LAN-only door, port 80 closed; router hardening already in place (6.3) | decided 2026-12-27, rest proposed |
| State | OpenTofu encryption `enforced`, state in a separate private repo, hook + gitleaks in both repos, see R1 | decided |
| Backups | Immutable NAS snapshots (existing); no offsite copy (R4) | decided 2026-12-27 |

### 9.1 Renovate, auto-merge and signed commits **[decided; not yet applied to `renovate.json`]**
The risk is a compromised upstream release being auto-merged and deployed within minutes. The cheap, effective defences do not need a human per update:
1. **Release-age cooldown:** `minimumReleaseAge` (for example 3 days for workloads, 7 days for `apps/infra`). Most poisoned releases are detected and pulled within days.
2. **Pin by digest** (`pinDigests`), so a tag cannot be silently re-pointed; an admission policy blocks `latest` and unpinned images.
3. **Required checks before auto-merge:** `argocd-diff-preview` renders, helm lint, and optionally a Trivy scan that fails on new CRITICAL CVEs.
4. **Tiers:** workloads patch/minor/digest auto-merge after the cooldown and green checks; `apps/infra` auto-merges patch/digest only (longer cooldown), while infra minor/major arrive as one grouped weekly PR you review. Majors of anything always need review.
5. **Ordered rollout limits the damage:** RollingSync halts at the first unhealthy wave; daily Longhorn backups give a data rollback.
6. **Signed commits:** GitHub signs merge/squash commits with its own key, so Renovate-merged commits are signed. ArgoCD would trust your key and GitHub's key. Honest limit: this proves a change went through GitHub's merge, not that a human approved it. The real controls are branch protection (PR required, checks required, no force-push, applies to admins), 2FA/passkeys on the GitHub account, and a least-privilege PAT. Direct pushes with a stolen SSH key or token are what the signature check stops.

Owner decisions (2026-12-26): keep Renovate fully automatic so everything stays as current as possible; the cooldowns, digest pinning, required checks, auto-merge tiers
and the weekly grouped infra PR above are all accepted; signed commits accepted. **`renovate.json` is deliberately not changed yet**; this section is the target.
Owner decision (2026-12-27): no extra review gate for the control-plane components (ArgoCD, Kyverno, Cilium, Sealed Secrets, cert-manager, Traefik); the tiers above stay as documented. A compromised release of one of them that passes the cooldown and checks would be deployed unreviewed, which is accepted as R6.
Update 2026-12-27: the printcost exception is **removed**. `ghcr.io/dewildedaan/printcost` is pinned by tag and digest like every other image and Renovate proposes bumps, so `latest` plus `imagePullPolicy: Always` can no longer deploy a new image without a commit. The policy that blocks `latest` and unpinned images has no exceptions.

### 9.2 Pod Security rollout (`restricted`)
Inventory of the live cluster (2026-12-26, `docs/workload-inventory.md`): of 88 containers only 19 already satisfy the restricted
checks (`allowPrivilegeEscalation: false`, run as non-root, drop ALL, seccomp profile). 63 do not drop capabilities, 57 allow privilege escalation, 65 do not set runAsNonRoot, 69 set no seccomp profile.
So "restricted by default" cannot be switched on at once without breaking apps. Rollout: every namespace gets `pod-security.kubernetes.io/warn=restricted` and `audit=restricted` from day one;
`enforce=restricted` is added per app as its chart gets a `securityContext` that passes; until then the namespace enforces `baseline`. Exceptions (privileged, hostPath, NET_ADMIN) are listed per namespace in the app's `app.yaml`.
Talos already enforces `baseline` and sets **`restricted` for audit and warn** cluster-wide by default **[verified]**, so the audit/warn half needs no work; only the per-namespace `enforce=restricted` labels and the Longhorn `privileged` label are ours. Do not copy the starter's cluster-wide settings blindly: it adds `bind-address: 0.0.0.0` on the scheduler and controller-manager for metrics, which we do not need (no observability) and which widens exposure.

### 9.3 etcd backup **[deferred by owner on 2026-12-26]**
No etcd backup in the first version. Consequence: if all etcd data is lost, the cluster is rebuilt from OpenTofu + Git and the
data is restored from Longhorn backups and DB dumps; anything that exists only in etcd and not in Git (for example Secrets created by hand, cert-manager issued certificates) is lost or re-issued. Revisit after the cutover soak.
What is known when it is picked up again:
`talosctl etcd snapshot <file>` takes a consistent snapshot from any healthy control-plane node, and restore is
`talosctl bootstrap --recover-from=<file>` **[verified]**. If etcd has lost quorum, `talosctl cp /var/lib/etcd/member/snap/db` copies a possibly inconsistent database and needs `--recover-skip-hash-check`.
Plan: a scheduled job takes a snapshot, encrypts it (age, key kept outside the cluster) and writes it to the NAS. How the job authenticates to the Talos API (a Talos service account role for etcd backup, or the community `talos-backup` tool, which targets S3) is **unverified**; decide when the code is written.
A restore also needs the Talos machine secrets, which are in the encrypted OpenTofu state, so the passphrase is part of the recovery path.

### 9.4 Proxmox firewall checklist **[decided 2026-12-27; steps proposed, verify against the Proxmox docs for the installed version]**
Why it matters: the Proxmox hosts, the Talos VMs and the NAS share one L2 segment, and Cilium policies only constrain pods. After an escape onto a node, an attacker acts as that node and can talk to Proxmox `:8006` and `:22` directly, with no router in between. Proxmox root means every VM disk, including etcd. The Proxmox firewall is the only barrier on that path.
Steps, in order:
1. Datacenter, Firewall, IPSet: create an IPSet named `management` holding the admin PC and the router VPN range. (A `management` IPSet is a special name Proxmox uses for management access instead of the auto-detected local network; **[verify]**. Without it Proxmox allows 8006/22 from the whole local subnet by default.)
2. Datacenter rules: allow TCP 8006 and 22 from `management`; allow all traffic between the three host IPs (`.11-.13`), which covers cluster, corosync, SSH and migration traffic if the hosts are clustered; allow ICMP. Output policy stays ACCEPT (hosts need NFS to the NAS and DNS, NTP, updates).
3. Before enabling anything, schedule an automatic rollback: `systemd-run --on-active=10m pve-firewall stop`. **This matters because the iGPU passthrough takes the host's console (section 5)**, so a lockout cannot be fixed at a monitor on that host.
4. Enable the firewall at datacenter level, set the input policy to DROP, and enable it per node. VM firewalls stay off, so Talos VM traffic (including to the NAS) is unaffected.
5. Verify: the admin PC and a VPN client reach 8006 and 22; from a Talos VM or any other LAN host `nc -zv 192.168.4.11 8006` fails; OpenTofu (which runs from the admin PC) still reaches the API. Cancel the rollback timer only after this passes (`systemctl stop` the transient timer).
6. Repeat on all three hosts; record the final ruleset in the runbook.

### 9.5 Admin credentials and Talos/Kubernetes API access **[decided 2026-12-27]**
- Talos API (50000) and kube-apiserver (6443, including the VIP `.20`) accept connections only from the admin PC, the VPN range and the nodes (6.4).
- **[proposed detail]** Day-to-day use a `talosconfig` with a reduced role (for example `os:reader`) instead of `os:admin`, and keep the permanent admin `talosconfig`/kubeconfig that come out of the state for rebuilds, upgrades and break-glass (8.4) only.

## 10. Known Talos-specific repo changes (from the current k3s config)

- `apps/traefik`: a chart replacing the k3s `HelmChartConfig`, deployed **twice** (`traefik-public`, `traefik-admin`; 6.6).
- `apps/trivy`: disable the node collector (hostPaths under `/var/lib/rancher`, `/etc/rancher`).
- `apps/crowdsec`: drop `/var/log/auth.log` and `/var/log/sshd.log` acquisitions (no such files on Talos); drop `rsync-shim`. The CrowdSec UI (`crowdsec-ui`) is on the admin door.
- `apps/metallb`, `apps/adguard`: removed (Cilium LB-IPAM, no DNS app). Per-app `loadBalancerIP`s (immich `.32`, paperless `.33`, servarr `.35`, pocketid `.36`/`.34`, syslog `.37`) are removed; services become ClusterIP behind Traefik. Syslog needs a non-HTTP entrypoint (6.5).
- Longhorn `daily-backup` CronJob and instance managers are privileged/hostPath by design; they get a privileged namespace, nothing else does.
- Longhorn: `iscsi-tools` and `util-linux-tools` extensions, a `UserVolumeConfig` data disk at `/var/mnt/longhorn` with the matching Longhorn data path and kubelet `extraMounts` (3.3), privileged namespace. No multipath tuning is needed (the starter's multipath troubleshooting is for Ubuntu/Debian; Talos has no `multipathd`).
- NFS: Talos has no `rpc.statd`; the docs only show `nfsvers=3` with `nolock`. NFSv4 has built-in locking and probably needs no statd, but that is **unverified**. Prove `nfsvers=4.1` in the rehearsal; fallback v3 + `nolock` (then Synology needs NFSv3 enabled). Weak supporting evidence: the community starter configures `nfs.csi.k8s.io` with `nfsvers=4.1` on Talos (it does not prove it was tested). Talos's docs reference the upstream `csi-driver-nfs`; switching from `nfs-subdir-external-provisioner` is an option for later, not needed now (existing PVs and `pathPattern` would need care).
- Longhorn vs Talos 1.14 workload isolation: the docs say only the deprecated in-tree iSCSI volume plugin breaks (the kubelet cannot reach host `iscsid`); CSI drivers are said to be unaffected **[verified]**. Longhorn is a CSI driver that talks to the host `iscsid`, so it should work, but Longhorn-specific confirmation is missing. Rehearsal gate; fallback is `SecurityProfileConfig.workloadIsolation: false` (weaker isolation, recorded as an accepted risk if used).
- Talos forbids `CAP_SYS_MODULE` and unsigned kernel modules **[verified]**; Cilium must not request it (already in the values). Gluetun/qBittorrent need `/dev/net/tun` and `NET_ADMIN`: **unverified**, rehearsal gate. Owner (2026-12-27): a dedicated network policy for this workload already exists on the old cluster; port it to the Cilium default-deny model (egress only through the tunnel, plus NFS).
- README says "internal-only": update together with the exposure decision.

## 11. Decisions, checks and gaps

### 11.0 Decided on 2026-12-26
Talos version = latest at code time. IPs: Proxmox `.11-.13`, VMs `.21-.23`, VIP `.20`, public door `.30`, admin door `.31`; old and new VMs never run at the same time.
RollingSync accepted. PSA `restricted` target. Native routing, WireGuard off at first, default-deny from day one, Hubble on. Port-forward kept, port 80 closed. VPN exists on the router. Admin set fixed (homepage and Pocket ID public).
No management VLAN. State passphrase and Talos secrets stay on the owner's PC (disk encrypted, not synced to OneDrive) and a password manager other than Vaultwarden. VM backups (vzdump) approved. Per-app LoadBalancer IPs removed.
Renovate: fully automatic with cooldowns, digest pins, required checks, tiers and signed commits (9.1), config change when the owner chooses; printcost keeps `latest`. Egress model (4.1) accepted. Syslog moves from `.37` to a LAN-only entrypoint on `.31`, a gap is fine.
Proxmox hardening (2FA, API token, firewall) and DHCP exclusions accepted. etcd backup deferred. Hardware assumed identical on pve1-pve3. Longhorn volumes: restore plain first, encrypt later. iGPU: test on `c3`. No Cloudflare proxying. Tetragon later.
Boot/disk: option 3, no SecureBoot, no TPM, no Talos disk encryption (R2); firmware chosen by the iGPU test.
Security review decisions of 2026-12-27: see 11.4 (state in a private repo, public/admin split, two Traefiks with a separate admin certificate and `sniStrict`, namespaces and network policies owned by the infra side, restore-before-route, Proxmox firewall checklist, printcost pinned, accepted risks R3 to R8).
Checked and fine: NAS exports allow `.21-.23`; GitHub security settings; UniFi settings; `publicip.daandewilde.be` has only an A record; VT-d active with the iGPU alone in an IOMMU group; `swtpm` installed (no longer needed); owner's drive encrypted and not on OneDrive.

### 11.1 Decisions still to take
None blocking. The owner chooses when to apply the Renovate changes from 9.1.
Proposed on 2026-12-27 and **not answered yet**: a CAA record limiting issuance to Let's Encrypt (optionally bound to the ACME account) and DNSSEC for the zone; restricting read access to the vzdump share (3.1).

### 11.2 To check on the current hardware / setup
- **iGPU test on `c3`'s host** (section 5): passthrough mode (OVMF+q35 vs SeaBIOS+i440fx) and `/dev/dri` inside Talos.
- VM bridge on the 2.5G Intel NIC: confirmed on pve1 (`vmbr0` on `enp2s0` = PCI 02:00.0, the I226-V); owner confirms pve2 and pve3 are identical.
- Cloudflare DNS-01 token scope: `Zone.Zone` and `Zone.DNS` (owner, 2026-12-26). Least privilege: read for Zone, edit for DNS, restricted to the `daandewilde.be` zone only. A Cloudflare token can only be scoped per zone, so a stolen token can edit any record in the zone (accepted, R5; delegating `_acme-challenge.home` by CNAME to a second zone was declined 2026-12-27).
- Use the Let's Encrypt staging issuer for all rehearsal certificates (7).

### 11.3 Open gaps and questions I still see
- **No etcd backup** (deferred), so recovery depends on Git, the OpenTofu state passphrase, Longhorn backups and DB dumps. Keep them all current.
- **Egress** is a compromise model, not an allowlist (4.1).
- **Unverified on Talos**, each is a rehearsal gate: Longhorn iSCSI under workload isolation, NFS `4.1`, qBittorrent TUN device, `cryptsetup` for Longhorn encryption, iGPU on HD 630 (Intel-on-Talos is only a third-party report), Talos firewall vs LoadBalancer traffic (6.4), Cilium native routing, `hostLegacyRouting` DNS behaviour, and (later) WireGuard cross-node, L2 announcement failover, ArgoCD self-management hand-off and RollingSync self-heal.
- **Docs are from Talos 1.14, latest is 1.15.0** (see 2.4): re-verify at build.
- **I could not watch the YouTube video** the owner shared; everything above from outside the Talos/Cilium/Longhorn/provider docs comes from the starter repo's files, not from the video.
- **Cutover mechanics:** old and new cannot announce the same IPs, so the rehearsal on `c3` uses `.60-.70` and tests with a hosts-file override; at cutover the pool changes to `.30-.50`. Rollback = power off the Talos VM, power on the old VM (same IP).
- **Source IP:** Cilium LB needs `externalTrafficPolicy: Local` (or DSR) to keep real client IPs for CrowdSec; prove in the rehearsal.
- **Capacity:** measure with `pods_top` after the restore rehearsal and set requests/limits (inventory section 3). **Cutover gate (decided 2026-12-27, R3):** every workload has memory requests and limits before public traffic is switched, at minimum immich, paperless, servarr and longhorn; otherwise one runaway pod can starve etcd on a control-plane node.
- **Documentation:** README ADRs, the Talos runbook replacing `setup.md` (including the break-glass path, 8.4), and the CI hardening review are not written.
- **To verify on the rehearsal (from the 2026-12-27 review):** CrowdSec bouncer fail-closed behaviour and the LAN/router allowlist (6.3), Traefik CRD-provider ingress classes and namespace-scoped RBAC for two instances (6.5, 6.6), whether the CrowdSec bouncer plugin needs egress at startup (6.6), first-run setup of each restored app (8.3), the Proxmox `management` IPSet behaviour (9.4), `toCIDRSet` egress rules with Hubble (4.1).
- **Repo hygiene:** done 2026-12-27 (2.2). gitleaks in CI/pre-commit is still to add in both repos.

### 11.4 Security review of 2026-12-27: outcome
A review that assumed the homelab is reachable from the public internet. Decisions and where they live:

| ID | Decision | Section |
|---|---|---|
| A1 | OpenTofu state moves to a separate private repo; this repo stays public | 2.2, R1 |
| A2 | Immutable NAS snapshots already exist; no offsite copy (accepted, R4) | 9 |
| A3 | Public/admin app set fixed; no third door, no tunnel | 6.3, 6.5 |
| A4 | CI on GitHub-hosted runners; keep `pull_request` only, outside-contributor approval, SHA-pinned actions | 9 |
| A5 | Namespaces come from the ApplicationSet; `workloads` project has no cluster-scoped kinds and no network policies; policies owned by infra | 4.1, 8.2, 8.4 |
| A6 | Restore-before-route for apps with first-run setup | 8.3 |
| A7 | `sniStrict`, separate admin certificate (`*.adm.home`), two Traefik Deployments, egress allow-list for the public one | 6.5, 6.6 |
| B1 | Declined: Cloudflare token stays zone-wide (R5) | 7, 11.2 |
| B2 | Accepted: control-plane nodes run workloads (R3); resource limits are a cutover gate | 11.3 |
| B3 | Talos API and kube-apiserver reachable only from admin PC, VPN range and nodes | 6.4, 9.5 |
| B4 | Proxmox firewall default-deny, documented checklist | 9.4 |
| B5 | Egress rule implemented with `toCIDRSet` and `except`, verified with Hubble | 4.1 |
| B6 | CrowdSec fail-closed (owner); LAN/router IP in the allowlist (owner believes done; confirm) | 6.3 |
| B7 | No extra review of control-plane updates (R6); printcost `latest` exception removed | 9.1 |
| B8 | Sealed Secrets key backed up off-cluster (owner: done) | 9 |
| B9 | NFS exports unchanged | 10 |
| B10 | Staging issuer for rehearsal certificates | 7, 11.2 |
| C1 | No monitoring or alerting for now (R8) | 1 |
| C2, C3, C6, C8 | Already in place (owner): router hardening, DNS-rebind handling, qBittorrent policy, account hygiene | 6.3, 6.5, 10 |
| C4 | Native ValidatingAdmissionPolicy for simple rules; Kyverno only where VAP cannot | 8.3, 9 |
| C5 | Break-glass path documented | 8.4 |
| C7 | Hubble UI stays on the admin door only | 4 |

Accepted risks (owner), in addition to R1 and R2 above:
- **R3** Control-plane nodes also run internet-facing workloads, so a container escape lands on a node holding etcd and every Secret. Mitigations: default-deny, PSA, per-app network policies, the resource-limit cutover gate.
- **R4** No offsite backup. Immutable NAS snapshots exist; a loss of the NAS or the home loses everything.
- **R5** The cert-manager Cloudflare token can edit any record in the `daandewilde.be` zone.
- **R6** Control-plane components (ArgoCD, Kyverno, Cilium, Sealed Secrets, cert-manager, Traefik) are auto-merged under the 9.1 tiers with no extra review, and there is no required human PR review (solo maintainer). A compromised upstream release that outlasts the cooldown would be deployed.
- **R7** The public repo discloses topology, which apps are public, and exact versions.
- **R8** No monitoring or alerting: a silent backup failure, a compromise or an outage is noticed only by chance. Revisit after the cutover soak.

## 12. Path from here

0. Preparation, no cluster impact: DHCP exclusions or reservations on the router, Proxmox 2FA, OpenTofu API token and datacenter firewall rules (checklist 9.4), `vzdump` approved. Also: create the private state repo and fix this repo's `.gitignore` (R1), add the `*.adm.home` DNS-only record to `192.168.4.31` when the admin door goes live.
1. Finish disk reclaim and free `c3` (see migration plan, old VMs stay as rollback). **Then** `vzdump` each k3s VM to the NAS (after the prune/`fstrim`, so the dumps are small); `c3` first.
2. Build `tofu/cluster` and one Talos node on `c3`'s host; prove: boot, firewall, Cilium, L2 announce, NFS, Longhorn, iGPU.
3. Restore rehearsal: Longhorn volumes, DB dumps, Sealed Secrets keys.
4. Restructure `apps/` into `infra`/`workloads` with `app.yaml` and RollingSync, on a branch.
5. Cut over `c1`, `c2`; soak 2-4 weeks; then retire the old VMs.

## 13. Cross-check against the community starter repo

Source: [mitchross/talos-argocd-proxmox-starter](https://github.com/mitchross/talos-argocd-proxmox-starter) (read 2026-12-27; Talos v1.13.5, Kubernetes v1.36.2). A hobby starter, not a security reference. What we took from it, and what we did not:

| Topic | In the starter | Us |
|---|---|---|
| Extensions | `iscsi-tools`, `util-linux-tools`, `qemu-guest-agent`, `nfsd` (decoded from its Image Factory schematic IDs) | same three, plus `i915`; no `nfsd` (server module) |
| Cluster config | `cni: none`, `proxy.disabled: true` | same |
| Firmware | `seabios`, CPU `host`, ballooning off, virtio NIC | same CPU/ballooning/NIC; firmware by iGPU test |
| Cilium | kube-proxy replacement, L2 announcements, Hubble, cgroup values | same, plus KubePrism and `hostLegacyRouting` (4) |
| Longhorn | `/var/lib/longhorn`, `machine.disks`, 1 replica, privileged namespace label | `UserVolumeConfig` + `/var/mnt/longhorn`, 3 replicas, privileged namespace label |
| Proxmox provider | `insecure = true`, SSH password in variables | TLS verified, API token, SSH key |
| Talos config | talhelper + SOPS | `siderolabs/talos` provider + OpenTofu encrypted state |
| Ingress | Cilium Gateway API, optional Cloudflare tunnel | Traefik, port-forward |
| GitOps | three AppSets (infrastructure, monitoring, apps) | infra/workloads split with RollingSync waves |
| Scope | observability stack, Nvidia GPU worker | no observability, Intel iGPU |

Its repository layout (separate `infrastructure/`, `monitoring/`, `my-apps/` AppSets) independently confirms the infra/workloads split we chose; it has no ordering between them beyond sync waves inside one app.
