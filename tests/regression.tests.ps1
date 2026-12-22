#Requires -Version 7.0
# Private Cloud Lab — Automated Unit & Safety Regression Suite (L01.1 - L01.8)
# Validates configuration schema, Git working tree/index/remote non-mutation (including poisoned GIT_* environments),
# snapshot allow-listing and secret refusal, instance ownership proof (mocked runtime, never a real foreign profile),
# per-run test namespaces, cache integrity, pinned GitOps revisions, port-forward ownership, and prerequisites.
# Uses strictly isolated temporary directories; never mutates the working repository or existing clusters.
# Status values: PASS, FAIL, SKIP (skipped tests are never counted as passed). Every report carries the exact source
# fingerprint (head + statusSha256 + manifestSha256); the suite FAILS if the sources change during the run.

[CmdletBinding()]
param(
    [string]$ReportPath
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot

. (Join-Path $repoRoot 'scripts/lib.ps1')
. (Join-Path $repoRoot 'scripts/runtime/minikube.ps1')
. (Join-Path $repoRoot 'scripts/secrets.ps1')
. (Join-Path $repoRoot 'scripts/dependencies.ps1')
. (Join-Path $repoRoot 'scripts/commands.ps1')

$testResults = [System.Collections.Generic.List[object]]::new()
$tempSandbox = Join-Path ([IO.Path]::GetTempPath()) ("pcl-regression-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tempSandbox | Out-Null

# Redirect PCL_WORK_ROOT and the dependency cache during regression tests so repository .work/ is untouched
$origWorkRoot = $script:WorkRoot
$origCacheDir = $script:SharedCacheDir
$realCacheDir = $script:SharedCacheDir
$script:WorkRoot = Join-Path $tempSandbox 'work'
$script:SharedCacheDir = Join-Path $tempSandbox 'cache'
$env:PCL_WORK_ROOT = $script:WorkRoot

$sourceFingerprintStart = Get-SourceFingerprint -SourceRoot $repoRoot

function Skip-Test {
    param([Parameter(Mandatory)][string]$Reason)
    throw [System.OperationCanceledException]::new($Reason)
}

function Run-Test {
    param(
        [Parameter(Mandatory)][string]$Category,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Body
    )
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $detail = & $Body
        $status = 'PASS'
    } catch [System.OperationCanceledException] {
        $detail = $_.Exception.Message
        $status = 'SKIP'
    } catch {
        $detail = "$($_.Exception.Message)`n$($_.ScriptStackTrace)"
        $status = 'FAIL'
    }
    $sw.Stop()
    $testResults.Add([pscustomobject]@{
        category = $Category
        name     = $Name
        status   = $status
        ms       = [math]::Round($sw.Elapsed.TotalMilliseconds, 1)
        detail   = ("$detail").Trim()
    })
    $color = switch ($status) { 'PASS' { 'Green' } 'SKIP' { 'Yellow' } default { 'Red' } }
    Write-Host ("[{0}] [{1}] {2}" -f $status, $Category, $Name) -ForegroundColor $color
    if ($status -ne 'PASS') {
        Write-Host ("       " + ((("$detail") -split "`r?`n")[0])) -ForegroundColor $color
    }
}

function Assert-Equal {
    param($Actual, $Expected, [string]$Message = '')
    if ($Actual -cne $Expected) {
        throw "Assertion failed ($Message): expected '$Expected', got '$Actual'."
    }
}

function Assert-True {
    param([bool]$Condition, [string]$Message = 'Expected condition to be true')
    if (-not $Condition) { throw "Assertion failed: $Message" }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$ExpectedPattern)
    $threw = $false
    $errText = ''
    try {
        & $Action
    } catch {
        $threw = $true
        $errText = $_.Exception.Message
    }
    if (-not $threw) {
        throw "Expected exception matching '$ExpectedPattern', but no exception was thrown."
    }
    if ($ExpectedPattern -and $errText -notmatch $ExpectedPattern) {
        throw "Exception message '$errText' did not match expected pattern '$ExpectedPattern'."
    }
}

# ---------- Sandbox helpers ----------
$sandboxHooks = Join-Path $tempSandbox 'empty-hooks'
New-Item -ItemType Directory -Force -Path $sandboxHooks | Out-Null

function Invoke-SandboxGit {
    # Git for building sandbox fixtures: sanitized GIT_* env, fixed identity, no user hooks or signing.
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string[]]$GitArgs, [switch]$AllowFail)
    $fullArgs = @('-C', $Repo, '-c', 'core.longpaths=true', '-c', 'user.name=Developer', '-c', 'user.email=dev@example.org', '-c', 'commit.gpgsign=false', '-c', "core.hooksPath=$sandboxHooks", '-c', 'core.autocrlf=false') + $GitArgs
    return Invoke-Native -File 'git' -Arguments $fullArgs -EnvironmentOverrides (New-GitChildEnvironment) -Quiet -AllowFail:$AllowFail
}

function Write-TextFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Content)
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
    [IO.File]::WriteAllText($Path, $Content, [Text.UTF8Encoding]::new($false))
}

function Get-DirectoryContentHash {
    # Hash of every file (path + content) under a directory: detects ANY change inside a .git directory.
    param([Parameter(Mandatory)][string]$Path)
    $root = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $lines = foreach ($f in (Get-ChildItem -LiteralPath $root -Recurse -File -Force | Sort-Object FullName)) {
        "$($f.FullName.Substring($root.Length + 1))=$((Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash)"
    }
    return (Get-Sha256Hex -Text (($lines -join "`n")))
}

$script:RootAppYaml = @'
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: private-cloud-lab
  namespace: argocd
spec:
  project: platform
  source:
    repoURL: git://git-source.git-source.svc.cluster.local:9418/platform.git
    targetRevision: main
    path: gitops/core
'@

$script:ArgoAppYaml = @'
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: argocd
  namespace: argocd
spec:
  project: platform
  sources:
    - repoURL: git://git-source.git-source.svc.cluster.local:9418/upstream-charts.git
      targetRevision: main
      path: charts/argo-cd
      helm:
        valueFiles:
          - $repo/platform/argocd/values.yaml
    - repoURL: git://git-source.git-source.svc.cluster.local:9418/platform.git
      targetRevision: main
      ref: repo
'@

function New-SandboxSourceRepo {
    # Minimal repository with the L01 layout (root app, AppProject, bootstrap, core Argo CD app + values).
    param([Parameter(Mandatory)][string]$Path, [switch]$WithoutLayout)
    New-Item -ItemType Directory -Force -Path $Path | Out-Null
    [void](Invoke-SandboxGit -Repo $Path -GitArgs @('init', '-q', '-b', 'main'))
    if (-not $WithoutLayout) {
        Write-TextFile -Path (Join-Path $Path 'gitops/root-application.yaml') -Content $script:RootAppYaml
        Write-TextFile -Path (Join-Path $Path 'gitops/projects/platform.yaml') -Content "apiVersion: argoproj.io/v1alpha1`nkind: AppProject`nmetadata:`n  name: platform`n"
        Write-TextFile -Path (Join-Path $Path 'bootstrap/git-source/git-source.yaml') -Content "apiVersion: v1`nkind: Namespace`nmetadata:`n  name: git-source`n"
        Write-TextFile -Path (Join-Path $Path 'gitops/core/argocd.yaml') -Content $script:ArgoAppYaml
    }
    Write-TextFile -Path (Join-Path $Path 'platform/argocd/values.yaml') -Content "marker: committed-v1`n"
    Write-TextFile -Path (Join-Path $Path 'archive/n8n-poc/n8n.yaml') -Content "archived-poc`n"
    Write-TextFile -Path (Join-Path $Path 'staged-file.txt') -Content "base-staged`n"
    [void](Invoke-SandboxGit -Repo $Path -GitArgs @('add', '-A'))
    [void](Invoke-SandboxGit -Repo $Path -GitArgs @('commit', '-q', '-m', 'initial baseline'))
}

function Get-BundleClone {
    param([Parameter(Mandatory)][string]$BundlePath, [Parameter(Mandatory)][string]$Destination)
    [void](Invoke-Native -File 'git' -Arguments @('-c', 'core.longpaths=true', 'clone', '-q', $BundlePath, $Destination) -EnvironmentOverrides (New-GitChildEnvironment) -Quiet)
    return $Destination
}

function Write-TestInstanceMetadata {
    param([int]$Schema = 2, [string]$State = 'owned', [string]$ContainerId = ('a' * 64), [string]$KubeSystemUid = '11111111-2222-3333-4444-555555555555')
    $meta = [ordered]@{
        schemaVersion = $Schema
        managedBy     = 'private-cloud-lab'
        instanceName  = $script:InstanceName
        instanceUid   = '99999999-8888-7777-6666-555555555555'
        profile       = 'minimal'
        createdAtUtc  = '2026-01-01T00:00:00Z'
    }
    if ($Schema -ge 2) {
        $meta.ownership = [ordered]@{ state = $State; runtimeDriver = 'docker'; containerId = $ContainerId; kubeSystemUid = $KubeSystemUid }
    }
    Save-InstanceMetadata -Metadata $meta
}

try {
    # =========================================================================
    # 1. Configuration Validation & Minimal Profile Predictability (L01.4)
    # =========================================================================
    Run-Test -Category 'L01.4-Config' -Name 'Default configuration selects deterministic 1-node minimal profile' {
        $cfg = Initialize-LabContext -Instance 'reg-default'
        Assert-Equal $cfg.Profile 'minimal' 'Default profile'
        Assert-Equal $cfg.Nodes 1 'Minimal profile node count'
        Assert-Equal $cfg.MemoryMb 4096 'Minimal profile memory MB'
    }

    Run-Test -Category 'L01.4-Config' -Name 'Rejects discontinued auto topology and invalid node/memory/port combinations' {
        $badAuto = Get-RawLabConfig
        $badAuto.Profile = 'auto'
        $resAuto = Test-LabConfigObject -Config $badAuto
        Assert-True (-not $resAuto.IsValid) 'Profile=auto must be rejected'

        $badMinimalMulti = Get-RawLabConfig
        $badMinimalMulti.Profile = 'minimal'
        $badMinimalMulti.Nodes = 3
        $resMin = Test-LabConfigObject -Config $badMinimalMulti
        Assert-True (-not $resMin.IsValid) 'Minimal profile with 3 nodes must be rejected'

        $badName = Get-RawLabConfig
        $badName.InstanceName = '../Invalid_Name!'
        $resName = Test-LabConfigObject -Config $badName
        Assert-True (-not $resName.IsValid) 'Unsafe InstanceName must be rejected'

        $badPorts = Get-RawLabConfig
        $badPorts.Ports.Litmus = $badPorts.Ports.ArgoCd
        $resPorts = Test-LabConfigObject -Config $badPorts
        Assert-True (-not $resPorts.IsValid) 'Duplicate ports within instance must be rejected'
    }

    # =========================================================================
    # 2. Git Publication Safety (L01.1)
    # =========================================================================
    Run-Test -Category 'L01.1-GitSafety' -Name 'Snapshot preserves staged index, unstaged edits, untracked files, HEAD, and origin; bundle pinned A->B' {
        $gitSandbox = Join-Path $tempSandbox 'git-safety'
        $bareOrigin = Join-Path $gitSandbox 'origin.git'
        $workRepo   = Join-Path $gitSandbox 'working-repo'
        New-Item -ItemType Directory -Force -Path $bareOrigin | Out-Null
        [void](Invoke-Native -File 'git' -Arguments @('init', '-q', '--bare', '--initial-branch=main', $bareOrigin) -EnvironmentOverrides (New-GitChildEnvironment) -Quiet)
        New-SandboxSourceRepo -Path $workRepo
        [void](Invoke-SandboxGit -Repo $workRepo -GitArgs @('remote', 'add', 'origin', $bareOrigin))
        [void](Invoke-SandboxGit -Repo $workRepo -GitArgs @('push', '-q', 'origin', 'main'))

        # Dirty the repo: staged edit, unstaged edit (allow-listed values file), untracked private notes
        Write-TextFile -Path (Join-Path $workRepo 'staged-file.txt') -Content "user-staged-work-in-progress`n"
        [void](Invoke-SandboxGit -Repo $workRepo -GitArgs @('add', 'staged-file.txt'))
        Write-TextFile -Path (Join-Path $workRepo 'platform/argocd/values.yaml') -Content "marker: unstaged-dev-edit-v2`n"
        Write-TextFile -Path (Join-Path $workRepo 'untracked-student-notes.txt') -Content "private-local-notes`n"

        $headBefore     = (Invoke-SandboxGit -Repo $workRepo -GitArgs @('rev-parse', 'HEAD')).Trim()
        $originBefore   = (Invoke-Native -File 'git' -Arguments @('-C', $bareOrigin, 'rev-parse', 'refs/heads/main') -EnvironmentOverrides (New-GitChildEnvironment) -Quiet).Trim()
        $statusBefore   = Invoke-SandboxGit -Repo $workRepo -GitArgs @('status', '--porcelain=v2')
        $gitDirBefore   = Get-DirectoryContentHash -Path (Join-Path $workRepo '.git')

        [void](Initialize-LabContext -Instance 'git-test')
        $upstream = @{ 'upstream-charts' = ('a' * 40) }

        foreach ($mode in @('HEAD', 'WorkingTree')) {
            $snap = if ($mode -eq 'HEAD') {
                New-IsolatedGitOpsSnapshot -SourceRoot $workRepo -Revision 'HEAD' -UpstreamRevisions $upstream
            } else {
                New-IsolatedGitOpsSnapshot -SourceRoot $workRepo -IncludeWorkingTree -UpstreamRevisions $upstream
            }
            Assert-Equal ((Invoke-SandboxGit -Repo $workRepo -GitArgs @('rev-parse', 'HEAD')).Trim()) $headBefore "HEAD unchanged ($mode)"
            Assert-Equal ((Invoke-Native -File 'git' -Arguments @('-C', $bareOrigin, 'rev-parse', 'refs/heads/main') -EnvironmentOverrides (New-GitChildEnvironment) -Quiet).Trim()) $originBefore "origin unchanged ($mode)"
            Assert-Equal (Invoke-SandboxGit -Repo $workRepo -GitArgs @('status', '--porcelain=v2')) $statusBefore "git status unchanged ($mode)"
            Assert-Equal (Get-DirectoryContentHash -Path (Join-Path $workRepo '.git')) $gitDirBefore ".git directory bit-for-bit unchanged ($mode)"

            $clone = Get-BundleClone -BundlePath $snap.BundlePath -Destination (Join-Path $gitSandbox "clone-$mode")
            $expectedMarker = if ($mode -eq 'HEAD') { 'marker: committed-v1' } else { 'marker: unstaged-dev-edit-v2' }
            Assert-Equal ((Get-Content -LiteralPath (Join-Path $clone 'platform/argocd/values.yaml') -Raw).Trim()) $expectedMarker "values source ($mode)"
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $clone 'untracked-student-notes.txt'))) "Untracked notes not published ($mode)"
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $clone 'staged-file.txt'))) "Non allow-listed file not published ($mode)"
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $clone 'archive'))) "archive/ excluded ($mode)"

            # Pinning: HEAD = SnapshotSha (B), parent = ContentSha (A); child app pinned to A and upstream SHA
            Assert-Equal ((Invoke-Native -File 'git' -Arguments @('-C', $clone, 'rev-parse', 'HEAD') -EnvironmentOverrides (New-GitChildEnvironment) -Quiet).Trim()) $snap.SnapshotSha "bundle head = snapshot ($mode)"
            Assert-Equal ((Invoke-Native -File 'git' -Arguments @('-C', $clone, 'rev-parse', 'HEAD^') -EnvironmentOverrides (New-GitChildEnvironment) -Quiet).Trim()) $snap.ContentSha "bundle parent = content ($mode)"
            $revs = Get-ApplicationTargetRevisions -Text ([IO.File]::ReadAllText((Join-Path $clone 'gitops/core/argocd.yaml')))
            Assert-Equal (($revs | Where-Object Repo -eq 'upstream-charts').TargetRevision) ('a' * 40) "upstream pinned ($mode)"
            Assert-Equal (($revs | Where-Object Repo -eq 'platform').TargetRevision) $snap.ContentSha "platform self-reference pinned to content commit ($mode)"
            Remove-Item -LiteralPath $snap.BundlePath -Force -ErrorAction SilentlyContinue
        }
        'HEAD and working-tree modes: user repository untouched; bundles allow-listed and pinned'
    }

    Run-Test -Category 'L01.1-GitIsolation' -Name 'Poisoned caller GIT_* environment cannot redirect staging Git into another repository' {
        $iso = Join-Path $tempSandbox 'git-isolation'
        $source = Join-Path $iso 'source'
        $victim = Join-Path $iso 'victim'
        New-SandboxSourceRepo -Path $source
        New-SandboxSourceRepo -Path $victim
        $sentinel = Join-Path $iso 'hook-ran.txt'
        $evilHooks = Join-Path $iso 'evil-hooks'
        Write-TextFile -Path (Join-Path $evilHooks 'pre-commit') -Content "#!/bin/sh`necho ran > '$($sentinel.Replace('\', '/'))'`n"
        $victimGitBefore = Get-DirectoryContentHash -Path (Join-Path $victim '.git')
        $sourceGitBefore = Get-DirectoryContentHash -Path (Join-Path $source '.git')
        [void](Initialize-LabContext -Instance 'git-iso-test')

        $poison = [ordered]@{
            GIT_DIR                = (Join-Path $victim '.git')
            GIT_WORK_TREE          = $victim
            GIT_INDEX_FILE         = (Join-Path $victim '.git/index')
            GIT_OBJECT_DIRECTORY   = (Join-Path $victim '.git/objects')
            GIT_COMMON_DIR         = (Join-Path $victim '.git')
            GIT_CONFIG_COUNT       = '2'
            GIT_CONFIG_KEY_0       = 'core.hooksPath'
            GIT_CONFIG_VALUE_0     = $evilHooks
            GIT_CONFIG_KEY_1       = 'commit.gpgsign'
            GIT_CONFIG_VALUE_1     = 'true'
        }
        $saved = @{}
        foreach ($k in $poison.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k) }
        try {
            foreach ($k in $poison.Keys) { [Environment]::SetEnvironmentVariable($k, $poison[$k]) }
            $snapA = New-IsolatedGitOpsSnapshot -SourceRoot $source -Revision 'HEAD' -UpstreamRevisions @{ 'upstream-charts' = ('b' * 40) }
            $snapB = New-IsolatedGitOpsSnapshot -SourceRoot $source -IncludeWorkingTree -UpstreamRevisions @{ 'upstream-charts' = ('b' * 40) }
            # The calling process environment must be exactly as the caller set it
            foreach ($k in $poison.Keys) {
                Assert-Equal ([Environment]::GetEnvironmentVariable($k)) $poison[$k] "caller env var $k untouched"
            }
        } finally {
            foreach ($k in $poison.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
        }
        Assert-Equal (Get-DirectoryContentHash -Path (Join-Path $victim '.git')) $victimGitBefore 'Victim repository (.git objects/index/refs/config) unchanged'
        Assert-Equal (Get-DirectoryContentHash -Path (Join-Path $source '.git')) $sourceGitBefore 'Source repository unchanged'
        Assert-True (-not (Test-Path -LiteralPath $sentinel)) 'Inherited hooks configuration must not run in staging'
        $cloneA = Get-BundleClone -BundlePath $snapA.BundlePath -Destination (Join-Path $iso 'clone-a')
        Assert-Equal ((Get-Content -LiteralPath (Join-Path $cloneA 'platform/argocd/values.yaml') -Raw).Trim()) 'marker: committed-v1' 'Snapshot built from the requested source, not the poisoned GIT_DIR'
        Remove-Item -LiteralPath $snapA.BundlePath, $snapB.BundlePath -Force -ErrorAction SilentlyContinue
        'GIT_DIR/GIT_WORK_TREE/GIT_INDEX_FILE/GIT_OBJECT_DIRECTORY/GIT_COMMON_DIR/GIT_CONFIG_* stripped in children only'
    }

    Run-Test -Category 'L01.1-BundleSecrets' -Name 'Working-tree snapshot never publishes .env/notes/non allow-listed files and fails closed on secrets' {
        $bs = Join-Path $tempSandbox 'bundle-secrets'
        $repo = Join-Path $bs 'repo'
        New-SandboxSourceRepo -Path $repo
        [void](Initialize-LabContext -Instance 'bundle-secret-test')
        $up = @{ 'upstream-charts' = ('c' * 40) }

        # 1. Secret-like and private files OUTSIDE the allow-list are silently excluded
        Write-TextFile -Path (Join-Path $repo '.env') -Content "DB_PASSWORD=do-not-publish`n"
        Write-TextFile -Path (Join-Path $repo 'local.secrets.json') -Content "{`"k`":`"v`"}`n"
        Write-TextFile -Path (Join-Path $repo 'tools/helper.py') -Content "print('x')`n"
        Write-TextFile -Path (Join-Path $repo 'platform/argocd/extra-notes.txt') -Content "not referenced`n"
        $snap = New-IsolatedGitOpsSnapshot -SourceRoot $repo -IncludeWorkingTree -UpstreamRevisions $up
        $clone = Get-BundleClone -BundlePath $snap.BundlePath -Destination (Join-Path $bs 'clone-1')
        $published = @(Get-RelativeFileList -Root $clone | Where-Object { -not $_.StartsWith('.git/') })
        foreach ($f in $published) {
            Assert-True ((Test-PathInAllowList -RelPath $f -AllowList $snap.AllowList) -or $f -eq '.pcl-snapshot.json') "Published file '$f' must be allow-listed"
        }
        foreach ($bad in @('.env', 'local.secrets.json', 'tools/helper.py', 'platform/argocd/extra-notes.txt')) {
            Assert-True ($published -notcontains $bad) "'$bad' must not be published"
        }
        Remove-Item -LiteralPath $snap.BundlePath -Force -ErrorAction SilentlyContinue

        # 2. Secret-named file INSIDE an allow-listed directory => refusal (fail closed)
        Write-TextFile -Path (Join-Path $repo 'gitops/core/dev.env') -Content "TOKEN=x`n"
        Assert-Throws -Action { New-IsolatedGitOpsSnapshot -SourceRoot $repo -IncludeWorkingTree -UpstreamRevisions $up } -ExpectedPattern 'matches secret pattern'
        Remove-Item -LiteralPath (Join-Path $repo 'gitops/core/dev.env') -Force

        # 3. Secret content inside an allow-listed file => refusal, value never echoed
        Write-TextFile -Path (Join-Path $repo 'platform/argocd/values.yaml') -Content "tls: |`n  -----BEGIN RSA PRIVATE KEY-----`n  MIIfake`n"
        Assert-Throws -Action { New-IsolatedGitOpsSnapshot -SourceRoot $repo -IncludeWorkingTree -UpstreamRevisions $up } -ExpectedPattern 'secret signature \(value not shown\)'

        # 4. Unresolved upstream reference => refusal (no floating 'main' for upstream repos)
        Write-TextFile -Path (Join-Path $repo 'platform/argocd/values.yaml') -Content "marker: ok`n"
        Assert-Throws -Action { New-IsolatedGitOpsSnapshot -SourceRoot $repo -IncludeWorkingTree -UpstreamRevisions @{} } -ExpectedPattern "no published revision"

        # 5. Revision without the L01 layout => explicit refusal
        $legacy = Join-Path $bs 'legacy'
        New-SandboxSourceRepo -Path $legacy -WithoutLayout
        Assert-Throws -Action { New-IsolatedGitOpsSnapshot -SourceRoot $legacy -Revision 'HEAD' -UpstreamRevisions $up } -ExpectedPattern 'does not contain required bootstrap/GitOps file'
        'excluded: .env, *.secrets.json, tools/, unreferenced files; refused: secret names, secret content, unpinned upstream, legacy layout'
    }

    Run-Test -Category 'L01.2-GitSourceImage' -Name 'git-source manifest references the content-derived local image tag, never pulls, never installs packages' {
        $ctx = Join-Path $repoRoot 'bootstrap/git-source/image'
        $spec = Get-GitSourceImageSpec -ContextDir $ctx
        $manifest = [IO.File]::ReadAllText((Join-Path $repoRoot 'bootstrap/git-source/git-source.yaml'))
        $problems = @(Test-GitSourceManifestImage -ManifestText $manifest -Tag $spec.Tag)
        Assert-Equal $problems.Count 0 "Repository manifest must match its build context ($($problems -join '; '))"
        $df = [IO.File]::ReadAllText((Join-Path $ctx 'Dockerfile'))
        Assert-True ($df -match '(?m)^FROM\s+\S+@sha256:[0-9a-f]{64}\s*$') 'Base image must be pinned by digest'
        $dfInstructions = (($df -split "`r?`n") | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        Assert-True ($dfInstructions -notmatch '--allow-untrusted') 'No --allow-untrusted in the image build instructions'
        Assert-True ($dfInstructions -match 'apk verify' -and $dfInstructions -match 'sha256sum -c packages\.sha256') 'Build must verify package signatures and checksums'
        $lockLines = @(Get-Content -LiteralPath (Join-Path $ctx 'packages.sha256') | Where-Object { $_ })
        Assert-True (@($lockLines | Where-Object { $_ -notmatch '^[0-9a-f]{64}  [a-z0-9][a-z0-9.+_-]*-\d[^ ]*-r\d+\.apk$' }).Count -eq 0) 'Package lock lines must be "<sha256>  <name>-<version>-r<n>.apk"'
        Assert-True (@($lockLines | Where-Object { $_ -match '  git-daemon-' }).Count -eq 1) 'git-daemon pinned exactly once'
        # Negative cases: stale tag, pull policy, runtime package installation
        $stale = $manifest -replace [regex]::Escape($spec.Tag), 'pcl/git-source:2.49.1-0000000000000000'
        Assert-True (@(Test-GitSourceManifestImage -ManifestText $stale -Tag $spec.Tag).Count -gt 0) 'Stale image tag must be rejected'
        Assert-True (@(Test-GitSourceManifestImage -ManifestText ($manifest -replace 'imagePullPolicy: Never', 'imagePullPolicy: IfNotPresent') -Tag $spec.Tag).Count -gt 0) 'Pullable image policy must be rejected'
        Assert-True (@(Test-GitSourceManifestImage -ManifestText ($manifest + "`n# apk add --allow-untrusted x`n") -Tag $spec.Tag).Count -gt 0) 'Runtime package installation must be rejected'
        $spec2 = Get-GitSourceImageSpec -ContextDir $ctx
        Assert-Equal $spec2.Tag $spec.Tag 'Content tag is deterministic'
        "tag=$($spec.Tag) packages=$($lockLines.Count)"
    }

    # =========================================================================
    # J1 platform modules: registry (L02), gateway (L03), PostgreSQL
    # =========================================================================
    Run-Test -Category 'J1-Images' -Name 'Image references must be pinned by exact digest; every J1 module image is locked' {
        foreach ($good in @(('registry:3.1.4@sha256:' + ('a' * 64)), ('localhost:5000/j1/hello@sha256:' + ('0' * 64)))) {
            Assert-True (Test-ImageReferencePinned -Reference $good) "accepted: $good"
        }
        foreach ($bad in @('registry:3.1.4', 'localhost:5000/j1/hello:latest', ('x@sha256:' + ('a' * 63)), ('x@sha256:' + ('A' * 64)), ('x@sha512:' + ('a' * 64)), '')) {
            Assert-True (-not (Test-ImageReferencePinned -Reference $bad)) "rejected: '$bad'"
        }
        $lock = Get-Content -LiteralPath (Join-Path $repoRoot 'dependencies.lock.json') -Raw | ConvertFrom-Json
        foreach ($m in @('registry', 'gateway', 'postgres')) {
            $locked = @($lock.containerImages."module:$m" | ForEach-Object { $_.image })
            Assert-True ($locked.Count -gt 0) "module:$m images are listed in dependencies.lock.json"
            foreach ($f in (Get-ChildItem -LiteralPath (Join-Path $repoRoot "modules/$m/manifests") -Filter '*.yaml' -File)) {
                foreach ($ref in (Get-ManifestImageReferences -Text ([IO.File]::ReadAllText($f.FullName)))) {
                    Assert-True (Test-ImageReferencePinned -Reference $ref) "$($f.Name): '$ref' not pinned by digest"
                    Assert-True ($locked -contains $ref) "$($f.Name): '$ref' not recorded in the lockfile"
                }
            }
        }
        Assert-True ((@($lock.containerImages.'module:registry' | ForEach-Object { $_.image })) -contains $script:RegistryRelayImage) 'Registry relay image locked'
        Assert-True (Test-ImageReferencePinned -Reference $script:RegistryRelayImage) 'Registry relay image pinned'
        $art = @($lock.artifacts | Where-Object { $_.id -eq 'gateway-api' })
        Assert-Equal $art.Count 1 'gateway-api CRD artifact locked once'
        Assert-Equal $art[0].scope 'module:gateway' 'gateway-api scope'
    }

    Run-Test -Category 'J1-Gateway' -Name 'Platform owns GatewayClass/Gateway; routes only from labelled namespaces; students get HTTPRoute-only RBAC' {
        $t = [IO.File]::ReadAllText((Join-Path $repoRoot 'modules/gateway/manifests/traefik.yaml'))
        Assert-True ($t -match '(?ms)kind: GatewayClass.*?name: pcl-gateway.*?controllerName: traefik\.io/gateway-controller') 'GatewayClass pcl-gateway bound to Traefik'
        Assert-True ($t -match '(?ms)kind: Gateway\s*\nmetadata:\s*\n\s*name: shared\s*\n\s*namespace: pcl-gateway') 'Shared Gateway lives in the platform namespace'
        Assert-True ($t -match '(?ms)from: Selector\s*\n\s*selector:\s*\n\s*matchLabels:\s*\n\s*private-cloud-lab\.io/gateway-access: "true"') 'allowedRoutes restricted to labelled namespaces'
        Assert-True ($t -notmatch 'from: All') 'No listener accepts routes from all namespaces'
        Assert-True ($t -match '(?ms)name: pcl-httproute-editor.*?resources: \[httproutes\]\s*\n\s*verbs: \[get, list, watch, create, update, patch, delete\].*?resources: \[gateways, gatewayclasses\]\s*\n\s*verbs: \[get, list, watch\]') 'Students may edit HTTPRoutes and only read Gateways'
        Assert-True ($t -notmatch '(?m)^\s*type:\s*(NodePort|LoadBalancer)') 'Gateway Service not exposed beyond ClusterIP'
        $app = [IO.File]::ReadAllText((Join-Path $repoRoot 'modules/gateway/gitops/application.yaml'))
        Assert-True ($app -match 'upstream-charts\.git' -and $app -match 'path: manifests/gateway-api') 'Gateway API CRDs come from the pinned upstream-charts repository'
        $ex = [IO.File]::ReadAllText((Join-Path $repoRoot 'docs/j1/examples/hello/app.yaml'))
        Assert-True ($ex -match 'kind: HTTPRoute' -and $ex -match 'namespace: pcl-gateway' -and $ex -notmatch 'kind: Gateway\s*\n') 'Student example uses an HTTPRoute attached to the shared Gateway only'
    }

    Run-Test -Category 'J1-Registry' -Name 'Registry relay is ownership-bound: foreign container refused/left untouched, own container recreated' {
        [void](Initialize-LabContext -Instance 'reg-relay-test')
        Write-TestInstanceMetadata -ContainerId ('a' * 64)
        $script:MockRelayLabel = 'ffffffff-0000-0000-0000-000000000000'
        $calls = [System.Collections.Generic.List[string]]::new()
        function Get-MinikubeProfiles { return @([pscustomobject]@{ Name = 'reg-relay-test' }) }
        function Get-RuntimeContainerId { return ('a' * 64) }
        function Assert-LabContext { }
        function Invoke-Native {
            param([string]$File, [string[]]$Arguments, [string]$StandardInput, [string]$WorkingDirectory, [hashtable]$EnvironmentOverrides, [switch]$AllowFail, [switch]$Quiet, [switch]$StdoutOnly)
            $global:LabExit = 0
            $a = "$File $($Arguments -join ' ')"; $calls.Add($a)
            if ($a -match 'container inspect --format \{\{index \.Config\.Labels') { return "$($script:MockRelayLabel)|true" }
            if ($a -match 'NetworkSettings') { return '192.168.58.2' }
            return ''
        }
        Assert-Throws -Action { Start-RegistryRelay } -ExpectedPattern 'not owned by instance'
        Stop-RegistryRelay
        Assert-True (-not ($calls | Where-Object { $_ -match 'container rm|docker run' })) 'Foreign relay container must never be removed or replaced'
        $script:MockRelayLabel = '99999999-8888-7777-6666-555555555555'
        $calls.Clear()
        $ep = Start-RegistryRelay
        Assert-Equal $ep "127.0.0.1:$([int](Get-LabConfig).Ports.Registry)" 'Push endpoint is the daemon loopback with the instance port'
        $run = @($calls | Where-Object { $_ -match '^docker run' })
        Assert-Equal $run.Count 1 'Relay started once'
        Assert-True ($run[0] -match 'bind=127\.0\.0\.1' -and $run[0] -match 'io\.private-cloud-lab\.instance-uid=99999999' -and $run[0] -match [regex]::Escape($script:RegistryRelayImage)) 'Relay is loopback-only, labelled with the instance UID, pinned image'
        $m = [IO.File]::ReadAllText((Join-Path $repoRoot 'modules/registry/manifests/registry.yaml'))
        Assert-True ($m -notmatch '(?m)^\s*type:\s*(NodePort|LoadBalancer)' -and $m -notmatch 'hostPort') 'No NodePort/LoadBalancer/hostPort exposure for the registry'
        $c = Initialize-LabContext -Instance 'reg-relay-test' -PortOffset 7
        Assert-Equal ([int]$c.Ports.Registry) 5057 'Registry port follows PortOffset'
        Assert-Equal ([int]$c.Ports.Gateway) 8095 'Gateway port follows PortOffset'
    }

    Run-Test -Category 'J1-Postgres' -Name 'Configurations A/B: isolated roles/databases, secret references only, values reused (never regenerated)' {
        [void](Initialize-LabContext -Instance 'pg-secrets-test')
        $init = [IO.File]::ReadAllText((Join-Path $repoRoot 'modules/postgres/manifests/postgres.yaml'))
        foreach ($sql in @('REVOKE CONNECT ON DATABASE postgres FROM PUBLIC', 'REVOKE CONNECT ON DATABASE template1 FROM PUBLIC', 'CREATE DATABASE app_a OWNER app_a', 'CREATE DATABASE app_b OWNER app_b', 'REVOKE ALL ON DATABASE app_a FROM PUBLIC', 'REVOKE ALL ON DATABASE app_b FROM PUBLIC')) {
            Assert-True ($init.Contains($sql)) "init SQL contains '$sql'"
        }
        Assert-True ($init -notmatch 'GRANT ') 'No cross grants between configurations'
        Assert-True ($init -match "PASSWORD :'pw_a'" -and $init -notmatch "PASSWORD '[^:]") 'Role passwords come from secret-backed variables, never literals'
        Assert-True ($init -match '(?ms)kind: NetworkPolicy.*?private-cloud-lab\.io/postgres-client: "true"') 'PostgreSQL reachable only from labelled namespaces'
        $ns = [IO.File]::ReadAllText((Join-Path $repoRoot 'modules/postgres/manifests/namespaces.yaml'))
        Assert-True ($ns -match '(?ms)name: j1-config-a.*?postgres-config: a' -and $ns -match '(?ms)name: j1-config-b.*?postgres-config: b') 'Distinct student namespaces A and B'
        foreach ($f in (Get-ChildItem -LiteralPath (Join-Path $repoRoot 'modules/postgres') -Recurse -File)) {
            $txt = [IO.File]::ReadAllText($f.FullName)
            Assert-True ($txt -notmatch '(?m)^\s*(PGPASSWORD|POSTGRES_PASSWORD|APP_[AB]_PASSWORD)\s*:\s*\S') "$($f.Name) must not contain password values"
        }
        $script:Captured = @{}
        function Ensure-ManagedKubernetesSecret {
            param([string]$Scope, [string]$Namespace, [string]$SecretName, [hashtable]$KeyGenerators)
            $vals = @{}; foreach ($k in $KeyGenerators.Keys) { $vals[$k] = [string](& $KeyGenerators[$k]) }
            $script:Captured["$Namespace/$SecretName"] = $vals
        }
        Ensure-PostgresModuleSecrets
        $a = $script:Captured['j1-config-a/pcl-postgres-a']; $b = $script:Captured['j1-config-b/pcl-postgres-b']; $roles = $script:Captured['pcl-postgres/pcl-postgres-roles']
        Assert-True ($null -ne $a -and $null -ne $b -and $null -ne $roles -and $null -ne $script:Captured['pcl-postgres/pcl-postgres-admin']) 'Four secrets in their own namespaces'
        Assert-Equal $a.PGDATABASE 'app_a' 'A database'; Assert-Equal $a.PGUSER 'app_a' 'A role'
        Assert-Equal $b.PGDATABASE 'app_b' 'B database'; Assert-Equal $b.PGUSER 'app_b' 'B role'
        Assert-Equal $a.PGHOST 'postgres.pcl-postgres.svc.cluster.local' 'Documented host'; Assert-Equal $a.PGPORT '5432' 'Documented port'
        Assert-Equal $a.PGPASSWORD $roles.APP_A_PASSWORD 'A secret matches the role created at init'
        Assert-Equal $b.PGPASSWORD $roles.APP_B_PASSWORD 'B secret matches the role created at init'
        Assert-True ($a.PGPASSWORD -cne $b.PGPASSWORD) 'A and B credentials differ'
        # Existing local store: values are reused, never regenerated
        Write-LocalSecretStore -Scope 'postgres' -Values @{ 'pcl-postgres-roles' = @{ APP_A_PASSWORD = 'keepA1234567890'; APP_B_PASSWORD = 'keepB1234567890' }; 'pcl-postgres-admin' = @{ POSTGRES_PASSWORD = 'keepAdmin123456' } } | Out-Null
        Ensure-PostgresModuleSecrets
        Assert-Equal $script:Captured['j1-config-a/pcl-postgres-a'].PGPASSWORD 'keepA1234567890' 'A credential reused from the protected store'
        Assert-Equal $script:Captured['pcl-postgres/pcl-postgres-admin'].POSTGRES_PASSWORD 'keepAdmin123456' 'Admin credential reused'
    }

    Run-Test -Category 'J1-Snapshot' -Name 'Snapshot with registry/gateway/postgres enabled publishes their manifests only (no docs/examples, pinned sources)' {
        [void](Initialize-LabContext -Instance 'snap-j1-test')
        foreach ($m in @('registry', 'gateway', 'postgres')) { Set-ModuleActivation -Name $m -Enabled $true }
        $snap = New-IsolatedGitOpsSnapshot -SourceRoot $repoRoot -IncludeWorkingTree -UpstreamRevisions @{ 'upstream-charts' = ('3' * 40) }
        $clone = Get-BundleClone -BundlePath $snap.BundlePath -Destination (Join-Path $tempSandbox 'clone-j1')
        $published = @(Get-RelativeFileList -Root $clone | Where-Object { -not $_.StartsWith('.git/') })
        foreach ($req in @('modules/registry/manifests/registry.yaml', 'modules/gateway/manifests/traefik.yaml', 'modules/postgres/manifests/postgres.yaml', 'gitops/core/module-registry.yaml', 'gitops/core/module-gateway.yaml', 'gitops/core/module-postgres.yaml')) {
            Assert-True ($published -contains $req) "'$req' published"
        }
        Assert-True (-not ($published | Where-Object { $_ -like 'docs/*' -or $_ -like 'modules/*/module.json' })) 'Docs and module descriptors are not published'
        foreach ($app in @('gitops/core/module-registry.yaml', 'gitops/core/module-gateway.yaml', 'gitops/core/module-postgres.yaml')) {
            foreach ($r in (Get-ApplicationTargetRevisions -Text ([IO.File]::ReadAllText((Join-Path $clone $app))))) {
                Assert-True ($r.TargetRevision -match '^[0-9a-f]{40}$') "$app source '$($r.Repo)' not pinned"
            }
        }
        Remove-Item -LiteralPath $snap.BundlePath -Force -ErrorAction SilentlyContinue
        "$($published.Count) files published"
    }

    Run-Test -Category 'L01.2-LongPaths' -Name 'Snapshot works when source, work root and staged file paths exceed 260 characters (Windows MAX_PATH)' {
        # Deterministic: process working directories stay below MAX_PATH (a hard Windows/.NET limit for cwd that no
        # Git setting can lift), while the repository-relative file path alone makes every full file path > 260 chars.
        $deep = Join-Path $tempSandbox 'lp'
        $origWr = $script:WorkRoot
        try {
            $script:WorkRoot = Join-Path $deep 'work'
            $src = Join-Path $deep 'source'
            New-SandboxSourceRepo -Path $src
            $longRel = 'platform/argocd/' + ('v' * 100) + '/' + ('w' * 100)
            Write-TextFile -Path (Join-Path $src "$longRel/values.yaml") -Content "marker: long`n"
            # Reference the long file from the core Application so it is allow-listed and staged
            Write-TextFile -Path (Join-Path $src 'gitops/core/argocd.yaml') -Content ($script:ArgoAppYaml -replace 'platform/argocd/values.yaml', "$longRel/values.yaml")
            [void](Invoke-SandboxGit -Repo $src -GitArgs @('add', '-A'))
            [void](Invoke-SandboxGit -Repo $src -GitArgs @('commit', '-q', '-m', 'long path'))
            [void](Initialize-LabContext -Instance 'long-path-test')
            $stagedProbe = Join-Path $script:InstanceTmpDir ('gs-' + ('0' * 12) + "/$longRel/values.yaml")
            Assert-True ($stagedProbe.Length -gt 260) "Staged path length $($stagedProbe.Length) must exceed 260"
            Assert-True ((Join-Path $src "$longRel/values.yaml").Length -gt 260) 'Source path must exceed 260'
            $up = @{ 'upstream-charts' = ('9' * 40) }
            foreach ($mode in @('WorkingTree', 'HEAD')) {
                $snap = if ($mode -eq 'HEAD') {
                    New-IsolatedGitOpsSnapshot -SourceRoot $src -Revision 'HEAD' -UpstreamRevisions $up
                } else {
                    New-IsolatedGitOpsSnapshot -SourceRoot $src -IncludeWorkingTree -UpstreamRevisions $up
                }
                $clone = Get-BundleClone -BundlePath $snap.BundlePath -Destination (Join-Path $deep "clone-$mode")
                Assert-Equal ((Get-Content -LiteralPath (Join-Path $clone "$longRel/values.yaml") -Raw).Trim()) 'marker: long' "long-path file published ($mode)"
                Remove-Item -LiteralPath $snap.BundlePath -Force -ErrorAction SilentlyContinue
            }
            "staged path length $($stagedProbe.Length); HEAD and working-tree snapshots OK"
        } finally {
            $script:WorkRoot = $origWr
        }
    }

    Run-Test -Category 'L01.1-BundleAllowList' -Name 'Real working tree snapshot (litmus + podtato enabled) contains only allow-listed GitOps paths' {
        [void](Initialize-LabContext -Instance 'snap-real-test')
        Set-ModuleActivation -Name 'litmus' -Enabled $true
        Set-ExampleActivation -Name 'podtato-head' -Enabled $true
        $snap = New-IsolatedGitOpsSnapshot -SourceRoot $repoRoot -IncludeWorkingTree -UpstreamRevisions @{ 'upstream-charts' = ('1' * 40); 'chaos-charts' = ('2' * 40) }
        $clone = Get-BundleClone -BundlePath $snap.BundlePath -Destination (Join-Path $tempSandbox 'clone-real')
        $published = @(Get-RelativeFileList -Root $clone | Where-Object { -not $_.StartsWith('.git/') })
        foreach ($f in $published) {
            $ok = (Test-PathInAllowList -RelPath $f -AllowList $snap.AllowList) -or $f -eq '.pcl-snapshot.json' -or $f -like 'gitops/core/module-*.yaml' -or $f -like 'gitops/core/example-*.yaml' -or $f -like 'gitops/projects/*.yaml'
            Assert-True $ok "Published file '$f' is not allow-listed"
            Assert-True ($f -notmatch '^(archive|tools|tests|docs|scripts|reports|\.work)/') "Published file '$f' belongs to an excluded area"
            Assert-True ($f -notmatch '(\.secrets\.json|\.secret|\.env)$') "Published file '$f' looks like a secret"
        }
        foreach ($req in @('gitops/root-application.yaml', 'gitops/projects/platform.yaml', 'bootstrap/git-source/git-source.yaml', 'platform/argocd/values.yaml', 'gitops/core/module-litmus.yaml', 'gitops/core/example-podtato-head.yaml')) {
            Assert-True ($published -contains $req) "Required file '$req' missing from snapshot"
        }
        foreach ($app in @('gitops/core/argocd.yaml', 'gitops/core/module-litmus.yaml', 'gitops/core/example-podtato-head.yaml')) {
            foreach ($r in (Get-ApplicationTargetRevisions -Text ([IO.File]::ReadAllText((Join-Path $clone $app))))) {
                Assert-True ($r.TargetRevision -match '^[0-9a-f]{40}$') "$app source '$($r.Repo)' not pinned ('$($r.TargetRevision)')"
            }
        }
        Remove-Item -LiteralPath $snap.BundlePath -Force -ErrorAction SilentlyContinue
        "$($published.Count) files published; all allow-listed and pinned"
    }

    # =========================================================================
    # 3. Resource Ownership, PID Verification & Port Isolation (L01.2 / L01.1 hardening)
    # =========================================================================
    Run-Test -Category 'L01.2-Isolation' -Name 'Distinct instances derive disjoint kubeconfigs, state dirs, secrets, and offset ports' {
        $c1 = Initialize-LabContext -Instance 'inst-alpha' -PortOffset 0
        $k1 = $script:Kubeconfig
        $d1 = $script:InstanceDir

        $c2 = Initialize-LabContext -Instance 'inst-beta' -PortOffset 200
        $k2 = $script:Kubeconfig
        $d2 = $script:InstanceDir

        Assert-True ($k1 -cne $k2) 'Kubeconfig paths must differ per instance'
        Assert-True ($d1 -cne $d2) 'Instance directories must differ per instance'
        Assert-Equal ([int]$c2.Ports.ArgoCd) ([int]$c1.Ports.ArgoCd + 200) 'Port offset applied cleanly'
    }

    Run-Test -Category 'L01.2-ProcessSafety' -Name 'Stop-PortForward refuses to kill live unrelated process when PID file points to non-owned PID' {
        [void](Initialize-LabContext -Instance 'pid-guard-test')
        New-Item -ItemType Directory -Force -Path $script:InstancePidDir | Out-Null
        $fakePidFile = Join-Path $script:InstancePidDir 'pf-argocd.json'

        # Point PID file at our OWN live PowerShell process ID! If Stop-PortForward relied solely on PID, this test runner would kill itself!
        $fakeMeta = @{
            pid             = $PID
            processName     = 'kubectl'
            startTimeUnixMs = 1577836800000
            instanceName    = 'pid-guard-test'
            localPort       = 18443
            kubeconfigPath  = $script:Kubeconfig
        }
        $fakeMeta | ConvertTo-Json | Set-Content -LiteralPath $fakePidFile -Encoding utf8NoBOM

        Assert-True (-not (Test-OwnedPortForwardProcess -PidMetadata ([pscustomobject]$fakeMeta))) 'Ownership check must reject unrelated process'
        Stop-PortForward -Name 'argocd'
        Assert-True (-not (Test-Path -LiteralPath $fakePidFile)) 'Stale PID metadata file must be cleaned up without killing unrelated process'

        if (-not (Test-Tool -Name 'kubectl')) { return 'kubectl absent: live cmdline guard part not exercised' }
        # Verify cmdline guard rejects a live non-port-forward kubectl process even when PID and startTimeUnixMs match
        $spParams = @{ FilePath = 'kubectl'; ArgumentList = 'proxy --port=0'; PassThru = $true }
        if ($IsWindows) { $spParams.WindowStyle = 'Hidden' }
        $proxyProc = Start-Process @spParams
        try {
            Start-Sleep -Milliseconds 250
            $liveMeta = [pscustomobject]@{
                pid             = $proxyProc.Id
                processName     = $proxyProc.ProcessName
                startTimeUnixMs = ([DateTimeOffset]$proxyProc.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds()
                instanceName    = 'pid-guard-test'
                localPort       = 18443
                kubeconfigPath  = $script:Kubeconfig
            }
            Assert-True (-not (Test-OwnedPortForwardProcess -PidMetadata $liveMeta)) 'Cmdline guard must reject non-port-forward kubectl process'
        } finally {
            if ($IsWindows) {
                Get-CimInstance -ClassName Win32_Process -Filter "ParentProcessId = $($proxyProc.Id)" -ErrorAction SilentlyContinue | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
            }
            Stop-Process -Id $proxyProc.Id -Force -ErrorAction SilentlyContinue
        }
    }

    Run-Test -Category 'L01.1-PortForward' -Name 'Ownership requires exact kubeconfig, port and --context tokens; unreadable command line is never owned' {
        $meta = [pscustomobject]@{ instanceName = 'pcl'; localPort = 8443; kubeconfigPath = 'C:\Lab Dir\.work\instances\pcl\kubeconfig' }
        $good = 'kubectl --kubeconfig "C:\Lab Dir\.work\instances\pcl\kubeconfig" --context pcl -n argocd port-forward svc/argocd-server 8443:443 --address 127.0.0.1'
        Assert-True (Test-PortForwardCommandLine -CommandLine $good -PidMetadata $meta) 'Exact command line must be accepted'
        Assert-True (-not (Test-PortForwardCommandLine -CommandLine '' -PidMetadata $meta)) 'Empty/unreadable command line must be rejected'
        Assert-True (-not (Test-PortForwardCommandLine -CommandLine ($good -replace '--context pcl', '--context pcl-2') -PidMetadata $meta)) 'Context substring (pcl vs pcl-2) must be rejected'
        Assert-True (-not (Test-PortForwardCommandLine -CommandLine ($good -replace 'Lab Dir', 'Other Dir') -PidMetadata $meta)) 'Different kubeconfig must be rejected'
        Assert-True (-not (Test-PortForwardCommandLine -CommandLine ($good -replace '8443:443', '9443:443') -PidMetadata $meta)) 'Different local port must be rejected'
        $noKube = [pscustomobject]@{ instanceName = 'pcl'; localPort = 8443 }
        Assert-True (-not (Test-PortForwardCommandLine -CommandLine $good -PidMetadata $noKube)) 'Legacy metadata without kubeconfigPath must be rejected'
    }

    Run-Test -Category 'L01.1-PortForward' -Name 'Start-Process command line preserves arguments with spaces, quotes and trailing backslashes' {
        $py = Get-Command python -ErrorAction SilentlyContinue
        if (-not $py) { Skip-Test 'python not available to echo argv' }
        $argsIn = @('C:\Program Files\kube dir\kube config', 'he said "hi"', 'trail\', 'a\\b c', '', '127.0.0.1')
        $outFile = Join-Path $tempSandbox 'argv.json'
        $sp = @{
            FilePath               = $py.Source
            ArgumentList           = (ConvertTo-NativeCommandLine -Arguments (@('-I', '-c', 'import sys,json;print(json.dumps(sys.argv[1:]))') + $argsIn))
            PassThru               = $true
            Wait                   = $true
            RedirectStandardOutput = $outFile
            RedirectStandardError  = (Join-Path $tempSandbox 'argv.err')
        }
        if ($IsWindows) { $sp.WindowStyle = 'Hidden' }
        $p = Start-Process @sp
        Assert-Equal $p.ExitCode 0 'echo process exit code'
        $got = @(Get-Content -LiteralPath $outFile -Raw | ConvertFrom-Json)
        Assert-Equal $got.Count $argsIn.Count 'argument count preserved'
        for ($i = 0; $i -lt $argsIn.Count; $i++) { Assert-Equal ([string]$got[$i]) $argsIn[$i] "argument $i preserved" }
    }

    Run-Test -Category 'L01.2-PortCollision' -Name 'Detects bound host port and fails safely with actionable diagnostic' {
        [void](Initialize-LabContext -Instance 'port-clash-test')
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try {
            $busyPort = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
            Assert-Throws -Action {
                Assert-PortAvailableForInstance -Port $busyPort -Purpose 'argocd'
            } -ExpectedPattern "127\.0\.0\.1:$busyPort.*already bound"
            $owners = Get-ListeningProcessIds -Port $busyPort
            if ($null -ne $owners) {
                Assert-True (@($owners) -contains $PID) 'Listener ownership lookup must identify the real owning PID'
            }
        } finally {
            $listener.Stop()
        }
    }

    # ---- Ownership proof (all runtime calls mocked; no real Minikube profile is ever touched) ----
    Run-Test -Category 'L01.1-Ownership' -Name 'Foreign profile without local record: start/stop/destroy refused, nothing executed' {
        [void](Initialize-LabContext -Instance 'own-foreign-test')
        $calls = [System.Collections.Generic.List[string]]::new()
        function Get-MinikubeProfiles { return @([pscustomobject]@{ Name = 'own-foreign-test' }) }
        function Invoke-Native { param([string]$File, [string[]]$Arguments, [string]$StandardInput, [string]$WorkingDirectory, [hashtable]$EnvironmentOverrides, [switch]$AllowFail, [switch]$Quiet, [switch]$StdoutOnly) $calls.Add("$File $($Arguments -join ' ')"); $global:LabExit = 0; return '' }
        Assert-Throws -Action { Assert-RuntimeOwnership -AllowCreate } -ExpectedPattern 'no Private Cloud Lab ownership record'
        Assert-Throws -Action { Remove-RuntimeCluster -ConfirmInstance 'own-foreign-test' } -ExpectedPattern 'no Private Cloud Lab ownership record'
        Assert-Throws -Action { Stop-RuntimeCluster } -ExpectedPattern 'no Private Cloud Lab ownership record'
        Assert-True (-not ($calls | Where-Object { $_ -match '^minikube (delete|stop|start)' })) "No mutating minikube call allowed (got: $($calls -join ' | '))"
    }

    Run-Test -Category 'L01.1-Ownership' -Name 'Destroy of a stopped profile is refused when the node container does not match (or Docker cannot prove it)' {
        [void](Initialize-LabContext -Instance 'own-stopped-test')
        Write-TestInstanceMetadata -ContainerId ('a' * 64)
        $calls = [System.Collections.Generic.List[string]]::new()
        function Get-MinikubeProfiles { return @([pscustomobject]@{ Name = 'own-stopped-test' }) }
        function Get-RuntimeClusterStatus { return 'Stopped' }
        function Invoke-Native { param([string]$File, [string[]]$Arguments, [string]$StandardInput, [string]$WorkingDirectory, [hashtable]$EnvironmentOverrides, [switch]$AllowFail, [switch]$Quiet, [switch]$StdoutOnly) $calls.Add("$File $($Arguments -join ' ')"); $global:LabExit = 0; return '' }
        function Get-RuntimeContainerId { return ('b' * 64) }
        Assert-Throws -Action { Remove-RuntimeCluster -ConfirmInstance 'own-stopped-test' } -ExpectedPattern 'Ownership proof failed'
        function Get-RuntimeContainerId { return $null }
        Assert-Throws -Action { Remove-RuntimeCluster -ConfirmInstance 'own-stopped-test' } -ExpectedPattern 'Ownership proof failed'
        Assert-True (-not ($calls | Where-Object { $_ -match '^minikube delete' })) 'minikube delete must never be called without proof'
        Assert-True (Test-Path -LiteralPath $script:InstanceMetaFile) 'Instance state must be preserved after refusal'
    }

    Run-Test -Category 'L01.1-Ownership' -Name 'Incomplete creation and unproven v1 metadata are refused (no implicit adoption)' {
        [void](Initialize-LabContext -Instance 'own-state-test')
        function Get-MinikubeProfiles { return @([pscustomobject]@{ Name = 'own-state-test' }) }
        function Get-RuntimeContainerId { return ('a' * 64) }
        function Get-RuntimeClusterStatus { return 'Stopped' }
        Write-TestInstanceMetadata -State 'creating'
        Assert-Throws -Action { Assert-RuntimeOwnership } -ExpectedPattern 'never completed'
        Write-TestInstanceMetadata -Schema 1
        Assert-Throws -Action { Assert-RuntimeOwnership } -ExpectedPattern 'Migration requires a running cluster'
        Assert-Equal ([int](Get-InstanceMetadata).schemaVersion) 1 'v1 record must not be rewritten without proof'
    }

    Run-Test -Category 'L01.1-Ownership' -Name 'Running cluster without the in-cluster marker (or with another kube-system UID) is refused' {
        [void](Initialize-LabContext -Instance 'own-marker-test')
        Write-TestInstanceMetadata
        Write-TextFile -Path $script:Kubeconfig -Content 'apiVersion: v1'
        $script:MockMarker = ''
        $script:MockKsUid = '11111111-2222-3333-4444-555555555555'
        function Invoke-Native {
            param([string]$File, [string[]]$Arguments, [string]$StandardInput, [string]$WorkingDirectory, [hashtable]$EnvironmentOverrides, [switch]$AllowFail, [switch]$Quiet, [switch]$StdoutOnly)
            $global:LabExit = 0
            $a = $Arguments -join ' '
            if ($a -match 'current-context') { return 'own-marker-test' }
            if ($a -match 'get nodes') { return '{"items":[{"metadata":{"name":"own-marker-test"}}]}' }
            if ($a -match 'configmap pcl-instance-ownership') { return $script:MockMarker }
            if ($a -match 'get namespace kube-system') { return $script:MockKsUid }
            return ''
        }
        Assert-Throws -Action { Assert-LabContext } -ExpectedPattern 'marker .* is missing'
        $script:MockMarker = '{"data":{"managedBy":"private-cloud-lab","instanceName":"own-marker-test","instanceUid":"00000000-0000-0000-0000-000000000000"}}'
        Assert-Throws -Action { Assert-LabContext } -ExpectedPattern 'UID mismatch'
        $script:MockMarker = '{"data":{"managedBy":"private-cloud-lab","instanceName":"own-marker-test","instanceUid":"99999999-8888-7777-6666-555555555555"}}'
        $script:MockKsUid = 'ffffffff-2222-3333-4444-555555555555'
        Assert-Throws -Action { Assert-LabContext } -ExpectedPattern 'kube-system UID'
        $script:MockKsUid = '11111111-2222-3333-4444-555555555555'
        Assert-LabContext
        'missing marker / foreign UID / re-created cluster refused; matching identities accepted'
    }

    Run-Test -Category 'L01.1-Ownership' -Name 'Starting a proven existing profile never writes an ownership marker; proven stopped destroy proceeds' {
        [void](Initialize-LabContext -Instance 'own-proven-test')
        Write-TestInstanceMetadata -ContainerId ('a' * 64)
        $calico = Join-Path $tempSandbox 'calico.yaml'
        Write-TextFile -Path $calico -Content 'kind: List'
        $calls = [System.Collections.Generic.List[string]]::new()
        function Get-MinikubeProfiles { return @([pscustomobject]@{ Name = 'own-proven-test' }) }
        function Get-RuntimeContainerId { return ('a' * 64) }
        function Get-RuntimeClusterStatus { return 'Running' }
        function Invoke-Native { param([string]$File, [string[]]$Arguments, [string]$StandardInput, [string]$WorkingDirectory, [hashtable]$EnvironmentOverrides, [switch]$AllowFail, [switch]$Quiet, [switch]$StdoutOnly) $calls.Add("$File $($Arguments -join ' ')"); $global:LabExit = 0; return '' }
        function Assert-LabContext { }
        function Wait-CalicoReady { }
        function New-ClusterOwnershipMarker { throw 'marker must never be written on an existing profile' }
        function New-InstanceMetadataForCreation { throw 'metadata must not be re-created for an existing profile' }
        Start-RuntimeCluster -CalicoManifestPath $calico
        Assert-True ($calls -contains 'minikube update-context -p own-proven-test') 'context synchronized'
        Assert-True (-not ($calls | Where-Object { $_ -match '^minikube start' })) 'running profile must not be restarted'

        function Get-RuntimeClusterStatus { return 'Stopped' }
        Remove-RuntimeCluster -ConfirmInstance 'own-proven-test'
        Assert-True ($calls -contains 'minikube delete -p own-proven-test') 'proven destroy must delete the profile'
        Assert-True (-not (Test-Path -LiteralPath $script:InstanceDir)) 'proven destroy removes only this instance state'
    }

    # ---- Per-run test namespaces ----
    Run-Test -Category 'L01.1-Namespaces' -Name 'Verification namespaces are created per run and only deleted when owned by that run' {
        [void](Initialize-LabContext -Instance 'ns-test')
        $calls = [System.Collections.Generic.List[string]]::new()
        $script:MockNs = ''
        function Invoke-Native {
            param([string]$File, [string[]]$Arguments, [string]$StandardInput, [string]$WorkingDirectory, [hashtable]$EnvironmentOverrides, [switch]$AllowFail, [switch]$Quiet, [switch]$StdoutOnly)
            $global:LabExit = 0
            $a = $Arguments -join ' '
            $calls.Add($a)
            if ($a -match 'get namespace') { return $script:MockNs }
            return ''
        }
        $n1 = Get-TestNamespaceName -Purpose 'np' -RunId '20261219-aaaaaa'
        $n2 = Get-TestNamespaceName -Purpose 'np' -RunId '20261219-bbbbbb'
        Assert-True ($n1 -cne $n2 -and $n1 -ne 'netpol-test') 'Names are unique per run and never the legacy fixed name'
        New-OwnedTestNamespace -Name $n1 -RunId '20261219-aaaaaa'
        Assert-True ([bool]($calls | Where-Object { $_ -match ' create -f -$' })) 'Namespace must be created with create (never apply/adopt)'

        $script:MockNs = '{"metadata":{"name":"netpol-test","labels":{}}}'
        Assert-True (-not (Remove-OwnedTestNamespace -Name 'netpol-test' -RunId '20261219-aaaaaa')) 'Pre-existing unlabelled namespace must be left untouched'
        $script:MockNs = "{`"metadata`":{`"name`":`"$n1`",`"labels`":{`"app.kubernetes.io/managed-by`":`"private-cloud-lab-verify`",`"private-cloud-lab.io/instance`":`"ns-test`",`"private-cloud-lab.io/verify-run`":`"20261219-bbbbbb`"}}}"
        Assert-True (-not (Remove-OwnedTestNamespace -Name $n1 -RunId '20261219-aaaaaa')) 'Namespace of another run must be left untouched'
        Assert-True (-not ($calls | Where-Object { $_ -match 'delete namespace' })) 'No delete issued for foreign namespaces'
        $script:MockNs = $script:MockNs.Replace('20261219-bbbbbb', '20261219-aaaaaa')
        Assert-True (Remove-OwnedTestNamespace -Name $n1 -RunId '20261219-aaaaaa') 'Own namespace is deleted'
        Assert-True ([bool]($calls | Where-Object { $_ -match "delete namespace $n1" })) 'delete issued for owned namespace only'
    }

    # ---- GitOps pinned revisions ----
    Run-Test -Category 'L01.1-Revisions' -Name 'Reconciled revision check rejects floating targets and drift, accepts exact pinned SHAs' {
        $a = 'a' * 40; $c = 'c' * 40; $u = 'f' * 40
        $text = Set-ApplicationTargetRevisions -Text $script:ArgoAppYaml -Revisions @{ 'upstream-charts' = $u; platform = $c }
        $revs = Get-ApplicationTargetRevisions -Text $text
        Assert-Equal (($revs | Where-Object Repo -eq 'upstream-charts').TargetRevision) $u 'upstream rewritten'
        Assert-Equal (($revs | Where-Object Repo -eq 'platform').TargetRevision) $c 'platform rewritten'
        $expected = @{ platform = @($c); 'upstream-charts' = @($u) }
        $mk = { param($targets, $synced) [pscustomobject]@{ Name = 'argocd'; Sync = 'Synced'; Health = 'Healthy'; SyncedRevisions = $synced; Sources = @(
            [pscustomobject]@{ RepoURL = 'git://git-source.git-source.svc.cluster.local:9418/upstream-charts.git'; TargetRevision = $targets[0] },
            [pscustomobject]@{ RepoURL = 'git://git-source.git-source.svc.cluster.local:9418/platform.git'; TargetRevision = $targets[1] }) } }
        Assert-True (Test-ArgoAppRevisions -App (& $mk @($u, $c) @($u, $c)) -ExpectedRepoRevisions $expected).Ok 'exact pinned + reconciled accepted'
        Assert-True (-not (Test-ArgoAppRevisions -App (& $mk @($u, 'main') @($u, $c)) -ExpectedRepoRevisions $expected).Ok) 'floating main rejected'
        Assert-True (-not (Test-ArgoAppRevisions -App (& $mk @($u, $c) @($u, $a)) -ExpectedRepoRevisions $expected).Ok) 'reconciled drift rejected'
        Assert-True (-not (Test-ArgoAppRevisions -App (& $mk @($u, $c) @($u)) -ExpectedRepoRevisions $expected).Ok) 'missing reconciled revision rejected'

        $pub = [pscustomobject]@{ snapshotSha = $a; contentSha = $c; upstream = [pscustomobject]@{ 'upstream-charts' = $u } }
        function Get-ArgoApps { return @(& $mk @($u, $c) @($u, $a)) }
        Assert-True (-not (Wait-ArgoApps -TimeoutSec 1 -Publication $pub)) 'Wait-ArgoApps must not report success on revision drift'
        function Get-ArgoApps { return @(& $mk @($u, $c) @($u, $c)) }
        Assert-True (Wait-ArgoApps -TimeoutSec 1 -Publication $pub) 'Wait-ArgoApps succeeds only when reconciled at the published SHAs'
    }

    # =========================================================================
    # 4. Module & Example Separation and Dependency Rules (L01.3)
    # =========================================================================
    Run-Test -Category 'L01.3-Modularity' -Name 'Enforces explicit module dependencies and keeps minimal profile clean by default' {
        [void](Initialize-LabContext -Instance 'mod-rules-test')
        $initial = Get-ActivationState
        Assert-Equal $initial.enabledModules.Count 0 'Minimal profile enables zero optional modules by default'
        Assert-Equal $initial.enabledExamples.Count 0 'Minimal profile enables zero example packs by default'

        # Cannot enable podtato-head without litmus
        Assert-Throws -Action {
            Set-ExampleActivation -Name 'podtato-head' -Enabled $true
        } -ExpectedPattern "requires optional capability module 'litmus'"

        # Enable litmus, then podtato-head
        Set-ModuleActivation -Name 'litmus' -Enabled $true
        Set-ExampleActivation -Name 'podtato-head' -Enabled $true

        # Cannot disable litmus while podtato-head is active
        Assert-Throws -Action {
            Set-ModuleActivation -Name 'litmus' -Enabled $false
        } -ExpectedPattern "Cannot disable module 'litmus' while dependent example pack 'podtato-head' is enabled"

        # Clean disable sequence
        Set-ExampleActivation -Name 'podtato-head' -Enabled $false
        Set-ModuleActivation -Name 'litmus' -Enabled $false
        $finalState = Get-ActivationState
        Assert-Equal $finalState.enabledModules.Count 0 'Modules cleanly disabled'
    }

    # =========================================================================
    # 5. Secret Lifecycle Safety & File Permissions (L01.6)
    # =========================================================================
    Run-Test -Category 'L01.6-Secrets' -Name 'Decision engine prevents silent regeneration, drift overwrite, and orphan PVC corruption' {
        $keys = @('DB_PASS', 'API_KEY')

        # 1. Fresh install -> GenerateAndCreate
        $d1 = Evaluate-SecretLifecycleDecision -LocalValues $null -ClusterDecodedValues $null -RequiredKeys $keys -HasExistingPvcs $false
        Assert-Equal $d1.Action 'GenerateAndCreate' 'Fresh install'

        # 2. Matching local and cluster -> NoOp
        $vals = @{ DB_PASS = 'secret123'; API_KEY = 'key456' }
        $d2 = Evaluate-SecretLifecycleDecision -LocalValues $vals -ClusterDecodedValues $vals -RequiredKeys $keys -HasExistingPvcs $true
        Assert-Equal $d2.Action 'NoOp' 'Idempotent match'

        # 3. Drift between local and cluster -> Fail
        $drifted = @{ DB_PASS = 'different999'; API_KEY = 'key456' }
        $d3 = Evaluate-SecretLifecycleDecision -LocalValues $vals -ClusterDecodedValues $drifted -RequiredKeys $keys -HasExistingPvcs $true
        Assert-Equal $d3.Action 'Fail' 'Drift must fail safely'

        # 4. Local store lost while cluster secret exists -> Fail
        $d4 = Evaluate-SecretLifecycleDecision -LocalValues $null -ClusterDecodedValues $vals -RequiredKeys $keys -HasExistingPvcs $false
        Assert-Equal $d4.Action 'Fail' 'Missing local backup with live cluster secret must fail'

        # 5. Both secrets missing while persistent PVC exists -> Fail
        $d5 = Evaluate-SecretLifecycleDecision -LocalValues $null -ClusterDecodedValues $null -RequiredKeys $keys -HasExistingPvcs $true
        Assert-Equal $d5.Action 'Fail' 'Orphan PVC without secrets must fail'
    }

    Run-Test -Category 'L01.6-SecretACL' -Name 'Local secret store enforces restricted user-only permissions and log redaction' {
        [void](Initialize-LabContext -Instance 'secret-acl-test')
        $file = Write-LocalSecretStore -Scope 'unit' -Values @{ token = 'SuperSecretValue123!' }
        Assert-True (Test-SecretFileRestricted -LiteralPath $file) 'Secret file must restrict permissions to current user only'

        $scrubbed = Remove-SensitiveText -Text 'login password=SuperSecretValue123! --from-literal=ADMIN_PASSWORD=TopSecret99'
        Assert-True ($scrubbed -notmatch 'SuperSecretValue123' -and $scrubbed -notmatch 'TopSecret99') 'Sensitive values must be redacted from log text'
    }

    # =========================================================================
    # 6. Vendorization Removal & Upstream Dependency Integrity (D05, L01.7, L01.1 hardening)
    # =========================================================================
    Run-Test -Category 'L01.7-Dependencies' -Name 'Repository has no vendor/ directory and lockfile rejects latest, malformed checksums, and non-HTTPS URLs' {
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'vendor'))) 'vendor/ directory must not exist'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'versions.lock.yaml'))) 'Legacy versions.lock.yaml must not exist'
        $mkLock = { param($version, $url, $sha) [pscustomobject]@{ artifacts = @([pscustomobject]@{ id = 'bad'; version = $version; upstreamUrl = $url; sha256 = $sha }) } }
        Assert-Throws -Action { Test-DependencyLock -Lock (& $mkLock 'latest' 'https://example.org/c.tgz' ('a' * 64)) } -ExpectedPattern "Floating 'latest' version is prohibited"
        Assert-Throws -Action { Test-DependencyLock -Lock (& $mkLock '1.0.0' 'https://example.org/c.tgz' ('a' * 63)) } -ExpectedPattern 'valid 64-hex-character SHA-256'
        Assert-Throws -Action { Test-DependencyLock -Lock (& $mkLock '1.0.0' 'https://example.org/c.tgz' ('G' * 64)) } -ExpectedPattern 'valid 64-hex-character SHA-256'
        Assert-Throws -Action { Test-DependencyLock -Lock (& $mkLock '1.0.0' 'http://example.org/c.tgz' ('a' * 64)) } -ExpectedPattern 'explicit HTTPS upstream URL'
        Test-DependencyLock -Lock (Get-Content -LiteralPath (Join-Path $repoRoot 'dependencies.lock.json') -Raw | ConvertFrom-Json)
    }

    Run-Test -Category 'L01.1-CacheIntegrity' -Name 'Tampered download is rejected with a typed integrity error and leaves no cached or partial file' {
        [void](Initialize-LabContext -Instance 'cache-dl-test')
        $script:SharedCacheDir = Join-Path $tempSandbox 'cache-dl'
        $genuine = 'genuine artifact payload'
        $art = [pscustomobject]@{ id = 'unit'; version = '1.0.0'; fileName = 'unit-1.0.0.txt'; upstreamUrl = 'https://example.invalid/unit-1.0.0.txt'; sha256 = (Get-Sha256Hex -Text $genuine) }
        $script:MockPayload = 'tampered payload'
        function Invoke-WebRequest { param($Uri, $OutFile, $MaximumRedirection, $TimeoutSec) [IO.File]::WriteAllText($OutFile, $script:MockPayload, [Text.UTF8Encoding]::new($false)) }
        $typed = $false
        try { [void](Resolve-UpstreamDownload -Artifact $art) } catch [System.IO.InvalidDataException] { $typed = $true }
        Assert-True $typed 'Checksum mismatch must raise System.IO.InvalidDataException'
        $dl = Join-Path $script:SharedCacheDir 'downloads'
        Assert-Equal @(Get-ChildItem -LiteralPath $dl -File | Where-Object { $_.Name -notlike '*.lock' }).Count 0 'No final or partial file may remain'

        # Corrupted cached file is detected and replaced by a verified download
        [IO.File]::WriteAllText((Join-Path $dl $art.fileName), 'corrupted', [Text.UTF8Encoding]::new($false))
        $script:MockPayload = $genuine
        $path = Resolve-UpstreamDownload -Artifact $art
        Assert-Equal ([IO.File]::ReadAllText($path)) $genuine 'Corrupted cache replaced by verified content'
    }

    Run-Test -Category 'L01.1-CacheIntegrity' -Name 'Prepared trees are verified by digest before reuse, rebuilt atomically when tampered or stale, and locked' {
        [void](Initialize-LabContext -Instance 'cache-tree-test')
        $script:SharedCacheDir = Join-Path $tempSandbox 'cache-tree'
        $root = Join-Path $script:SharedCacheDir 'extracted'
        New-Item -ItemType Directory -Force -Path $root | Out-Null
        $art = [pscustomobject]@{ id = 'unit-tree'; version = '1.0.0'; sha256 = ('d' * 64) }
        $script:Builds = 0
        $builder = { param($tmp) $script:Builds++; Write-TextFile -Path (Join-Path $tmp 'chart/Chart.yaml') -Content "name: unit`n" }
        $d1 = Resolve-PreparedDependencyTree -Artifact $art -ExtractRoot $root -CacheKey 'unit-tree-1.0.0' -Builder $builder
        $d2 = Resolve-PreparedDependencyTree -Artifact $art -ExtractRoot $root -CacheKey 'unit-tree-1.0.0' -Builder $builder
        Assert-Equal $script:Builds 1 'Valid tree reused without rebuild'
        Write-TextFile -Path (Join-Path $d1 'chart/Chart.yaml') -Content "name: tampered`n"
        [void](Resolve-PreparedDependencyTree -Artifact $art -ExtractRoot $root -CacheKey 'unit-tree-1.0.0' -Builder $builder)
        Assert-Equal $script:Builds 2 'Tampered tree rebuilt'
        Assert-Equal ([IO.File]::ReadAllText((Join-Path $d1 'chart/Chart.yaml'))) "name: unit`n" 'Tampered content replaced'
        $art2 = [pscustomobject]@{ id = 'unit-tree'; version = '1.0.0'; sha256 = ('e' * 64) }
        [void](Resolve-PreparedDependencyTree -Artifact $art2 -ExtractRoot $root -CacheKey 'unit-tree-1.0.0' -Builder $builder)
        Assert-Equal $script:Builds 3 'Tree prepared for another artifact checksum is never reused'
        $failing = { param($tmp) Write-TextFile -Path (Join-Path $tmp 'partial.txt') -Content 'x'; throw 'builder failure' }
        Assert-Throws -Action { Resolve-PreparedDependencyTree -Artifact $art -ExtractRoot $root -CacheKey 'unit-fail-1.0.0' -Builder $failing } -ExpectedPattern 'builder failure'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $root 'unit-fail-1.0.0'))) 'Failed build never published'
        Assert-Equal @(Get-ChildItem -LiteralPath $root -Directory | Where-Object { $_.Name -like '*.tmp-*' -or $_.Name -like '*.stale-*' }).Count 0 'No temporary or stale directories left'
        $held = Enter-CacheLock -Name 'extract-unit-tree-1.0.0'
        try {
            Assert-Throws -Action { Enter-CacheLock -Name 'extract-unit-tree-1.0.0' -TimeoutSec 1 } -ExpectedPattern 'Timed out'
        } finally {
            $held.Dispose()
        }
    }

    Run-Test -Category 'L01.7-Resolution' -Name 'Resolves upstream dependencies (sandbox cache seeded from local verified downloads), applies Podtato patch, validates renders' {
        $seed = Join-Path $realCacheDir 'downloads'
        $lock = Get-Content -LiteralPath (Join-Path $repoRoot 'dependencies.lock.json') -Raw | ConvertFrom-Json
        $missing = @($lock.artifacts | Where-Object { -not (Test-Path -LiteralPath (Join-Path $seed $_.fileName)) })
        if ($missing.Count -gt 0) { Skip-Test "Local verified downloads missing ($(($missing.fileName) -join ', ')); network resolution is not exercised by this suite" }
        foreach ($t in @('helm', 'kubectl', 'tar')) { if (-not (Test-Tool -Name $t)) { Skip-Test "'$t' not available" } }
        $script:SharedCacheDir = Join-Path $tempSandbox 'cache-resolution'
        New-Item -ItemType Directory -Force -Path (Join-Path $script:SharedCacheDir 'downloads') | Out-Null
        foreach ($a in $lock.artifacts) { Copy-Item -LiteralPath (Join-Path $seed $a.fileName) -Destination (Join-Path $script:SharedCacheDir 'downloads') }
        function Invoke-WebRequest { throw 'network access is not allowed in this test' }
        [void](Initialize-LabContext -Instance 'deps-test')
        $resolved = Resolve-PlatformDependencies -All

        Assert-True (Test-Path -LiteralPath $resolved.CalicoManifestPath) 'Calico manifest resolved'
        Assert-True (Test-Path -LiteralPath (Join-Path $resolved.ArgoCdChartDir 'Chart.yaml')) 'Argo CD chart extracted'
        Assert-True (Test-Path -LiteralPath (Join-Path $resolved.LitmusChartDir 'Chart.yaml')) 'Litmus chart extracted'
        Assert-True (Test-Path -LiteralPath (Join-Path $resolved.LitmusAgentDir 'Chart.yaml')) 'Litmus Agent chart extracted'
        Assert-True (Test-Path -LiteralPath (Join-Path $resolved.ChaosChartsDir 'generated-faults/kustomization.yaml')) 'ChaosHub generated-faults staged'
        Assert-True (Test-Path -LiteralPath (Join-Path $resolved.PodtatoChartDir 'Chart.yaml')) 'Podtato-head chart extracted'

        $argoRender = Invoke-Native -File 'helm' -Arguments @('template', 'argocd', $resolved.ArgoCdChartDir, '-n', 'argocd', '-f', (Join-Path $repoRoot 'platform/argocd/values.yaml')) -Quiet
        Assert-True ($argoRender -match 'kind: StatefulSet' -or $argoRender -match 'argocd-application-controller') 'Argo CD chart renders cleanly'

        $pthRender = Invoke-Native -File 'helm' -Arguments @(
            'template', 'podtato-head', $resolved.PodtatoChartDir,
            '-f', (Join-Path $repoRoot 'examples/podtato-head/values/common.yaml'),
            '-f', (Join-Path $repoRoot 'examples/podtato-head/profiles/resilient.yaml')
        ) -Quiet
        $probeMatches = ([regex]::Matches($pthRender, 'livenessProbe:')).Count
        Assert-Equal $probeMatches 6 'Patched Podtato-head chart must render livenessProbe on all 6 deployments'

        $kustomOut = Invoke-Native -File 'kubectl' -Arguments @('kustomize', (Join-Path $resolved.ChaosChartsDir 'generated-faults')) -Quiet
        $faultCount = ([regex]::Matches($kustomOut, 'kind: ChaosExperiment')).Count
        Assert-Equal $faultCount 53 'Kustomize render of upstream chaos-charts must yield 53 ChaosExperiment manifests'
        Assert-True ($kustomOut -notmatch 'litmuschaos\.docker\.scarf\.sh') 'Telemetry proxy registry rewritten to docker.io'

        # Second resolution reuses verified trees (digest check) without rebuilding
        $again = Resolve-PlatformDependencies -All
        Assert-Equal $again.PodtatoChartDir $resolved.PodtatoChartDir 'Stable prepared tree path'
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'vendor'))) 'vendor/ must still not exist after resolution'
    }

    # =========================================================================
    # 7. Prerequisite Detection & Non-Mutating Remediation (L01.5)
    # =========================================================================
    Run-Test -Category 'L01.5-Doctor' -Name 'Doctor detects missing prerequisite in isolated PATH and emits actionable remediation without installing' {
        $emptyBin = Join-Path $tempSandbox 'empty-bin'
        New-Item -ItemType Directory -Force -Path $emptyBin | Out-Null
        $pwshExe = (Get-Process -Id $PID).MainModule.FileName
        $labScript = Join-Path $repoRoot 'lab.ps1'

        $out = Invoke-Native -File $pwshExe -Arguments @('-NoProfile', '-File', $labScript, 'doctor', '-Instance', 'doc-missing-test') -EnvironmentOverrides @{
            PATH          = $emptyBin
            PCL_WORK_ROOT = (Join-Path $tempSandbox 'work-doc')
        } -AllowFail -Quiet

        Assert-True ($global:LabExit -ne 0) 'Doctor must exit non-zero when tools are missing'
        Assert-True ($out -match 'MISSING prerequisite' -and $out -match 'Remediation:') 'Doctor must output explicit remediation guidance'
    }

    Run-Test -Category 'L01.1-Kubeconfig' -Name 'Doctor never reads the global ~/.kube/config' {
        $def = (Get-Command Invoke-Doctor).Definition
        Assert-True ($def -notmatch '\.kube[/\\]config' -and $def -notmatch 'UserProfile') 'Invoke-Doctor must not reference the user kubeconfig'
        foreach ($f in @('scripts/lib.ps1', 'scripts/commands.ps1', 'scripts/runtime/minikube.ps1', 'scripts/dependencies.ps1', 'scripts/secrets.ps1')) {
            $txt = Get-Content -LiteralPath (Join-Path $repoRoot $f) -Raw
            Assert-True ($txt -notmatch "Join-Path[^\r\n]*'\.kube/config'") "$f must not build a path to the global kubeconfig"
        }
    }

} finally {
    $script:WorkRoot = $origWorkRoot
    $script:SharedCacheDir = $origCacheDir
    Remove-Item Env:PCL_WORK_ROOT -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tempSandbox -Recurse -Force -ErrorAction SilentlyContinue
}

# Evidence binding: the run is only attributable if the sources did not change while it executed
$sourceFingerprintEnd = Get-SourceFingerprint -SourceRoot $repoRoot
if (-not (Test-SourceFingerprintEqual -A $sourceFingerprintStart -B $sourceFingerprintEnd)) {
    $testResults.Add([pscustomobject]@{
        category = 'Evidence'
        name     = 'Source fingerprint unchanged during the run'
        status   = 'FAIL'
        ms       = 0
        detail   = "start=$($sourceFingerprintStart | ConvertTo-Json -Compress) end=$($sourceFingerprintEnd | ConvertTo-Json -Compress)"
    })
    Write-Host '[FAIL] [Evidence] Source fingerprint changed during the run' -ForegroundColor Red
}

$passed  = @($testResults | Where-Object { $_.status -eq 'PASS' }).Count
$failed  = @($testResults | Where-Object { $_.status -eq 'FAIL' }).Count
$skipped = @($testResults | Where-Object { $_.status -eq 'SKIP' }).Count
Write-Host ("`nRegression Suite Summary — Passed: {0} | Failed: {1} | Skipped: {2} | Total: {3}" -f $passed, $failed, $skipped, $testResults.Count) -ForegroundColor $(if ($failed -gt 0) { 'Red' } else { 'Green' })
Write-Host ("Source fingerprint: head={0} status={1} manifest={2}" -f $sourceFingerprintStart.head, $sourceFingerprintStart.statusSha256, $sourceFingerprintStart.manifestSha256)

if ($ReportPath) {
    $parent = Split-Path -Parent $ReportPath
    if ($parent) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    ([ordered]@{
        timestampUtc      = (Get-Date).ToUniversalTime().ToString('o')
        psVersion         = $PSVersionTable.PSVersion.ToString()
        os                = $PSVersionTable.OS
        sourceFingerprint = $sourceFingerprintStart
        sourceFingerprintEnd = $sourceFingerprintEnd
        passed            = $passed
        failed            = $failed
        skipped           = $skipped
        total             = $testResults.Count
        results           = $testResults.ToArray()
    } | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $ReportPath -Encoding utf8NoBOM
}

if ($failed -gt 0) {
    exit 1
}
