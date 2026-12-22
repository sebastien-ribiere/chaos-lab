# Migration Guide: `chaos-lab` -> `private-cloud-lab` (L01)

This guide covers breaking changes for operators upgrading from the inherited `chaos-lab` baseline (`6ee1ccb054bab2097f4e69798da25234710f9402`).

> [!IMPORTANT]
> **No Automatic Data Migration**: Private Cloud Lab L01 does **not** automatically migrate or delete existing `chaos-lab` clusters, PVCs, `.kube/config`, or `.work/secrets.json` files. Existing `chaos-lab` instances are protected by ownership checks.

## Key Breaking Changes

1. **PowerShell 7 Required**: Windows PowerShell 5.1 is no longer supported. Invoke all commands with `pwsh ./lab.ps1 ...`.
2. **Explicit Instance Identity**: Default profile name changed from hardcoded `chaos-lab` to configurable `pcl` (`.work/instances/<instance>/kubeconfig`). Existing `chaos-lab` Minikube profiles are untouched and protected from accidental modification.
3. **No Implicit Git Commits or Pushes**: `lab.ps1 install` and `lab.ps1 publish` no longer run `git add -A`, commit working-tree changes, or push to `origin`.
   - Committed `HEAD` is published by default.
   - Pass `-IncludeWorkingTree` explicitly when testing uncommitted local edits.
4. **Minimal Core by Default**: `install` deploys only Minikube + Calico, `git-source`, and Argo CD.
   - `litmus` is now an optional capability module (`pwsh ./lab.ps1 module enable litmus`).
   - `podtato-head` is now an optional example pack (`pwsh ./lab.ps1 example enable podtato-head`).
   - `n8n` PoC has been moved to `archive/n8n-poc/` and excluded from the platform.
5. **No `vendor/` Directory**: `lab.ps1 vendor` and `versions.lock.yaml` are replaced by `pwsh ./lab.ps1 deps` and `dependencies.lock.json`.
6. **Configuration Schema (`lab.config.json`)**: `Topology: "auto"` is replaced by explicit `Profile: "minimal"` (`Nodes: 1`, `MemoryMb: 4096`) or `"multinode"`. Environment variables use the `PCL_*` prefix.

## Recommended Clean Start for Existing `chaos-lab` Users

1. Back up any needed data from your existing `chaos-lab` cluster (if required) and stop or delete the old cluster manually (`minikube delete -p chaos-lab`) when ready.
2. Pull the refactored `private-cloud-lab` branch and verify prerequisites: `pwsh ./lab.ps1 doctor`.
3. Provision the new isolated minimal instance: `pwsh ./lab.ps1 install`.
