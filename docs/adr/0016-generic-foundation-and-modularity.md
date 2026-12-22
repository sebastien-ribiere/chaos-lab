# ADR-0016: Generic Minimal Core and Optional Module Separation

- Status: Accepted
- Date: 2026-12-12
- Context: Mission L01 (`D01`, `D03`, `L01.3`)

## Context

The inherited root App-of-Apps unconditionally deployed LitmusChaos (`53` `ChaosExperiment`s, MongoDB, ChaosCenter, 5 controllers) and Podtato-head (`13` pods + 42 `WorkflowTemplate`s), while PR #1 embedded an `n8n` + `pgvector` PoC under the Sustainable Use License inside the repository.

## Decision

1. Restrict the default core platform (`gitops/core/`) to `argocd` on top of Minikube + Calico + `git-source`.
2. Isolate LitmusChaos as an opt-in capability module (`modules/litmus/module.json`, disabled by default).
3. Isolate Podtato-head as an opt-in example pack (`examples/podtato-head/example.json`, disabled by default) with an explicit `requiresModules: ["litmus"]` dependency rule.
4. Relocate `n8n` PoC sources to `archive/n8n-poc/` to preserve source history while excluding it from GitOps snapshots, platform distribution, and active deployment graphs.

## Consequences

- Minimal installations stay lightweight (~`2.0 GiB` container RSS) and free of course-specific or non-OSI workloads.
- Activating or deactivating modules/examples updates per-instance state without mutating tracked repository files.
