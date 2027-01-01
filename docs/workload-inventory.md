# Workload inventory (live k3s cluster, 2026-12-26)

Generated from the read-only cluster view (Deployments, StatefulSets, DaemonSets and CronJobs, 78 workloads, 88 containers).
It is a snapshot of the **old** cluster, used to plan the Talos migration (`docs/talos-architecture.md`, sections 9.2 and 10).

Not included: pods created by operators at runtime (Longhorn instance-managers, CNPG database pods, Trivy scan jobs). Workloads scaled to 0 are included
because their templates still exist. No Secret or environment values are read.

## 1. Privileged / host access

Everything that is not a plain unprivileged pod. These need a Pod Security exception (or removal).

| Workload | What it uses | On Talos |
|---|---|---|
| `longhorn/*` engine-image DaemonSets (5), `longhorn-manager`, `longhorn-csi-plugin`, CSI sidecars, `daily-backup` | privileged, hostPath (`/var/lib/longhorn`, `/dev`, `/proc`, `/sys`, `/lib/modules`, kubelet plugin dirs), `SYS_ADMIN` | needs a privileged namespace; unverified items in section 10 of the architecture doc. Five engine-image DaemonSets (v1.11.2 to v1.13.1) exist today, probably left over from upgrades; a fresh install starts with one. |
| `metallb/*` | `hostNetwork`, `NET_ADMIN`, `NET_RAW`, `SYS_ADMIN` | **goes away** (Cilium LB-IPAM + L2) |
| `crowdsec/crowdsec-agent` | hostPath `/var/log` | stays; remove the `auth.log`/`sshd.log` acquisitions; Talos pod logs live under `/var/log/pods` |
| `servarr/qbittorrent` | `NET_ADMIN` (VPN client) | needs `/dev/net/tun` on Talos: unverified |
| `kube-system/coredns` | `NET_BIND_SERVICE` | stock; Talos installs its own CoreDNS |

No workload sets `hostPID`, `hostIPC` or `runAsUser: 0` explicitly.

## 2. Images on `latest` (or without a tag)

| Workload | Image |
|---|---|
| `bentopdf/bentopdf` | `ghcr.io/alam00000/bentopdf-simple:latest` |
| `crowdsec-ui/crowdsec-web-ui` | `ghcr.io/theduffman85/crowdsec-web-ui:latest` |
| `homepage/homepage` | `ghcr.io/gethomepage/homepage:latest` |
| `printcost/printcost-printcost` | `ghcr.io/dewildedaan/printcost:latest` |

Door after the 2026-12-27 security review: bentopdf, homepage and printcost are public; crowdsec-web-ui is admin-door only. Pin all four (tag + digest), printcost included (its `latest` exception was removed), before the admission policy starts blocking `latest`.

## 3. Resource requests and limits

- 63 of 88 containers have **no requests at all**; 64 have no memory limit; 73 have no CPU limit.
- By namespace (containers without any requests): longhorn 18, servarr 10, metallb 8, argocd 7, syslog 3, paperless-ngx 3, cert-manager 3, kube-system 2, immich 2, and 1 each in vaultwarden, trivy, sealed-secrets, pocketid, nfs-storage, argo-rollouts, adguard.
- With 3 nodes and 14 GB each, set at least memory requests+limits for the large apps (immich, paperless, servarr, longhorn) before cutover so one runaway pod cannot starve the node.

Containers without a memory limit:

```
adguard/adguard/app
argo-rollouts/argo-rollouts/argo-rollouts
argocd/argocd-application-controller/application-controller
argocd/argocd-applicationset-controller/applicationset-controller
argocd/argocd-dex-server/dex-server
argocd/argocd-notifications-controller/notifications-controller
argocd/argocd-redis/redis
argocd/argocd-repo-server/repo-server
argocd/argocd-server/server
cert-manager/cert-manager-cainjector/cert-manager-cainjector
cert-manager/cert-manager-webhook/cert-manager-webhook
cert-manager/cert-manager/cert-manager-controller
immich/immich-machine-learning/main
immich/immich-server/main
kube-system/local-path-provisioner/local-path-provisioner
kube-system/metrics-server/metrics-server
kube-system/traefik/traefik
longhorn/csi-attacher/csi-attacher
longhorn/csi-provisioner/csi-provisioner
longhorn/csi-resizer/csi-resizer
longhorn/csi-snapshotter/csi-snapshotter
longhorn/daily-backup/daily-backup
longhorn/engine-image-ei-2f3240cb/engine-image-ei-2f3240cb
longhorn/engine-image-ei-493e04e7/engine-image-ei-493e04e7
longhorn/engine-image-ei-4fd85ddc/engine-image-ei-4fd85ddc
longhorn/engine-image-ei-a4d05f02/engine-image-ei-a4d05f02
longhorn/engine-image-ei-c9fa6d45/engine-image-ei-c9fa6d45
longhorn/longhorn-csi-plugin/longhorn-csi-plugin
longhorn/longhorn-csi-plugin/longhorn-liveness-probe
longhorn/longhorn-csi-plugin/node-driver-registrar
longhorn/longhorn-driver-deployer/longhorn-driver-deployer
longhorn/longhorn-global-manager/longhorn-global-manager
longhorn/longhorn-manager/longhorn-manager
longhorn/longhorn-manager/pre-pull-share-manager-image
longhorn/longhorn-ui/longhorn-ui
metallb/metallb-controller/controller
metallb/metallb-frr-k8s-statuscleaner/frr-k8s-statuscleaner
metallb/metallb-frr-k8s/controller
metallb/metallb-frr-k8s/frr
metallb/metallb-frr-k8s/frr-metrics
metallb/metallb-frr-k8s/frr-status
metallb/metallb-frr-k8s/reloader
metallb/metallb-speaker/speaker
nfs-storage/nfs-storage-nfs-subdir-external-provisioner/nfs-subdir-external-provisioner
paperless-ngx/paperless-gotenberg/gotenberg
paperless-ngx/paperless-ngx/paperless-ngx
paperless-ngx/paperless-tika/tika
pocketid/pocketid-pocket-id/pocket-id
sealed-secrets/sealed-secrets-controller/controller
servarr/bazarr/app
servarr/flaresolverr/app
servarr/jellyfin/app
servarr/maintainerr/app
servarr/prowlarr/app
servarr/qbittorrent/app
servarr/qbittorrent/gluetun
servarr/radarr/app
servarr/seerr/app
servarr/sonarr/app
syslog/syslog/app
syslog/syslog/browse
syslog/syslog/prune
trivy/trivy-trivy-operator/trivy-operator
vaultwarden/vaultwarden/vaultwarden
```

## 4. Pod Security `restricted` readiness

Checks: `allowPrivilegeEscalation: false`, `runAsNonRoot: true`, `capabilities.drop: [ALL]`, `seccompProfile` set (container or pod level).

| Check failing | Containers |
|---|---|
| no `drop: ALL` | 63 |
| privilege escalation not disabled | 57 |
| `runAsNonRoot` not set | 65 |
| no seccomp profile | 69 |

Only **19 of 88** containers pass all four as the charts are written today. See section 9.2 of the architecture doc for the rollout (warn/audit everywhere, enforce per app).

## How this was produced

`kubectl get deploy,sts,ds,cronjob -A -o json` with the read-only kubeconfig, filtered with `jq` on `.spec.template.spec` (CronJobs: `.spec.jobTemplate.spec.template.spec`). Re-run before cutover; the numbers will change as charts are fixed.
