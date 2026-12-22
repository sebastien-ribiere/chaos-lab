# Operations Runbook

## 1. Initial Installation (Minimal Profile)

```powershell
pwsh ./lab.ps1 doctor
pwsh ./lab.ps1 install
pwsh ./lab.ps1 verify
```

If you are testing uncommitted local repository edits during development, explicitly pass `-IncludeWorkingTree`:

```powershell
pwsh ./lab.ps1 install -IncludeWorkingTree
```

## 2. Accessing Services (Loopback Only)

```powershell
pwsh ./lab.ps1 argocd
```

Argo CD admin credentials are saved in `.work/instances/<instance>/secrets/argocd.secrets.json` (protected by user-only filesystem permissions).

## 3. Stop / Start Persistence

```powershell
pwsh ./lab.ps1 stop
pwsh ./lab.ps1 start
```

Persistent volumes (`git-source/git-data`, plus any enabled module PVCs) are retained across `stop` and `start`.

## 4. Enabling Optional Capabilities (Litmus / Podtato-head)

```powershell
pwsh ./lab.ps1 module enable litmus
pwsh ./lab.ps1 example enable podtato-head
pwsh ./lab.ps1 sync -Publish
pwsh ./lab.ps1 verify
```

> [!WARNING]
> Enabling `litmus` and `podtato-head` adds MongoDB, ChaosCenter, 5 Litmus controllers, and 6 Podtato-head microservices. Increase `MemoryMb` (e.g. `PCL_MEMORY_MB=6144`) if running all optional stacks simultaneously.

## 5. Multi-Instance Parallel Execution

Run a second isolated instance without colliding with the default `pcl` instance or any pre-existing `chaos-lab` cluster:

```powershell
pwsh ./lab.ps1 install -Instance test2 -PortOffset 200
pwsh ./lab.ps1 verify  -Instance test2 -PortOffset 200
pwsh ./lab.ps1 destroy -Instance test2 -ConfirmInstance test2
```

## 6. Automated Regression Suite

```powershell
pwsh ./tests/regression.tests.ps1
```
