# Troubleshooting & Known Limitations

## 1. Common Issues & Diagnostics

| Symptom | Cause | Resolution |
|---|---|---|
| `doctor` or `install` refuses pre-existing Minikube profile | A Minikube profile with the same name exists without `.work/instances/<id>/instance.json` (e.g., legacy `chaos-lab`). | Choose a distinct instance name (`-Instance <name>`) or migrate/remove the legacy profile manually. |
| Port collision error (`127.0.0.1:<port> is already bound`) | Another Private Cloud Lab instance or host service owns the loopback port. | Pass `-PortOffset <N>` (e.g., `-PortOffset 100`) or change `Ports` in `lab.config.json`. |
| `Secret safety check failed` (drift or orphan PVC) | Local `.work/instances/<id>/secrets/*.secrets.json` is missing or differs from the live Kubernetes Secret / PVCs. | Restore the local secret backup or inspect the cluster secret; Private Cloud Lab refuses to overwrite persistent credentials automatically. |
| Dependency download or SHA-256 verification error | Offline environment, transient network failure, or upstream mismatch. | Check network connectivity to GitHub / `raw.githubusercontent.com` and re-run `pwsh ./lab.ps1 deps`. |
| `kubectl` +/-3 minor skew warning in `doctor` | Host `kubectl` version differs from cluster `v1.34.0` by >1 minor release. | Functional in L01 tests with `kubectl v1.37.1`, though matching `v1.34.x` is recommended. |

## 2. Known Limitations (L01 Baseline)

1. **Linux Execution Untested**: Cross-platform PowerShell 7 guards are implemented, but all L01 execution tests ran on Windows 11 + Docker Desktop (WSL2). Linux execution remains unverified.
2. **Internet Prerequisite**: Initial dependency resolution (`dependencies.lock.json`) and container image pulls require internet access; air-gapped installation is out of scope.
3. **`git-source` First-Boot `apk fetch`**: The `git-source` pod caches `git-daemon` from Alpine CDN into `/data/.apk-cache` on first boot (subsequent restarts run offline from the PVC cache).
4. **No Container Image Digest Pinning or Local OCI Registry Yet**: Deferred to subsequent roadmap milestones (D01).
5. **No Automated Secret Rotation**: Manual procedure is documented in `docs/architecture/lifecycle.md`.
6. **Optional Litmus Module Uses Legacy Bitnami Image**: `litmus` chart `3.30.0` subchart references `bitnamilegacy/mongodb:8.0.13-debian-12-r0` (SSPL-1.0); disabled by default.
