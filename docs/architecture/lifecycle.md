# Resource Lifecycle & Ownership

## 1. Ownership Matrix

| Resource | Scope / Namespace | Lifecycle | Owner | Notes |
|---|---|---|---|---|
| `.work/instances/<id>/*` | Host filesystem | Created on `install`, removed on `destroy` | `lab.ps1` | Isolated per instance (`instance.json`, `kubeconfig`, `secrets/`, `pids/`, `state/`, `logs/`, `reports/`). |
| `.work/cache/dependencies/` | Host filesystem | Shared untracked download cache | `scripts/dependencies.ps1` | Verified by SHA-256 against `dependencies.lock.json` on every resolution. |
| Minikube profile `<id>` | Host Docker / `~/.minikube` | Created on `install`, stopped on `stop`, deleted on `destroy` | `scripts/runtime/minikube.ps1` | Refuses to operate if a pre-existing profile lacks matching `instance.json`. |
| `ConfigMap/pcl-instance-ownership` | `kube-system` | Permanent for cluster lifetime | `scripts/runtime/minikube.ps1` | Stores `instanceName` and `instanceUid` checked before operations and destruction. |
| `git-source` (`Deployment`, `PVC/git-data`, `NetworkPolicy`) | `git-source` | Bootstrap (outside Argo CD) | `lab.ps1` (`Install-GitSource`) | Receives isolated Git bundles via `kubectl exec -i`; serves read-only `git://`. |
| Argo CD (`Deployment`s, `StatefulSet`, `Secret/argocd-initial-admin-secret`) | `argocd` | Initial `helm upgrade --install`, then self-managed | `helm` -> `Application/argocd` | Password reference backed up to `.work/instances/<id>/secrets/argocd.secrets.json`. |
| Root `Application/private-cloud-lab` & `AppProject/platform` | `argocd` | Permanent | `lab.ps1 install` | Watches `gitops/core/` in `platform.git`. |
| Optional `litmus` & `podtato-head` resources | `litmus`, `podtato-head` | Opt-in per instance (`activation.json`) | Argo CD (`module-litmus`, `example-podtato-head`) | Absent from minimal profile unless explicitly enabled. |

## 2. State Transitions

1. `doctor` -> validates host prerequisites, lockfile, ports, and foreign profile non-collision.
2. `install` -> resolves SHA-256 dependencies -> provisions Minikube + Calico -> deploys `git-source` -> publishes isolated snapshot -> bootstraps Argo CD -> waits for `Synced/Healthy`.
3. `stop` -> validates ownership -> stops verified `kubectl` port-forwards -> `minikube stop -p <id>` (preserves PVCs).
4. `start` -> validates ownership -> resumes Minikube -> resynchronizes dedicated kubeconfig -> waits for `git-source` and `argocd`.
5. `destroy` -> validates ownership (local metadata + in-cluster UID when running) -> stops port-forwards -> `minikube delete -p <id>` -> removes `.work/instances/<id>/`.

## 3. Secret Lifecycle & Recovery Procedures

### Rules Enforced (`scripts/secrets.ps1`)
- Fresh install with no cluster Secret and no PVCs -> generates random credentials into `.work/instances/<id>/secrets/<scope>.secrets.json` (user-only ACL) and creates Kubernetes Secret via `kubectl create -f -`.
- Local store matches cluster Secret -> idempotent no-op.
- Drift between local store and cluster Secret -> **fails safely** (`Stop-Lab`).
- Missing local store when cluster Secret or persistent PVCs already exist -> **fails safely** (`Stop-Lab`).

### Manual Recovery & Future Credential Rotation Procedure
1. **Lost local secret store while cluster/PVC still exists**:
   - Export the live secret from the cluster using the dedicated kubeconfig (`kubectl --kubeconfig .work/instances/<id>/kubeconfig -n <ns> get secret <name> -o json`) or restore `.work/instances/<id>/secrets/<scope>.secrets.json` from backup.
   - Re-run `pwsh ./lab.ps1 install -Instance <id>`.
2. **Intentional future credential rotation (manual procedure until automated rotation is introduced)**:
   - Rotate credentials inside the backing database/service first (e.g., MongoDB user password or ChaosCenter admin password).
   - Update `.work/instances/<id>/secrets/<scope>.secrets.json` to match.
   - Replace the Kubernetes `Secret` explicitly and restart dependent pods (`kubectl rollout restart`).
