# multi-region-control-plane

This repo is a worked example of deploying vCluster Platform across **two
independent HA clusters in two GCP regions**, in a way that survives the
**complete loss of one region** without taking vCluster Platform down.

Concretely: two 3-node vCluster Standalone clusters, each running a full copy of vCluster Platform, sharing one
Cloud SQL database, reachable through one global load balancer, with Flux
owning every chart install and OpenBao + External Secrets Operator owning
every secret that reaches the cluster. If `gcp_region_a` disappears
entirely, `gcp_region_b` keeps serving every existing tenant and the management API,
with a short, bounded write-latency/availability gap while the database
layer fails over.

This is a template, not a finished production system — see "Key
differences from the documented multi-region setup" below for exactly
where it diverges from vCluster's own reference architecture.

## HA Standalone and multi-region Platform, per the vCluster docs

Two separate vCluster features are stacked here. Both are Enterprise-only.

**vCluster Standalone HA** (what runs the vCluster Platform management
cluster itself) is documented at
[`deploy/control-plane/binary/high-availability`](https://vcluster.com/docs/vcluster/deploy/control-plane/binary/high-availability).

**vCluster Platform multi-region** (what gives the *management plane*
itself regional failover, as opposed to just the clusters it manages) is
documented at
[`administer/clusters/advanced/multi-region/overview`](https://vcluster.com/docs/platform/administer/clusters/advanced/multi-region/overview)
and its companion
[AWS/EKS deploy walkthrough](https://vcluster.com/docs/platform/administer/clusters/advanced/multi-region/deploy).

## Key differences from the documented setup

| Documented reference (AWS/EKS) | This repo (GCP) |
| --- | --- |
| EKS as the host cluster | vCluster Standalone (embedded etcd), not host-in-a-cluster |
| Route 53 latency DNS + regional ALBs | One GCP global load balancer |
| RDS MariaDB | Cloud SQL Postgres, primary + cross-region DR replica with scripted promotion |
| Peered VPCs + a dedicated DERP relay for cross-region traffic | One global VPC, no peering needed. `multiRegion.host` reuses each region's LB hostname instead of a dedicated relay |

`multiRegion.enabled`/`host`/`region` on the Platform HelmRelease are the
same fields the documented feature uses — see
`platform/vcluster-platform/overlays/gcp/values.yaml`.

## Technology choices

- **Cloud SQL for PostgreSQL**: GCP native database for the platform instance. 
- **GCP global load balancer**: one anycast IP, health-checked regional
  failover, TCP passthrough so cert-manager's cert is what clients see —
  not DNS-based routing.
- **Flux**: GitOps tool managing the deployed applications. Deploys and configures an ArgoCD integration with the vCluster platform.

## Deployment methodology

1. **OpenTofu** forms the GCP environment: VPC, KMS, Cloud SQL, compute,
   DNS, global LB. 
2. **Ansible** configures the VMs, forms each HA cluster, bootstraps Flux,
   and mints credentials Flux structurally can't (`platform/secrets`,
   `platform/argocd-connector`, `platform/access-key`) — then gets out of
   the way.
3. **Flux** deploys the Platform and everything around it (cert-manager,
   OpenBao, ESO, Argo CD, db-grants, vCluster Platform) as
   `HelmRelease`/`Kustomization` objects. Nothing is ever `helm install`ed
   by hand.

## Getting started

### 1. Prerequisites

- A GCP project with billing enabled, and a domain delegated to Cloud DNS.
- An **Enterprise-tier** vCluster Platform license.
- `tofu`, `ansible`, `gcloud` (authenticated)
- IAM roles on your own operator account (separate from the per-region
  service accounts Terraform creates):

  | Role | Why |
  | --- | --- |
  | `roles/editor` | Covers nearly everything this root creates |
  | `roles/resourcemanager.projectIamAdmin` | Project-level IAM bindings (`iam.tf`) |
  | `roles/iam.serviceAccountAdmin` | IAM policy on the `kine_shared` service account |
  | `roles/cloudkms.admin` | IAM policy on the OpenBao unseal key |
  | `roles/servicenetworking.networksAdmin` | Cloud SQL's Private Services Access peering |
  | `roles/iap.tunnelResourceAccessor` | IAP tunnels to any node |
  | `roles/compute.osLogin` | SSH once a tunnel is open |
  | `roles/dns.admin` | Manage the Cloud DNS zone |

  A fresh project needs `roles/owner` to grant these in the first place.

### 2. Set the required variables

- `grep -rn CHANGEME .` finds every placeholder (domain, project ID, IAP
  SSH members). `platform/flux/git-repository.yaml`'s `url` stays
  `CHANGEME` permanently — `cluster/flux-bootstrap` takes the real remote
  at runtime instead.
- `cp config/terraform/gcp/terraform.tfvars.example terraform.tfvars` —
  fill in `project_id`, `domain`, `iap_ssh_members`, `acme_email`.
- Nothing below is ever written to a file in this repo:
  - `LICENSE_TOKEN` — exported when needed.
  - `GITHUB_PAT` — fine-grained, read-only, repo-scoped, for Argo CD's
    git-clone.
  - The Flux deploy key (`~/.ssh/platform-deployment` by default).

### 3. Terraform

```bash
cd config/terraform/gcp
tofu init
tofu plan 
tofu apply
cd -
```

Delegate your custom domain to `tofu output dns_zone_name_servers`.

### 4. Config scripts

```bash
scripts/gcp-tofu-to-inventory.sh   # writes both regions' inventory.ini from tofu output
```

Rerun after any `tofu apply` that creates/recreates nodes.

### 5. Ansible — once per region (`gcp_region_a` first)

1. `host/setup`
2. `cluster/setup` — seed joins first, others follow one at a time
   (`daemon_lb`).
3. `cluster/flux-bootstrap -e flux_git_url=<your remote>` — installs Flux;
   `vcluster-platform` stays pending until step 4.
4. `platform/secrets` (with `LICENSE_TOKEN`/`GITHUB_PAT` exported). Only
   the primary region generates the admin password (printed once); the
   other region needs it passed explicitly:
   ```bash
   config/ansible/play global/gcp_region_b platform/secrets \
     -e primary_admin_password=<value gcp_region_a printed>
   ```
5. Confirm `vcluster-platform-tls` Certificate is `Ready`.
6. `platform/flux-gateway-kubeconfig` — **run in every region.**
7. Once per deployment: `platform/argocd-connector`. On demand, only if
   adding a Regional later: `platform/access-key`.

### 6. Verify

```bash
config/ansible/play global/<env> platform/license-status
```

Then work through the checklist below.

## Repo overview

```
config/terraform/gcp/                  # OpenTofu: VPC, IAM, KMS, Cloud SQL, compute, DNS, global LB
config/ansible/play                    # the only way playbooks are invoked: play <scope>/<env> <app>/<action>
config/ansible/common/playbooks/       # host bootstrap + Standalone/Cilium install, shared by every env
config/ansible/global/playbooks/       # secret staging + credential minting
config/ansible/global/envs/gcp_region_a|b/   # inventory + group_vars (instance values)
config/global/gcp_region_a|b/cluster.gcp_region_*.yaml  # every Flux Kustomization each region runs
config/README.md                      # how the three config/ trees above fit together
platform/<app>/                        # one Flux-installed app: Namespace + HelmRepository + HelmRelease
platform/<app>/base/ + overlays/gcp/   # apps needing GCP-specific values
scripts/gcp-*.sh                       # tofu-output -> inventory, day-2 start/stop
docs/architecture.md                   # design rationale: HA modes, scale tuning, why Ansible stages secrets
docs/argocd-integration.md             # the Argo CD connector flow and rules for adding catalog apps
CLAUDE.md                              # secrets handling and SSH/IAP tunnel notes
```


| Kind of value | Where |
| --- | --- |
| Same everywhere | `platform/<app>/` |
| Differs by profile | `platform/<app>/overlays/gcp/` |
| Differs by instance | the `cluster-config` ConfigMap, from `group_vars` |

Both regions use the same `gcp` profile and differ only in
`cluster-config`.

## Argo CD integration

The Platform's Argo CD integration deploys catalog apps
(`ArgoCDApplicationTemplate`) onto registered clusters — it doesn't
replace Flux, which still owns both regions' own installs. One Argo CD for
the whole fleet, installed on both regions, reached through the Platform's
proxy.

| Piece | Where |
|---|---|
| Install | `platform/argocd/`, the `argocd` Kustomization |
| Connector | `platform/argocd-connector.yml`, run once against either region |
| Global's `Cluster` | patched by the same play |

This template ships no catalog apps — `platform/argocd/sites/global/apps/`
(create it) is where they'd go, applied through the Platform's management
gateway the same way `vcluster-platform-identities` already is. Rules:
Server-Side Apply only, always the `/kubernetes/management/...` endpoint
(never a `vcluster platform connect cluster` context), standalone
`ArgoCDApplication`s go in a Project namespace (`p-default`), and replace
the `--insecure-kubeconfig-tls=true` TLS shortcut before production.

Sources: [Connect to Argo CD](https://vcluster.com/docs/platform/integrations/argocd/connect-argocd),
[Deploy applications](https://vcluster.com/docs/platform/integrations/argocd/deploy-applications),
[Multi-region overview](https://vcluster.com/docs/platform/administer/clusters/advanced/multi-region/overview).

## Extending this template

- **Regional cluster**: `platform/access-key` mints a key for the
  already-declared `regional-registrar` identity; the Regional's own
  bootstrap isn't part of this template.
- **Argo CD app**: add `platform/argocd/sites/global/apps/`, then an
  `argocd-apps` Kustomization per region (`dependsOn:
  [vcluster-platform, argocd]`, `kubeConfig.secretRef.name:
  flux-gateway-kubeconfig`).
- **New environment**: copy the closest `cluster.<env>.yaml` and Ansible
  env, then run `cluster/flux-bootstrap` against it.
