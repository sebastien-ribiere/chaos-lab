# Compatibility Matrix

Versions recorded in [`dependencies.lock.json`](../../dependencies.lock.json) as of Mission L01.

| Component | Locked Version | Origin | License | L01 Verification Status |
|---|---|---|---|---|
| **PowerShell** | `>= 7.0` (`7.7.1` tested on Windows 11) | Microsoft PowerShell | MIT | **Verified on Windows 11**; Linux `pwsh` compatibility coded but **not executed on Linux** |
| **Kubernetes** | `v1.34.0` | Minikube preload | Apache-2.0 | **Verified** on 1-node `minimal` profile |
| **Minikube** | `>= 1.39.0` (`v1.39.0` tested) | `kubernetes/minikube` | Apache-2.0 | **Verified** (`docker` driver, `containerd 2.3.4`) |
| **Calico CNI** | `v3.31.7` | `projectcalico/calico` | Apache-2.0 | **Verified** (SHA-256 checked, pod-level `NetworkPolicy` allow/deny PASS) |
| **Argo CD** | Chart `10.20.4` / App `v3.6.4` | `argoproj/argo-helm` | Apache-2.0 | **Verified** (SHA-256 checked, self-managed `Synced/Healthy`) |
| **Redis (Argo CD)** | `8.6.4-alpine` | `ecr-public.aws.com/docker/library/redis` | RSALv2 / SSPLv1 / AGPL-3.0-only | **Verified** in minimal core |
| **Alpine Git (`git-source`)** | `2.47.2` | `docker.io/alpine/git` | MIT / GPL-2.0-only | **Verified** (`--enable=receive-pack` removed, `NetworkPolicy` enforced) |
| **LitmusChaos (Optional)** | `3.30.0` (Agent `3.30.1`) | `litmuschaos/litmus-helm` & `chaos-charts` | Apache-2.0 (+ MongoDB SSPL-1.0) | **Staging & Kustomize render verified** (53 `ChaosExperiment`s); disabled by default |
| **Podtato-head (Optional)** | `0.2.7` + probes patch | `podtato-head/podtato-head` | Apache-2.0 | **Patch + Helm render verified** (6 deployments); disabled by default |

## Host OS Status

- **Windows 11 + Docker Desktop (WSL2) + PowerShell 7.7.1**: Fully executed and qualified on minimal single-node profile (`pcl-l01-test`).
- **Linux + PowerShell 7+**: Cross-platform guards (`$IsWindows`, `$IsLinux`, `/proc/meminfo`, `chmod 600`, `/proc/<pid>/cmdline`, `Start-Process` without `-WindowStyle`) are implemented, **but Linux execution has not been tested in L01 and must not be claimed as verified until tested on Linux**.
- **Windows PowerShell 5.1**: Explicitly discontinued (`#Requires -Version 7.0`).
