#Requires -Version 7.0
<#
.SYNOPSIS
  Private Cloud Lab — PowerShell 7 Lifecycle CLI (Windows & Linux).
.DESCRIPTION
  Manages isolated local Kubernetes & GitOps platform instances (Minikube + Calico + git-source + Argo CD),
  with optional capability modules (e.g., LitmusChaos) and disabled-by-default example packs (e.g., Podtato-head).
  Guarantees:
    - Explicit instance identity (-Instance / PCL_INSTANCE) isolating profile, kubeconfig, ports, PIDs, and state.
    - Zero implicit Git commits, staging (`git add -A`), history rewrites, or pushes to external remotes.
    - Upstream version-locked dependency retrieval with SHA-256 verification (no repository vendor/ directory).
    - Strict secret lifecycle protection (never silently regenerates or overwrites persistent service credentials).
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Command = 'help',
    [Parameter(Position = 1, ValueFromRemainingArguments = $true)][string[]]$Rest,
    [string]$Instance,
    [int]$PortOffset = 0,
    [string]$Revision = 'HEAD',
    [string]$ConfirmInstance,
    [switch]$IncludeWorkingTree,
    [switch]$Publish,
    [switch]$Chaos,
    [switch]$All
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts/lib.ps1')
. (Join-Path $PSScriptRoot 'scripts/runtime/minikube.ps1')
. (Join-Path $PSScriptRoot 'scripts/secrets.ps1')
. (Join-Path $PSScriptRoot 'scripts/dependencies.ps1')
. (Join-Path $PSScriptRoot 'scripts/commands.ps1')

function Show-Help {
@"
Private Cloud Lab CLI (PowerShell 7+)

Usage:
  pwsh ./lab.ps1 <command> [-Instance <name>] [-PortOffset <n>] [options]

Core Platform Commands:
  doctor                        Validate host prerequisites, versions, ports, and instance isolation
  deps [-All]                   Download and verify version-locked upstream dependencies into .work/cache/
  install [-Revision <rev>]     Bootstrap minimal platform (Minikube + Calico + git-source + Argo CD)
          [-IncludeWorkingTree]   (optional: publish isolated snapshot including uncommitted dev files)
  start | stop                  Start or stop the instance without losing persistent volumes
  status                        Display cluster nodes, enabled modules/examples, and Argo CD status
  publish [-Revision <rev>]     Publish isolated source snapshot to internal git-source only (never touches Git index/origin)
  sync [-Publish]               Trigger Argo CD hard reconciliation (optionally publishing internal snapshot first)
  verify [-Chaos]               Run platform verification suite (reports PASS / FAIL / SKIP separately)
  argocd                        Open local port-forward to Argo CD UI (127.0.0.1:<ArgoCdPort>)
  destroy [-ConfirmInstance <n>] Destroy the laboratory instance after validating ownership

Modularity Commands:
  module list                   List optional platform capability modules and activation state
  module enable|disable <name>  Enable or disable an optional capability module (e.g., litmus)
  example list                  List optional example workload packs and activation state
  example enable|disable <name> Enable or disable an example pack (e.g., podtato-head; requires litmus)
  example profile podtato-head <fragile|resilient>

Optional Module / Example Access (when enabled):
  portal                        Open local port-forward to Litmus ChaosCenter (requires 'litmus' module)
  app                           Open local port-forward to Podtato-head UI (requires 'podtato-head' example)
  registry                      Open loopback port-forward to the local OCI registry (requires 'registry' module)
  gateway                       Open loopback port-forward to the shared Gateway (requires 'gateway' module)
  grafana                       Open local Grafana port-forward (observability module)
"@ | Write-Host
}

try {
    $cmd = $Command.ToLowerInvariant()
    if ($cmd -in @('help', '-h', '--help', '/?')) {
        Show-Help
        exit 0
    }

    [void](Initialize-LabContext -Instance $Instance -PortOffset $PortOffset)

    switch ($cmd) {
        'doctor'  { Invoke-Doctor }
        'deps'    { [void](Invoke-Deps -All:$All) }
        'install' { Invoke-Install -Revision $Revision -IncludeWorkingTree:$IncludeWorkingTree }
        'start'   { Invoke-Start }
        'stop'    { Invoke-Stop }
        'status'  { Invoke-Status }
        'publish' { [void](Invoke-Publish -Revision $Revision -IncludeWorkingTree:$IncludeWorkingTree) }
        'sync'    { Invoke-Sync -Publish:$Publish -Revision $Revision -IncludeWorkingTree:$IncludeWorkingTree }
        'verify'  { Invoke-Verify -Chaos:$Chaos }
        'argocd'  { Show-Access -Target 'argocd' }
        'portal'  { Show-Access -Target 'portal' }
        'app'     { Show-Access -Target 'app' }
        'registry' { Show-Access -Target 'registry' }
        'gateway' { Show-Access -Target 'gateway' }
        'grafana' { Show-Access -Target 'grafana' }
        'module'  { Invoke-ModuleCommand -ArgsList $Rest }
        'example' { Invoke-ExampleCommand -ArgsList $Rest }
        'destroy' { Invoke-Destroy -ConfirmInstance $ConfirmInstance }
        default   { Stop-Lab "Unknown command '$Command'. Run 'pwsh ./lab.ps1 help' for usage." }
    }
} catch {
    if (-not $_.Exception.Message) {
        Write-Error $_
    }
    exit 1
}
