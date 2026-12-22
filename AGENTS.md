# AGENTS.md — Repository Engineering Rules

## Non-Negotiable Operational Safety Rules

1. **PowerShell 7+ Runtime**: All lifecycle scripts require PowerShell 7+ (`#Requires -Version 7.0`). Do not introduce Windows PowerShell 5.1 workarounds or Windows-only parameters without `$IsWindows` guards.
2. **Instance & Kubeconfig Isolation**: Always operate through `lab.ps1 -Instance <name>` or explicit `--kubeconfig .work/instances/<instance>/kubeconfig --context <instance>`. Never read or modify `~/.kube/config`, global Docker settings, or foreign Minikube profiles.
3. **Git Safety (`L01.1`)**: Never run `git add -A`, automatic `git commit`, `git push` to external remotes, or history rewrites inside lifecycle tooling. Internal GitOps publication (`publish`, `sync -Publish`) must build isolated bundles from an explicit Git revision (default `HEAD`) or, when explicitly requested via `-IncludeWorkingTree`, from an isolated staging directory with `GIT_DIR` / `GIT_WORK_TREE` bound strictly outside the user's `.git` repository.
4. **No Vendorization (`D05`)**: Never commit third-party Helm charts, CNI manifests, or upstream experiment catalogs into the repository. Record pinned upstream URLs and SHA-256 hashes in `dependencies.lock.json` and document license/patch obligations in `THIRD_PARTY_NOTICES.md`. Runtime downloads go exclusively under `.work/cache/` (gitignored).
5. **Secret Lifecycle Safety (`L01.6`)**: Never commit secrets to Git, print secret values to stdout/logs/reports, or silently regenerate/overwrite existing Kubernetes Secrets or credentials backing existing PVCs.
6. **Platform / Workload Separation (`D03`)**: Keep `gitops/core/` strictly limited to core platform components (`argocd`). Optional capabilities belong in `modules/<name>/` and examples in `examples/<name>/`, both disabled by default. `archive/n8n-poc/` must remain excluded from GitOps snapshots and active deployment graphs.
7. **Honest Reporting (`L01.8`)**: Never report skipped tests (`SKIP`) as passed (`PASS`). Distinguish verified measurements from estimates, and keep Linux compatibility marked unverified until executed on a Linux host.

## Key Commands

- `pwsh ./lab.ps1 doctor [-Instance <name>]`
- `pwsh ./lab.ps1 deps [-All]`
- `pwsh ./lab.ps1 install [-Instance <name>] [-PortOffset <n>] [-Revision <rev>] [-IncludeWorkingTree]`
- `pwsh ./lab.ps1 verify [-Instance <name>] [-PortOffset <n>]`
- `pwsh ./tests/regression.tests.ps1`
