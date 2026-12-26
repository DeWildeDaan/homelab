#!/usr/bin/env bash
# Generate Longhorn restore manifests from the LIVE (old) cluster's newest backups.
#
# For every Longhorn PVC it emits:
#   - a Longhorn Volume (restored from the newest Completed backup)
#   - a PV whose claimRef reserves it for the PVC's namespace/name, so the chart's
#     (or StatefulSet's) own PVC binds to it when ArgoCD creates it. No PVC is
#     created or bound by hand.
#
# Usage:  KUBECONFIG=<old-cluster> ./gen-longhorn-restore.sh > restore.yaml
#         (review it, then on the NEW cluster: kubectl apply -f restore.yaml)
# Env:    REPLICAS=3     replicas for restored volumes (1 for a single-node rehearsal)
#         WITH_PVC=1     also emit PVCs with volumeName (fallback if claimRef-only binding fails)
#         LH_NS=longhorn Longhorn namespace
#         SKIP=regex     ns/pvc to leave out (caches; CNPG data PVCs are excluded by label)
set -euo pipefail

LH_NS=${LH_NS:-longhorn}
REPLICAS=${REPLICAS:-3}
WITH_PVC=${WITH_PVC:-0}
SKIP=${SKIP:-'^kube-system/traefik-plugins-storage$|^ballast/'}

backups=$(kubectl -n "$LH_NS" get backups.longhorn.io -o json)
pvcs=$(kubectl get pvc -A -o json | jq -r '
  .items[]
  | select(.spec.storageClassName == "longhorn")
  | select(.metadata.labels["cnpg.io/cluster"] | not)
  | [.metadata.namespace, .metadata.name, .spec.volumeName,
     .status.capacity.storage, (.spec.accessModes | join(","))] | @tsv')
missing=0

while IFS=$'\t' read -r ns pvc vol cap modes; do
  if [[ "$ns/$pvc" =~ $SKIP ]]; then echo "skip $ns/$pvc" >&2; continue; fi

  b=$(jq -c --arg v "$vol" '
      [.items[] | select(.metadata.labels["backup-volume"] == $v and .status.state == "Completed")]
      | sort_by(.status.snapshotCreatedAt) | last // empty' <<<"$backups")
  if [[ -z "$b" ]]; then echo "NO COMPLETED BACKUP for $ns/$pvc ($vol)" >&2; missing=1; continue; fi
  url=$(jq -r .status.url <<<"$b"); size=$(jq -r .status.volumeSize <<<"$b")
  echo "ok   $ns/$pvc <- $(jq -r .metadata.name <<<"$b") ($(jq -r .status.snapshotCreatedAt <<<"$b"))" >&2

  name="rst-$(printf '%s' "$ns/$pvc" | sha1sum | cut -c1-10)"   # unique, <=63 chars
  if [[ "$modes" == *ReadWriteMany* ]]; then lhmode=rwx; else lhmode=rwo; fi
  am="[${modes//,/, }]"
  cat <<EOF
---
apiVersion: longhorn.io/v1beta2
kind: Volume
metadata:
  name: $name
  namespace: $LH_NS
  annotations: {restore.homelab/for: "$ns/$pvc"}
spec:
  size: "$size"
  fromBackup: "$url"
  numberOfReplicas: $REPLICAS
  accessMode: $lhmode
  frontend: blockdev
  dataEngine: v1
---
apiVersion: v1
kind: PersistentVolume
metadata:
  name: $name
  annotations: {restore.homelab/for: "$ns/$pvc"}
spec:
  capacity: {storage: $cap}
  accessModes: $am
  volumeMode: Filesystem
  storageClassName: longhorn
  persistentVolumeReclaimPolicy: Retain   # deleting a PVC must never delete restored data
  claimRef: {namespace: $ns, name: $pvc}
  csi: {driver: driver.longhorn.io, fsType: ext4, volumeHandle: $name}
EOF
  if [[ "$WITH_PVC" == 1 ]]; then cat <<EOF
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: $pvc, namespace: $ns}
spec:
  accessModes: $am
  resources: {requests: {storage: $cap}}
  storageClassName: longhorn
  volumeName: $name
EOF
  fi
done <<<"$pvcs"

if [[ $missing == 1 ]]; then echo "ABORT: volumes above have no Completed backup" >&2; exit 1; fi
