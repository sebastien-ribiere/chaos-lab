# Configuration Reference

## 1. `lab.config.json`

Default configuration committed at repository root:

```json
{
  "InstanceName": "pcl",
  "Profile": "minimal",
  "Nodes": 1,
  "Cpus": 4,
  "MemoryMb": 4096,
  "DiskSize": "20g",
  "KubernetesVersion": "v1.34.0",
  "Driver": "docker",
  "Runtime": "containerd",
  "Ports": {
    "ArgoCd": 8443,
    "Litmus": 9091,
    "ExampleApp": 8080
  }
}
```

### Validation Rules (`Test-LabConfigObject`)
- `InstanceName`: lowercase alphanumeric and hyphens (`^[a-z0-9]([-a-z0-9]{0,28}[a-z0-9])?$`).
- `Profile`: explicit `'minimal'` (`Nodes = 1`) or `'multinode'` (`Nodes >= 2`). Legacy `'auto'` host-memory autodetection is rejected.
- `Cpus`: `>= 2`.
- `MemoryMb`: `>= 2048` (`4096` recommended for `minimal` 16 GB laptop profile).
- `DiskSize`: `<number>g|m` (e.g., `20g`).
- `KubernetesVersion`: explicit semver `vX.Y.Z` (`v1.34.0`).
- `Runtime`: `containerd`.
- `Ports`: unique unprivileged ports (`1024..65535`).

## 2. Environment Variable Overrides

| Variable | Overrides |
|---|---|
| `PCL_INSTANCE` | `InstanceName` |
| `PCL_PROFILE` | `Profile` (`minimal` or `multinode`) |
| `PCL_NODES` | `Nodes` |
| `PCL_CPUS` | `Cpus` |
| `PCL_MEMORY_MB` | `MemoryMb` |
| `PCL_DISK_SIZE` | `DiskSize` |
| `PCL_KUBERNETES_VERSION` | `KubernetesVersion` |
| `PCL_DRIVER` | `Driver` |
| `PCL_PORT_OFFSET` | Integer offset added to all `Ports` |
| `PCL_ARGOCD_PORT`, `PCL_LITMUS_PORT`, `PCL_APP_PORT` | Individual local loopback ports |
| `PCL_WORK_ROOT`, `PCL_CACHE_DIR` | Untracked instance/cache storage directories |
