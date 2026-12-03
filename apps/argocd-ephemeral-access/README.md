# argocd-ephemeral-access

[Argo CD Ephemeral Access](https://github.com/argoproj-labs/argocd-ephemeral-access):
users request time-boxed, per-app elevated access instead of holding it
permanently. There is no upstream Helm chart, so `templates/` is the upstream
`install.yaml` (v1.2.1) split per concern. Changes vs upstream: no `Namespace`
(the ApplicationSet creates it), image / pull policy / resources / access
duration come from `values.yaml`.

## Where the pieces live

| Piece | Location |
| --- | --- |
| Controller, backend, CRDs | this chart |
| UI extension, `extension.config.ephemeral`, `extensions, invoke, ephemeral` RBAC, `rbac.scopes` (email) | [`apps/argocd/values.yaml`](../argocd/values.yaml) |
| RoleTemplates, AccessBindings, demo project | [`demo/ephemeral-access-config`](../../demo/ephemeral-access-config), deployed by [`applicationset/demo.yaml`](../../applicationset/demo.yaml) |
| Demo workload | [`demo/ephemeral-access`](../../demo/ephemeral-access) |

## Notes

- Access duration (`accessDuration`) is backend-wide, not per role. The
  backend reads it at startup: restart `deploy/backend` after changing it.
- Roles are granted to the user's **email**, so ArgoCD must match the `email`
  claim (`configs.rbac.scopes: "[groups, email]"`).
- Apps must not be in the `default` AppProject.
- Bumping the version: change `image.tag`, re-vendor the manifests from the
  release's `install.yaml`, and update the extension URLs in `apps/argocd`.

## Verifying

```bash
kubectl -n argocd-ephemeral-access get pods
kubectl -n argocd get accessrequests   # one per request: who, app, role, status, expiry
```
