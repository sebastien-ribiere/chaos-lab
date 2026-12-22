#Requires -Version 7.0
# Private Cloud Lab — Upstream Dependency Resolution & Integrity Module (D05, L01.7)
# Discontinues repository vendorization. Downloads explicit versions from official upstream URLs,
# verifies SHA-256 checksums against dependencies.lock.json, caches outside tracked files,
# and applies project-owned patches/transformations in isolated runtime staging.
# Cache integrity (L01.1 hardening): per-artifact exclusive locks, extraction into private temporary directories,
# SHA-256 tree digest recorded in a marker bound to the lockfile checksum, atomic rename publication, and
# re-verification of the tree digest before every reuse. Integrity failures raise [System.IO.InvalidDataException].

$script:CacheMarkerName   = '.pcl-cache.json'
$script:CacheRecipeVersion = 2

function Get-DependencyLock {
    param([string]$LockFilePath)
    $path = if ($LockFilePath) { $LockFilePath } else { Join-Path $script:Root 'dependencies.lock.json' }
    if (-not (Test-Path -LiteralPath $path)) {
        Stop-Lab "Dependency lockfile not found at '$path'."
    }
    $lock = Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json
    Test-DependencyLock -Lock $lock
    return $lock
}

function Test-DependencyLock {
    param([Parameter(Mandatory)][pscustomobject]$Lock)
    if (-not $Lock.artifacts -or @($Lock.artifacts).Count -eq 0) {
        Stop-Lab "Dependency lockfile contains no artifacts."
    }
    foreach ($art in $Lock.artifacts) {
        if ([string]::IsNullOrWhiteSpace($art.id) -or [string]::IsNullOrWhiteSpace($art.version)) {
            Stop-Lab "Dependency artifact '$($art.id)' is missing an explicit version."
        }
        if ($art.version -match '(?i)^latest$' -or $art.upstreamUrl -match '(?i)/latest(/|$)') {
            Stop-Lab "Floating 'latest' version is prohibited in dependencies.lock.json (found on '$($art.id)')."
        }
        if ([string]$art.sha256 -notmatch '^[0-9a-f]{64}$') {
            Stop-Lab "Dependency artifact '$($art.id)' is missing a valid 64-hex-character SHA-256 checksum."
        }
        if ([string]$art.upstreamUrl -notmatch '^https://') {
            Stop-Lab "Dependency artifact '$($art.id)' must use an explicit HTTPS upstream URL."
        }
    }
}

function Get-RequiredDependencyScopes {
    param([switch]$All)
    $scopes = [System.Collections.Generic.HashSet[string]]::new()
    [void]$scopes.Add('core')
    if ($All) {
        foreach ($m in (Get-AvailableModules).Keys)  { [void]$scopes.Add("module:$m") }
        foreach ($e in (Get-AvailableExamples).Keys) { [void]$scopes.Add("example:$e") }
        return @($scopes)
    }
    $state = Get-ActivationState
    foreach ($m in @($state.enabledModules))  { [void]$scopes.Add("module:$m") }
    foreach ($e in @($state.enabledExamples)) { [void]$scopes.Add("example:$e") }
    return @($scopes)
}

function Stop-Integrity {
    # Integrity failures are typed (never matched on message text) and logged without partial state left behind.
    param([Parameter(Mandatory)][string]$Message)
    Write-Log -Message $Message -Level 'ERROR'
    throw [System.IO.InvalidDataException]::new($Message)
}

function Enter-CacheLock {
    # Exclusive cross-process lock (FileShare.None) serializing download/extraction of one cache entry.
    param([Parameter(Mandatory)][string]$Name, [int]$TimeoutSec = 900)
    $lockDir = Join-Path $script:SharedCacheDir 'locks'
    New-Item -ItemType Directory -Force -Path $lockDir | Out-Null
    $safeName = $Name -replace '[^A-Za-z0-9._-]', '_'
    $path = Join-Path $lockDir "$safeName.lock"
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        try {
            return [IO.File]::Open($path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        } catch [System.IO.IOException] {
            if ((Get-Date) -gt $deadline) {
                Stop-Lab "Timed out after ${TimeoutSec}s waiting for dependency cache lock '$safeName' (another Private Cloud Lab process is resolving it)."
            }
            Start-Sleep -Milliseconds 500
        }
    }
}

function Get-DirectoryTreeDigest {
    # SHA-256 over "<file sha256>  <relative path>`n" for every file (ordinal order), excluding the cache marker.
    # Links/reparse points inside a cached tree are an integrity failure.
    param([Parameter(Mandatory)][string]$Path)
    $root = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $entries = [System.Collections.Generic.List[string]]::new()
    foreach ($item in (Get-ChildItem -LiteralPath $root -Recurse -Force)) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            Stop-Integrity "Cached dependency tree '$root' contains a link/reparse point ('$($item.FullName)')."
        }
        if ($item.PSIsContainer) { continue }
        $rel = $item.FullName.Substring($root.Length + 1).Replace('\', '/')
        if ($rel -ceq $script:CacheMarkerName) { continue }
        $entries.Add("$((Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant())  $rel")
    }
    $arr = $entries.ToArray()
    [Array]::Sort($arr, [StringComparer]::Ordinal)
    $payload = if ($arr.Count -gt 0) { ($arr -join "`n") + "`n" } else { '' }
    return (Get-Sha256Hex -Text $payload)
}

function Test-PreparedDependencyTree {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ExpectedArtifactSha
    )
    $marker = Join-Path $Path $script:CacheMarkerName
    if (-not (Test-Path -LiteralPath $marker -PathType Leaf)) { return $false }
    try {
        $m = Get-Content -LiteralPath $marker -Raw -Encoding utf8 | ConvertFrom-Json
    } catch {
        return $false
    }
    if ([int]$m.recipeVersion -ne $script:CacheRecipeVersion) { return $false }
    if (([string]$m.artifactSha256).ToLowerInvariant() -cne $ExpectedArtifactSha.ToLowerInvariant()) { return $false }
    if ([string]$m.treeSha256 -notmatch '^[0-9a-f]{64}$') { return $false }
    try {
        $actual = Get-DirectoryTreeDigest -Path $Path
    } catch [System.IO.InvalidDataException] {
        return $false
    }
    return ($actual -ceq [string]$m.treeSha256)
}

function Resolve-PreparedDependencyTree {
    # Returns the path of a verified prepared tree for -Artifact, building it with -Builder if missing or invalid.
    # The builder writes into a private temporary directory which is atomically renamed into place.
    param(
        [Parameter(Mandatory)][pscustomobject]$Artifact,
        [Parameter(Mandatory)][string]$ExtractRoot,
        [Parameter(Mandatory)][string]$CacheKey,
        [Parameter(Mandatory)][scriptblock]$Builder
    )
    $dest = Join-Path $ExtractRoot $CacheKey
    $expectedSha = ([string]$Artifact.sha256).ToLowerInvariant()
    $lock = Enter-CacheLock -Name "extract-$CacheKey"
    try {
        if (Test-PreparedDependencyTree -Path $dest -ExpectedArtifactSha $expectedSha) {
            return $dest
        }
        if (Test-Path -LiteralPath $dest) {
            Write-Log "Cached dependency tree '$CacheKey' is missing, stale, or failed its tree digest check; rebuilding." 'WARN'
        }
        $tmp = "$dest.tmp-$([guid]::NewGuid().ToString('N'))"
        New-Item -ItemType Directory -Force -Path $tmp | Out-Null
        try {
            & $Builder $tmp
            $digest = Get-DirectoryTreeDigest -Path $tmp
            ([ordered]@{
                recipeVersion  = $script:CacheRecipeVersion
                artifactId     = [string]$Artifact.id
                version        = [string]$Artifact.version
                artifactSha256 = $expectedSha
                treeSha256     = $digest
                preparedAtUtc  = (Get-Date).ToUniversalTime().ToString('o')
            } | ConvertTo-Json) | Set-Content -LiteralPath (Join-Path $tmp $script:CacheMarkerName) -Encoding utf8NoBOM
            if (Test-Path -LiteralPath $dest) {
                $stale = "$dest.stale-$([guid]::NewGuid().ToString('N'))"
                Move-Item -LiteralPath $dest -Destination $stale
                Remove-Item -LiteralPath $stale -Recurse -Force -ErrorAction SilentlyContinue
            }
            Move-Item -LiteralPath $tmp -Destination $dest
        } catch {
            Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
            throw
        }
        if (-not (Test-PreparedDependencyTree -Path $dest -ExpectedArtifactSha $expectedSha)) {
            Stop-Integrity "Prepared dependency tree '$CacheKey' failed verification immediately after publication."
        }
        return $dest
    } finally {
        $lock.Dispose()
    }
}

function Resolve-UpstreamDownload {
    param([Parameter(Mandatory)][pscustomobject]$Artifact)
    $dlDir = Join-Path $script:SharedCacheDir 'downloads'
    New-Item -ItemType Directory -Force -Path $dlDir | Out-Null
    if ([string]$Artifact.fileName -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
        Stop-Lab "Dependency artifact '$($Artifact.id)' has an unsafe fileName '$($Artifact.fileName)'."
    }
    $targetFile = Join-Path $dlDir $Artifact.fileName
    $expectedSha = ([string]$Artifact.sha256).ToLowerInvariant()

    $lock = Enter-CacheLock -Name "download-$($Artifact.fileName)"
    try {
        if (Test-Path -LiteralPath $targetFile) {
            $cachedSha = (Get-FileHash -LiteralPath $targetFile -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($cachedSha -ceq $expectedSha) {
                return $targetFile
            }
            Write-Log "Cached artifact '$($Artifact.fileName)' failed SHA-256 check ($cachedSha != $expectedSha); re-downloading." 'WARN'
            Remove-Item -LiteralPath $targetFile -Force
        }

        $tmpDownload = "$targetFile.part-$([guid]::NewGuid().ToString('N'))"
        Write-Log "Downloading upstream dependency '$($Artifact.id)' ($($Artifact.version)) from $($Artifact.upstreamUrl)..."
        try {
            try {
                Invoke-WebRequest -Uri $Artifact.upstreamUrl -OutFile $tmpDownload -MaximumRedirection 5 -TimeoutSec 180
            } catch {
                Stop-Lab "Failed to download upstream dependency '$($Artifact.id)' from '$($Artifact.upstreamUrl)': $($_.Exception.Message)"
            }
            $actualSha = (Get-FileHash -LiteralPath $tmpDownload -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actualSha -cne $expectedSha) {
                Stop-Integrity "SHA-256 integrity verification failed for '$($Artifact.id)' ($($Artifact.upstreamUrl)): expected $expectedSha, got $actualSha."
            }
            Move-Item -LiteralPath $tmpDownload -Destination $targetFile -Force
        } finally {
            Remove-Item -LiteralPath $tmpDownload -Force -ErrorAction SilentlyContinue
        }
        Write-Log "Verified '$($Artifact.id)' ($($Artifact.version)) SHA-256 = $($expectedSha.Substring(0, 16))..." 'OK'
        return $targetFile
    } finally {
        $lock.Dispose()
    }
}

function Invoke-IsolatedGitApply {
    # Applies a project patch inside a cache staging directory without ever discovering the enclosing user repository.
    param([Parameter(Mandatory)][string]$Directory, [Parameter(Mandatory)][string]$PatchFile)
    $parent = Split-Path -Parent ([IO.Path]::GetFullPath($Directory))
    $emptyCfg = "$Directory.gitconfig-empty"
    [IO.File]::WriteAllText($emptyCfg, '')
    try {
        $envMap = New-GitChildEnvironment -Hermetic -EmptyGlobalConfig $emptyCfg -CeilingDirectory $parent
        [void](Invoke-Native -File 'git' -Arguments @('-c', 'core.longpaths=true', 'apply', '--unsafe-paths', "--directory=$Directory", '-p1', $PatchFile) -WorkingDirectory $Directory -EnvironmentOverrides $envMap -Quiet)
    } finally {
        Remove-Item -LiteralPath $emptyCfg -Force -ErrorAction SilentlyContinue
    }
}

function Resolve-PlatformDependencies {
    param([switch]$All)
    $lock = Get-DependencyLock
    $scopes = Get-RequiredDependencyScopes -All:$All
    $extractRoot = Join-Path $script:SharedCacheDir 'extracted'
    New-Item -ItemType Directory -Force -Path $extractRoot | Out-Null

    $resolved = @{
        CalicoManifestPath = $null
        ArgoCdChartDir     = $null
        LitmusChartDir     = $null
        LitmusAgentDir     = $null
        ChaosChartsDir     = $null
        PodtatoChartDir    = $null
        GatewayApiCrdsPath = $null
    }

    foreach ($art in $lock.artifacts) {
        if ($scopes -notcontains [string]$art.scope) { continue }
        $downloaded = Resolve-UpstreamDownload -Artifact $art

        switch ([string]$art.id) {
            'calico' {
                $resolved.CalicoManifestPath = $downloaded
            }
            'gateway-api' {
                # Verified (SHA-256) Gateway API CRD bundle, published unchanged under upstream-charts.git/manifests/gateway-api
                $resolved.GatewayApiCrdsPath = $downloaded
            }
            'argo-cd' {
                $dest = Resolve-PreparedDependencyTree -Artifact $art -ExtractRoot $extractRoot -CacheKey "argo-cd-$($art.version)" -Builder {
                    param($tmp)
                    [void](Invoke-Native -File 'tar' -Arguments @('-xzf', $downloaded, '-C', $tmp) -Quiet)
                    if (-not (Test-Path -LiteralPath (Join-Path $tmp 'argo-cd/Chart.yaml'))) {
                        Stop-Integrity "Archive '$downloaded' does not contain the expected 'argo-cd/Chart.yaml'."
                    }
                }
                $resolved.ArgoCdChartDir = Join-Path $dest 'argo-cd'
            }
            'litmus-helm' {
                $archiveRoot = [string]$art.archiveRoot
                $dest = Resolve-PreparedDependencyTree -Artifact $art -ExtractRoot $extractRoot -CacheKey "litmus-helm-$($art.version)" -Builder {
                    param($tmp)
                    [void](Invoke-Native -File 'tar' -Arguments @('-xzf', $downloaded, '-C', $tmp) -Quiet)
                    foreach ($c in @('charts/litmus/Chart.yaml', 'charts/litmus-agent/Chart.yaml')) {
                        if (-not (Test-Path -LiteralPath (Join-Path (Join-Path $tmp $archiveRoot) $c))) {
                            Stop-Integrity "Archive '$downloaded' does not contain the expected '$archiveRoot/$c'."
                        }
                    }
                }
                $rootFolder = Join-Path $dest $archiveRoot
                $resolved.LitmusChartDir = Join-Path $rootFolder 'charts/litmus'
                $resolved.LitmusAgentDir = Join-Path $rootFolder 'charts/litmus-agent'
            }
            'chaos-charts' {
                $artCopy = $art
                $dest = Resolve-PreparedDependencyTree -Artifact $art -ExtractRoot $extractRoot -CacheKey "chaos-charts-$($art.version)" -Builder {
                    param($tmp)
                    [void](Invoke-Native -File 'tar' -Arguments @('-xzf', $downloaded, '-C', $tmp) -Quiet)
                    $rawTree = Join-Path $tmp $artCopy.archiveRoot
                    if (-not (Test-Path -LiteralPath (Join-Path $rawTree 'faults'))) {
                        Stop-Integrity "Archive '$downloaded' does not contain the expected '$($artCopy.archiveRoot)/faults'."
                    }
                    $hubDir = Join-Path $tmp 'hub'
                    Move-Item -LiteralPath $rawTree -Destination $hubDir

                    # Apply documented registry transformation (litmuschaos.docker.scarf.sh/ -> docker.io/)
                    foreach ($yf in (Get-ChildItem -LiteralPath $hubDir -Recurse -File | Where-Object { $_.Extension -in '.yaml', '.yml' })) {
                        $txt = [IO.File]::ReadAllText($yf.FullName)
                        if ($txt.Contains('litmuschaos.docker.scarf.sh/')) {
                            [IO.File]::WriteAllText($yf.FullName, $txt.Replace('litmuschaos.docker.scarf.sh/', 'docker.io/'), [Text.UTF8Encoding]::new($false))
                        }
                    }

                    # Build generated-faults Kustomize directory for Argo CD without requiring Python/PyYAML
                    $genDir = Join-Path $hubDir 'generated-faults'
                    New-Item -ItemType Directory -Force -Path $genDir | Out-Null
                    $faultRelPaths = [System.Collections.Generic.List[string]]::new()
                    $byCategory = [ordered]@{}

                    $faultsRoot = Join-Path $hubDir 'faults'
                    foreach ($catDir in (Get-ChildItem -LiteralPath $faultsRoot -Directory | Sort-Object Name)) {
                        $catList = [System.Collections.Generic.List[string]]::new()
                        foreach ($fDir in (Get-ChildItem -LiteralPath $catDir.FullName -Directory | Sort-Object Name)) {
                            $fYaml = Join-Path $fDir.FullName 'fault.yaml'
                            if (-not (Test-Path -LiteralPath $fYaml)) { continue }
                            $outCatDir = Join-Path $genDir $catDir.Name
                            New-Item -ItemType Directory -Force -Path $outCatDir | Out-Null
                            $relPath = "$($catDir.Name)/$($fDir.Name).yaml"
                            Copy-Item -LiteralPath $fYaml -Destination (Join-Path $genDir $relPath) -Force
                            $faultRelPaths.Add($relPath)
                            $catList.Add($fDir.Name)
                        }
                        if ($catList.Count -gt 0) {
                            $byCategory[$catDir.Name] = $catList.ToArray()
                        }
                    }

                    $indexCm = [ordered]@{
                        apiVersion = 'v1'
                        kind       = 'ConfigMap'
                        metadata   = [ordered]@{
                            name      = 'litmus-fault-catalog'
                            namespace = 'litmus'
                            labels    = [ordered]@{
                                'app.kubernetes.io/part-of' = 'litmus'
                            }
                        }
                        data = [ordered]@{
                            FAULTS_TOTAL = [string]$faultRelPaths.Count
                            SOURCE       = "litmuschaos/chaos-charts $($artCopy.version) @ $($artCopy.commit)"
                            'faults.json' = ($byCategory | ConvertTo-Json -Depth 4)
                        }
                    }
                    ($indexCm | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath (Join-Path $genDir 'catalog-index.json') -Encoding utf8NoBOM

                    $kustomLines = @(
                        'apiVersion: kustomize.config.k8s.io/v1beta1',
                        'kind: Kustomization',
                        'namespace: litmus',
                        'commonAnnotations:',
                        '  argocd.argoproj.io/sync-options: SkipDryRunOnMissingResource=true',
                        'resources:',
                        '  - catalog-index.json'
                    ) + ($faultRelPaths | ForEach-Object { "  - $_" })
                    ($kustomLines -join "`n") + "`n" | Set-Content -LiteralPath (Join-Path $genDir 'kustomization.yaml') -Encoding utf8NoBOM -NoNewline
                }
                $resolved.ChaosChartsDir = Join-Path $dest 'hub'
            }
            'podtato-head' {
                $artCopy = $art
                $repoRoot = $script:Root
                $dest = Resolve-PreparedDependencyTree -Artifact $art -ExtractRoot $extractRoot -CacheKey "podtato-head-$($art.version)" -Builder {
                    param($tmp)
                    [void](Invoke-Native -File 'tar' -Arguments @('-xzf', $downloaded, '-C', $tmp) -Quiet)
                    $srcChart = Join-Path (Join-Path $tmp $artCopy.archiveRoot) $artCopy.archiveSubpath
                    if (-not (Test-Path -LiteralPath (Join-Path $srcChart 'Chart.yaml'))) {
                        Stop-Integrity "Archive '$downloaded' does not contain the expected chart '$($artCopy.archiveRoot)/$($artCopy.archiveSubpath)'."
                    }
                    Copy-Item -LiteralPath $srcChart -Destination (Join-Path $tmp 'podtato-head') -Recurse -Force
                    Remove-Item -LiteralPath (Join-Path $tmp $artCopy.archiveRoot) -Recurse -Force

                    foreach ($relPatch in @($artCopy.localPatches)) {
                        $patchSrc = Join-Path $repoRoot $relPatch
                        if (-not (Test-Path -LiteralPath $patchSrc)) {
                            Stop-Lab "Required project patch '$relPatch' not found at '$patchSrc'."
                        }
                        # Normalize patch to LF (outside the tree being digested) so git apply succeeds regardless of autocrlf
                        $lfPatch = "$tmp.normalized.patch"
                        $patchText = ([IO.File]::ReadAllText($patchSrc)).Replace("`r`n", "`n")
                        [IO.File]::WriteAllText($lfPatch, $patchText, [Text.UTF8Encoding]::new($false))
                        try {
                            Invoke-IsolatedGitApply -Directory $tmp -PatchFile $lfPatch
                        } finally {
                            Remove-Item -LiteralPath $lfPatch -Force -ErrorAction SilentlyContinue
                        }
                    }
                }
                $resolved.PodtatoChartDir = Join-Path $dest 'podtato-head'
            }
        }
    }

    return [pscustomobject]$resolved
}

function New-StagedRepositoryBundle {
    # Commits a staged directory into an isolated repository and bundles `main`; returns @{ Sha; BundlePath }.
    param([Parameter(Mandatory)][string]$StageDir, [Parameter(Mandatory)][string]$Message, [Parameter(Mandatory)][string]$BundlePath)
    [void](Initialize-StagingRepository -StageDir $StageDir)
    [void](Invoke-StagingGit -StageDir $StageDir -Arguments @('add', '-A'))
    [void](Invoke-StagingGit -StageDir $StageDir -Arguments @('commit', '-q', '-m', $Message))
    $sha = (Invoke-StagingGit -StageDir $StageDir -Arguments @('rev-parse', 'HEAD')).Trim()
    [void](Invoke-StagingGit -StageDir $StageDir -Arguments @('bundle', 'create', '-q', $BundlePath, 'HEAD', 'main'))
    return [pscustomobject]@{ Sha = $sha; BundlePath = $BundlePath }
}

function New-UpstreamArtifactBundles {
    # Builds (but does not push) the internal upstream repositories; their SHAs are pinned into the platform snapshot.
    param([Parameter(Mandatory)][pscustomobject]$ResolvedDependencies)
    $null = Get-LabConfig
    New-Item -ItemType Directory -Force -Path $script:InstanceTmpDir | Out-Null
    $result = [ordered]@{}
    $stageId = [guid]::NewGuid().ToString('N').Substring(0, 12)

    # 1. Verified upstream Helm charts -> `upstream-charts.git`
    $chartsStage = Join-Path $script:InstanceTmpDir "uc-$stageId"
    New-Item -ItemType Directory -Force -Path (Join-Path $chartsStage 'charts') | Out-Null
    try {
        Copy-Item -LiteralPath $ResolvedDependencies.ArgoCdChartDir -Destination (Join-Path $chartsStage 'charts/argo-cd') -Recurse -Force
        if ($ResolvedDependencies.LitmusChartDir) {
            Copy-Item -LiteralPath $ResolvedDependencies.LitmusChartDir -Destination (Join-Path $chartsStage 'charts/litmus') -Recurse -Force
        }
        if ($ResolvedDependencies.LitmusAgentDir) {
            Copy-Item -LiteralPath $ResolvedDependencies.LitmusAgentDir -Destination (Join-Path $chartsStage 'charts/litmus-agent') -Recurse -Force
        }
        if ($ResolvedDependencies.GatewayApiCrdsPath) {
            New-Item -ItemType Directory -Force -Path (Join-Path $chartsStage 'manifests/gateway-api') | Out-Null
            Copy-Item -LiteralPath $ResolvedDependencies.GatewayApiCrdsPath -Destination (Join-Path $chartsStage 'manifests/gateway-api/standard-install.yaml') -Force
        }
        if ($ResolvedDependencies.PodtatoChartDir) {
            Copy-Item -LiteralPath $ResolvedDependencies.PodtatoChartDir -Destination (Join-Path $chartsStage 'charts/podtato-head') -Recurse -Force
        }
        $result['upstream-charts'] = New-StagedRepositoryBundle -StageDir $chartsStage -Message 'verified upstream charts' -BundlePath (Join-Path $script:InstanceTmpDir "upstream-charts-$stageId.bundle")
    } finally {
        Remove-StagingDirectory -StageDir $chartsStage
    }

    # 2. If the Litmus module is enabled, `chaos-charts.git`
    if ($ResolvedDependencies.ChaosChartsDir) {
        $ccStage = Join-Path $script:InstanceTmpDir "cc-$stageId"
        try {
            Copy-Item -LiteralPath $ResolvedDependencies.ChaosChartsDir -Destination $ccStage -Recurse -Force
            $result['chaos-charts'] = New-StagedRepositoryBundle -StageDir $ccStage -Message 'verified chaos-charts' -BundlePath (Join-Path $script:InstanceTmpDir "chaos-charts-$stageId.bundle")
        } finally {
            Remove-StagingDirectory -StageDir $ccStage
        }
    }
    return $result
}
