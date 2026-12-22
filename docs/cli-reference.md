# Lifecycle Command Reference (`lab.ps1`)

All commands require **PowerShell 7+** (`pwsh`). Common isolation flags accepted by every command:

- `-Instance <name>` (or `PCL_INSTANCE`): Target instance identity (default from `lab.config.json`: `pcl`).
- `-PortOffset <int>` (or `PCL_PORT_OFFSET`): Offset added to all configured local ports for parallel instances.

## Core Lifecycle Commands

| Command | Options | Behavior |
|---|---|---|
| `doctor` | — | Checks PowerShell 7+, host RAM/CPUs, required CLI versions (`git`, `docker`, `minikube`, `kubectl`, `helm`, `tar`), Docker daemon, WSL2 status (Windows), port availability/ownership, Minikube profile ownership collision, and `dependencies.lock.json` integrity. Never installs host packages. |
| `deps` | `[-All]` | Downloads and SHA-256 verifies required upstream artifacts into `.work/cache/dependencies/`. Use `-All` to pre-cache optional modules and examples too. |
| `install` | `[-Revision <rev>] [-IncludeWorkingTree]` | Runs `doctor`, resolves dependencies, creates/starts isolated Minikube + Calico cluster, writes in-cluster ownership marker, deploys hardened `git-source`, publishes isolated GitOps snapshot, installs/adopts Argo CD, and waits for `Synced/Healthy`. Never modifies Git working tree/index/remote. |
| `start` | — | Validates ownership, resumes stopped Minikube instance, resynchronizes dedicated kubeconfig, waits for `git-source` & `argocd`, preserves all PVCs. |
| `stop` | — | Validates ownership, terminates only verified owned port-forwards, stops Minikube instance (`PVCs` preserved). |
| `status` | — | Prints active instance, enabled modules/examples, nodes, Argo CD Applications, and non-running pods. |
| `publish` | `[-Revision <rev>] [-IncludeWorkingTree]` | Builds an isolated Git bundle from `<rev>` (default `HEAD`, or working tree copy if `-IncludeWorkingTree` is passed), pushes to internal `git-source` only, and triggers Argo CD hard refresh. |
| `sync` | `[-Publish] [-Revision <rev>] [-IncludeWorkingTree]` | Triggers Argo CD hard refresh (and internal snapshot publication if `-Publish` is specified) and waits for convergence. |
| `verify` | `[-Chaos]` | Runs `tests/verify.ps1`, emitting separate `PASS` / `FAIL` / `SKIP` counts and writing reports to `.work/instances/<id>/reports/`. |
| `argocd` | — | Opens loopback port-forward (`127.0.0.1:<ArgoCdPort>`) to Argo CD UI. Credentials are stored in `.work/instances/<id>/secrets/argocd.secrets.json` (never printed to stdout/logs). |
| `destroy` | `[-ConfirmInstance <name>]` | Validates local and in-cluster ownership, stops owned port-forwards, deletes only the target Minikube profile, and removes `.work/instances/<id>/`. Prompts for exact instance name unless `-ConfirmInstance` matches. |

## Optional Module & Example Commands

| Command | Behavior |
|---|---|
| `module list` | Lists available optional capability modules (`litmus`) and activation state. |
| `module enable <name>` / `disable <name>` | Enables or disables an optional module for the target instance, enforcing declared dependencies (`requiresModules`). |
| `example list` | Lists available example packs (`podtato-head`) and activation state. |
| `example enable <name>` / `disable <name>` | Enables or disables an example pack, verifying required capability modules are enabled first. |
| `example profile podtato-head <fragile\|resilient>` | Records the example profile in `.work/instances/<id>/state/activation.json` without modifying tracked Git files. |
| `portal` / `app` | Opens loopback port-forwards for optional `litmus` ChaosCenter or `podtato-head` UI when enabled. |
| `registry` | (module `registry`) Starts the per-instance push relay and prints the push endpoint `127.0.0.1:<Ports.Registry>`; Pods pull `localhost:5000/<repo>@sha256:<digest>`. See `docs/j1/platform.md`. |
| `gateway` | (module `gateway`) Opens a loopback port-forward `127.0.0.1:<Ports.Gateway>` to the shared Gateway; use `http://<app>.<instance>.localtest.me:<port>/`. |
