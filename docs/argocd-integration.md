# Argo CD integration

How vCluster Platform's Argo CD integration is wired in this repo.
Referenced from `platform/argocd/helm-release.yaml`,
`platform/flux/flux-instance.yaml`, and
`config/ansible/global/playbooks/platform/argocd-connector.yml`.

## What this is (and isn't)

vCluster Platform's Argo CD integration deploys catalog apps
(`ArgoCDApplicationTemplate`) onto *registered* clusters — it doesn't
replace Flux, which still owns installing the Platform itself and
everything around it (`cert-manager`, OpenBao, ESO, Argo CD, db-grants,
`vcluster-platform`) in every region, as `Kustomization`/`HelmRelease`
objects. One Argo CD per Global region (installed by
`platform/argocd/helm-release.yaml`), reached through the Platform's own
management-gateway proxy — never a second Argo CD stood up on a Regional
cluster or inside a tenant.

## The connector flow

1. `platform/argocd/helm-release.yaml`'s `configs.cm.accounts` /
   `configs.rbac` create a dedicated `vcluster-platform` Argo CD account
   and role — cluster/application CRUD plus sync only, not Argo CD's own
   admin account.
2. `config/ansible/global/playbooks/platform/argocd-connector.yml` logs
   into Argo CD as the bootstrap admin (`argocd-initial-admin-secret`,
   Argo CD's own first-install `Secret`), mints that `vcluster-platform`
   account's API token, and stages it as a connector `Secret`
   (`argocd-connector.yml`'s `connector_name`, default `argocd-main`)
   labeled `loft.sh/connector-type: argocd`.
3. The same play patches Global's own `Cluster` object
   (`spec.argoCD.enabled: true`, `spec.argoCD.connector: <connector
   name>`) through the management gateway, which is what actually turns
   the integration on for that cluster.
4. Minting is one-shot: Argo CD's token API appends a new, non-expiring
   token on every call, so the play never re-mints once the connector
   `Secret` exists — delete the `Secret` first to force a remint.

Run it once per region, against that region's `control_plane_seed` — each
region's Argo CD instance gets its own connector this way.

## Rules for anything added under `platform/argocd/sites/global/apps/`

This template ships no catalog apps; that directory (create it) is where
they'd go, applied through the Platform's management gateway the same way
`platform/vcluster-platform/sites/global/identities` already is
(`spec.kubeConfig.secretRef.name: flux-gateway-kubeconfig`). Rules, all
load-bearing:

- **Server-Side Apply only** — the management gateway requires it.
- **Always the `/kubernetes/management/...` endpoint** — never a
  `vcluster platform connect cluster` context. That context's server is a
  raw passthrough into one cluster's own embedded storage, not the
  management API; an object created through it can succeed yet stay
  invisible to the real management API, with no controller ever acting on
  it (see `admin-session-key.yml`'s header comment for the full
  explanation of this trap).
- Standalone `ArgoCDApplication`s go in a Project namespace (`p-default`),
  not the `argocd` namespace.
- Replace `platform/flux/flux-instance.yaml`'s
  `--insecure-kubeconfig-tls=true` shortcut before production. It exists
  only because the gateway's `loft` Service serves a self-signed cert
  whose SANs are hardcoded to the `loft` namespace regardless of the
  namespace it's actually installed into here (`vcluster-platform`), so
  no hostname this repo's kubeconfigs use would ever validate against it
  — see that file's own comment.

## Sources

- [Connect to Argo CD](https://vcluster.com/docs/platform/integrations/argocd/connect-argocd)
- [Deploy applications](https://vcluster.com/docs/platform/integrations/argocd/deploy-applications)
- [Multi-region overview](https://vcluster.com/docs/platform/administer/clusters/advanced/multi-region/overview)
