# config/ — Flux wiring

How this repo's three config trees fit together: `config/terraform/`,
`config/ansible/`, and `config/global/`. Referenced throughout as "see
config/README.md".

## The three trees

```
config/terraform/gcp/                        # OpenTofu: VPC, IAM, KMS, Cloud SQL, compute, DNS, global LB
config/ansible/play                          # the only way playbooks are invoked: play <scope>/<env> <app>/<action>
config/ansible/common/playbooks/             # host bootstrap + Standalone/Cilium install, shared by every env
config/ansible/global/playbooks/             # secret staging + credential minting, Global-scope only
config/ansible/global/envs/gcp_region_a|b/   # inventory + group_vars — instance values for each env
config/global/gcp_region_a|b/cluster.gcp_region_*.yaml   # every Flux Kustomization that env runs
```

`config/<scope>/envs/<env>/` is Ansible's view of an environment
(inventory, instance values); `config/<scope>/<env>/` is Flux's view of
the same environment (which Kustomizations it runs). The two are kept in
step by hand — adding an environment means adding both (see the root
README's "Extending this template" / "New environment").

## The entry point

`cluster/flux-bootstrap` points Flux's `GitRepository` at this repo and
applies exactly one hand-written object: the root **entrypoint**
`Kustomization`, whose `spec.path` is `./config/<scope>/<env>/`. Flux
builds a directory with no `kustomization.yaml` by including every YAML
file in it — in practice that's the single `cluster.<env>.yaml` file,
which lists every other Flux `Kustomization` that environment runs
(`cert-manager`, `openbao`, `vcluster-platform`, ...). Everything below
the entrypoint reconciles from Git from then on; `cluster/flux-bootstrap`
only needs rerunning to change what it stages directly itself (the
`cluster-config` ConfigMap, the deploy key, the tracked branch).

`entrypoint`'s `prune: true` means removing a `Kustomization` from
`cluster.<env>.yaml` deletes it — and everything it applied — from the
cluster. Treat edits to that file like any other deletion-capable Git
change.

## `cluster-config`: instance values

Each environment's `group_vars/all.yml` declares a `cluster_config`
mapping (hostnames, the GCP project ID, the region) plus
`cluster_config_tofu_outputs` — a mapping of `cluster-config` key to
Terraform output name, for values Terraform generates (`db_write_endpoint`,
`acme_email`). `cluster/flux-bootstrap` assembles both into one
`cluster-config` ConfigMap per cluster, reading the Terraform-generated
values live with `tofu output -raw` from the workstation at apply time.

Any Flux `Kustomization` that needs an instance value lists
`cluster-config` in `postBuild.substituteFrom` and references it as
`${the_key}` in its manifests. `platform/flux/flux-instance.yaml` turns on
`StrictPostBuildSubstitutions`, so a `${var}` that `cluster-config`
doesn't define fails the build loudly instead of silently rendering
empty — a missing key becomes a failed `Kustomization`, not a broken live
value (an empty KMS project, an empty hostname) with no error anywhere.

`cluster-config` carries instance-specific **scalars only**. Structural
config — replica counts, which overlay applies, whether a feature is
enabled at all — belongs in Git, in the relevant `platform/<app>/base/`
or `platform/<app>/overlays/gcp/`, never templated through
`cluster-config`.

## Ordering

`cluster.<env>.yaml`'s `Kustomization`s declare `dependsOn` where the
install order genuinely matters (`vcluster-platform` depends on
`openbao-secretstore`, `db-grants`, and `cert-manager-issuer`; `db-grants`
depends on `openbao-secretstore`; `argocd-repo-credentials` depends on
`argocd`, `openbao`, and `external-secrets`). One rule is load-bearing
enough to call out: **`cert-manager-issuer` must never `dependsOn`
`vcluster-platform`**, even though the Platform needs the `Certificate`
`cert-manager-issuer` produces — `vcluster-platform` itself `dependsOn`
`cert-manager-issuer`, so the reverse edge would deadlock the very first
bootstrap, when neither has ever come up.

Kustomizations that write to the Platform's own management API instead of
the host cluster's (`vcluster-platform-identities`, and anything later
added under `platform/argocd/sites/global/apps/`) set
`spec.kubeConfig.secretRef.name: flux-gateway-kubeconfig` — see
[docs/argocd-integration.md](../docs/argocd-integration.md) for why that
kubeconfig needs `insecure-kubeconfig-tls=true`.
