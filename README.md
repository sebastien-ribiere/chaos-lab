# Private Cloud Lab

A lightweight, isolated, reproducible local Kubernetes and GitOps platform foundation for Cloud Native development, architecture experimentation, technical training, and integration/resilience testing.

[Litmus Core sans IHM — 29 scénarios Podtato-Head et 22 expériences](examples/podtato-head/headless/README.md)

## Architecture Overview

- **Runtime (`D02`)**: Minikube (`docker` driver, `containerd`) + Calico CNI (`v3.31.7`), defaulting to a predictable **1-node `minimal` profile** (`4` vCPUs, `4096 MB` RAM, `20g` disk) suited for 16 GB laptops.
- **Core GitOps Control Plane**: Hardened read-only internal Git server (`git-source`) + self-managed Argo CD (`v3.6.4`) reconciling `gitops/core/`.
- **Zero Vendorization (`D05`)**: Official upstream charts and manifests are downloaded on demand and SHA-256 verified against [`dependencies.lock.json`](dependencies.lock.json) into `.work/cache/dependencies/`.
- **Strict Separation (`D03`)**: Historical workloads and optional stacks are excluded from the minimal core:
  - Optional capability module: `modules/litmus/` (LitmusChaos `3.30.0`, disabled by default).
  - Optional example pack: `examples/podtato-head/` (Podtato-head `0.2.7` + chaos scenarios, disabled by default).
  - Archived PoC: `archive/n8n-poc/` (preserved source history, excluded from platform distribution and deployment).
- **Operational Safety (`L01.1`, `L01.2`, `L01.6`)**:
  - Dedicated per-instance kubeconfig, Minikube profile, local ports, PID metadata, and state directory under `.work/instances/<instance>/`.
  - Lifecycle commands never run `git add -A`, never create commits in your working repository, and never push to external remotes.
  - Local credentials are protected with user-only ACLs (`0600` / Windows ACL) and are never silently regenerated over existing secrets or PVCs.

## Prerequisites

- **PowerShell 7+** (`pwsh`) on Windows or Linux
- **Docker** (Docker Desktop on Windows with WSL2 backend, or Docker Engine on Linux)
- **Minikube** `>= 1.39.0`
- **kubectl** (`~v1.34.x`, matching cluster `v1.34.0` within +/-1 minor skew)
- **Helm** `>= 3.16.0`
- **Git** and **tar** (`bsdtar` / GNU `tar`)
- Internet connectivity during initial dependency resolution and container image pulls (air-gapped installation is out of scope).

Run `pwsh ./lab.ps1 doctor` to check all prerequisites without mutating host configuration.

## Quick Start (Minimal Core)

```powershell
pwsh ./lab.ps1 doctor
pwsh ./lab.ps1 install
pwsh ./lab.ps1 verify
pwsh ./lab.ps1 argocd          # Opens loopback port-forward to https://127.0.0.1:8443
```

Multiple isolated instances can run on the same host using `-Instance` and `-PortOffset`:

```powershell
pwsh ./lab.ps1 install -Instance lab2 -PortOffset 100
pwsh ./lab.ps1 verify  -Instance lab2 -PortOffset 100
pwsh ./lab.ps1 destroy -Instance lab2 -ConfirmInstance lab2
```

## Optional Capability Modules & Examples

```powershell
pwsh ./lab.ps1 module list
pwsh ./lab.ps1 module enable litmus
pwsh ./lab.ps1 example enable podtato-head
pwsh ./lab.ps1 sync -Publish
```

## Repository Structure

| Path | Purpose |
|---|---|
| `lab.ps1`, `scripts/` | PowerShell 7 lifecycle CLI, Minikube runtime isolation, secret safety, and upstream dependency resolver |
| `dependencies.lock.json`, `THIRD_PARTY_NOTICES.md` | Version-locked upstream inventory, SHA-256 checksums, patch metadata, and license notices |
| `bootstrap/git-source/` | Hardened internal read-only GitOps repository service (`git://` + `NetworkPolicy`) |
| `platform/argocd/` | Core Argo CD Helm values |
| `gitops/` | Root `Application` (`private-cloud-lab`), `platform` `AppProject`, and `gitops/core/` |
| `modules/litmus/` | Optional LitmusChaos capability module (disabled by default) |
| `examples/podtato-head/` | Optional Podtato-head example pack + project-owned probes patch (disabled by default) |
| `archive/n8n-poc/` | Archived historical `n8n` PoC sources (excluded from distribution and GitOps) |
| `tests/` | Platform acceptance suite (`verify.ps1`) and automated regression suite (`regression.tests.ps1`) |
| `docs/` | Architecture, ADRs, CLI reference, configuration reference, runbooks, troubleshooting, and migration guide |

## Documentation

- [Architecture Overview](docs/architecture/overview.md)
- [Resource Lifecycle & Ownership](docs/architecture/lifecycle.md)
- [Compatibility Matrix](docs/architecture/compatibility-matrix.md)
- [Lifecycle CLI Reference](docs/cli-reference.md)
- [Configuration Reference](docs/configuration.md)
- [Operations Runbook](docs/runbooks/operations.md)
- [Troubleshooting & Known Limitations](docs/troubleshooting/windows.md)
- [Migration Guide (`chaos-lab` -> `private-cloud-lab`)](docs/migration.md)
- [Architecture Decision Records (ADRs)](docs/adr/README.md)
- [Validation Status](docs/validation-status.md)
