#Requires -Version 7.0
# Private Cloud Lab — Lifecycle Commands (PowerShell 7+, Windows & Linux)

function Get-ToolRemediation {
    param([Parameter(Mandatory)][string]$Tool)
    if ($IsWindows) {
        switch ($Tool) {
            'git'      { return 'Install via: winget install --id Git.Git -e' }
            'docker'   { return 'Install/start Docker Desktop (WSL2 backend): winget install --id Docker.DockerDesktop -e' }
            'minikube' { return 'Install via: winget install --id Kubernetes.minikube -e' }
            'kubectl'  { return 'Install via: winget install --id Kubernetes.kubectl -e' }
            'helm'     { return 'Install via: winget install --id Helm.Helm -e' }
            'tar'      { return 'Ensure Windows system32 bsdtar (C:\Windows\System32\tar.exe) is on PATH.' }
            default    { return "Install '$Tool' and ensure it is available on PATH." }
        }
    }
    switch ($Tool) {
        'git'      { return 'Install via distribution package manager (e.g., sudo apt-get install git / sudo dnf install git).' }
        'docker'   { return 'Install Docker Engine and ensure your user can access /var/run/docker.sock (https://docs.docker.com/engine/install/).' }
        'minikube' { return 'Install Minikube >= 1.39 from https://minikube.sigs.k8s.io/docs/start/' }
        'kubectl'  { return 'Install kubectl matching cluster version (~v1.34) from https://kubernetes.io/docs/tasks/tools/' }
        'helm'     { return 'Install Helm >= 3.16 from https://helm.sh/docs/intro/install/' }
        'tar'      { return 'Install GNU tar / bsdtar via your distribution package manager.' }
        default    { return "Install '$Tool' and ensure it is available on PATH." }
    }
}

function Invoke-Doctor {
    param([switch]$SkipDaemonCheck)
    $cfg = Get-LabConfig
    Write-Log "=== doctor: prerequisite & isolation check (instance='$($script:InstanceName)', profile='$($cfg.Profile)') ==="
    $ok = $true

    # 1. PowerShell 7 check
    if ($PSVersionTable.PSVersion.Major -lt 7) {
        Write-Log "PowerShell $($PSVersionTable.PSVersion) detected; PowerShell 7.0+ is required." 'ERROR'
        $ok = $false
    } else {
        Write-Log "PowerShell runtime: $($PSVersionTable.PSVersion) ($($PSVersionTable.OS))" 'OK'
    }

    # 2. Hardware check (no implicit multi-node topology escalation)
    $ram = Get-HostRamGb
    $cpu = Get-HostCpuCount
    Write-Log "Host resources: $cpu logical CPUs, $ram GB RAM | Configured profile: $($cfg.Profile) ($($cfg.Nodes) node(s), $($cfg.Cpus) vCPUs, $($cfg.MemoryMb) MB)"
    if ($ram -gt 0 -and $ram -lt 8) {
        Write-Log "Host RAM ($ram GB) is below 8 GB; cluster startup may fail under memory pressure (16 GB recommended)." 'WARN'
    } elseif ($ram -gt 0 -and $ram -lt 15) {
        Write-Log "Host RAM ($ram GB) is below the 16 GB reference target; keep optional heavyweight modules disabled." 'WARN'
    }

    # 3. Ownership collision check against pre-existing Minikube profiles
    if (Test-Tool -Name 'minikube') {
        $existingProfile = Get-MinikubeProfiles | Where-Object { $_.Name -ceq $script:InstanceName }
        $localMeta = Get-InstanceMetadata
        if ($existingProfile -and -not $localMeta) {
            Write-Log "Collision detected: Minikube profile '$($script:InstanceName)' already exists without Private Cloud Lab ownership metadata ($($script:InstanceMetaFile)). Choose a distinct '-Instance <name>'." 'ERROR'
            $ok = $false
        } elseif ($existingProfile -and $localMeta) {
            if ([int]$localMeta.schemaVersion -lt 2) {
                Write-Log "Instance '$($script:InstanceName)' uses schema v1 ownership metadata; it will be migrated only with positive proof (running cluster + matching in-cluster marker)." 'WARN'
            } elseif ($localMeta.ownership.state -ne 'owned') {
                Write-Log "Minikube profile '$($script:InstanceName)' exists but its creation never completed (ownership '$($localMeta.ownership.state)'); it will not be modified." 'ERROR'
                $ok = $false
            } elseif ((Test-Tool -Name 'docker')) {
                $cid = Get-RuntimeContainerId
                if ($cid -and $cid -cne [string]$localMeta.ownership.containerId) {
                    Write-Log "Collision detected: Minikube profile '$($script:InstanceName)' node container does not match the recorded ownership (re-created or foreign profile). Choose a distinct '-Instance <name>'." 'ERROR'
                    $ok = $false
                } elseif (-not $cid) {
                    Write-Log "Ownership of existing profile '$($script:InstanceName)' cannot be proven right now (Docker unreachable); lifecycle mutations will be refused until it can." 'WARN'
                }
            }
        }
    }

    # 4. Required CLI binaries & version checks
    foreach ($tool in @('git', 'docker', 'minikube', 'kubectl', 'helm', 'tar')) {
        if (-not (Test-Tool -Name $tool)) {
            $rem = Get-ToolRemediation -Tool $tool
            Write-Log "MISSING prerequisite '$tool'. Remediation: $rem" 'ERROR'
            $ok = $false
            continue
        }
        $verText = switch ($tool) {
            'git'      { Invoke-Native -File 'git' -Arguments @('--version') -AllowFail -Quiet }
            'docker'   { Invoke-Native -File 'docker' -Arguments @('--version') -AllowFail -Quiet }
            'minikube' { Invoke-Native -File 'minikube' -Arguments @('version', '--short') -AllowFail -Quiet }
            'kubectl'  { (Invoke-Native -File 'kubectl' -Arguments @('version', '--client') -AllowFail -Quiet) -split "`r?`n" | Select-Object -First 1 }
            'helm'     { Invoke-Native -File 'helm' -Arguments @('version', '--short') -AllowFail -Quiet }
            'tar'      { (Invoke-Native -File 'tar' -Arguments @('--version') -AllowFail -Quiet) -split "`r?`n" | Select-Object -First 1 }
        }
        Write-Log "OK  ${tool}: $verText" 'OK'

        if ($tool -eq 'minikube' -and $verText -match 'v?(\d+\.\d+\.\d+)') {
            if ([version]$Matches[1] -lt [version]'1.39.0') {
                Write-Log "Minikube $($Matches[1]) is older than tested minimum 1.39.0. Upgrade Minikube." 'ERROR'
                $ok = $false
            }
        }
        if ($tool -eq 'helm' -and $verText -match 'v?(\d+\.\d+\.\d+)') {
            if ([version]$Matches[1] -lt [version]'3.16.0') {
                Write-Log "Helm $($Matches[1]) is older than minimum 3.16.0. Upgrade Helm." 'ERROR'
                $ok = $false
            }
        }
        if ($tool -eq 'kubectl' -and $verText -match 'v(\d+)\.(\d+)\.(\d+)') {
            $clientMinor = [int]$Matches[2]
            if ($cfg.KubernetesVersion -match '^v(\d+)\.(\d+)\.') {
                $targetMinor = [int]$Matches[2]
                $skew = [math]::Abs($clientMinor - $targetMinor)
                if ($skew -gt 1) {
                    Write-Log "kubectl client minor version (1.$clientMinor) differs from target Kubernetes $($cfg.KubernetesVersion) by $skew minor releases (Kubernetes policy recommends +/-1 minor skew)." 'WARN'
                }
            }
        }
    }

    # 5. Docker daemon & WSL2 checks
    if (-not $SkipDaemonCheck -and (Test-Tool -Name 'docker')) {
        $dInfo = Invoke-Native -File 'docker' -Arguments @('info', '--format', 'Server={{.ServerVersion}} Cgroup={{.CgroupVersion}} OS={{.OperatingSystem}}') -AllowFail -Quiet
        if ($global:LabExit -eq 0) {
            Write-Log "Docker daemon reachable: $dInfo" 'OK'
            if ($dInfo -match 'Cgroup=(\S+)' -and $Matches[1] -ne '2') {
                Write-Log "Docker daemon reports Cgroup=$($Matches[1]); cgroup v2 is recommended for Kubernetes v1.34." 'WARN'
            }
        } else {
            $rem = if ($IsWindows) { 'Start Docker Desktop and wait for the Linux engine to report running.' } else { 'Start dockerd (sudo systemctl start docker) and verify socket permissions.' }
            Write-Log "Docker daemon unreachable. Remediation: $rem" 'ERROR'
            $ok = $false
        }
    }

    if ($IsWindows -and (Test-Tool -Name 'wsl')) {
        $wslOut = Invoke-Native -File 'wsl.exe' -Arguments @('--status') -AllowFail -Quiet
        $summary = (($wslOut -split "`r?`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 2) -join ' | ')
        if ($summary) { Write-Log "WSL2 status: $summary" }
    }

    # 6. Port availability & instance ownership check
    $state = Get-ActivationState
    $portsToCheck = [ordered]@{ 'argocd' = [int]$cfg.Ports.ArgoCd }
    if ($state.enabledModules -contains 'litmus')       { $portsToCheck['litmus'] = [int]$cfg.Ports.Litmus }
    if ($state.enabledExamples -contains 'podtato-head') { $portsToCheck['app']    = [int]$cfg.Ports.ExampleApp }
    if ($state.enabledModules -contains 'observability') { $portsToCheck['grafana'] = [int]$cfg.Ports.Grafana }
    if ($state.enabledModules -contains 'gateway')      { $portsToCheck['gateway']  = [int]$cfg.Ports.Gateway }

    foreach ($kv in $portsToCheck.GetEnumerator()) {
        $port = [int]$kv.Value
        if (Test-LocalPort -Port $port) {
            $owner = Find-PortOwnerAcrossInstances -Port $port
            if ($owner -and $owner.instanceName -ceq $script:InstanceName) {
                Write-Log "Port 127.0.0.1:$port ($($kv.Key)) active and owned by current instance '$($script:InstanceName)' (PID $($owner.pid))." 'OK'
            } elseif ($owner) {
                Write-Log "Port 127.0.0.1:$port ($($kv.Key)) is already owned by another Private Cloud Lab instance '$($owner.instanceName)' (PID $($owner.pid)). Remediation: pass '-PortOffset <N>' or stop '$($owner.instanceName)'." 'ERROR'
                $ok = $false
            } else {
                Write-Log "Port 127.0.0.1:$port ($($kv.Key)) is already bound by an unrelated host service. Remediation: free port $port or pass '-PortOffset <N>'." 'ERROR'
                $ok = $false
            }
        } else {
            Write-Log "Port 127.0.0.1:$port ($($kv.Key)) is free." 'OK'
        }
    }

    # 7. Dependency lockfile validation
    [void](Get-DependencyLock)
    Write-Log "Dependency lockfile 'dependencies.lock.json' validated." 'OK'

    # 8. Kubeconfig isolation: the user global kubeconfig is never read; only the dedicated per-instance file is used.
    Write-Log "Dedicated kubeconfig for this instance: $($script:Kubeconfig) (all kubectl/helm/minikube child processes run with KUBECONFIG set to it)." 'OK'

    if (-not $ok) {
        Stop-Lab "doctor failed: one or more mandatory prerequisites or isolation checks did not pass."
    }
    Write-Log "doctor passed: all prerequisites and isolation checks satisfied." 'OK'
}

function Invoke-Deps {
    param([switch]$All)
    Write-Log "=== deps: resolving and verifying official upstream dependencies ==="
    $resolved = Resolve-PlatformDependencies -All:$All
    Write-Log "Upstream dependencies cached and SHA-256 verified under '$($script:SharedCacheDir)'." 'OK'
    return $resolved
}

function Install-GitSource {
    # The bootstrap manifest comes from the SAME staged snapshot as the published bundle (never from the working tree).
    param([Parameter(Mandatory)][string]$ManifestPath)
    $image = Publish-GitSourceImage -ManifestPath $ManifestPath
    [void](Invoke-Kubectl -Arguments @('apply', '-f', $ManifestPath))
    [void](Invoke-Kubectl -Arguments @('-n', 'git-source', 'rollout', 'status', 'deploy/git-source', '--timeout=240s'))
    Assert-GitSourceRunningImage -Image $image
    Write-Log "Internal GitOps source service ('git-source') ready on image $($image.Tag) ($($image.ClusterImageId.Substring(0, 19)))." 'OK'
}

# ---------- Dedicated git-source image (ADR-0017 amendment, decision C) ----------
# Local build only (docker), loaded into this instance's Minikube node; no registry, no runtime package install.
function Get-GitSourceImageSpec {
    # Content-based tag: SHA-256 over the normalized Dockerfile + package lock. Any change => new tag (no stale reuse).
    param([Parameter(Mandatory)][string]$ContextDir)
    $df = Join-Path $ContextDir 'Dockerfile'
    $pk = Join-Path $ContextDir 'packages.sha256'
    foreach ($f in @($df, $pk)) {
        if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { Stop-Lab "git-source image build context incomplete: '$f' is missing." }
    }
    $norm = { param($p) ([IO.File]::ReadAllText($p)).Replace("`r`n", "`n") }
    $hash = Get-Sha256Hex -Text ((& $norm $df) + "`n--packages.sha256--`n" + (& $norm $pk))
    return [pscustomobject]@{
        ContextDir  = $ContextDir
        ContentHash = $hash
        Tag         = "pcl/git-source:2.49.1-$($hash.Substring(0, 16))"
    }
}

function Test-GitSourceManifestImage {
    # The manifest must reference exactly the content tag of the image built from the same snapshot, never pulled.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$ManifestText, [Parameter(Mandatory)][string]$Tag)
    $problems = @()
    if ($ManifestText -notmatch ('(?m)^\s*image:\s*' + [regex]::Escape($Tag) + '\s*$')) { $problems += "image is not '$Tag'" }
    if ($ManifestText -notmatch '(?m)^\s*imagePullPolicy:\s*Never\s*$') { $problems += "imagePullPolicy is not 'Never'" }
    if ($ManifestText -match '(?i)\bapk\s+(add|fetch)\b|--allow-untrusted') { $problems += 'runtime package installation detected' }
    return $problems
}

function Publish-GitSourceImage {
    param([Parameter(Mandatory)][string]$ManifestPath)
    $spec = Get-GitSourceImageSpec -ContextDir (Join-Path (Split-Path -Parent $ManifestPath) 'image')
    $problems = Test-GitSourceManifestImage -ManifestText ([IO.File]::ReadAllText($ManifestPath)) -Tag $spec.Tag
    if ($problems.Count -gt 0) {
        Stop-Lab "git-source manifest does not match its image build context ($($problems -join '; ')). Update 'image:' to '$($spec.Tag)'."
    }
    $label = 'io.private-cloud-lab.content-sha256'
    $inspect = { (Invoke-Native -File 'docker' -Arguments @('image', 'inspect', '--format', "{{.Id}}|{{index .Config.Labels `"$label`"}}", $spec.Tag) -AllowFail -Quiet -StdoutOnly).Trim() }
    $local = & $inspect
    if ($global:LabExit -ne 0 -or $local -notmatch "\|$($spec.ContentHash)$") {
        Write-Log "Building dedicated git-source image $($spec.Tag) locally (pinned base digest, verified package lock)..."
        [void](Invoke-Native -File 'docker' -Arguments @('build', '--label', "$label=$($spec.ContentHash)", '-t', $spec.Tag, $spec.ContextDir))
        $local = & $inspect
        if ($global:LabExit -ne 0 -or $local -notmatch "\|$($spec.ContentHash)$") { Stop-Lab "Local git-source image build did not produce '$($spec.Tag)' with the expected content label." }
    }
    $localId = ($local -split '\|')[0]
    [void](Invoke-Native -File 'minikube' -Arguments @('-p', $script:InstanceName, 'image', 'load', '--overwrite=true', $spec.Tag))
    $raw = Invoke-Native -File 'minikube' -Arguments @('-p', $script:InstanceName, 'ssh', '--', 'sudo', 'crictl', 'inspecti', '-o', 'json', "docker.io/$($spec.Tag)") -AllowFail -Quiet -StdoutOnly
    $clusterId = $null; $clusterLabel = $null
    try {
        $j = $raw.Substring($raw.IndexOf('{')) | ConvertFrom-Json
        $clusterId = [string]$j.status.id
        $clusterLabel = [string]$j.info.imageSpec.config.Labels.$label
    } catch { }
    if (-not $clusterId -or $clusterLabel -cne $spec.ContentHash) {
        Stop-Lab "Image '$($spec.Tag)' loaded in node '$($script:InstanceName)' does not carry the expected content label (found '$clusterLabel'). Refusing to start git-source on an unverified image."
    }
    Write-Log "git-source image $($spec.Tag) loaded and verified in node (content $($spec.ContentHash.Substring(0, 12)), local $($localId.Substring(0, 19)), node $($clusterId.Substring(0, 19)))." 'OK'
    return [pscustomobject]@{ Tag = $spec.Tag; ContentHash = $spec.ContentHash; LocalImageId = $localId; ClusterImageId = $clusterId }
}

function Assert-GitSourceRunningImage {
    # The running container must use exactly the image ID verified in the node.
    param([Parameter(Mandatory)]$Image)
    $ids = Invoke-Kubectl -Arguments @('-n', 'git-source', 'get', 'pods', '-l', 'app=git-source', '-o', 'jsonpath={range .items[*]}{.status.containerStatuses[0].imageID}{"\n"}{end}') -Quiet
    $running = @($ids -split "`r?`n" | Where-Object { $_ })
    if ($running.Count -eq 0 -or ($running | Where-Object { $_ -notlike "*$($Image.ClusterImageId)" })) {
        Stop-Lab "git-source pods run image(s) '$($running -join ', ')' instead of verified '$($Image.ClusterImageId)'."
    }
}

function Format-ArgoWaitFailure {
    $details = if ($script:LastArgoWaitProblems) { $script:LastArgoWaitProblems -join '; ' } else { 'no Applications reported' }
    return $details
}

function Invoke-Install {
    param(
        [string]$Revision = 'HEAD',
        [switch]$IncludeWorkingTree
    )
    $cfg = Get-LabConfig
    $state = Get-ActivationState
    Write-Log "=== install: Private Cloud Lab foundation bootstrap (instance='$($script:InstanceName)', profile='$($cfg.Profile)') ==="
    Invoke-Doctor
    $deps = Resolve-PlatformDependencies
    Start-RuntimeCluster -CalicoManifestPath $deps.CalicoManifestPath
    Assert-LabContext

    if ($state.enabledModules -contains 'litmus') {
        Ensure-LitmusModuleSecrets
    }
    if ($state.enabledModules -contains 'observability') {
        Ensure-ManagedKubernetesSecret -Scope 'observability' -Namespace 'pcl-observability' -SecretName 'grafana-admin' -KeyGenerators @{
            password = { New-RandomSecret -Length 32 }
        }
    }
    if ($state.enabledModules -contains 'postgres') {
        Ensure-PostgresModuleSecrets
    }

    # Upstream bundles + platform snapshot (pinned SHAs); git-source bootstrapped from that same snapshot before pushing
    $snap = Publish-PlatformRevision -ResolvedDependencies $deps -Revision $Revision -IncludeWorkingTree:$IncludeWorkingTree -BeforePush {
        param($s)
        Install-GitSource -ManifestPath (Join-Path $s.StageDir 'bootstrap/git-source/git-source.yaml')
    }
    try {
        # Bootstrap Argo CD (initial Helm install; subsequently self-managed via gitops/core/argocd.yaml)
        $argoNsJson = (@{ apiVersion = 'v1'; kind = 'Namespace'; metadata = @{ name = 'argocd' } } | ConvertTo-Json -Depth 4)
        [void](Invoke-Kubectl -Arguments @('apply', '-f', '-') -StandardInput $argoNsJson -Quiet)

        $argoValues = Join-Path $snap.StageDir 'platform/argocd/values.yaml'
        if (-not (Test-Path -LiteralPath $argoValues -PathType Leaf)) {
            Stop-Lab "Published snapshot '$($snap.SourceLabel)' does not contain 'platform/argocd/values.yaml'."
        }
        Write-Log "Installing/upgrading Argo CD (chart 10.20.4 / app v3.6.4) with values from snapshot $($snap.ContentSha.Substring(0, 12))..."
        [void](Invoke-Native -File 'helm' -Arguments @(
            'upgrade', '--install', 'argocd', $deps.ArgoCdChartDir,
            '-n', 'argocd',
            '-f', $argoValues,
            '--wait', '--timeout', '8m'
        ))

        $secretRefPath = Sync-ArgoAdminSecretReference
        if ($secretRefPath) {
            Write-Log "Argo CD admin credential reference recorded in protected local store (omitted from logs/output)." 'OK'
        }

        # AppProjects and the root Application come from the staged snapshot; root pinned to the published SHA
        Invoke-StagedAppProjectsApply -StageDir $snap.StageDir
        Invoke-StagedRootApplicationApply -Snapshot $snap

        $expectedApps = @('private-cloud-lab', 'argocd') + @($state.enabledModules) + @($state.enabledExamples)
        Write-Log "Waiting for Argo CD Applications to converge on the published revisions ($($expectedApps -join ', '))..."
        if (-not (Wait-ArgoApps -TimeoutSec 900 -Names $expectedApps -Publication $snap.Publication)) {
            Stop-Lab "Argo CD Applications did not reconcile the published revisions within timeout: $(Format-ArgoWaitFailure)"
        }
    } finally {
        Remove-StagingDirectory -StageDir $snap.StageDir
    }
    Write-Log "All active Argo CD Applications are Synced, Healthy, and reconciled at the published revisions." 'OK'
    Invoke-Status
}

function Invoke-Start {
    Write-Log "=== start: resuming instance '$($script:InstanceName)' ==="
    [void](Assert-RuntimeOwnership)
    $deps = Resolve-PlatformDependencies
    Start-RuntimeCluster -CalicoManifestPath $deps.CalicoManifestPath
    Assert-LabContext
    [void](Invoke-Kubectl -Arguments @('-n', 'git-source', 'rollout', 'status', 'deploy/git-source', '--timeout=240s'))
    [void](Invoke-Kubectl -Arguments @('-n', 'argocd', 'wait', '--for=condition=Available', 'deploy', '--all', '--timeout=300s'))
    [void](Sync-ArgoAdminSecretReference)
    if (-not (Wait-ArgoApps -TimeoutSec 300 -Publication (Get-PublicationRecord))) {
        Write-Log "One or more Argo CD Applications are not yet reconciled at the last published revisions: $(Format-ArgoWaitFailure)" 'WARN'
    } else {
        Write-Log "Instance '$($script:InstanceName)' started and reconciled cleanly (persistent volumes preserved)." 'OK'
    }
    Invoke-Status
}

function Invoke-Stop {
    Write-Log "=== stop: stopping instance '$($script:InstanceName)' ==="
    Stop-RuntimeCluster
}

function Invoke-Status {
    Assert-LabContext
    $cfg = Get-LabConfig
    $state = Get-ActivationState
    Write-Host "`n== Instance: $($script:InstanceName) (profile=$($cfg.Profile), k8s=$($cfg.KubernetesVersion))"
    Write-Host "   Enabled capability modules : $(if ($state.enabledModules.Count -gt 0) { $state.enabledModules -join ', ' } else { 'none (minimal core)' })"
    Write-Host "   Enabled example packs      : $(if ($state.enabledExamples.Count -gt 0) { $state.enabledExamples -join ', ' } else { 'none' })"

    Write-Host "`n== Nodes"
    Write-Host (Invoke-Kubectl -Arguments @('get', 'nodes', '-o', 'wide') -Quiet)

    Write-Host "`n== Argo CD Applications"
    $apps = Get-ArgoApps
    if ($apps.Count -gt 0) {
        $apps | Format-Table -AutoSize | Out-String | Write-Host
    } else {
        Write-Host "No Argo CD Applications registered."
    }

    Write-Host "== Non-Running Pods (excluding Succeeded)"
    $nonRunning = Invoke-Kubectl -Arguments @('get', 'pods', '-A', '--field-selector=status.phase!=Running,status.phase!=Succeeded') -AllowFail -Quiet
    Write-Host $nonRunning
}

function Invoke-Publish {
    param(
        [string]$Revision = 'HEAD',
        [switch]$IncludeWorkingTree
    )
    Assert-LabContext
    $deps = Resolve-PlatformDependencies
    $state = Get-ActivationState
    if ($state.enabledModules -contains 'litmus') {
        Ensure-LitmusModuleSecrets
    }
    if ($state.enabledModules -contains 'observability') {
        Ensure-ManagedKubernetesSecret -Scope 'observability' -Namespace 'pcl-observability' -SecretName 'grafana-admin' -KeyGenerators @{
            password = { New-RandomSecret -Length 32 }
        }
    }
    if ($state.enabledModules -contains 'postgres') {
        Ensure-PostgresModuleSecrets
    }
    $snap = Publish-PlatformRevision -ResolvedDependencies $deps -Revision $Revision -IncludeWorkingTree:$IncludeWorkingTree -ApplyProjects
    try {
        Invoke-StagedRootApplicationApply -Snapshot $snap
    } finally {
        Remove-StagingDirectory -StageDir $snap.StageDir
    }
    Invoke-ArgoRefresh -Hard
    return $snap.Publication
}

function Invoke-Sync {
    param(
        [switch]$Publish,
        [string]$Revision = 'HEAD',
        [switch]$IncludeWorkingTree
    )
    Assert-LabContext
    if ($Publish) {
        $publication = Invoke-Publish -Revision $Revision -IncludeWorkingTree:$IncludeWorkingTree
    } else {
        Invoke-ArgoRefresh -Hard
        $publication = Get-PublicationRecord
    }
    Write-Log "Argo CD hard refresh triggered."
    if (-not (Wait-ArgoApps -TimeoutSec 600 -Publication $publication)) {
        Stop-Lab "Argo CD Applications did not reconcile the published revisions within 600s: $(Format-ArgoWaitFailure)"
    }
    Get-ArgoApps | Format-Table -AutoSize | Out-String | Write-Host
}

function Show-Access {
    param([Parameter(Mandatory)][ValidateSet('argocd','portal','app','registry','gateway','grafana')][string]$Target)
    Assert-LabContext
    $cfg = Get-LabConfig
    $state = Get-ActivationState

    switch ($Target) {
        'argocd' {
            $port = [int]$cfg.Ports.ArgoCd
            Start-PortForward -Name 'argocd' -Namespace 'argocd' -Service 'argocd-server' -LocalPort $port -RemotePort 443
            $credFile = Sync-ArgoAdminSecretReference
            Write-Host "Argo CD UI : https://127.0.0.1:$port (self-signed TLS, user: admin)"
            if ($credFile) {
                Write-Host "Credentials stored in restricted local file (not printed to console/logs): $credFile"
            }
        }
        'portal' {
            if ($state.enabledModules -notcontains 'litmus') {
                Stop-Lab "Optional module 'litmus' is disabled for instance '$($script:InstanceName)'. Enable it via 'lab.ps1 module enable litmus'."
            }
            $port = [int]$cfg.Ports.Litmus
            Start-PortForward -Name 'portal' -Namespace 'litmus' -Service 'litmus-frontend-service' -LocalPort $port -RemotePort 9091
            $credFile = Get-LocalSecretStorePath -Scope 'litmus'
            Write-Host "Litmus ChaosCenter UI : http://127.0.0.1:$port (user: admin)"
            Write-Host "Credentials stored in restricted local file (not printed to console/logs): $credFile"
        }
        'app' {
            if ($state.enabledExamples -notcontains 'podtato-head') {
                Stop-Lab "Example pack 'podtato-head' is disabled for instance '$($script:InstanceName)'. Enable it via 'lab.ps1 example enable podtato-head'."
            }
            $port = [int]$cfg.Ports.ExampleApp
            Start-PortForward -Name 'app' -Namespace 'podtato-head' -Service 'podtato-head-entry' -LocalPort $port -RemotePort 9000
            Write-Host "Podtato-head Example UI : http://127.0.0.1:$port"
        }
        'registry' {
            if ($state.enabledModules -notcontains 'registry') {
                Stop-Lab "Optional module 'registry' is disabled for instance '$($script:InstanceName)'. Enable it via 'lab.ps1 module enable registry'."
            }
            $endpoint = Start-RegistryRelay
            Write-Host "OCI registry push endpoint (host loopback only): $endpoint"
            Write-Host "  docker tag <image> $endpoint/<repo>:<tag>; docker push $endpoint/<repo>:<tag>   (prints 'digest: sha256:...')"
            Write-Host "In Pods reference images by digest: 'localhost:5000/<repo>@sha256:<digest>' (node-local pull)."
        }
        'grafana' {
            if ($state.enabledModules -notcontains 'observability') { Stop-Lab 'Enable observability first.' }
            $port = [int]$cfg.Ports.Grafana
            Start-PortForward -Name 'grafana' -Namespace 'pcl-observability' -Service 'grafana' -LocalPort $port -RemotePort 3000
            Write-Host "Grafana: http://127.0.0.1:$port/ (admin, protected observability secret store)"
        }
        'gateway' {
            if ($state.enabledModules -notcontains 'gateway') {
                Stop-Lab "Optional module 'gateway' is disabled for instance '$($script:InstanceName)'. Enable it via 'lab.ps1 module enable gateway'."
            }
            $port = [int]$cfg.Ports.Gateway
            Start-PortForward -Name 'gateway' -Namespace 'pcl-gateway' -Service 'traefik' -LocalPort $port -RemotePort 8000
            Write-Host "Shared Gateway (loopback only): http://<app>.$($script:InstanceName).localtest.me:$port/ (or 'curl -H Host:<hostname> http://127.0.0.1:$port/')"
        }
    }
}

function Invoke-ModuleCommand {
    param([string[]]$ArgsList)
    $action = if ($ArgsList -and $ArgsList.Count -ge 1) { $ArgsList[0].ToLowerInvariant() } else { 'list' }
    $mods = Get-AvailableModules
    $state = Get-ActivationState

    switch ($action) {
        'list' {
            if ($mods.Count -eq 0) {
                Write-Host "No optional capability modules found."
                return
            }
            $rows = foreach ($k in ($mods.Keys | Sort-Object)) {
                $m = $mods[$k]
                [pscustomobject]@{
                    Module      = $m.name
                    Enabled     = ($state.enabledModules -contains $m.name)
                    Default     = [bool]$m.defaultEnabled
                    Requires    = if ($m.requiresModules) { ($m.requiresModules -join ', ') } else { '-' }
                    Description = $m.description
                }
            }
            $rows | Format-Table -AutoSize | Out-String | Write-Host
        }
        'enable' {
            if (-not $ArgsList -or $ArgsList.Count -lt 2) { Stop-Lab "Usage: lab.ps1 module enable <module-name>" }
            Set-ModuleActivation -Name $ArgsList[1] -Enabled $true
        }
        'disable' {
            if (-not $ArgsList -or $ArgsList.Count -lt 2) { Stop-Lab "Usage: lab.ps1 module disable <module-name>" }
            Set-ModuleActivation -Name $ArgsList[1] -Enabled $false
        }
        default {
            Stop-Lab "Usage: lab.ps1 module <list|enable|disable> [name]"
        }
    }
}

function Invoke-ExampleCommand {
    param([string[]]$ArgsList)
    $action = if ($ArgsList -and $ArgsList.Count -ge 1) { $ArgsList[0].ToLowerInvariant() } else { 'list' }
    $exs = Get-AvailableExamples
    $state = Get-ActivationState

    switch ($action) {
        'list' {
            if ($exs.Count -eq 0) {
                Write-Host "No example packs found."
                return
            }
            $rows = foreach ($k in ($exs.Keys | Sort-Object)) {
                $e = $exs[$k]
                [pscustomobject]@{
                    Example         = $e.name
                    Enabled         = ($state.enabledExamples -contains $e.name)
                    Default         = [bool]$e.defaultEnabled
                    RequiresModules = if ($e.requiresModules) { ($e.requiresModules -join ', ') } else { '-' }
                    ActiveProfile   = if ($state.exampleProfiles[$e.name]) { $state.exampleProfiles[$e.name] } else { '-' }
                    Description     = $e.description
                }
            }
            $rows | Format-Table -AutoSize | Out-String | Write-Host
        }
        'enable' {
            if (-not $ArgsList -or $ArgsList.Count -lt 2) { Stop-Lab "Usage: lab.ps1 example enable <example-name>" }
            Set-ExampleActivation -Name $ArgsList[1] -Enabled $true
        }
        'disable' {
            if (-not $ArgsList -or $ArgsList.Count -lt 2) { Stop-Lab "Usage: lab.ps1 example disable <example-name>" }
            Set-ExampleActivation -Name $ArgsList[1] -Enabled $false
        }
        'profile' {
            if (-not $ArgsList -or $ArgsList.Count -lt 3) { Stop-Lab "Usage: lab.ps1 example profile podtato-head <fragile|resilient>" }
            $exName = $ArgsList[1]
            $profName = $ArgsList[2]
            if ($exName -ne 'podtato-head' -or $profName -notin @('fragile', 'resilient')) {
                Stop-Lab "Supported example profile options: podtato-head <fragile|resilient>"
            }
            if ($state.enabledExamples -notcontains 'podtato-head') {
                Stop-Lab "Example pack 'podtato-head' is disabled. Run 'lab.ps1 example enable podtato-head' first."
            }
            $state.exampleProfiles['podtato-head'] = $profName
            Save-ActivationState -State $state
            Write-Log "Set example 'podtato-head' profile to '$profName' in instance state (working tree untouched). Run 'lab.ps1 sync -Publish' to apply." 'OK'
        }
        default {
            Stop-Lab "Usage: lab.ps1 example <list|enable|disable|profile> [...]"
        }
    }
}

function Invoke-Destroy {
    param([string]$ConfirmInstance)
    Write-Log "=== destroy: removing instance '$($script:InstanceName)' ==="
    Remove-RuntimeCluster -ConfirmInstance $ConfirmInstance
}

function Invoke-Verify {
    param([switch]$Chaos)
    $verifyScript = Join-Path $script:Root 'tests/verify.ps1'
    & $verifyScript -Instance $script:InstanceName -PortOffset $script:ActivePortOffset -Chaos:$Chaos
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
        Stop-Lab "Verification failed with non-zero exit code ($LASTEXITCODE)."
    }
}
