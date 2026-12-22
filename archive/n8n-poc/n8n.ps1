# Independent PoC bootstrap. PowerShell 5.1+; never uses the default kubeconfig.
[CmdletBinding()]
param(
    [Parameter(Position=0)]
    [ValidateSet('install','status','verify','open')]
    [string]$Command = 'status'
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'scripts/lib.ps1')

function Initialize-N8nSecrets {
    $file = Join-Path $WorkDir 'n8n-secrets.json'
    $keys = @('POSTGRES_PASSWORD','N8N_DB_PASSWORD','RAG_DB_PASSWORD','N8N_ENCRYPTION_KEY')
    $existing = Invoke-Kubectl @('-n','n8n','get','secret','n8n-runtime','--ignore-not-found','-o','json') -Quiet
    if (Test-Path $file) {
        $s = Get-Content $file -Raw | ConvertFrom-Json
    } elseif ($existing) {
        Stop-Lab 'Secret n8n-runtime exists but local backup is missing. Restore the backup; no rotation attempted.'
    } else {
        $pvcs = Invoke-Kubectl @('-n','n8n','get','pvc','-o','name') -Quiet
        if ($pvcs) { Stop-Lab 'Existing PVCs without secrets. Restore the backup before proceeding.' }
        $s = [ordered]@{}
        foreach ($key in $keys) { $s[$key] = New-RandomSecret 48 }
        New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
        $s | ConvertTo-Json | Set-Content -Path $file -Encoding UTF8
        $s = Get-Content $file -Raw | ConvertFrom-Json
    }
    $data = @{}
    foreach ($key in $keys) {
        if (-not $s.$key) { Stop-Lab "Missing key in local n8n secret backup: $key" }
        $data[$key] = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$s.$key))
    }
    if ($existing) {
        $remote = $existing | ConvertFrom-Json
        foreach ($key in $keys) {
            if ($remote.data.$key -cne $data[$key]) { Stop-Lab 'Local and cluster n8n secrets differ. No secret changed.' }
        }
        return
    }
    $obj = @{apiVersion='v1';kind='Secret';metadata=@{name='n8n-runtime';namespace='n8n'};type='Opaque';data=$data}
    $obj | ConvertTo-Json -Depth 5 -Compress | & kubectl --kubeconfig $Kubeconfig --context $ProfileName create -f -
    if ($LASTEXITCODE -ne 0) { Stop-Lab 'Failed to create n8n-runtime.' }
}

function Install-N8n {
    Invoke-Kubectl @('-n','argocd','get','deployment','argocd-repo-server') -Quiet | Out-Null
    Invoke-Kubectl @('-n','git-source','exec','deploy/git-source','--','git','-C','/data/chaos-lab.git','cat-file','-e','main:apps/n8n/kustomization.yaml') -Quiet | Out-Null
    $ns = Invoke-Kubectl @('get','namespace','n8n','--ignore-not-found','-o','name') -Quiet
    if (-not $ns) { Invoke-Kubectl @('create','namespace','n8n') | Out-Null }
    Initialize-N8nSecrets
    Invoke-Kubectl @('apply','-f',(Join-Path $Root 'gitops/n8n/bootstrap.yaml')) | Out-Null
    Write-Host 'Argo CD application n8n-poc registered. Check .\n8n.ps1 status.'
}

function Verify-N8n {
    Invoke-Kubectl @('-n','n8n','rollout','status','statefulset/postgres','--timeout=300s') | Write-Host
    Invoke-Kubectl @('-n','n8n','rollout','status','deployment/n8n','--timeout=480s') | Write-Host
    $ext = Invoke-Kubectl @('-n','n8n','exec','statefulset/postgres','--','psql','-X','-U','postgres','-d','rag','-At','-v','ON_ERROR_STOP=1','-c',"SELECT extversion FROM pg_extension WHERE extname='vector';") -Quiet
    if (-not $ext.Trim()) { Stop-Lab 'pgvector extension not installed in rag database.' }
    Write-Host "pgvector extension: $ext"
    Start-PortForward -Name 'n8n' -Namespace 'n8n' -Service 'n8n' -LocalPort 5678 -RemotePort 5678
    $r = Invoke-WebRequest -UseBasicParsing -Uri 'http://localhost:5678/healthz/readiness' -TimeoutSec 15
    if ($r.StatusCode -ne 200) { Stop-Lab 'n8n readiness failed.' }
    Write-Host 'n8n readiness HTTP 200. Open http://localhost:5678/'
}

Assert-LabContext
switch ($Command) {
    'install' { Install-N8n }
    'status' {
        Invoke-Kubectl @('-n','argocd','get','application','n8n-poc') | Write-Host
        Invoke-Kubectl @('-n','n8n','get','pods,svc,pvc') | Write-Host
    }
    'verify' { Verify-N8n }
    'open' {
        Start-PortForward -Name 'n8n' -Namespace 'n8n' -Service 'n8n' -LocalPort 5678 -RemotePort 5678
        Write-Host 'n8n: http://localhost:5678/'
    }
}
