#Requires -Version 7.0
# Private Cloud Lab — Minikube Runtime Isolation Module (D02, L01.2, L01.4)
# Encapsulates Minikube operations for the single supported provider without speculative abstractions.
# Never modifies global Docker, WSL2, or user ~/.kube/config settings.
#
# Ownership model (instance.json schemaVersion 2, L01.1 hardening):
#   - A profile is created ONLY when it does not exist; the in-cluster marker is written ONLY right after that creation.
#   - Positive proof recorded at creation: Docker container ID of the primary node + kube-system namespace UID.
#   - Any mutation (start/stop/destroy) of an existing profile requires the container ID to match; when the API is
#     reachable the mandatory in-cluster marker and kube-system UID must match too. Uncertainty => refusal.
#   - schemaVersion 1 records are migrated only with proof (running cluster + matching in-cluster marker UID).

function Get-MinikubeProfiles {
    $raw = Invoke-Native -File 'minikube' -Arguments @('profile', 'list', '-o', 'json') -AllowFail -Quiet
    if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
    try {
        # Strip any non-JSON warning lines emitted by minikube before `{`
        $idx = $raw.IndexOf('{')
        if ($idx -lt 0) { return @() }
        $parsed = $raw.Substring($idx) | ConvertFrom-Json
        $valid = @()
        if ($parsed.valid)   { $valid += @($parsed.valid) }
        if ($parsed.invalid) { $valid += @($parsed.invalid) }
        return $valid
    } catch {
        return @()
    }
}

function Test-MinikubeProfileExists {
    $null = Get-LabConfig
    return [bool](Get-MinikubeProfiles | Where-Object { $_.Name -ceq $script:InstanceName })
}

function Get-RuntimeClusterStatus {
    $null = Get-LabConfig
    $raw = Invoke-Native -File 'minikube' -Arguments @('status', '-p', $script:InstanceName, '--format', '{{.Host}}') -AllowFail -Quiet
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -match '^\s*(Running|Stopped|Paused|Error|Nonexistent)\s*$') {
            return $Matches[1]
        }
    }
    if (-not (Test-MinikubeProfileExists)) { return 'Nonexistent' }
    return 'Stopped'
}

function Get-RuntimeContainerId {
    # Docker driver: the primary node container is named after the profile. Returns $null when it cannot be proven.
    $cfg = Get-LabConfig
    if ([string]$cfg.Driver -ne 'docker') { return $null }
    $out = Invoke-Native -File 'docker' -Arguments @('container', 'inspect', '--format', '{{.Id}}', $script:InstanceName) -AllowFail -Quiet -StdoutOnly
    if ($global:LabExit -ne 0) { return $null }
    $id = ([string]$out).Trim()
    if ($id -match '^[0-9a-f]{64}$') { return $id }
    return $null
}

function Assert-RuntimeOwnership {
    # Returns @{ ProfileExists; Metadata }. Throws unless the profile is absent (and creation allowed) or positively owned.
    param([switch]$AllowCreate)
    $null = Get-LabConfig
    $profileExists = Test-MinikubeProfileExists
    $meta = Get-InstanceMetadata
    if ($meta) { Assert-InstanceMetadataShape -Metadata $meta }

    if (-not $profileExists) {
        if (-not $meta -and -not $AllowCreate) {
            Stop-Lab "Instance '$($script:InstanceName)' is not initialized ($($script:InstanceMetaFile) not found)."
        }
        return [pscustomobject]@{ ProfileExists = $false; Metadata = $meta }
    }

    if (-not $meta) {
        Stop-Lab "Minikube profile '$($script:InstanceName)' already exists on this host, but no Private Cloud Lab ownership record exists at '$($script:InstanceMetaFile)'. Refusing to modify or overwrite a pre-existing or foreign Minikube profile."
    }

    if ([int]$meta.schemaVersion -lt 2) {
        $meta = Invoke-OwnershipMigration -Metadata $meta
    }
    if ($meta.ownership.state -ne 'owned') {
        Stop-Lab "Minikube profile '$($script:InstanceName)' exists but its creation by Private Cloud Lab never completed (ownership state '$($meta.ownership.state)'). It cannot be proven to be ours; refusing to modify it. Inspect it and remove it manually ('minikube delete -p $($script:InstanceName)') if appropriate."
    }
    $recorded = [string]$meta.ownership.containerId
    $actual = Get-RuntimeContainerId
    if (-not $actual -or -not $recorded -or $actual -cne $recorded) {
        Stop-Lab "Ownership proof failed for Minikube profile '$($script:InstanceName)': node container ID is '$actual' but '$recorded' was recorded at creation (or Docker is unreachable). Refusing to modify a profile that cannot be proven to be ours."
    }
    return [pscustomobject]@{ ProfileExists = $true; Metadata = $meta }
}

function Invoke-OwnershipMigration {
    # schemaVersion 1 -> 2 ONLY with positive proof: running cluster, dedicated context, matching in-cluster marker UID.
    param([Parameter(Mandatory)]$Metadata)
    $status = Get-RuntimeClusterStatus
    if ($status -ne 'Running') {
        Stop-Lab "Instance '$($script:InstanceName)' has schema v1 ownership metadata and its cluster is '$status'. Migration requires a running cluster to prove ownership; start it yourself ('minikube start -p $($script:InstanceName)') then re-run. No implicit adoption."
    }
    if (-not (Test-Path -LiteralPath $script:Kubeconfig)) {
        Stop-Lab "Cannot migrate instance '$($script:InstanceName)': dedicated kubeconfig '$($script:Kubeconfig)' is missing."
    }
    $ctx = (Invoke-Native -File 'kubectl' -Arguments @('--kubeconfig', $script:Kubeconfig, 'config', 'current-context') -AllowFail -Quiet).Trim()
    if ($ctx -cne $script:InstanceName) {
        Stop-Lab "Cannot migrate instance '$($script:InstanceName)': unexpected context '$ctx' in dedicated kubeconfig."
    }
    Assert-ClusterOwnershipMarker -Metadata $Metadata
    $containerId = Get-RuntimeContainerId
    $kubeSystemUid = Get-ClusterKubeSystemUid
    if (-not $containerId -or -not $kubeSystemUid) {
        Stop-Lab "Cannot migrate instance '$($script:InstanceName)': container ID or kube-system UID could not be read."
    }
    $new = [ordered]@{}
    foreach ($p in $Metadata.PSObject.Properties) { $new[$p.Name] = $p.Value }
    $new['schemaVersion'] = 2
    $new['ownership'] = [ordered]@{
        state                = 'owned'
        runtimeDriver        = [string](Get-LabConfig).Driver
        creationStartedAtUtc = $null
        containerId          = $containerId
        kubeSystemUid        = $kubeSystemUid
        provenAtUtc          = (Get-Date).ToUniversalTime().ToString('o')
        migratedFromSchema   = 1
    }
    Save-InstanceMetadata -Metadata $new
    Write-Log "Ownership metadata of instance '$($script:InstanceName)' migrated to schema v2 after positive proof (in-cluster marker UID matched)." 'OK'
    return (Get-InstanceMetadata)
}

function New-ClusterOwnershipMarker {
    # Create-only: used exclusively right after this tool created the profile.
    param([Parameter(Mandatory)]$Metadata)
    $cmObj = [ordered]@{
        apiVersion = 'v1'
        kind       = 'ConfigMap'
        metadata   = [ordered]@{
            name      = 'pcl-instance-ownership'
            namespace = 'kube-system'
            labels    = [ordered]@{
                'app.kubernetes.io/managed-by' = 'private-cloud-lab'
                'private-cloud-lab.io/instance' = $Metadata.instanceName
            }
        }
        data = [ordered]@{
            managedBy    = 'private-cloud-lab'
            instanceName = [string]$Metadata.instanceName
            instanceUid  = [string]$Metadata.instanceUid
            profile      = [string]$Metadata.profile
            createdAtUtc = [string]$Metadata.createdAtUtc
        }
    }
    $existingRaw = Invoke-Kubectl -Arguments @('-n', 'kube-system', 'get', 'configmap', 'pcl-instance-ownership', '--ignore-not-found', '-o', 'json') -Quiet
    if (-not [string]::IsNullOrWhiteSpace($existingRaw)) {
        Stop-Lab "A freshly created cluster for '$($script:InstanceName)' already carries an ownership marker. Aborting (unexpected state)."
    }
    $json = $cmObj | ConvertTo-Json -Depth 6
    [void](Invoke-Kubectl -Arguments @('create', '-f', '-') -StandardInput $json -Quiet)
}

function Complete-InstanceOwnership {
    # Records positive identities of the cluster we have just created and marks the instance 'owned'.
    param([Parameter(Mandatory)]$Metadata)
    $containerId = Get-RuntimeContainerId
    if (-not $containerId) {
        Stop-Lab "Created Minikube profile '$($script:InstanceName)' but could not read its node container ID; ownership cannot be recorded."
    }
    New-ClusterOwnershipMarker -Metadata $Metadata
    $kubeSystemUid = Get-ClusterKubeSystemUid
    if (-not $kubeSystemUid) {
        Stop-Lab "Created Minikube profile '$($script:InstanceName)' but could not read the kube-system namespace UID."
    }
    $new = [ordered]@{}
    foreach ($p in $Metadata.PSObject.Properties) { $new[$p.Name] = $p.Value }
    $own = [ordered]@{}
    foreach ($p in $Metadata.ownership.PSObject.Properties) { $own[$p.Name] = $p.Value }
    $own['state'] = 'owned'
    $own['containerId'] = $containerId
    $own['kubeSystemUid'] = $kubeSystemUid
    $own['provenAtUtc'] = (Get-Date).ToUniversalTime().ToString('o')
    $new['ownership'] = $own
    Save-InstanceMetadata -Metadata $new
    return (Get-InstanceMetadata)
}

function Wait-CalicoReady {
    # Wait for Calico DaemonSet/Deployment pods to be scheduled by kube-controller-manager before kubectl wait
    $cniDeadline = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $cniDeadline) {
        $calicoPods = Invoke-Kubectl -Arguments @('-n', 'kube-system', 'get', 'pods', '-l', 'k8s-app=calico-node', '-o', 'name') -AllowFail -Quiet
        if (-not [string]::IsNullOrWhiteSpace($calicoPods)) { break }
        Start-Sleep -Seconds 2
    }
    [void](Invoke-Kubectl -Arguments @('-n', 'kube-system', 'rollout', 'status', 'daemonset/calico-node', '--timeout=300s'))
    [void](Invoke-Kubectl -Arguments @('-n', 'kube-system', 'rollout', 'status', 'deployment/calico-kube-controllers', '--timeout=300s'))
    [void](Invoke-Kubectl -Arguments @('-n', 'kube-system', 'wait', '--for=condition=Ready', 'pod', '-l', 'k8s-app=calico-node', '--timeout=300s'))
    [void](Invoke-Kubectl -Arguments @('-n', 'kube-system', 'wait', '--for=condition=Ready', 'pod', '-l', 'k8s-app=calico-kube-controllers', '--timeout=300s'))
}

function Start-RuntimeCluster {
    param([Parameter(Mandatory)][string]$CalicoManifestPath)
    $cfg = Get-LabConfig
    $own = Assert-RuntimeOwnership -AllowCreate

    if (-not (Test-Path -LiteralPath $CalicoManifestPath)) {
        Stop-Lab "Resolved Calico CNI manifest not found at '$CalicoManifestPath'."
    }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $script:Kubeconfig) | Out-Null

    if ($own.ProfileExists) {
        # Proven existing profile (container ID matched): resume or synchronize, never re-mark.
        $status = Get-RuntimeClusterStatus
        if ($status -ne 'Running') {
            Write-Log "Resuming proven Minikube instance '$($script:InstanceName)' (status '$status')..."
            [void](Invoke-Native -File 'minikube' -Arguments @('start', '-p', $script:InstanceName))
        }
        [void](Invoke-Native -File 'minikube' -Arguments @('update-context', '-p', $script:InstanceName) -Quiet)
        Assert-LabContext
        Wait-CalicoReady
        Write-Log "Minikube instance '$($script:InstanceName)' running (ownership proven, dedicated kubeconfig synchronized)." 'OK'
        return
    }

    $meta = New-InstanceMetadataForCreation
    Write-Log "Creating Minikube instance '$($script:InstanceName)' (profile=$($cfg.Profile), nodes=$($cfg.Nodes), cpus=$($cfg.Cpus), memory=$($cfg.MemoryMb)MB, disk=$($cfg.DiskSize), k8s=$($cfg.KubernetesVersion), CNI=Calico)..."
    $mkArgs = @(
        'start',
        '-p', $script:InstanceName,
        "--driver=$($cfg.Driver)",
        "--container-runtime=$($cfg.Runtime)",
        "--kubernetes-version=$($cfg.KubernetesVersion)",
        "--nodes=$($cfg.Nodes)",
        "--cpus=$($cfg.Cpus)",
        "--memory=$($cfg.MemoryMb)",
        "--disk-size=$($cfg.DiskSize)",
        "--cni=$CalicoManifestPath",
        '--extra-config=kubelet.max-pods=110'
    )
    [void](Invoke-Native -File 'minikube' -Arguments $mkArgs)
    [void](Complete-InstanceOwnership -Metadata $meta)
    Assert-LabContext
    Wait-CalicoReady
    Write-Log "Runtime cluster '$($script:InstanceName)' created and ready with Calico CNI (ownership recorded)." 'OK'
}

function Stop-RuntimeCluster {
    $null = Get-LabConfig
    $own = Assert-RuntimeOwnership
    Stop-PortForwards
    Stop-RegistryRelay
    if (-not $own.ProfileExists) {
        Write-Log "Minikube profile '$($script:InstanceName)' does not exist; nothing to stop." 'WARN'
        return
    }
    $status = Get-RuntimeClusterStatus
    if ($status -eq 'Stopped') {
        Write-Log "Minikube instance '$($script:InstanceName)' is already stopped." 'OK'
        return
    }
    if ($status -eq 'Running') {
        Assert-LabContext
    }
    [void](Invoke-Native -File 'minikube' -Arguments @('stop', '-p', $script:InstanceName))
    Write-Log "Minikube instance '$($script:InstanceName)' stopped cleanly (persistent volumes preserved)." 'OK'
}

function Remove-RuntimeCluster {
    param([string]$ConfirmInstance)
    $null = Get-LabConfig
    # Positive proof BEFORE confirmation and regardless of runtime status (container ID; plus API checks when running)
    $own = Assert-RuntimeOwnership

    if ($ConfirmInstance) {
        if ($ConfirmInstance -cne $script:InstanceName) {
            Stop-Lab "Confirmation mismatch: -ConfirmInstance '$ConfirmInstance' does not match target instance '$($script:InstanceName)'."
        }
    } else {
        Write-Host "WARNING: This permanently destroys Private Cloud Lab instance '$($script:InstanceName)' (Minikube cluster, PVCs, and local instance state)." -ForegroundColor Red
        $typed = Read-Host "Type exact instance name '$($script:InstanceName)' to confirm"
        if ($typed -cne $script:InstanceName) {
            Write-Log "Destruction cancelled by operator." 'WARN'
            return
        }
    }

    if ($own.ProfileExists) {
        $status = Get-RuntimeClusterStatus
        if ($status -eq 'Running') {
            Assert-LabContext
        }
        # Re-check the container identity immediately before the destructive call (narrows any race window)
        $actual = Get-RuntimeContainerId
        if (-not $actual -or $actual -cne [string]$own.Metadata.ownership.containerId) {
            Stop-Lab "Ownership proof changed during destroy for '$($script:InstanceName)'; aborting without deleting anything."
        }
    }

    Stop-PortForwards
    Stop-RegistryRelay
    if ($own.ProfileExists) {
        [void](Invoke-Native -File 'minikube' -Arguments @('delete', '-p', $script:InstanceName))
    }

    # Remove ONLY this instance's state directory; never touch sibling instances or global ~/.kube/config
    if (Test-Path -LiteralPath $script:InstanceDir) {
        Remove-Item -LiteralPath $script:InstanceDir -Recurse -Force
    }
    Write-Host ("{0} [{1}] [OK] Instance '{1}' destroyed and instance state directory removed." -f (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss'), $script:InstanceName) -ForegroundColor Green
}

# ---------- J1 registry push relay (ADR-0019) ----------
# The Docker Desktop daemon runs in its own VM: neither the Windows loopback (kubectl port-forward) nor the ports
# published by the node container are reachable from it, and only 127.0.0.0/8 registries are accepted over HTTP
# without global Docker configuration. A per-instance relay container (host network of the Docker VM) therefore
# listens on 127.0.0.1:<Ports.Registry> of the daemon's own loopback and forwards to this instance's node port 5000.
$script:RegistryRelayImage = 'alpine/socat:1.8.1.3@sha256:9377a8c05fe81402d2f68885eb417d485c02c1456b9ca6b8b60ce09064252908'

function Get-RegistryRelayName { return "pcl-regrelay-$($script:InstanceName)" }

function Get-RegistryRelayState {
    # Returns $null (absent) or @{ Owned; Running } based on ownership labels bound to this instance UID.
    $meta = Get-InstanceMetadata
    $raw = Invoke-Native -File 'docker' -Arguments @('container', 'inspect', '--format', '{{index .Config.Labels "io.private-cloud-lab.instance-uid"}}|{{.State.Running}}', (Get-RegistryRelayName)) -AllowFail -Quiet -StdoutOnly
    if ($global:LabExit -ne 0) { return $null }
    $parts = ([string]$raw).Trim() -split '\|'
    return [pscustomobject]@{ Owned = ($meta -and $parts[0] -ceq [string]$meta.instanceUid); Running = ($parts[1] -eq 'true') }
}

function Start-RegistryRelay {
    $cfg = Get-LabConfig
    $own = Assert-RuntimeOwnership
    if (-not $own.ProfileExists) { Stop-Lab "Instance '$($script:InstanceName)' has no cluster; cannot expose its registry." }
    Assert-LabContext
    $state = Get-RegistryRelayState
    if ($state -and -not $state.Owned) {
        Stop-Lab "A container named '$(Get-RegistryRelayName)' exists but is not owned by instance '$($script:InstanceName)' (UID label mismatch). Refusing to touch it."
    }
    if ($state) {
        [void](Invoke-Native -File 'docker' -Arguments @('container', 'rm', '-f', (Get-RegistryRelayName)) -Quiet)
    }
    $nodeIp = (Invoke-Native -File 'docker' -Arguments @('container', 'inspect', '--format', "{{(index .NetworkSettings.Networks `"$($script:InstanceName)`").IPAddress}}", [string]$own.Metadata.ownership.containerId) -Quiet -StdoutOnly).Trim()
    if ($nodeIp -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { Stop-Lab "Cannot determine node IP of instance '$($script:InstanceName)' (got '$nodeIp')." }
    $port = [int]$cfg.Ports.Registry
    [void](Invoke-Native -File 'docker' -Arguments @(
        'run', '-d', '--name', (Get-RegistryRelayName), '--network', 'host', '--restart', 'no',
        '--label', 'app.kubernetes.io/managed-by=private-cloud-lab',
        '--label', "io.private-cloud-lab.instance=$($script:InstanceName)",
        '--label', "io.private-cloud-lab.instance-uid=$($own.Metadata.instanceUid)",
        $script:RegistryRelayImage,
        "TCP-LISTEN:$port,bind=127.0.0.1,fork,reuseaddr", "TCP:${nodeIp}:5000"
    ) -Quiet)
    Start-Sleep -Milliseconds 1500
    $after = Get-RegistryRelayState
    if (-not $after -or -not $after.Running) {
        $logs = Invoke-Native -File 'docker' -Arguments @('logs', (Get-RegistryRelayName)) -AllowFail -Quiet
        Stop-Lab "Registry relay failed to listen on 127.0.0.1:$port in the Docker engine (port in use by another instance? use -PortOffset). $logs"
    }
    Write-Log "Registry push relay '$(Get-RegistryRelayName)' active: daemon loopback 127.0.0.1:$port -> ${nodeIp}:5000." 'OK'
    return "127.0.0.1:$port"
}

function Stop-RegistryRelay {
    $state = Get-RegistryRelayState
    if (-not $state) { return }
    if (-not $state.Owned) {
        Write-Log "Container '$(Get-RegistryRelayName)' is not owned by instance '$($script:InstanceName)'; left untouched." 'WARN'
        return
    }
    [void](Invoke-Native -File 'docker' -Arguments @('container', 'rm', '-f', (Get-RegistryRelayName)) -Quiet)
    Write-Log "Registry push relay '$(Get-RegistryRelayName)' removed." 'OK'
}
