#Requires -Version 7.0
# Private Cloud Lab — Core Lifecycle Library (PowerShell 7+, Windows & Linux)
# Enforces instance isolation, dedicated kubeconfig, process ownership verification,
# out-of-Git secret safety, and zero implicit mutations of the user's Git repository.

$PSNativeCommandUseErrorActionPreference = $false
[Console]::InputEncoding  = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

$script:Root = if ($env:PCL_REPO_ROOT) {
    [IO.Path]::GetFullPath($env:PCL_REPO_ROOT)
} else {
    Split-Path -Parent $PSScriptRoot
}
$script:WorkRoot = if ($env:PCL_WORK_ROOT) {
    [IO.Path]::GetFullPath($env:PCL_WORK_ROOT)
} else {
    Join-Path $script:Root '.work'
}
$script:SharedCacheDir = if ($env:PCL_CACHE_DIR) {
    [IO.Path]::GetFullPath($env:PCL_CACHE_DIR)
} else {
    Join-Path $script:WorkRoot 'cache/dependencies'
}

# Active instance context variables (initialized via Initialize-LabContext)
$script:InstanceName       = 'pcl'
$script:ActivePortOffset   = 0
$script:InstanceDir        = $null
$script:InstanceMetaFile   = $null
$script:InstanceLogDir     = $null
$script:InstanceTmpDir     = $null
$script:InstancePidDir     = $null
$script:InstanceSecretsDir = $null
$script:InstanceStateDir   = $null
$script:ReportsDir         = $null
$script:Kubeconfig         = $null
$script:LabConfig          = $null
$script:GitSourceBaseUrl   = 'git://git-source.git-source.svc.cluster.local:9418'

function Test-InstanceName {
    param([Parameter(Mandatory)][string]$Name)
    return ($Name -cmatch '^[a-z0-9]([-a-z0-9]{0,28}[a-z0-9])?$')
}

function Get-RawLabConfig {
    param([string]$ConfigPath)
    $cfg = [ordered]@{
        InstanceName      = 'pcl'
        Profile           = 'minimal'
        Nodes             = 1
        Cpus              = 4
        MemoryMb          = 4096
        DiskSize          = '20g'
        KubernetesVersion = 'v1.34.0'
        Driver            = 'docker'
        Runtime           = 'containerd'
        Ports             = [ordered]@{
            ArgoCd     = 8443
            Litmus     = 9091
            ExampleApp = 8080
            Registry   = 5050
            Grafana    = 3000
            Gateway    = 8088
        }
    }

    $path = if ($ConfigPath) { $ConfigPath } else { Join-Path $script:Root 'lab.config.json' }
    if (Test-Path -LiteralPath $path) {
        $json = Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json
        foreach ($prop in $json.PSObject.Properties) {
            if ($prop.Name -eq 'Ports' -and $null -ne $prop.Value) {
                foreach ($pp in $prop.Value.PSObject.Properties) {
                    $cfg.Ports[$pp.Name] = [int]$pp.Value
                }
            } else {
                $cfg[$prop.Name] = $prop.Value
            }
        }
    }

    # Explicit environment overrides (PCL_* primary; no automatic host-RAM multi-node switching)
    if ($env:PCL_INSTANCE)           { $cfg.InstanceName      = $env:PCL_INSTANCE }
    if ($env:PCL_PROFILE)            { $cfg.Profile           = $env:PCL_PROFILE }
    if ($env:PCL_NODES)              { $cfg.Nodes             = [int]$env:PCL_NODES }
    if ($env:PCL_CPUS)               { $cfg.Cpus              = [int]$env:PCL_CPUS }
    if ($env:PCL_MEMORY_MB)          { $cfg.MemoryMb          = [int]$env:PCL_MEMORY_MB }
    if ($env:PCL_DISK_SIZE)          { $cfg.DiskSize          = $env:PCL_DISK_SIZE }
    if ($env:PCL_KUBERNETES_VERSION) { $cfg.KubernetesVersion = $env:PCL_KUBERNETES_VERSION }
    if ($env:PCL_DRIVER)             { $cfg.Driver            = $env:PCL_DRIVER }
    if ($env:PCL_ARGOCD_PORT)        { $cfg.Ports.ArgoCd      = [int]$env:PCL_ARGOCD_PORT }
    if ($env:PCL_LITMUS_PORT)        { $cfg.Ports.Litmus      = [int]$env:PCL_LITMUS_PORT }
    if ($env:PCL_APP_PORT)           { $cfg.Ports.ExampleApp  = [int]$env:PCL_APP_PORT }
    if ($env:PCL_REGISTRY_PORT)      { $cfg.Ports.Registry    = [int]$env:PCL_REGISTRY_PORT }
    if ($env:PCL_GATEWAY_PORT)       { $cfg.Ports.Gateway     = [int]$env:PCL_GATEWAY_PORT }

    # Profile defaults when profile is explicitly set to multinode without custom Nodes
    if ($cfg.Profile -eq 'minimal' -and -not $env:PCL_NODES -and [int]$cfg.Nodes -lt 1) {
        $cfg.Nodes = 1
    } elseif ($cfg.Profile -eq 'multinode' -and [int]$cfg.Nodes -lt 2) {
        $cfg.Nodes = 3
    }

    $cfg.Nodes    = [int]$cfg.Nodes
    $cfg.Cpus     = [int]$cfg.Cpus
    $cfg.MemoryMb = [int]$cfg.MemoryMb
    return $cfg
}

function Test-LabConfigObject {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Config)
    $errors = [System.Collections.Generic.List[string]]::new()

    if (-not (Test-InstanceName -Name ([string]$Config.InstanceName))) {
        $errors.Add("Invalid InstanceName '$($Config.InstanceName)': must match ^[a-z0-9]([-a-z0-9]{0,28}[a-z0-9])?$ (lowercase alphanumeric/hyphens, 1-30 chars).")
    }
    if ($Config.Profile -notin @('minimal', 'multinode')) {
        $errors.Add("Invalid Profile '$($Config.Profile)': supported values are 'minimal' and 'multinode' ('auto' topology autodetection is discontinued).")
    }
    if ($Config.Profile -eq 'minimal' -and [int]$Config.Nodes -ne 1) {
        $errors.Add("Profile 'minimal' requires Nodes = 1 (configured: $($Config.Nodes)). Use Profile 'multinode' for multi-node topologies.")
    }
    if ($Config.Profile -eq 'multinode' -and [int]$Config.Nodes -lt 2) {
        $errors.Add("Profile 'multinode' requires Nodes >= 2 (configured: $($Config.Nodes)).")
    }
    if ([int]$Config.Cpus -lt 2) {
        $errors.Add("Invalid Cpus '$($Config.Cpus)': Kubernetes requires at least 2 vCPUs.")
    }
    if ([int]$Config.MemoryMb -lt 2048) {
        $errors.Add("Invalid MemoryMb '$($Config.MemoryMb)': must be at least 2048 MB.")
    }
    if ([string]$Config.DiskSize -notmatch '^\d+[gGmM]$') {
        $errors.Add("Invalid DiskSize '$($Config.DiskSize)': expected format like '20g'.")
    }
    if ([string]$Config.KubernetesVersion -notmatch '^v\d+\.\d+\.\d+$') {
        $errors.Add("Invalid KubernetesVersion '$($Config.KubernetesVersion)': expected explicit semver 'vX.Y.Z'.")
    }
    if ([string]$Config.Runtime -ne 'containerd') {
        $errors.Add("Invalid Runtime '$($Config.Runtime)': only 'containerd' is supported in L01.")
    }

    $seenPorts = @{}
    foreach ($entry in $Config.Ports.GetEnumerator()) {
        $p = [int]$entry.Value
        if ($p -lt 1024 -or $p -gt 65535) {
            $errors.Add("Port '$($entry.Key)' ($p) out of valid unprivileged range 1024..65535.")
        } elseif ($seenPorts.ContainsKey($p)) {
            $errors.Add("Duplicate local port $p assigned to both '$($seenPorts[$p])' and '$($entry.Key)'.")
        } else {
            $seenPorts[$p] = $entry.Key
        }
    }

    return [pscustomobject]@{
        IsValid = ($errors.Count -eq 0)
        Errors  = $errors.ToArray()
    }
}

function Initialize-LabContext {
    param(
        [string]$Instance,
        [int]$PortOffset = 0,
        [string]$ConfigPath
    )
    $cfg = Get-RawLabConfig -ConfigPath $ConfigPath
    if ($Instance) { $cfg.InstanceName = $Instance }

    $effectiveOffset = if ($PortOffset -ne 0) {
        $PortOffset
    } elseif ($env:PCL_PORT_OFFSET) {
        [int]$env:PCL_PORT_OFFSET
    } else {
        0
    }
    if ($effectiveOffset -ne 0) {
        foreach ($k in @($cfg.Ports.Keys)) {
            $cfg.Ports[$k] = [int]$cfg.Ports[$k] + $effectiveOffset
        }
    }

    $validation = Test-LabConfigObject -Config $cfg
    if (-not $validation.IsValid) {
        throw ("Invalid laboratory configuration:`n - " + ($validation.Errors -join "`n - "))
    }

    $script:LabConfig          = $cfg
    $script:InstanceName       = [string]$cfg.InstanceName
    $script:ActivePortOffset   = $effectiveOffset
    $script:InstanceDir        = Join-Path $script:WorkRoot "instances/$($script:InstanceName)"
    $script:InstanceMetaFile   = Join-Path $script:InstanceDir 'instance.json'
    $script:InstanceLogDir     = Join-Path $script:InstanceDir 'logs'
    $script:InstanceTmpDir     = Join-Path $script:InstanceDir 'tmp'
    $script:InstancePidDir     = Join-Path $script:InstanceDir 'pids'
    $script:InstanceSecretsDir = Join-Path $script:InstanceDir 'secrets'
    $script:InstanceStateDir   = Join-Path $script:InstanceDir 'state'
    $script:ReportsDir         = Join-Path $script:InstanceDir 'reports'
    $script:Kubeconfig         = Join-Path $script:InstanceDir 'kubeconfig'

    return $cfg
}

function Get-LabConfig {
    if (-not $script:LabConfig) {
        [void](Initialize-LabContext)
    }
    return $script:LabConfig
}

function Remove-SensitiveText {
    param([AllowEmptyString()][string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $clean = $Text -replace "`0", ''
    $clean = $clean -replace '(--from-literal=[^=\s]+=)\S+', '$1***'
    $clean = $clean -replace '(?i)(password|token|secret|access_key|encryption_key)(\s*[:=]\s*["'']?)([^"''\s,}]+)', '$1$2***'
    return $clean
}

function Write-Log {
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Message,
        [ValidateSet('INFO','WARN','ERROR','OK')][string]$Level = 'INFO'
    )
    $null = Get-LabConfig
    $safeMsg = Remove-SensitiveText -Text $Message
    $line = '{0} [{1}] [{2}] {3}' -f (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss'), $script:InstanceName, $Level, $safeMsg
    if ($script:InstanceLogDir) {
        New-Item -ItemType Directory -Force -Path $script:InstanceLogDir | Out-Null
        $logFile = Join-Path $script:InstanceLogDir ("lab-{0}.log" -f (Get-Date -Format 'yyyyMMdd'))
        Add-Content -LiteralPath $logFile -Value $line -Encoding utf8NoBOM -ErrorAction SilentlyContinue
    }
    $color = switch ($Level) {
        'INFO'  { 'Gray' }
        'WARN'  { 'Yellow' }
        'ERROR' { 'Red' }
        'OK'    { 'Green' }
    }
    Write-Host $line -ForegroundColor $color
}

function Stop-Lab {
    param([Parameter(Mandatory)][string]$Message)
    Write-Log -Message $Message -Level 'ERROR'
    throw $Message
}

function Test-Tool {
    param([Parameter(Mandatory)][string]$Name)
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

function Invoke-Native {
    param(
        [Parameter(Mandatory)][string]$File,
        [string[]]$Arguments = @(),
        [string]$StandardInput,
        [string]$WorkingDirectory,
        [hashtable]$EnvironmentOverrides,
        [switch]$AllowFail,
        [switch]$Quiet,
        [switch]$StdoutOnly
    )
    $null = Get-LabConfig
    $psi = [System.Diagnostics.ProcessStartInfo]::new($File)
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $PSBoundParameters.ContainsKey('StandardInput')
    $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
    if ($WorkingDirectory) {
        $psi.WorkingDirectory = $WorkingDirectory
    }
    foreach ($arg in $Arguments) {
        [void]$psi.ArgumentList.Add([string]$arg)
    }
    if ($script:Kubeconfig) {
        $psi.Environment['KUBECONFIG'] = $script:Kubeconfig
    }
    if ($EnvironmentOverrides) {
        foreach ($kv in $EnvironmentOverrides.GetEnumerator()) {
            if ($null -eq $kv.Value) {
                [void]$psi.Environment.Remove([string]$kv.Key)
            } else {
                $psi.Environment[[string]$kv.Key] = [string]$kv.Value
            }
        }
    }

    $proc = [System.Diagnostics.Process]::new()
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        if ($psi.RedirectStandardInput) {
            $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($StandardInput)
            $proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            $proc.StandardInput.Close()
        }
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $proc.WaitForExit()
        $stdout = $stdoutTask.GetAwaiter().GetResult() -replace "`0", ''
        $stderr = $stderrTask.GetAwaiter().GetResult() -replace "`0", ''
        $code = $proc.ExitCode
    } finally {
        $proc.Dispose()
    }

    $global:LabExit = $code
    $combined = (@($stdout, $stderr) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join "`n"
    $combined = $combined.TrimEnd("`r", "`n")

    if (-not $Quiet -and $script:InstanceLogDir) {
        New-Item -ItemType Directory -Force -Path $script:InstanceLogDir | Out-Null
        $logFile = Join-Path $script:InstanceLogDir ("lab-{0}.log" -f (Get-Date -Format 'yyyyMMdd'))
        $safeArgs = Remove-SensitiveText -Text ($Arguments -join ' ')
        $safeOut  = Remove-SensitiveText -Text $combined
        Add-Content -LiteralPath $logFile -Value ("`$ $File $safeArgs`n$safeOut") -Encoding utf8NoBOM -ErrorAction SilentlyContinue
    }

    if ($code -ne 0 -and -not $AllowFail) {
        $safeArgs = Remove-SensitiveText -Text ($Arguments -join ' ')
        $safeOut  = Remove-SensitiveText -Text $combined
        Stop-Lab "Command failed (exit $code): $File $safeArgs`n$safeOut"
    }
    if ($StdoutOnly) {
        # Raw, untrimmed stdout (used for byte-exact fingerprints; stderr is never mixed in)
        return $stdout
    }
    return $combined
}

# ---------- Isolated Git Child Environment (L01.1) ----------
# Every Git invocation by the lifecycle tooling gets an environment built here. Inherited GIT_* variables
# (GIT_DIR, GIT_INDEX_FILE, GIT_OBJECT_DIRECTORY, GIT_COMMON_DIR, GIT_ALTERNATE_OBJECT_DIRECTORIES, GIT_CONFIG_*,
# GIT_NAMESPACE, ...) are removed from the CHILD process only; the calling PowerShell process environment is never
# modified (Invoke-Native applies overrides to ProcessStartInfo.Environment).
function Get-InheritedGitVariableNames {
    return @([Environment]::GetEnvironmentVariables().Keys | Where-Object { ([string]$_) -like 'GIT_*' } | ForEach-Object { [string]$_ })
}

function New-GitChildEnvironment {
    param(
        [string]$GitDir,
        [string]$WorkTree,
        [string]$IndexFile,
        [string]$EmptyGlobalConfig,
        [string]$CeilingDirectory,
        [switch]$Hermetic
    )
    $envMap = @{}
    foreach ($name in (Get-InheritedGitVariableNames)) {
        $envMap[$name] = $null
    }
    $envMap['GIT_TERMINAL_PROMPT'] = '0'
    $envMap['GIT_OPTIONAL_LOCKS']  = '0'
    if ($Hermetic) {
        if ([string]::IsNullOrWhiteSpace($EmptyGlobalConfig)) {
            throw 'New-GitChildEnvironment -Hermetic requires -EmptyGlobalConfig.'
        }
        $envMap['GIT_CONFIG_NOSYSTEM'] = '1'
        $envMap['GIT_CONFIG_GLOBAL']   = $EmptyGlobalConfig
        $envMap['GIT_ATTR_NOSYSTEM']   = '1'
        $envMap['GIT_AUTHOR_NAME']     = 'private-cloud-lab'
        $envMap['GIT_AUTHOR_EMAIL']    = 'pcl@localhost'
        $envMap['GIT_COMMITTER_NAME']  = 'private-cloud-lab'
        $envMap['GIT_COMMITTER_EMAIL'] = 'pcl@localhost'
        $envMap['GIT_AUTHOR_DATE']     = '2026-01-01T00:00:00Z'
        $envMap['GIT_COMMITTER_DATE']  = '2026-01-01T00:00:00Z'
    }
    if ($GitDir)           { $envMap['GIT_DIR'] = $GitDir }
    if ($WorkTree)         { $envMap['GIT_WORK_TREE'] = $WorkTree }
    if ($IndexFile)        { $envMap['GIT_INDEX_FILE'] = $IndexFile }
    if ($CeilingDirectory) { $envMap['GIT_CEILING_DIRECTORIES'] = $CeilingDirectory }
    return $envMap
}

function Initialize-GitStagingControl {
    # Control directory placed NEXT TO (never inside) the staged work tree: repository, index, empty config, empty hooks.
    param([Parameter(Mandatory)][string]$StageDir)
    $ctl = "$StageDir.g"   # short sibling name: Git refuses a GIT_DIR longer than MAX_PATH on Windows
    New-Item -ItemType Directory -Force -Path (Join-Path $ctl 'hooks'), (Join-Path $ctl 'template') | Out-Null
    $cfg = Join-Path $ctl 'empty.gitconfig'
    if (-not (Test-Path -LiteralPath $cfg)) { [IO.File]::WriteAllText($cfg, '') }
    return [pscustomobject]@{
        ControlDir  = $ctl
        GitDir      = (Join-Path $ctl 'r.git')
        IndexFile   = (Join-Path $ctl 'index')
        EmptyConfig = $cfg
        HooksDir    = (Join-Path $ctl 'hooks')
        TemplateDir = (Join-Path $ctl 'template')
    }
}

function Invoke-StagingGit {
    # Runs Git against an isolated staging repository only (hermetic config, no hooks, no signing, explicit index).
    param(
        [Parameter(Mandatory)][string]$StageDir,
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$AllowFail
    )
    $ctl = Initialize-GitStagingControl -StageDir $StageDir
    $envMap = New-GitChildEnvironment -Hermetic -GitDir $ctl.GitDir -WorkTree $StageDir -IndexFile $ctl.IndexFile -EmptyGlobalConfig $ctl.EmptyConfig
    $fullArgs = @(
        '-c', "core.hooksPath=$($ctl.HooksDir)",
        '-c', 'commit.gpgsign=false',
        '-c', 'tag.gpgsign=false',
        '-c', 'core.longpaths=true',
        '-c', 'core.autocrlf=input',
        '-c', 'core.safecrlf=false',
        '-c', 'core.fsmonitor=false',
        '-c', 'core.symlinks=false',
        '-c', 'gc.auto=0'
    ) + $Arguments
    return Invoke-Native -File 'git' -Arguments $fullArgs -WorkingDirectory $StageDir -EnvironmentOverrides $envMap -Quiet -AllowFail:$AllowFail
}

function Initialize-StagingRepository {
    param([Parameter(Mandatory)][string]$StageDir)
    $ctl = Initialize-GitStagingControl -StageDir $StageDir
    [void](Invoke-StagingGit -StageDir $StageDir -Arguments @('init', '-q', "--template=$($ctl.TemplateDir)", '-b', 'main'))
    # Positive proof that Git resolved the isolated repository and nothing inherited from the caller
    $actualGitDir = (Invoke-StagingGit -StageDir $StageDir -Arguments @('rev-parse', '--absolute-git-dir')).Trim()
    $expected = [IO.Path]::GetFullPath($ctl.GitDir).TrimEnd('\', '/')
    $actual   = [IO.Path]::GetFullPath($actualGitDir).TrimEnd('\', '/')
    if (-not [string]::Equals($expected, $actual, [StringComparison]::OrdinalIgnoreCase)) {
        Stop-Lab "Isolated staging Git directory mismatch (expected '$expected', Git resolved '$actual'). Aborting to protect the user repository."
    }
    $actualTop = (Invoke-StagingGit -StageDir $StageDir -Arguments @('rev-parse', '--show-toplevel')).Trim()
    if (-not [string]::Equals([IO.Path]::GetFullPath($StageDir).TrimEnd('\', '/'), [IO.Path]::GetFullPath($actualTop).TrimEnd('\', '/'), [StringComparison]::OrdinalIgnoreCase)) {
        Stop-Lab "Isolated staging work tree mismatch (expected '$StageDir', Git resolved '$actualTop')."
    }
    return $ctl
}

function Remove-StagingDirectory {
    param([string]$StageDir)
    if ([string]::IsNullOrWhiteSpace($StageDir)) { return }
    foreach ($p in @($StageDir, "$StageDir.g")) {
        if (Test-Path -LiteralPath $p) {
            Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-SourceGit {
    # Read-only Git access to the user's source repository: inherited GIT_* removed, no optional locks (no index refresh).
    param(
        [Parameter(Mandatory)][string]$SourceRoot,
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$AllowFail,
        [switch]$StdoutOnly
    )
    $envMap = New-GitChildEnvironment
    return Invoke-Native -File 'git' -Arguments (@('-C', $SourceRoot, '-c', 'core.longpaths=true') + $Arguments) -EnvironmentOverrides $envMap -Quiet -AllowFail:$AllowFail -StdoutOnly:$StdoutOnly
}

function Get-SourceCandidateFiles {
    # Tracked + untracked-not-ignored paths (relative, '/'-separated, unquoted). Invoke-Native strips NUL bytes,
    # so newline-separated output with core.quotepath=off is used instead of -z.
    param([Parameter(Mandatory)][string]$SourceRoot)
    $listRaw = Invoke-SourceGit -SourceRoot $SourceRoot -Arguments @('-c', 'core.quotepath=off', 'ls-files', '-co', '--exclude-standard') -StdoutOnly
    return @($listRaw -split "`r?`n" | Where-Object { $_ } | Select-Object -Unique)
}

# ---------- Source Fingerprint (evidence binding) ----------
function Get-Sha256Hex {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Text)
    return ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))).ToLowerInvariant()
}

function Get-SourceFingerprint {
    # head + SHA-256(git status --porcelain=v1 -uall stdout) + SHA-256 of a canonical manifest
    # ("<sha256>  <path>`n" for every tracked-present or untracked-not-ignored file, ordinal path order).
    param([string]$SourceRoot = $script:Root)
    $head = (Invoke-SourceGit -SourceRoot $SourceRoot -Arguments @('rev-parse', '--verify', 'HEAD') -AllowFail -StdoutOnly)
    $head = if ($global:LabExit -eq 0) { $head.Trim() } else { 'no-head' }
    $status = Invoke-SourceGit -SourceRoot $SourceRoot -Arguments @('status', '--porcelain=v1', '-uall') -StdoutOnly
    $paths = [string[]]@(Get-SourceCandidateFiles -SourceRoot $SourceRoot)
    [Array]::Sort($paths, [StringComparer]::Ordinal)
    $sb = [Text.StringBuilder]::new()
    $count = 0
    foreach ($rel in $paths) {
        $full = Join-Path $SourceRoot $rel
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
        $h = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash.ToLowerInvariant()
        [void]$sb.Append("$h  $rel`n")
        $count++
    }
    return [pscustomobject][ordered]@{
        head           = $head
        statusSha256   = (Get-Sha256Hex -Text $status)
        manifestSha256 = (Get-Sha256Hex -Text $sb.ToString())
        fileCount      = $count
    }
}

function Test-SourceFingerprintEqual {
    param($A, $B)
    return ($A.head -ceq $B.head -and $A.statusSha256 -ceq $B.statusSha256 -and $A.manifestSha256 -ceq $B.manifestSha256)
}

function Invoke-Kubectl {
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [string]$StandardInput,
        [switch]$AllowFail,
        [switch]$Quiet
    )
    $null = Get-LabConfig
    $fullArgs = @('--kubeconfig', $script:Kubeconfig, '--context', $script:InstanceName) + $Arguments
    $params = @{
        File      = 'kubectl'
        Arguments = $fullArgs
        AllowFail = $AllowFail
        Quiet     = $Quiet
    }
    if ($PSBoundParameters.ContainsKey('StandardInput')) {
        $params.StandardInput = $StandardInput
    }
    return Invoke-Native @params
}

# ---------- Instance Ownership Metadata ----------
function Get-InstanceMetadata {
    $null = Get-LabConfig
    if (Test-Path -LiteralPath $script:InstanceMetaFile) {
        return (Get-Content -LiteralPath $script:InstanceMetaFile -Raw -Encoding utf8 | ConvertFrom-Json)
    }
    return $null
}

function Assert-InstanceMetadataShape {
    param([Parameter(Mandatory)]$Metadata)
    if ($Metadata.managedBy -ne 'private-cloud-lab' -or $Metadata.instanceName -cne $script:InstanceName -or [string]::IsNullOrWhiteSpace([string]$Metadata.instanceUid)) {
        Stop-Lab "Ownership validation failed for instance '$($script:InstanceName)': invalid or mismatched metadata in '$($script:InstanceMetaFile)'."
    }
}

function Save-InstanceMetadata {
    param([Parameter(Mandatory)]$Metadata)
    New-Item -ItemType Directory -Force -Path $script:InstanceDir | Out-Null
    $tmp = "$($script:InstanceMetaFile).tmp-$([guid]::NewGuid().ToString('N'))"
    $Metadata | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $tmp -Encoding utf8NoBOM
    Move-Item -LiteralPath $tmp -Destination $script:InstanceMetaFile -Force
}

function New-InstanceMetadataForCreation {
    # Called ONLY when the Minikube profile does not exist (we are about to create it ourselves).
    # schemaVersion 2: ownership.state 'creating' until positive identities are recorded after creation.
    $cfg = Get-LabConfig
    $existing = Get-InstanceMetadata
    $uid = [guid]::NewGuid().ToString('D')
    $createdAt = (Get-Date).ToUniversalTime().ToString('o')
    if ($existing) {
        Assert-InstanceMetadataShape -Metadata $existing
        # Local record without any profile on the host: re-creating our own instance; keep its UID.
        $uid = [string]$existing.instanceUid
        if ($existing.createdAtUtc) { $createdAt = [string]$existing.createdAtUtc }
    }
    $meta = [ordered]@{
        schemaVersion     = 2
        managedBy         = 'private-cloud-lab'
        instanceName      = $script:InstanceName
        instanceUid       = $uid
        profile           = $cfg.Profile
        nodes             = $cfg.Nodes
        kubernetesVersion = $cfg.KubernetesVersion
        ports             = $cfg.Ports
        createdAtUtc      = $createdAt
        ownership         = [ordered]@{
            state                = 'creating'
            runtimeDriver        = [string]$cfg.Driver
            creationStartedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
            containerId          = $null
            kubeSystemUid        = $null
            provenAtUtc          = $null
        }
    }
    Save-InstanceMetadata -Metadata $meta
    return (Get-InstanceMetadata)
}

function Get-ClusterKubeSystemUid {
    $uid = Invoke-Kubectl -Arguments @('get', 'namespace', 'kube-system', '-o', 'jsonpath={.metadata.uid}') -AllowFail -Quiet
    if ($global:LabExit -ne 0) { return $null }
    $uid = ([string]$uid).Trim()
    if ($uid -match '^[0-9a-f-]{36}$') { return $uid }
    return $null
}

function Assert-LabContext {
    # Strict, positive proof that the dedicated kubeconfig targets the cluster THIS instance created:
    # schemaVersion 2 'owned' metadata + context + node name + MANDATORY in-cluster marker UID + kube-system namespace UID.
    $null = Get-LabConfig
    $meta = Get-InstanceMetadata
    if (-not $meta) {
        Stop-Lab "Instance '$($script:InstanceName)' has no local ownership record ($($script:InstanceMetaFile)). Run 'lab.ps1 install -Instance $($script:InstanceName)' first."
    }
    Assert-InstanceMetadataShape -Metadata $meta
    if ([int]$meta.schemaVersion -lt 2) {
        Stop-Lab "Instance '$($script:InstanceName)' uses ownership metadata schema v1. Run 'lab.ps1 start -Instance $($script:InstanceName)' while the cluster is running to migrate it with positive ownership proof."
    }
    if ($meta.ownership.state -ne 'owned') {
        Stop-Lab "Instance '$($script:InstanceName)' ownership is '$($meta.ownership.state)' (creation never completed). Refusing to operate on an unproven cluster."
    }
    if (-not (Test-Path -LiteralPath $script:Kubeconfig)) {
        Stop-Lab "Dedicated kubeconfig not found ($($script:Kubeconfig)). Run 'lab.ps1 start -Instance $($script:InstanceName)' or 'install'."
    }
    $ctx = (Invoke-Native -File 'kubectl' -Arguments @('--kubeconfig', $script:Kubeconfig, 'config', 'current-context') -AllowFail -Quiet).Trim()
    if ($ctx -cne $script:InstanceName) {
        Stop-Lab "Unexpected Kubernetes context '$ctx' in dedicated kubeconfig (expected '$($script:InstanceName)'). Aborting to protect unrelated clusters."
    }
    $nodesRaw = Invoke-Kubectl -Arguments @('get', 'nodes', '-o', 'json') -AllowFail -Quiet
    if ($global:LabExit -ne 0 -or [string]::IsNullOrWhiteSpace($nodesRaw)) {
        Stop-Lab "Cannot reach Kubernetes API for instance '$($script:InstanceName)'. If the cluster or Docker daemon restarted, run 'lab.ps1 start -Instance $($script:InstanceName)'."
    }
    $nodes = ($nodesRaw | ConvertFrom-Json).items
    $primaryMatch = $nodes | Where-Object { $_.metadata.name -eq $script:InstanceName }
    if (-not $primaryMatch) {
        $names = ($nodes | ForEach-Object { $_.metadata.name }) -join ', '
        Stop-Lab "Cluster nodes ($names) do not match expected instance '$($script:InstanceName)'. Aborting."
    }
    Assert-ClusterOwnershipMarker -Metadata $meta
    $kubeSystemUid = Get-ClusterKubeSystemUid
    if (-not $kubeSystemUid -or $kubeSystemUid -cne [string]$meta.ownership.kubeSystemUid) {
        Stop-Lab "Cluster identity mismatch for instance '$($script:InstanceName)' (kube-system UID cluster='$kubeSystemUid', recorded='$($meta.ownership.kubeSystemUid)'). Refusing to operate on a foreign or re-created cluster."
    }
}

function Assert-ClusterOwnershipMarker {
    # The in-cluster marker is MANDATORY: absence is treated as a foreign/unproven cluster.
    param([Parameter(Mandatory)]$Metadata)
    $cmRaw = Invoke-Kubectl -Arguments @('-n', 'kube-system', 'get', 'configmap', 'pcl-instance-ownership', '--ignore-not-found', '-o', 'json') -AllowFail -Quiet
    if ($global:LabExit -ne 0) {
        Stop-Lab "Cannot read in-cluster ownership marker for instance '$($script:InstanceName)'. Refusing to operate without positive proof."
    }
    if ([string]::IsNullOrWhiteSpace($cmRaw)) {
        Stop-Lab "In-cluster ownership marker 'kube-system/pcl-instance-ownership' is missing for instance '$($script:InstanceName)'. The cluster cannot be proven to belong to this instance; refusing to operate (no implicit adoption)."
    }
    $cm = $cmRaw | ConvertFrom-Json
    if ($cm.data.managedBy -cne 'private-cloud-lab' -or $cm.data.instanceUid -cne [string]$Metadata.instanceUid -or $cm.data.instanceName -cne $script:InstanceName) {
        Stop-Lab "Cluster ownership UID mismatch (cluster='$($cm.data.instanceUid)', local='$($Metadata.instanceUid)'). Refusing to operate on foreign instance."
    }
}

# ---------- Process Metadata & Port Ownership ----------
function Test-LocalPort {
    param([Parameter(Mandatory)][int]$Port)
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $task = $client.ConnectAsync('127.0.0.1', $Port)
        return ($task.Wait(800) -and $client.Connected)
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Get-ProcessCommandLineSafe {
    param([int]$ProcessId)
    try {
        if ($IsLinux -and (Test-Path -LiteralPath "/proc/$ProcessId/cmdline")) {
            $bytes = [IO.File]::ReadAllBytes("/proc/$ProcessId/cmdline")
            return ([Text.Encoding]::UTF8.GetString($bytes) -replace "`0", ' ').Trim()
        }
        if ($IsWindows) {
            $cim = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $ProcessId" -ErrorAction SilentlyContinue
            if ($cim) { return [string]$cim.CommandLine }
        }
    } catch {
        return $null
    }
    return $null
}

function Test-OwnedPortForwardProcess {
    param([Parameter(Mandatory)][pscustomobject]$PidMetadata)
    if (-not $PidMetadata.pid) { return $false }
    $proc = Get-Process -Id ([int]$PidMetadata.pid) -ErrorAction SilentlyContinue
    if (-not $proc) { return $false }
    if ($proc.ProcessName -notmatch '^kubectl') { return $false }

    # Verify process start timestamp in UTC epoch ms (prevents killing a recycled PID or JSON date-parsing drift)
    try {
        $actualStartMs = ([DateTimeOffset]$proc.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds()
        $recordedStartMs = [long]$PidMetadata.startTimeUnixMs
        if ([math]::Abs($actualStartMs - $recordedStartMs) -gt 3000) {
            return $false
        }
    } catch {
        # If StartTime is inaccessible due to privileges, process is definitely not owned by current user
        return $false
    }

    # Command-line ownership proof is MANDATORY: unreadable command line => not owned (never kill on uncertainty).
    $cmdLine = Get-ProcessCommandLineSafe -ProcessId ([int]$PidMetadata.pid)
    return (Test-PortForwardCommandLine -CommandLine $cmdLine -PidMetadata $PidMetadata)
}

function Test-PortForwardCommandLine {
    param([AllowEmptyString()][string]$CommandLine, [Parameter(Mandatory)][pscustomobject]$PidMetadata)
    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $false }
    if ([string]::IsNullOrWhiteSpace([string]$PidMetadata.kubeconfigPath) -or -not $PidMetadata.localPort -or [string]::IsNullOrWhiteSpace([string]$PidMetadata.instanceName)) {
        return $false
    }
    $tokens = @('port-forward', [string]$PidMetadata.kubeconfigPath, "$([int]$PidMetadata.localPort):")
    foreach ($t in $tokens) {
        if (-not $CommandLine.Contains($t)) { return $false }
    }
    # Exact context token (avoids substring matches such as 'pcl' inside 'pcl-2')
    $ctxPattern = '(^|\s)"?--context"?\s+"?' + [regex]::Escape([string]$PidMetadata.instanceName) + '"?(\s|$)'
    return ($CommandLine -match $ctxPattern)
}

function ConvertTo-NativeArgument {
    # Quotes one argument following the MSVCRT / .NET ProcessStartInfo.Arguments parsing rules (Windows and Unix).
    param([AllowEmptyString()][string]$Value)
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $sb = [Text.StringBuilder]::new('"')
    $backslashes = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq [char]'\') { $backslashes++; continue }
        if ($ch -eq [char]'"') {
            [void]$sb.Append('\', ($backslashes * 2) + 1).Append('"')
        } else {
            if ($backslashes -gt 0) { [void]$sb.Append('\', $backslashes) }
            [void]$sb.Append($ch)
        }
        $backslashes = 0
    }
    if ($backslashes -gt 0) { [void]$sb.Append('\', $backslashes * 2) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function ConvertTo-NativeCommandLine {
    param([string[]]$Arguments = @())
    return (($Arguments | ForEach-Object { ConvertTo-NativeArgument -Value ([string]$_) }) -join ' ')
}

function Get-ProcessTreeIds {
    param([Parameter(Mandatory)][int]$RootPid)
    $ids = [System.Collections.Generic.HashSet[int]]::new()
    [void]$ids.Add($RootPid)
    if ($IsWindows) {
        $children = Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId = $RootPid" -ErrorAction SilentlyContinue
        foreach ($c in $children) { [void]$ids.Add([int]$c.ProcessId) }
    } elseif (Test-Path -LiteralPath "/proc/$RootPid/task/$RootPid/children") {
        foreach ($c in ((Get-Content -LiteralPath "/proc/$RootPid/task/$RootPid/children" -Raw) -split '\s+' | Where-Object { $_ })) {
            [void]$ids.Add([int]$c)
        }
    }
    return $ids
}

function Get-ListeningProcessIds {
    # Returns PIDs listening on 127.0.0.1:<Port>, or $null when the platform cannot tell (ownership then unverified).
    param([Parameter(Mandatory)][int]$Port)
    if ($IsWindows) {
        if (-not (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue)) { return $null }
        $conns = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
        return @($conns | ForEach-Object { [int]$_.OwningProcess } | Sort-Object -Unique)
    }
    if (Test-Tool -Name 'ss') {
        $out = Invoke-Native -File 'ss' -Arguments @('-H', '-l', '-t', '-n', '-p', "sport = :$Port") -AllowFail -Quiet
        if ($global:LabExit -ne 0) { return $null }
        return @([regex]::Matches([string]$out, 'pid=(\d+)') | ForEach-Object { [int]$_.Groups[1].Value } | Sort-Object -Unique)
    }
    return $null
}

function Find-PortOwnerAcrossInstances {
    param([Parameter(Mandatory)][int]$Port)
    $instancesRoot = Join-Path $script:WorkRoot 'instances'
    if (-not (Test-Path -LiteralPath $instancesRoot)) { return $null }
    foreach ($instDir in (Get-ChildItem -LiteralPath $instancesRoot -Directory -ErrorAction SilentlyContinue)) {
        $pidDir = Join-Path $instDir.FullName 'pids'
        if (-not (Test-Path -LiteralPath $pidDir)) { continue }
        foreach ($pf in (Get-ChildItem -LiteralPath $pidDir -Filter 'pf-*.json' -File -ErrorAction SilentlyContinue)) {
            try {
                $meta = Get-Content -LiteralPath $pf.FullName -Raw -Encoding utf8 | ConvertFrom-Json
                if ([int]$meta.localPort -eq $Port -and (Test-OwnedPortForwardProcess -PidMetadata $meta)) {
                    return $meta
                }
            } catch { }
        }
    }
    return $null
}

function Assert-PortAvailableForInstance {
    param(
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][string]$Purpose
    )
    if (-not (Test-LocalPort -Port $Port)) { return }
    $owner = Find-PortOwnerAcrossInstances -Port $Port
    if ($owner) {
        if ($owner.instanceName -ceq $script:InstanceName) {
            return # Owned by this active instance
        }
        Stop-Lab "Port 127.0.0.1:$Port ($Purpose) is already owned by Private Cloud Lab instance '$($owner.instanceName)' (PID $($owner.pid)). Use '-PortOffset <N>' (or PCL_PORT_OFFSET) or stop instance '$($owner.instanceName)'."
    }
    Stop-Lab "Port 127.0.0.1:$Port ($Purpose) is already bound by an unrelated host service. Configure a free port in lab.config.json or pass '-PortOffset <N>'."
}

function Start-PortForward {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Namespace,
        [Parameter(Mandatory)][string]$Service,
        [Parameter(Mandatory)][int]$LocalPort,
        [Parameter(Mandatory)][int]$RemotePort
    )
    $null = Get-LabConfig
    New-Item -ItemType Directory -Force -Path $script:InstancePidDir | Out-Null
    $metaFile = Join-Path $script:InstancePidDir "pf-$Name.json"

    if (Test-Path -LiteralPath $metaFile) {
        try {
            $oldMeta = Get-Content -LiteralPath $metaFile -Raw -Encoding utf8 | ConvertFrom-Json
            if (Test-OwnedPortForwardProcess -PidMetadata $oldMeta) {
                if ([int]$oldMeta.localPort -eq $LocalPort -and (Test-LocalPort -Port $LocalPort)) {
                    Write-Log "Port-forward '$Name' already active on 127.0.0.1:$LocalPort (PID $($oldMeta.pid))."
                    return
                }
                Stop-Process -Id ([int]$oldMeta.pid) -Force -ErrorAction SilentlyContinue
            }
        } catch { }
        Remove-Item -LiteralPath $metaFile -Force -ErrorAction SilentlyContinue
    }

    Assert-PortAvailableForInstance -Port $LocalPort -Purpose $Name

    $pfArgs = @(
        '--kubeconfig', $script:Kubeconfig,
        '--context', $script:InstanceName,
        '-n', $Namespace,
        'port-forward', "svc/$Service", "${LocalPort}:${RemotePort}",
        '--address', '127.0.0.1'
    )
    # Single pre-quoted command line: Start-Process joins array arguments with spaces WITHOUT quoting,
    # which breaks kubeconfig paths containing spaces. Output goes to per-instance log files (no console noise).
    New-Item -ItemType Directory -Force -Path $script:InstanceLogDir | Out-Null
    $startParams = @{
        FilePath               = 'kubectl'
        ArgumentList           = (ConvertTo-NativeCommandLine -Arguments $pfArgs)
        PassThru               = $true
        RedirectStandardOutput = (Join-Path $script:InstanceLogDir "pf-$Name.out.log")
        RedirectStandardError  = (Join-Path $script:InstanceLogDir "pf-$Name.err.log")
    }
    if ($IsWindows) {
        $startParams.WindowStyle = 'Hidden'
    }
    $proc = Start-Process @startParams
    $meta = [ordered]@{
        pid             = $proc.Id
        processName     = $proc.ProcessName
        startTimeUnixMs = ([DateTimeOffset]$proc.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds()
        startTimeUtc    = $proc.StartTime.ToUniversalTime().ToString('o')
        instanceName    = $script:InstanceName
        serviceName     = $Name
        namespace       = $Namespace
        targetService   = $Service
        localPort       = $LocalPort
        remotePort      = $RemotePort
        kubeconfigPath  = $script:Kubeconfig
    }
    $meta | ConvertTo-Json | Set-Content -LiteralPath $metaFile -Encoding utf8NoBOM

    $deadline = (Get-Date).AddSeconds(20)
    while (-not (Test-LocalPort -Port $LocalPort)) {
        if ($proc.HasExited -or (Get-Date) -gt $deadline) {
            if (-not $proc.HasExited) {
                Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
            }
            Remove-Item -LiteralPath $metaFile -Force -ErrorAction SilentlyContinue
            Stop-Lab "Port-forward '$Name' failed to listen on 127.0.0.1:$LocalPort."
        }
        Start-Sleep -Milliseconds 300
    }
    # A reachable port is not proof: a foreign process may have bound it between the availability check and kubectl.
    $listeners = Get-ListeningProcessIds -Port $LocalPort
    if ($null -ne $listeners) {
        $tree = Get-ProcessTreeIds -RootPid $proc.Id
        $owned = @($listeners | Where-Object { $tree.Contains([int]$_) })
        if ($owned.Count -eq 0 -or $proc.HasExited) {
            if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue }
            Remove-Item -LiteralPath $metaFile -Force -ErrorAction SilentlyContinue
            Stop-Lab "Port 127.0.0.1:$LocalPort is served by PID(s) $($listeners -join ', '), not by the port-forward started for '$Name' (PID $($proc.Id)). Aborting."
        }
    } else {
        Start-Sleep -Milliseconds 800
        if ($proc.HasExited) {
            Remove-Item -LiteralPath $metaFile -Force -ErrorAction SilentlyContinue
            Stop-Lab "Port-forward '$Name' exited right after start; 127.0.0.1:$LocalPort is served by another process."
        }
        Write-Log "Listener ownership of 127.0.0.1:$LocalPort could not be verified on this platform (process alive check only)." 'WARN'
    }
    Write-Log "Port-forward '$Name' active: 127.0.0.1:$LocalPort -> $Namespace/${Service}:$RemotePort (PID $($proc.Id))." 'OK'
}

function Stop-PortForward {
    param([Parameter(Mandatory)][string]$Name)
    $null = Get-LabConfig
    $metaFile = Join-Path $script:InstancePidDir "pf-$Name.json"
    if (-not (Test-Path -LiteralPath $metaFile)) { return }
    try {
        $meta = Get-Content -LiteralPath $metaFile -Raw -Encoding utf8 | ConvertFrom-Json
        if (Test-OwnedPortForwardProcess -PidMetadata $meta) {
            # Terminate verified owned process (and any direct child kubectl processes spawned by shim wrappers on Windows)
            $targetPid = [int]$meta.pid
            if ($IsWindows) {
                $children = Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId = $targetPid" -ErrorAction SilentlyContinue
                foreach ($c in $children) {
                    if ($c.Name -match '^kubectl') {
                        Stop-Process -Id ([int]$c.ProcessId) -Force -ErrorAction SilentlyContinue
                    }
                }
            }
            Stop-Process -Id $targetPid -Force -ErrorAction SilentlyContinue
            Write-Log "Stopped port-forward '$Name' (PID $targetPid)."
        } else {
            Write-Log "Skipped terminating PID $($meta.pid) for '$Name' (process no longer exists or failed ownership check)." 'WARN'
        }
    } finally {
        Remove-Item -LiteralPath $metaFile -Force -ErrorAction SilentlyContinue
    }
}

function Stop-PortForwards {
    $null = Get-LabConfig
    if (-not (Test-Path -LiteralPath $script:InstancePidDir)) { return }
    foreach ($f in (Get-ChildItem -LiteralPath $script:InstancePidDir -Filter 'pf-*.json' -File -ErrorAction SilentlyContinue)) {
        $name = $f.BaseName -replace '^pf-', ''
        Stop-PortForward -Name $name
    }
}

# ---------- Per-run Test Namespaces (verification suites) ----------
# Unique names, ownership labels, create-only, and deletion ONLY when the namespace carries the same run label.
function Get-TestNamespaceName {
    param([Parameter(Mandatory)][string]$Purpose, [Parameter(Mandatory)][string]$RunId)
    $name = ("pcl-vfy-$Purpose-$RunId").ToLowerInvariant()
    if ($name -notmatch '^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$') {
        throw "Invalid test namespace name '$name'."
    }
    return $name
}

function New-OwnedTestNamespace {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$RunId)
    $ns = [ordered]@{
        apiVersion = 'v1'
        kind       = 'Namespace'
        metadata   = [ordered]@{
            name   = $Name
            labels = [ordered]@{
                'app.kubernetes.io/managed-by'    = 'private-cloud-lab-verify'
                'private-cloud-lab.io/instance'   = $script:InstanceName
                'private-cloud-lab.io/verify-run' = $RunId
            }
        }
    }
    # `create` (not `apply`): fails if the namespace already exists, so nothing pre-existing is ever adopted
    [void](Invoke-Kubectl -Arguments @('create', '-f', '-') -StandardInput ($ns | ConvertTo-Json -Depth 5) -Quiet)
}

function Remove-OwnedTestNamespace {
    # Returns $true when deleted, $false when absent or not owned by -RunId (left untouched).
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$RunId)
    $raw = Invoke-Kubectl -Arguments @('get', 'namespace', $Name, '--ignore-not-found', '-o', 'json') -AllowFail -Quiet
    if ($global:LabExit -ne 0 -or [string]::IsNullOrWhiteSpace($raw)) { return $false }
    $obj = $raw | ConvertFrom-Json
    if ($obj.metadata.labels.'private-cloud-lab.io/verify-run' -cne $RunId -or
        $obj.metadata.labels.'app.kubernetes.io/managed-by' -cne 'private-cloud-lab-verify' -or
        $obj.metadata.labels.'private-cloud-lab.io/instance' -cne $script:InstanceName) {
        Write-Log "Namespace '$Name' is not owned by test run '$RunId'; it is left untouched." 'WARN'
        return $false
    }
    [void](Invoke-Kubectl -Arguments @('delete', 'namespace', $Name, '--wait=false') -AllowFail -Quiet)
    return $true
}

# ---------- Optional Modules & Example Packs State ----------
function Get-AvailableModules {
    $modRoot = Join-Path $script:Root 'modules'
    $list = @{}
    if (-not (Test-Path -LiteralPath $modRoot)) { return $list }
    foreach ($d in (Get-ChildItem -LiteralPath $modRoot -Directory)) {
        $mf = Join-Path $d.FullName 'module.json'
        if (Test-Path -LiteralPath $mf) {
            $m = Get-Content -LiteralPath $mf -Raw -Encoding utf8 | ConvertFrom-Json
            $list[$m.name] = $m
        }
    }
    return $list
}

function Get-AvailableExamples {
    $exRoot = Join-Path $script:Root 'examples'
    $list = @{}
    if (-not (Test-Path -LiteralPath $exRoot)) { return $list }
    foreach ($d in (Get-ChildItem -LiteralPath $exRoot -Directory)) {
        $ef = Join-Path $d.FullName 'example.json'
        if (Test-Path -LiteralPath $ef) {
            $e = Get-Content -LiteralPath $ef -Raw -Encoding utf8 | ConvertFrom-Json
            $list[$e.name] = $e
        }
    }
    return $list
}

function Get-ActivationState {
    $null = Get-LabConfig
    $stateFile = Join-Path $script:InstanceStateDir 'activation.json'
    if (Test-Path -LiteralPath $stateFile) {
        $s = Get-Content -LiteralPath $stateFile -Raw -Encoding utf8 | ConvertFrom-Json
        return [ordered]@{
            enabledModules  = @($s.enabledModules | Where-Object { $_ })
            enabledExamples = @($s.enabledExamples | Where-Object { $_ })
            exampleProfiles = @{
                'podtato-head' = if ($s.exampleProfiles.'podtato-head') { [string]$s.exampleProfiles.'podtato-head' } else { 'resilient' }
            }
        }
    }
    return [ordered]@{
        enabledModules  = @()
        enabledExamples = @()
        exampleProfiles = @{ 'podtato-head' = 'resilient' }
    }
}

function Save-ActivationState {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$State)
    New-Item -ItemType Directory -Force -Path $script:InstanceStateDir | Out-Null
    $stateFile = Join-Path $script:InstanceStateDir 'activation.json'
    $State | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $stateFile -Encoding utf8NoBOM
}

function Set-ModuleActivation {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][bool]$Enabled
    )
    $mods = Get-AvailableModules
    if (-not $mods.ContainsKey($Name)) {
        $known = ($mods.Keys | Sort-Object) -join ', '
        Stop-Lab "Unknown optional capability module '$Name'. Available modules: $(if ($known) { $known } else { 'none' })."
    }
    $state = Get-ActivationState
    $activeMods = [System.Collections.Generic.HashSet[string]]::new([string[]]@($state.enabledModules))
    $activeExs  = [System.Collections.Generic.HashSet[string]]::new([string[]]@($state.enabledExamples))

    if ($Enabled) {
        foreach ($dep in @($mods[$Name].requiresModules)) {
            if ($dep -and -not $activeMods.Contains($dep)) {
                Stop-Lab "Module '$Name' requires capability module '$dep'. Enable '$dep' first."
            }
        }
        [void]$activeMods.Add($Name)
    } else {
        # Check reverse dependencies from active modules and examples
        foreach ($m in $activeMods) {
            if ($m -ne $Name -and (@($mods[$m].requiresModules) -contains $Name)) {
                Stop-Lab "Cannot disable module '$Name' while dependent module '$m' is enabled."
            }
        }
        $exs = Get-AvailableExamples
        foreach ($e in $activeExs) {
            if ($exs.ContainsKey($e) -and (@($exs[$e].requiresModules) -contains $Name)) {
                Stop-Lab "Cannot disable module '$Name' while dependent example pack '$e' is enabled. Disable '$e' first."
            }
        }
        [void]$activeMods.Remove($Name)
    }

    $state.enabledModules = @($activeMods | Sort-Object)
    Save-ActivationState -State $state
    Write-Log "Module '$Name' $(if ($Enabled) { 'enabled' } else { 'disabled' }) for instance '$($script:InstanceName)'." 'OK'
}

function Set-ExampleActivation {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][bool]$Enabled
    )
    $exs = Get-AvailableExamples
    if (-not $exs.ContainsKey($Name)) {
        $known = ($exs.Keys | Sort-Object) -join ', '
        Stop-Lab "Unknown example pack '$Name'. Available examples: $(if ($known) { $known } else { 'none' })."
    }
    $state = Get-ActivationState
    $activeMods = [System.Collections.Generic.HashSet[string]]::new([string[]]@($state.enabledModules))
    $activeExs  = [System.Collections.Generic.HashSet[string]]::new([string[]]@($state.enabledExamples))

    if ($Enabled) {
        foreach ($req in @($exs[$Name].requiresModules)) {
            if ($req -and -not $activeMods.Contains($req)) {
                Stop-Lab "Example pack '$Name' requires optional capability module '$req'. Run 'lab.ps1 module enable $req' first."
            }
        }
        [void]$activeExs.Add($Name)
    } else {
        [void]$activeExs.Remove($Name)
    }

    $state.enabledExamples = @($activeExs | Sort-Object)
    Save-ActivationState -State $state
    Write-Log "Example pack '$Name' $(if ($Enabled) { 'enabled' } else { 'disabled' }) for instance '$($script:InstanceName)'." 'OK'
}

# ---------- Argo CD Helpers ----------
function Get-ArgoApps {
    $raw = Invoke-Kubectl -Arguments @('-n', 'argocd', 'get', 'applications.argoproj.io', '-o', 'json') -Quiet
    $j = $raw | ConvertFrom-Json
    return @($j.items | ForEach-Object { ConvertTo-ArgoAppSummary -Item $_ })
}

function ConvertTo-ArgoAppSummary {
    param([Parameter(Mandatory)]$Item)
    $sources = if ($Item.spec.sources) { @($Item.spec.sources) } elseif ($Item.spec.source) { @($Item.spec.source) } else { @() }
    $synced  = if ($Item.status.sync.revisions) { @($Item.status.sync.revisions | ForEach-Object { [string]$_ }) } elseif ($Item.status.sync.revision) { @([string]$Item.status.sync.revision) } else { @() }
    return [pscustomobject]@{
        Name            = $Item.metadata.name
        Sync            = $Item.status.sync.status
        Health          = $Item.status.health.status
        Revision        = ($Item.status.sync.revision -as [string])
        SyncedRevisions = $synced
        Sources         = @($sources | ForEach-Object { [pscustomobject]@{ RepoURL = [string]$_.repoURL; TargetRevision = [string]$_.targetRevision } })
    }
}

function Test-ArgoAppRevisions {
    # Pinned-snapshot mode: every source must target the exact SHA published for its repository, and Argo CD must
    # report that same SHA as reconciled (status.sync.revision / status.sync.revisions, positionally).
    param(
        [Parameter(Mandatory)]$App,
        [Parameter(Mandatory)][hashtable]$ExpectedRepoRevisions
    )
    $problems = [System.Collections.Generic.List[string]]::new()
    $i = 0
    foreach ($src in @($App.Sources)) {
        $repoName = if ($src.RepoURL -match '/([^/]+)\.git$') { $Matches[1] } else { $src.RepoURL }
        $allowed = @($ExpectedRepoRevisions[$repoName])
        if (-not $ExpectedRepoRevisions.ContainsKey($repoName)) {
            $problems.Add("source[$i] '$repoName' has no published revision")
        } elseif ($allowed -notcontains $src.TargetRevision) {
            $problems.Add("source[$i] '$repoName' targets '$($src.TargetRevision)' (expected $($allowed -join ' | '))")
        }
        $reconciled = if ($i -lt @($App.SyncedRevisions).Count) { @($App.SyncedRevisions)[$i] } else { $null }
        if ($reconciled -cne $src.TargetRevision) {
            $problems.Add("source[$i] '$repoName' reconciled '$reconciled' != target '$($src.TargetRevision)'")
        }
        $i++
    }
    return [pscustomobject]@{ Ok = ($problems.Count -eq 0); Problems = $problems.ToArray() }
}

function Wait-ArgoApps {
    param(
        [int]$TimeoutSec = 600,
        [string[]]$Names,
        $Publication
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $script:LastArgoWaitProblems = @()
    while ((Get-Date) -lt $deadline) {
        $apps = Get-ArgoApps
        if ($Names) {
            $apps = @($apps | Where-Object { $Names -contains $_.Name })
            if ($apps.Count -lt $Names.Count) {
                Start-Sleep -Seconds 5
                continue
            }
        }
        $problems = [System.Collections.Generic.List[string]]::new()
        foreach ($a in $apps) {
            if ($a.Sync -ne 'Synced' -or $a.Health -ne 'Healthy') { $problems.Add("$($a.Name)=$($a.Sync)/$($a.Health)") }
        }
        if ($Publication) {
            $expected = ConvertTo-ExpectedRepoRevisions -Publication $Publication
            foreach ($a in $apps) {
                $check = if ($a.Name -eq 'private-cloud-lab') {
                    Test-ArgoAppRevisions -App $a -ExpectedRepoRevisions @{ platform = @([string]$Publication.snapshotSha) }
                } else {
                    Test-ArgoAppRevisions -App $a -ExpectedRepoRevisions $expected
                }
                foreach ($p in $check.Problems) { $problems.Add("$($a.Name): $p") }
            }
        }
        $script:LastArgoWaitProblems = $problems.ToArray()
        if ($apps.Count -gt 0 -and $problems.Count -eq 0) {
            return $true
        }
        Start-Sleep -Seconds 5
    }
    return $false
}

function ConvertTo-ExpectedRepoRevisions {
    param([Parameter(Mandatory)]$Publication)
    $map = @{ platform = @([string]$Publication.contentSha) }
    foreach ($p in $Publication.upstream.PSObject.Properties) {
        $map[$p.Name] = @([string]$p.Value)
    }
    return $map
}

function Get-PublicationRecord {
    $null = Get-LabConfig
    $f = Join-Path $script:InstanceStateDir 'publication.json'
    if (Test-Path -LiteralPath $f) { return (Get-Content -LiteralPath $f -Raw -Encoding utf8 | ConvertFrom-Json) }
    return $null
}

function Save-PublicationRecord {
    param([Parameter(Mandatory)]$Record)
    New-Item -ItemType Directory -Force -Path $script:InstanceStateDir | Out-Null
    $f = Join-Path $script:InstanceStateDir 'publication.json'
    $Record | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $f -Encoding utf8NoBOM
}

function Invoke-ArgoRefresh {
    param([switch]$Hard)
    $mode = if ($Hard) { 'hard' } else { 'normal' }
    foreach ($a in (Get-ArgoApps)) {
        [void](Invoke-Kubectl -Arguments @('-n', 'argocd', 'annotate', 'application', $a.Name, "argocd.argoproj.io/refresh=$mode", '--overwrite') -AllowFail -Quiet)
    }
}

# ---------- Safe Internal GitOps Publication (L01.1) ----------
# NEVER calls `git add`, `git commit`, or `git push` against the user's working repository!
# Snapshots are built from a STRICT ALLOW-LIST derived from the Argo CD Applications actually deployed
# (root App-of-Apps + enabled modules/examples) plus the bootstrap manifests; everything else is refused by default.
$script:SnapshotDeniedNamePatterns = @('.env', '.env.*', '*.env', '*.secret', '*.secrets.json', '*.pem', '*.key', '*.pfx', '*.p12', '*kubeconfig*', 'id_rsa*', 'id_ecdsa*', 'id_ed25519*', '*.kdbx')
$script:SnapshotSkippedNamePatterns = @('__pycache__', '*.pyc', '.DS_Store', 'Thumbs.db')
$script:SnapshotSecretContentPatterns = @(
    '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----',
    'AKIA[0-9A-Z]{16}',
    'gh[pousr]_[A-Za-z0-9]{36,}',
    'glpat-[A-Za-z0-9_\-]{20,}',
    'xox[abprs]-[A-Za-z0-9-]{10,}',
    'client-key-data:\s*[A-Za-z0-9+/=]{20,}',
    'eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'
)
$script:SnapshotRequiredFiles = @('gitops/root-application.yaml', 'gitops/projects/platform.yaml', 'bootstrap/git-source/git-source.yaml')

function Get-ApplicationSourceRefs {
    # Line-oriented reader for the project's Argo CD Application manifests (no YAML module dependency).
    # Returns platform.git source paths (directories) and `$repo/...` value files.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $dirs  = [System.Collections.Generic.List[string]]::new()
    $files = [System.Collections.Generic.List[string]]::new()
    $currentRepo = ''
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -match '^\s*-?\s*repoURL:\s*(\S+)\s*$') { $currentRepo = $Matches[1]; continue }
        if ($line -match '^\s*path:\s*(\S+)\s*$') {
            $p = $Matches[1].Trim('"', "'").TrimEnd('/')
            if ($currentRepo -match '/platform\.git$') { $dirs.Add($p) }
            continue
        }
        if ($line -match '^\s*-\s*\$repo/(\S+)\s*$') { $files.Add($Matches[1].Trim('"', "'")) }
    }
    return [pscustomobject]@{ Directories = $dirs.ToArray(); Files = $files.ToArray() }
}

function Get-ApplicationTargetRevisions {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $result = [System.Collections.Generic.List[object]]::new()
    $currentRepo = ''
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -match '^\s*-?\s*repoURL:\s*(\S+)\s*$') { $currentRepo = $Matches[1]; continue }
        if ($line -match '^\s*targetRevision:\s*(\S+)\s*$') {
            $rev = $Matches[1].Trim('"', "'")
            $repoName = if ($currentRepo -match '/([^/]+)\.git$') { $Matches[1] } else { $currentRepo }
            $result.Add([pscustomobject]@{ Repo = $repoName; TargetRevision = $rev })
        }
    }
    return $result.ToArray()
}

function Set-ApplicationTargetRevisions {
    # Rewrites `targetRevision:` of every source whose repoURL is `<...>/<repo>.git` for repos present in -Revisions.
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [Parameter(Mandatory)][hashtable]$Revisions
    )
    $nl = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = $Text -split "`r?`n"
    $currentRepoName = ''
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^\s*-?\s*repoURL:\s*(\S+)\s*$') {
            $url = $Matches[1]
            $currentRepoName = if ($url -match '/([^/]+)\.git$') { $Matches[1] } else { '' }
            continue
        }
        if ($line -match '^(\s*targetRevision:\s*)\S+\s*$') {
            $prefix = $Matches[1]
            if ($currentRepoName -and $Revisions.ContainsKey($currentRepoName)) {
                $lines[$i] = $prefix + [string]$Revisions[$currentRepoName]
            }
        }
    }
    return ($lines -join $nl)
}

function Get-GitOpsSnapshotAllowList {
    param(
        [Parameter(Mandatory)][string]$RootApplicationText,
        [string[]]$ApplicationTexts = @()
    )
    $dirs  = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $files = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($f in $script:SnapshotRequiredFiles) { [void]$files.Add($f) }
    [void]$dirs.Add('gitops/projects')
    [void]$dirs.Add('bootstrap/git-source/image')   # dedicated git-source image build context (ADR-0017)
    foreach ($t in (@($RootApplicationText) + @($ApplicationTexts))) {
        $refs = Get-ApplicationSourceRefs -Text $t
        foreach ($d in $refs.Directories) { [void]$dirs.Add($d) }
        foreach ($f in $refs.Files) { [void]$files.Add($f) }
    }
    return [pscustomobject]@{
        Directories = @($dirs | Sort-Object)
        Files       = @($files | Sort-Object)
    }
}

function Test-PathInAllowList {
    param([Parameter(Mandatory)][string]$RelPath, [Parameter(Mandatory)]$AllowList)
    if ($AllowList.Files -ccontains $RelPath) { return $true }
    foreach ($d in $AllowList.Directories) {
        if ($RelPath.StartsWith("$d/", [StringComparison]::Ordinal)) { return $true }
    }
    return $false
}

function Get-SnapshotPathVerdict {
    # 'copy' | 'skip' ; throws (fail closed) on secret-like names, links/reparse points, or paths escaping the root.
    param([Parameter(Mandatory)][string]$ExportRoot, [Parameter(Mandatory)][string]$RelPath)
    $segments = $RelPath -split '/'
    if ($segments -contains '..' -or $segments -contains '.git' -or [IO.Path]::IsPathRooted($RelPath)) {
        Stop-Lab "Snapshot refused: unsafe path '$RelPath'."
    }
    foreach ($seg in $segments) {
        foreach ($pat in $script:SnapshotSkippedNamePatterns) { if ($seg -like $pat) { return 'skip' } }
        foreach ($pat in $script:SnapshotDeniedNamePatterns) {
            if ($seg -like $pat) { Stop-Lab "Snapshot refused: allow-listed path '$RelPath' matches secret pattern '$pat'. Move it out of the published tree." }
        }
    }
    $rootFull = [IO.Path]::GetFullPath($ExportRoot).TrimEnd('\', '/')
    $cursor = $rootFull
    foreach ($seg in $segments) {
        $cursor = Join-Path $cursor $seg
        $item = Get-Item -LiteralPath $cursor -Force -ErrorAction SilentlyContinue
        if (-not $item) { Stop-Lab "Snapshot refused: '$RelPath' disappeared during staging." }
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint -or $item.LinkType) {
            Stop-Lab "Snapshot refused: '$RelPath' is or traverses a link/reparse point (links are never published)."
        }
    }
    $full = [IO.Path]::GetFullPath((Join-Path $rootFull $RelPath))
    if (-not $full.StartsWith($rootFull + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        Stop-Lab "Snapshot refused: '$RelPath' resolves outside the source root."
    }
    return 'copy'
}

function Assert-SnapshotContentClean {
    param([Parameter(Mandatory)][string]$StageDir)
    $root = [IO.Path]::GetFullPath($StageDir).TrimEnd('\', '/')
    foreach ($f in (Get-ChildItem -LiteralPath $StageDir -Recurse -File -Force)) {
        $text = [IO.File]::ReadAllText($f.FullName)
        foreach ($pat in $script:SnapshotSecretContentPatterns) {
            if ($text -match $pat) {
                $rel = $f.FullName.Substring($root.Length + 1).Replace('\', '/')
                Stop-Lab "Snapshot refused: content of '$rel' matches a secret signature (value not shown). Remove the secret before publishing."
            }
        }
    }
}

function Get-RelativeFileList {
    param([Parameter(Mandatory)][string]$Root)
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
    return @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force | ForEach-Object { $_.FullName.Substring($rootFull.Length + 1).Replace('\', '/') })
}

function New-IsolatedGitOpsSnapshot {
    param(
        [string]$SourceRoot = $script:Root,
        [string]$Revision = 'HEAD',
        [switch]$IncludeWorkingTree,
        [hashtable]$UpstreamRevisions = @{},
        [string]$DestinationBundlePath,
        [switch]$KeepStage
    )
    $null = Get-LabConfig
    New-Item -ItemType Directory -Force -Path $script:InstanceTmpDir | Out-Null
    $stageId   = [guid]::NewGuid().ToString('N').Substring(0, 12)
    $stageDir  = Join-Path $script:InstanceTmpDir "gs-$stageId"
    $exportDir = Join-Path $script:InstanceTmpDir "gx-$stageId"
    New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
    $keep = $false

    try {
        # 1. Resolve the source tree (explicit commit via git archive, or explicit working-tree snapshot)
        $topLevel = (Invoke-SourceGit -SourceRoot $SourceRoot -Arguments @('rev-parse', '--show-toplevel') -AllowFail -StdoutOnly)
        if ($global:LabExit -ne 0 -or [string]::IsNullOrWhiteSpace($topLevel)) {
            Stop-Lab "Source directory '$SourceRoot' is not a Git repository; refusing to publish (allow-list relies on Git tracking and .gitignore)."
        }
        if ($IncludeWorkingTree) {
            $headSha = (Invoke-SourceGit -SourceRoot $SourceRoot -Arguments @('rev-parse', '--verify', 'HEAD') -AllowFail -StdoutOnly)
            $headSha = if ($global:LabExit -eq 0) { $headSha.Trim() } else { 'no-head' }
            $sourceLabel = "working-tree@$headSha"
            $exportRoot = $SourceRoot
            # Only tracked + untracked-not-ignored files are candidates (.gitignore honoured; ignored files never published)
            $candidates = @(Get-SourceCandidateFiles -SourceRoot $SourceRoot | Where-Object { Test-Path -LiteralPath (Join-Path $SourceRoot $_) -PathType Leaf })
        } else {
            $resolvedSha = (Invoke-SourceGit -SourceRoot $SourceRoot -Arguments @('rev-parse', '--verify', "$Revision^{commit}") -AllowFail -StdoutOnly)
            if ($global:LabExit -ne 0 -or [string]::IsNullOrWhiteSpace($resolvedSha)) {
                Stop-Lab "Cannot resolve Git commit revision '$Revision' in '$SourceRoot'."
            }
            $resolvedSha = $resolvedSha.Trim()
            $sourceLabel = "commit@$resolvedSha"
            New-Item -ItemType Directory -Force -Path $exportDir | Out-Null
            $tarFile = Join-Path $script:InstanceTmpDir "archive-$stageId.tar"
            try {
                [void](Invoke-SourceGit -SourceRoot $SourceRoot -Arguments @('archive', '--format=tar', '-o', $tarFile, $resolvedSha))
                [void](Invoke-Native -File 'tar' -Arguments @('-xf', $tarFile, '-C', $exportDir) -Quiet)
            } finally {
                Remove-Item -LiteralPath $tarFile -Force -ErrorAction SilentlyContinue
            }
            $exportRoot = $exportDir
            $candidates = Get-RelativeFileList -Root $exportDir
        }
        $candidateSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$candidates, [StringComparer]::Ordinal)

        foreach ($req in $script:SnapshotRequiredFiles) {
            if (-not $candidateSet.Contains($req)) {
                Stop-Lab "Source '$sourceLabel' does not contain required bootstrap/GitOps file '$req' (L01 layout). Commit the layout or publish with -IncludeWorkingTree."
            }
        }

        # 2. Derive the allow-list from the Applications that will actually be deployed
        $state = Get-ActivationState
        $rootText = [IO.File]::ReadAllText((Join-Path $exportRoot 'gitops/root-application.yaml'))
        $appTexts = [System.Collections.Generic.List[string]]::new()
        foreach ($d in (Get-ApplicationSourceRefs -Text $rootText).Directories) {
            foreach ($rel in ($candidates | Where-Object { $_.StartsWith("$d/", [StringComparison]::Ordinal) -and $_ -match '\.ya?ml$' })) {
                $t = [IO.File]::ReadAllText((Join-Path $exportRoot $rel))
                if ($t -match '(?m)^kind:\s*Application\s*$') { $appTexts.Add($t) }
            }
        }
        $injections = [System.Collections.Generic.List[object]]::new()
        foreach ($modName in @($state.enabledModules)) {
            foreach ($pair in @(@('project.yaml', "gitops/projects/module-$modName.yaml"), @('application.yaml', "gitops/core/module-$modName.yaml"))) {
                $srcRel = "modules/$modName/gitops/$($pair[0])"
                if (-not $candidateSet.Contains($srcRel)) { continue }
                $content = [IO.File]::ReadAllText((Join-Path $exportRoot $srcRel))
                $injections.Add([pscustomobject]@{ Rel = $pair[1]; Content = $content })
                if ($pair[0] -eq 'application.yaml') { $appTexts.Add($content) }
            }
        }
        foreach ($exName in @($state.enabledExamples)) {
            $projRel = "examples/$exName/gitops/project.yaml"
            if ($candidateSet.Contains($projRel)) {
                $injections.Add([pscustomobject]@{ Rel = "gitops/projects/example-$exName.yaml"; Content = [IO.File]::ReadAllText((Join-Path $exportRoot $projRel)) })
            }
            $appRel = "examples/$exName/gitops/application.yaml"
            if ($candidateSet.Contains($appRel)) {
                $appContent = [IO.File]::ReadAllText((Join-Path $exportRoot $appRel))
                if ($exName -eq 'podtato-head') {
                    $prof = $state.exampleProfiles['podtato-head']
                    if (-not $prof) { $prof = 'resilient' }
                    $appContent = $appContent -replace 'profiles/(fragile|resilient)\.yaml', "profiles/$prof.yaml"
                }
                $injections.Add([pscustomobject]@{ Rel = "gitops/core/example-$exName.yaml"; Content = $appContent })
                $appTexts.Add($appContent)
            }
        }
        $allow = Get-GitOpsSnapshotAllowList -RootApplicationText $rootText -ApplicationTexts $appTexts.ToArray()

        # 3. Copy allow-listed files only (deny-by-default; secret names / links fail closed)
        foreach ($rel in $candidates) {
            if (-not (Test-PathInAllowList -RelPath $rel -AllowList $allow)) { continue }
            if ((Get-SnapshotPathVerdict -ExportRoot $exportRoot -RelPath $rel) -ne 'copy') { continue }
            $dest = Join-Path $stageDir $rel
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
            Copy-Item -LiteralPath (Join-Path $exportRoot $rel) -Destination $dest -Force
        }
        foreach ($inj in $injections) {
            $dest = Join-Path $stageDir $inj.Rel
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) | Out-Null
            Set-Content -LiteralPath $dest -Value $inj.Content -Encoding utf8NoBOM -NoNewline
        }
        foreach ($f in $allow.Files) {
            if (-not (Test-Path -LiteralPath (Join-Path $stageDir $f) -PathType Leaf)) {
                Stop-Lab "Snapshot incomplete: '$f' is referenced by a deployed Application but is missing from '$sourceLabel'."
            }
        }

        # 4. Pin upstream repositories to the exact published SHAs; refuse any unresolved upstream reference
        $coreDir = Join-Path $stageDir 'gitops/core'
        foreach ($f in @(Get-ChildItem -LiteralPath $coreDir -Filter '*.yaml' -File -ErrorAction SilentlyContinue)) {
            $t = [IO.File]::ReadAllText($f.FullName)
            $t2 = Set-ApplicationTargetRevisions -Text $t -Revisions $UpstreamRevisions
            foreach ($r in (Get-ApplicationTargetRevisions -Text $t2)) {
                if ($r.Repo -ne 'platform' -and $r.TargetRevision -notmatch '^[0-9a-f]{40}$') {
                    Stop-Lab "Application '$($f.Name)' references repository '$($r.Repo)' with no published revision (targetRevision '$($r.TargetRevision)')."
                }
            }
            if ($t2 -cne $t) { [IO.File]::WriteAllText($f.FullName, $t2, [Text.UTF8Encoding]::new($false)) }
        }

        $metaStamp = [ordered]@{
            instanceName    = $script:InstanceName
            source          = $sourceLabel
            enabledModules  = @($state.enabledModules)
            enabledExamples = @($state.enabledExamples)
            upstream        = $UpstreamRevisions
            allowList       = $allow
        }
        $metaStamp | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $stageDir '.pcl-snapshot.json') -Encoding utf8NoBOM
        Assert-SnapshotContentClean -StageDir $stageDir

        # 5. Commit A (content) then commit B (child Applications pinned to A) in an isolated repository
        [void](Initialize-StagingRepository -StageDir $stageDir)
        [void](Invoke-StagingGit -StageDir $stageDir -Arguments @('add', '-A'))
        [void](Invoke-StagingGit -StageDir $stageDir -Arguments @('commit', '-q', '--allow-empty', '-m', "pcl snapshot content ($sourceLabel)"))
        $contentSha = (Invoke-StagingGit -StageDir $stageDir -Arguments @('rev-parse', 'HEAD')).Trim()

        foreach ($f in @(Get-ChildItem -LiteralPath $coreDir -Filter '*.yaml' -File -ErrorAction SilentlyContinue)) {
            $t = [IO.File]::ReadAllText($f.FullName)
            $t2 = Set-ApplicationTargetRevisions -Text $t -Revisions @{ platform = $contentSha }
            if ($t2 -cne $t) { [IO.File]::WriteAllText($f.FullName, $t2, [Text.UTF8Encoding]::new($false)) }
        }
        [void](Invoke-StagingGit -StageDir $stageDir -Arguments @('add', '-A'))
        [void](Invoke-StagingGit -StageDir $stageDir -Arguments @('commit', '-q', '--allow-empty', '-m', "pcl snapshot pin (content $contentSha)"))
        $snapshotSha = (Invoke-StagingGit -StageDir $stageDir -Arguments @('rev-parse', 'HEAD')).Trim()

        $bundlePath = if ($DestinationBundlePath) {
            $DestinationBundlePath
        } else {
            Join-Path $script:InstanceTmpDir "platform-$stageId.bundle"
        }
        [void](Invoke-StagingGit -StageDir $stageDir -Arguments @('bundle', 'create', '-q', $bundlePath, 'HEAD', 'main'))

        $keep = [bool]$KeepStage
        return [pscustomobject]@{
            BundlePath  = $bundlePath
            SnapshotSha = $snapshotSha
            ContentSha  = $contentSha
            SourceLabel = $sourceLabel
            StageDir    = if ($keep) { $stageDir } else { $null }
            AllowList   = $allow
        }
    } finally {
        if (Test-Path -LiteralPath $exportDir) { Remove-Item -LiteralPath $exportDir -Recurse -Force -ErrorAction SilentlyContinue }
        if ($keep) {
            Remove-Item -LiteralPath "$stageDir.g" -Recurse -Force -ErrorAction SilentlyContinue
        } else {
            Remove-StagingDirectory -StageDir $stageDir
        }
    }
}

function Invoke-GitBundlePush {
    param(
        [Parameter(Mandatory)][string]$RepoName,
        [Parameter(Mandatory)][string]$BundlePath,
        [Parameter(Mandatory)][string]$ExpectedSha,
        [int]$TimeoutSec = 120,
        [int]$Attempts = 3
    )
    $null = Get-LabConfig
    if ($RepoName -notmatch '^[a-z0-9][a-z0-9-]*$' -or $ExpectedSha -notmatch '^[0-9a-f]{40}$') {
        Stop-Lab "Invalid internal repository name or SHA ('$RepoName', '$ExpectedSha')."
    }
    # The previous main is kept reachable under refs/pcl/previous so Applications still pinned to it can be fetched
    # until the next reconciliation moves them to the new pinned SHA.
    $sh = "set -e; [ -d /data/$RepoName.git ] || git init -q --bare --initial-branch=main /data/$RepoName.git; " +
          "cat > /tmp/$RepoName.bundle; " +
          "git -C /data/$RepoName.git bundle verify -q /tmp/$RepoName.bundle; " +
          "if git -C /data/$RepoName.git rev-parse -q --verify refs/heads/main >/dev/null; then git -C /data/$RepoName.git update-ref refs/pcl/previous refs/heads/main; fi; " +
          "git -C /data/$RepoName.git fetch -q --force --update-head-ok /tmp/$RepoName.bundle +refs/heads/main:refs/heads/main; " +
          "rm -f /tmp/$RepoName.bundle; " +
          "git -C /data/$RepoName.git rev-parse refs/heads/main"

    for ($i = 1; $i -le $Attempts; $i++) {
        [void](Invoke-Kubectl -Arguments @('-n', 'git-source', 'wait', '--for=condition=Ready', 'pod', '-l', 'app=git-source', '--timeout=180s') -Quiet)

        $psi = [System.Diagnostics.ProcessStartInfo]::new('kubectl')
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.Environment['KUBECONFIG'] = $script:Kubeconfig
        foreach ($a in @('--kubeconfig', $script:Kubeconfig, '--context', $script:InstanceName, '-n', 'git-source', 'exec', '-i', 'deploy/git-source', '--', 'sh', '-c', $sh)) {
            [void]$psi.ArgumentList.Add($a)
        }

        $proc = [System.Diagnostics.Process]::new()
        $proc.StartInfo = $psi
        try {
            [void]$proc.Start()
            $fs = [IO.File]::OpenRead($BundlePath)
            try {
                $fs.CopyTo($proc.StandardInput.BaseStream)
            } finally {
                $fs.Dispose()
                $proc.StandardInput.Close()
            }
            $outTask = $proc.StandardOutput.ReadToEndAsync()
            $errTask = $proc.StandardError.ReadToEndAsync()
            $finished = $proc.WaitForExit($TimeoutSec * 1000)
            if (-not $finished) {
                try { $proc.Kill($true) } catch { }
            }
            $remoteSha = ($outTask.GetAwaiter().GetResult() -replace "`0", '').Trim()
            $errText   = ($errTask.GetAwaiter().GetResult() -replace "`0", '').Trim()
            if ($finished -and $proc.ExitCode -eq 0 -and $remoteSha -ceq $ExpectedSha) {
                return
            }
            $reason = if (-not $finished) { "timeout ${TimeoutSec}s" } elseif ($proc.ExitCode -ne 0) { "exit $($proc.ExitCode): $errText" } else { "remote '$remoteSha' != expected '$ExpectedSha'" }
            Write-Log "Internal bundle push to '$RepoName.git' failed ($reason), attempt $i/$Attempts." 'WARN'
        } finally {
            $proc.Dispose()
        }
        Start-Sleep -Seconds 2
    }
    Stop-Lab "Failed to publish bundle to internal GitOps repository '$RepoName.git' after $Attempts attempts."
}

function Get-RenderedRootApplication {
    # The root App-of-Apps is applied by the CLI from the staged snapshot, pinned to the published snapshot SHA.
    param([Parameter(Mandatory)][string]$StageDir, [Parameter(Mandatory)][string]$SnapshotSha)
    $t = [IO.File]::ReadAllText((Join-Path $StageDir 'gitops/root-application.yaml'))
    return (Set-ApplicationTargetRevisions -Text $t -Revisions @{ platform = $SnapshotSha })
}

function Publish-PlatformRevision {
    # Single publication path (install, publish, sync -Publish): upstream bundles, then platform snapshot pinned to them;
    # bootstrap manifests and AppProjects are read from the SAME staged snapshot, never from the working tree.
    # Returns the snapshot (StageDir kept; caller must call Remove-StagingDirectory) with a .Publication record.
    param(
        [Parameter(Mandatory)][pscustomobject]$ResolvedDependencies,
        [string]$Revision = 'HEAD',
        [switch]$IncludeWorkingTree,
        [scriptblock]$BeforePush,
        [switch]$ApplyProjects
    )
    $fingerprint = Get-SourceFingerprint -SourceRoot $script:Root
    $upstream = New-UpstreamArtifactBundles -ResolvedDependencies $ResolvedDependencies
    $snap = $null
    try {
        $revMap = @{}
        foreach ($k in $upstream.Keys) { $revMap[$k] = $upstream[$k].Sha }
        $snap = New-IsolatedGitOpsSnapshot -SourceRoot $script:Root -Revision $Revision -IncludeWorkingTree:$IncludeWorkingTree -UpstreamRevisions $revMap -KeepStage
        if ($BeforePush) { & $BeforePush $snap }
        foreach ($k in ($upstream.Keys | Sort-Object)) {
            Invoke-GitBundlePush -RepoName $k -BundlePath $upstream[$k].BundlePath -ExpectedSha $upstream[$k].Sha
        }
        Invoke-GitBundlePush -RepoName 'platform' -BundlePath $snap.BundlePath -ExpectedSha $snap.SnapshotSha
        if ($ApplyProjects) {
            Invoke-StagedAppProjectsApply -StageDir $snap.StageDir
        }
        $upObj = [ordered]@{}
        foreach ($k in ($revMap.Keys | Sort-Object)) { $upObj[$k] = $revMap[$k] }
        $record = [pscustomobject][ordered]@{
            schemaVersion     = 1
            snapshotSha       = $snap.SnapshotSha
            contentSha        = $snap.ContentSha
            upstream          = [pscustomobject]$upObj
            source            = $snap.SourceLabel
            sourceFingerprint = $fingerprint
            publishedAtUtc    = (Get-Date).ToUniversalTime().ToString('o')
        }
        Save-PublicationRecord -Record $record
        $snap | Add-Member -NotePropertyName Publication -NotePropertyValue $record
        Write-Log "Published isolated snapshot ($($snap.SourceLabel) -> pinned $($snap.SnapshotSha.Substring(0, 12)), content $($snap.ContentSha.Substring(0, 12))) to internal git-source (user Git repository untouched)." 'OK'
        return $snap
    } catch {
        if ($snap) { Remove-StagingDirectory -StageDir $snap.StageDir }
        throw
    } finally {
        foreach ($k in $upstream.Keys) { Remove-Item -LiteralPath $upstream[$k].BundlePath -Force -ErrorAction SilentlyContinue }
        if ($snap -and $snap.BundlePath) { Remove-Item -LiteralPath $snap.BundlePath -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-StagedAppProjectsApply {
    param([Parameter(Mandatory)][string]$StageDir)
    foreach ($proj in (Get-ChildItem -LiteralPath (Join-Path $StageDir 'gitops/projects') -Filter '*.yaml' -File | Sort-Object Name)) {
        [void](Invoke-Kubectl -Arguments @('apply', '-f', $proj.FullName) -Quiet)
    }
}

function Invoke-StagedRootApplicationApply {
    param([Parameter(Mandatory)]$Snapshot)
    $rendered = Get-RenderedRootApplication -StageDir $Snapshot.StageDir -SnapshotSha $Snapshot.SnapshotSha
    [void](Invoke-Kubectl -Arguments @('apply', '-f', '-') -StandardInput $rendered -Quiet)
}

# ---------- Host Hardware Helpers ----------
function Get-HostRamGb {
    if ($IsWindows) {
        return [math]::Round((Get-CimInstance -ClassName Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
    }
    if (Test-Path -LiteralPath '/proc/meminfo') {
        $line = (Get-Content -LiteralPath '/proc/meminfo' | Select-String '^MemTotal:').ToString()
        $kb = [double]($line -replace '[^0-9]', '')
        return [math]::Round($kb / 1MB, 1)
    }
    return 0.0
}

function Get-HostCpuCount {
    return [Environment]::ProcessorCount
}

# ---------- J1 image references (ADR-0019) ----------
function Test-ImageReferencePinned {
    # True only for references pinned by an exact lowercase sha256 digest (tag optional): repo[:tag]@sha256:<64 hex>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Reference)
    return ($Reference -cmatch '^[a-z0-9][a-z0-9._/:-]*(:[A-Za-z0-9._-]+)?@sha256:[0-9a-f]{64}$')
}

function Get-ManifestImageReferences {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    return @([regex]::Matches($Text, '(?m)^\s*-?\s*image:\s*"?([^"\s#]+)"?\s*$') | ForEach-Object { $_.Groups[1].Value })
}
