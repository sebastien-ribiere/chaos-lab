# ADR-0014: Instance Identity, Ownership Validation, and PowerShell 7 CLI

- Status: Accepted
- Date: 2026-12-12
- Context: Mission L01 (`D02`, `D04`, `L01.2`, `L01.4`, `L01.5`)

## Context

The inherited `chaos-lab` tooling hardcoded profile `chaos-lab`, relied on `.kube/config` and `.work/pf-*.pid` without process ownership checks, implicitly selected a 3-node topology on 16 GB laptops via `Topology: auto`, and contained Windows PowerShell 5.1 workarounds alongside Windows-only `Start-Process -WindowStyle Hidden` calls.

## Decision

1. Standardize the lifecycle CLI on **PowerShell 7+** (`#Requires -Version 7.0`) and encapsulate Minikube runtime operations behind `scripts/runtime/minikube.ps1`.
2. Introduce an explicit laboratory instance identity (`-Instance` / `PCL_INSTANCE`, default `pcl`) and port offset (`-PortOffset` / `PCL_PORT_OFFSET`), isolating kubeconfig, Minikube profile, logs, temporary files, secrets, activation state, and port-forward metadata under `.work/instances/<instance>/`.
3. Validate ownership before modifying or destroying clusters or terminating processes (`instance.json` + in-cluster `ConfigMap/pcl-instance-ownership` UID + process `startTimeUnixMs` and command line).
4. Replace `Topology: auto` with an explicit 1-node `minimal` default (`4` vCPUs, `4096 MB`, `20g`) targeting 16 GB developer laptops.

## Consequences

- Multiple Private Cloud Lab instances can coexist without colliding with each other, unrelated host services, or pre-existing `chaos-lab` profiles.
- Windows PowerShell 5.1 is discontinued. Linux `pwsh` compatibility is coded via `$IsWindows` / `$IsLinux` branches and remains flagged unverified until executed on Linux.

## Amendment 1 (2026-12-19, L01.1 hardening — supersedes parts of Decision 3)

Review finding (P0): ownership was not *positively* proven. `destroy` only checked the in-cluster marker when the
cluster was `Running`, `Assert-LabContext` accepted a missing marker, and the marker could be written onto a
pre-existing profile, implicitly adopting it.

Evolved decision (owner-approved option A):

1. `instance.json` moves to **schemaVersion 2** with an `ownership` block: `state` (`creating` → `owned`),
   `runtimeDriver`, the Docker **container ID** of the primary node and the **`kube-system` namespace UID**,
   both recorded right after this tool created the profile.
2. The in-cluster marker `kube-system/pcl-instance-ownership` is written **only** right after a creation performed by
   this tool (`kubectl create`, never `apply`) and is **mandatory** in `Assert-LabContext`, together with a matching
   `kube-system` UID.
3. Every mutation of an existing profile (`start`, `stop`, `destroy`) first requires the container ID to match, whatever
   the runtime status; when the API is reachable the marker and `kube-system` UID must match as well. A profile left in
   `creating` state (interrupted creation) is never touched automatically.
4. Schema v1 records are migrated **only with proof** (running cluster, dedicated context, matching marker UID).
   A stopped v1 cluster is refused; the operator starts it explicitly. No historical or foreign profile is ever adopted;
   uncertainty means refusal.
5. Port-forward ownership requires a readable command line containing the exact kubeconfig path, local port and
   `--context <instance>` token; arguments are quoted explicitly (paths with spaces), output goes to instance log files,
   and the listener PID is checked after start. `doctor` no longer reads the user's global kubeconfig.

Original Decision 3 remains the intent; this amendment defines what counts as proof.
