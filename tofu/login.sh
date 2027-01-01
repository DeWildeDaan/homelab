#!/usr/bin/env bash
# Refresh Talos/Kubernetes credentials from tofu into the DEFAULT locations (no exports needed):
#   talosctl -> ~/.talos/config      kubectl/k9s -> merged into ~/.kube/config
# Safe to re-run after every cluster rebuild. Your other clusters/contexts are never removed:
# fresh Talos entries win over stale ones of the same name, and nothing is written
# unless every context that existed before is still there.
set -euo pipefail
umask 077
cd "$(dirname "$0")/cluster"
[ -f ~/.config/homelab/tofu.env ] && source ~/.config/homelab/tofu.env

mkdir -p ~/.talos ~/.kube
new=$(mktemp); trap 'rm -f "$new" "$new.merged"' EXIT
tofu output -raw kubeconfig > "$new"

touch ~/.kube/config ~/.talos/config
stamp=$(date +%Y%m%d-%H%M%S)
cp -a ~/.kube/config  ~/.kube/config.bak.$stamp
cp -a ~/.talos/config ~/.talos/config.bak.$stamp
tofu output -raw talosconfig > ~/.talos/config

before=$(kubectl config get-contexts -o name | sort)
current=$(kubectl config current-context 2>/dev/null || true)

# first file wins on name clashes, so the fresh Talos entries replace stale ones
KUBECONFIG="$new":$HOME/.kube/config kubectl config view --flatten > "$new.merged"

after=$(KUBECONFIG="$new.merged" kubectl config get-contexts -o name | sort)
missing=$(comm -23 <(echo "$before") <(echo "$after"))
if [ -n "$missing" ]; then echo "ABORT, would lose contexts: $missing (nothing changed in ~/.kube/config)"; exit 1; fi

mv "$new.merged" ~/.kube/config
[ -n "$current" ] && kubectl config use-context "$current" >/dev/null   # keep your current context
echo "done. contexts:"; kubectl config get-contexts -o name
echo "switch: kubectl config use-context admin@homelab   (or :ctx in k9s)"
