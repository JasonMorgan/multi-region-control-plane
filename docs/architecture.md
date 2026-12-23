# Architecture notes

Deeper design rationale for decisions referenced throughout `config/` and
`platform/` as "see docs/architecture.md". The root [README](../README.md)
covers what this repo deploys and how to run it; this file covers *why* a
few of the less obvious choices were made.

## High availability

Each region (`gcp_region_a`, `gcp_region_b`) is its own independent
3-node vCluster Standalone HA cluster, each running a full copy of
vCluster Platform, sharing one Cloud SQL database (see
`config/terraform/gcp/database.tf` and `config/terraform/gcp/firewall.tf`'s
`internal` rule: a separate 3-node cluster sharing the one Cloud SQL
database, not nodes joining the other region's cluster). Nothing at the
node level — etcd, Cilium, the Kubernetes API — ever crosses the region
boundary; only the database and the Platform's own shared schema do.

Nodes join strictly sequentially (`cluster/setup.yml`'s `serial: 1`),
never in parallel — vcluster's own HA docs require control-plane joins to
happen one at a time. This split (seed first, then joiners one by one) is
also what makes an in-place version upgrade of an HA cluster safe with no
extra logic: never more than one etcd member restarts at once. Three
nodes is the quorum size for Standalone HA (`variables.tf`'s
`nodes_per_region`); changing it needs a matching change to the zone list,
not just the count.

Three HA endpoint modes are supported (`group_vars`' `ha_endpoint_mode`),
picked per environment:

- **`daemon_lb`** — what every environment in this repo actually uses.
  Every node, control-plane and worker alike, fans its own API traffic
  out across all control-plane members through a local daemon on
  `127.0.0.1:{{ daemon_lb_port }}`. No VIP, no external LB, no single
  stable admin-facing endpoint — that's the tradeoff for not depending on
  either one. `controlPlane.endpoint`/`kubeVip.enabled` stay unset in
  this mode.
- **`kube_vip`** — a floating VIP on `ha_vip_interface`, requiring
  `ha_vip`/`ha_vip_gateway` to be set.
- **`external_lb`** — a caller-provided `ha_external_endpoint`.

`kube_vip`/`external_lb` give every node a single stable address
(`controlPlane.endpoint`) for admin `kubectl` access and for workers to
dial when joining, at the cost of that address being a dependency.
`daemon_lb` has no such address, by design — see `kubeconfig.yml`'s own
comment on what that costs the generated kubeconfig.

Global — this repo's own multi-region Platform — always self-joins as a
worker (`control_plane_join_node: true` in every environment's
`group_vars`), unlike a Regional control plane at real scale, which can
carry enough external worker nodes that joining itself as one more node
is unnecessary (see `vcluster.yaml.j2`'s `standalone.joinNode.enabled`).

## Scale tuning

`config/ansible/common/playbooks/cluster/vars/scale-profiles.yml` holds
Regional-only profiles (`single-node`, `p5`, `p6`) for a control plane
that needs to carry a large number of private GPU/CPU worker nodes — not
used by any environment in *this* repo (Global never runs at that scale
here), but shared with Regional's own bootstrap, which isn't part of this
template (see the root README's "Extending this template"). The numbers
come from vcluster's own sizing-and-performance guidance (P5/P6 resource
profiles), with etcd/CoreDNS/konnectivity replica counts sized
proportionally for a large worker-node count. There is no vcluster-published
"tested to exactly N real nodes" ceiling — treat these as best-available
starting points, not verified limits, and re-check against the current
CoreDNS/konnectivity scaling guidance before relying on them for a real
build.

`GOGC`/`GOMEMLIMIT` tune the embedded apiserver/controller-manager/
scheduler binary's Go runtime through a systemd drop-in
(`vcluster-scale-tuning.conf.j2`), staged only when `scale_profile` is set
to something other than `single-node`.

## Why Ansible stages secrets and Flux installs charts

Credential minting — the admin password, AccessKeys, the Argo CD
connector token, the Flux gateway kubeconfig — lives in Ansible, not
Flux, because none of it is a chart install. Flux's job is reconciling
declared `HelmRelease`/`Kustomization` state from Git, and a
freshly-minted credential has no stable declared form to reconcile *to*:
an `OwnedAccessKey`'s value is generated server-side and surfaced exactly
once (see this repo's [CLAUDE.md](../CLAUDE.md)), which isn't something
Flux's drift-correcting reconcile loop can own. Ansible runs these as
one-shot operator steps instead — idempotent, rerunnable on demand, and
never touching Git.

## License-on-first-boot race

`platform/openbao-secretstore/externalsecret-license.yaml`'s
`vcluster-platform-license` `ExternalSecret` must exist *before* the
Platform's first boot — a Platform that starts with no license `Secret`
at all behaves differently than one that starts unlicensed-but-present.
So the license `ExternalSecret` sits ahead of `vcluster-platform` in Git
(one of its `dependsOn`/`healthChecks`), rather than relying on it to
catch up a few reconciles later.

## Networking

Cilium's `enableIPv4Masquerade` is set explicitly rather than left to
auto-detection: auto-detection can leave pod egress un-masqueraded, which
GCP's anti-spoofing checks on the VPC then silently drop — see
`cilium-values.yaml.j2`.
