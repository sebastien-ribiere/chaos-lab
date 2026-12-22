# Architecture Overview

## 1. Platform Foundation Topology

```text
Host Workstation (PowerShell 7+, Docker, Minikube, kubectl, helm, git, tar)
  ├── Instance Isolation (.work/instances/<id>/)
  │     ├── instance.json        (ownership UID, profile, ports)
  │     ├── kubeconfig           (dedicated KUBECONFIG; ~/.kube/config untouched)
  │     ├── secrets/             (ACL-restricted local secret stores)
  │     ├── state/activation.json (enabled optional modules & examples)
  │     ├── pids/pf-*.json       (PID + startTimeUnixMs + cmdline ownership)
  │     └── logs/, reports/, tmp/
  ├── Shared Upstream Cache (.work/cache/dependencies/)
  │     └── SHA-256 verified upstream archives & Calico manifest (no vendor/)
  └── Minikube Instance '<id>' (Docker driver, containerd, K8s v1.34.0, 1 node minimal default)
        ├── kube-system          : Calico CNI v3.31.7, CoreDNS, storage-provisioner, pcl-instance-ownership CM
        ├── git-source           : Read-only git-daemon (:9418, NetworkPolicy restricted, receive-pack disabled)
        │                          serving platform.git, upstream-charts.git (+ chaos-charts.git if litmus enabled)
        └── argocd               : Self-managed Argo CD v3.6.4 + Root Application 'private-cloud-lab'
                                   └── gitops/core/ (argocd by default; enabled modules/examples injected in snapshot)
```

## 2. Separation of Layers (D03)

1. **Core Platform (`bootstrap/`, `platform/`, `gitops/core/`, `gitops/projects/platform.yaml`)**:
   - Minimal single-node foundation containing only Minikube + Calico, `git-source`, and Argo CD (`argocd`).
2. **Optional Capability Modules (`modules/`)**:
   - `modules/litmus/`: LitmusChaos `3.30.0` (ChaosCenter, MongoDB with capped WiredTiger cache, Agent, and upstream fault catalog). Disabled by default (`defaultEnabled: false`).
3. **Optional Example Packs (`examples/`)**:
   - `examples/podtato-head/`: Podtato-head `0.2.7` microservices, `fragile`/`resilient` profiles, probes patch (`examples/podtato-head/patches/podtato-head-probes.patch`), and 42 chaos scenarios. Explicitly depends on `modules/litmus` and is disabled by default.
4. **Archived Historical PoC (`archive/n8n-poc/`)**:
   - Historical `n8n` + `pgvector` PoC retained only for source preservation; excluded from GitOps snapshots and platform distribution.

## 3. Security & Isolation Guardrails

- **Git Non-Mutation**: `publish` and `sync -Publish` build an isolated bundle in `.work/instances/<id>/tmp/` using `git archive` (or an isolated staging copy when `-IncludeWorkingTree` is explicitly requested) and never touch the user's `.git/index`, `HEAD`, or `origin` remote.
- **Process & Cluster Ownership**: Every destructive operation (`stop`, `destroy`, `Stop-PortForward`) validates ownership metadata (`instance.json`, `pcl-instance-ownership` ConfigMap UID, process `startTimeUnixMs`, and process command line).
- **Network Segmentation**: `git-source` drops `--enable=receive-pack` and restricts `:9418` ingress via `NetworkPolicy` to `argocd` and `litmus` namespaces.
- **Secret Safety**: Credentials are created only on fresh installations (`create -f -`), never silently overwritten, and never written to Git, stdout, or logs.
