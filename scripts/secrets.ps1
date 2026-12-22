#Requires -Version 7.0
# Private Cloud Lab — Secret Lifecycle Safety Module (L01.6)
# Enforces strict credential lifecycle guarantees:
#  1. Secrets are generated ONLY for new installations where neither cluster Secret nor persistent PVCs exist.
#  2. Existing cluster Secrets are NEVER silently regenerated or overwritten.
#  3. Drift between local secret backup and deployed Kubernetes Secret fails safely.
#  4. Missing local secret backup when persistent PVCs exist fails safely requiring human recovery.
#  5. Secret values never appear in Git, CLI arguments, command output, verification reports, or logs.
#  6. Local secret files have restricted filesystem permissions (ACL on Windows, 0600 on Linux).

function New-RandomSecret {
    param(
        [ValidateRange(12, 128)][int]$Length = 24,
        [switch]$LitmusPolicy
    )
    $chars = ((48..57) + (65..90) + (97..122)) | ForEach-Object { [char]$_ }
    $bytes = [byte[]]::new($Length)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    $raw = -join ($bytes | ForEach-Object { $chars[$_ % $chars.Count] })
    if ($LitmusPolicy) {
        # ChaosCenter password policy: 8-16 chars, 1 upper, 1 lower, 1 digit, 1 special
        return ('Lb' + $raw.Substring(0, 9) + '!7')
    }
    return $raw
}

function Protect-SecretPath {
    param(
        [Parameter(Mandatory)][string]$LiteralPath,
        [switch]$IsDirectory
    )
    if (-not (Test-Path -LiteralPath $LiteralPath)) { return }
    if ($IsWindows) {
        $sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $grantSpec = if ($IsDirectory) { "*${sid}:(OI)(CI)(F)" } else { "*${sid}:(R,W)" }
        [void](Invoke-Native -File 'icacls' -Arguments @($LiteralPath, '/inheritance:r', '/grant:r', $grantSpec) -Quiet)
    } else {
        $mode = if ($IsDirectory) { '700' } else { '600' }
        [void](Invoke-Native -File 'chmod' -Arguments @($mode, $LiteralPath) -Quiet)
    }
}

function Test-SecretFileRestricted {
    param([Parameter(Mandatory)][string]$LiteralPath)
    if (-not (Test-Path -LiteralPath $LiteralPath)) { return $false }
    if ($IsWindows) {
        $acl = Get-Acl -LiteralPath $LiteralPath
        if (-not $acl.AreAccessRulesProtected) { return $false }
        $currentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        foreach ($rule in $acl.Access) {
            $ruleSid = try { $rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value } catch { '' }
            if ($ruleSid -and $ruleSid -cne $currentSid) {
                return $false
            }
        }
        return $true
    } else {
        $stat = (Invoke-Native -File 'stat' -Arguments @('-c', '%a', $LiteralPath) -AllowFail -Quiet).Trim()
        return ($stat -eq '600')
    }
}

function Get-LocalSecretStorePath {
    param([Parameter(Mandatory)][string]$Scope)
    $null = Get-LabConfig
    return (Join-Path $script:InstanceSecretsDir "$Scope.secrets.json")
}

function Read-LocalSecretStore {
    param([Parameter(Mandatory)][string]$Scope)
    $file = Get-LocalSecretStorePath -Scope $Scope
    if (-not (Test-Path -LiteralPath $file)) { return $null }
    return (Get-Content -LiteralPath $file -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable)
}

function Write-LocalSecretStore {
    param(
        [Parameter(Mandatory)][string]$Scope,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Values
    )
    $null = Get-LabConfig
    New-Item -ItemType Directory -Force -Path $script:InstanceSecretsDir | Out-Null
    Protect-SecretPath -LiteralPath $script:InstanceSecretsDir -IsDirectory
    $file = Get-LocalSecretStorePath -Scope $Scope
    $Values | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $file -Encoding utf8NoBOM
    Protect-SecretPath -LiteralPath $file
    return $file
}

function Evaluate-SecretLifecycleDecision {
    <#
    .SYNOPSIS
      Pure deterministic decision engine for secret lifecycle safety (unit-testable offline and used live).
    #>
    param(
        [hashtable]$LocalValues,
        [hashtable]$ClusterDecodedValues,
        [string[]]$RequiredKeys,
        [bool]$HasExistingPvcs = $false
    )
    $hasLocal   = ($null -ne $LocalValues -and $LocalValues.Count -gt 0)
    $hasCluster = ($null -ne $ClusterDecodedValues -and $ClusterDecodedValues.Count -gt 0)

    if ($hasLocal) {
        foreach ($k in $RequiredKeys) {
            if (-not $LocalValues.ContainsKey($k) -or [string]::IsNullOrEmpty([string]$LocalValues[$k])) {
                return [pscustomobject]@{
                    Action = 'Fail'
                    Reason = "Local secret store is missing required key '$k'. Restore intact secret backup before proceeding."
                }
            }
        }
    }

    if ($hasLocal -and $hasCluster) {
        foreach ($k in $RequiredKeys) {
            $clusterVal = if ($ClusterDecodedValues.ContainsKey($k)) { [string]$ClusterDecodedValues[$k] } else { $null }
            if ($clusterVal -cne [string]$LocalValues[$k]) {
                return [pscustomobject]@{
                    Action = 'Fail'
                    Reason = "Secret drift detected on key '$k': local secret store differs from deployed Kubernetes Secret. Refusing to overwrite credentials."
                }
            }
        }
        return [pscustomobject]@{
            Action = 'NoOp'
            Reason = 'Local and cluster secrets match.'
        }
    }

    if (-not $hasLocal -and $hasCluster) {
        return [pscustomobject]@{
            Action = 'Fail'
            Reason = 'Deployed Kubernetes Secret already exists in cluster, but local secret store is missing. Refusing to regenerate or overwrite existing credentials.'
        }
    }

    if (-not $hasCluster -and $HasExistingPvcs) {
        return [pscustomobject]@{
            Action = 'Fail'
            Reason = 'Existing PersistentVolumeClaim(s) detected without deployed Kubernetes Secret. Refusing automatic secret creation to prevent credential/data mismatch; human recovery required.'
        }
    }

    if ($hasLocal -and -not $hasCluster) {
        return [pscustomobject]@{
            Action = 'CreateClusterSecretFromLocal'
            Reason = 'Using existing local secret store for fresh cluster resource.'
        }
    }

    return [pscustomobject]@{
        Action = 'GenerateAndCreate'
        Reason = 'Fresh installation with no existing secret or persistent volumes.'
    }
}

function Ensure-ManagedKubernetesSecret {
    param(
        [Parameter(Mandatory)][string]$Scope,
        [Parameter(Mandatory)][string]$Namespace,
        [Parameter(Mandatory)][string]$SecretName,
        [Parameter(Mandatory)][hashtable]$KeyGenerators
    )
    $requiredKeys = @($KeyGenerators.Keys | Sort-Object)

    # Ensure namespace exists only when creating fresh resources; inspect non-destructively first
    $nsExists = -not [string]::IsNullOrWhiteSpace((Invoke-Kubectl -Arguments @('get', 'namespace', $Namespace, '--ignore-not-found', '-o', 'name') -Quiet))
    $clusterDecoded = $null
    $hasPvcs = $false

    if ($nsExists) {
        $secRaw = Invoke-Kubectl -Arguments @('-n', $Namespace, 'get', 'secret', $SecretName, '--ignore-not-found', '-o', 'json') -Quiet
        if (-not [string]::IsNullOrWhiteSpace($secRaw)) {
            $secObj = $secRaw | ConvertFrom-Json
            $clusterDecoded = @{}
            if ($secObj.data) {
                foreach ($p in $secObj.data.PSObject.Properties) {
                    $clusterDecoded[$p.Name] = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$p.Value))
                }
            }
        }
        $pvcRaw = Invoke-Kubectl -Arguments @('-n', $Namespace, 'get', 'pvc', '-o', 'name') -Quiet
        $hasPvcs = -not [string]::IsNullOrWhiteSpace($pvcRaw)
    }

    $fullLocal = Read-LocalSecretStore -Scope $Scope
    $localSubset = $null
    if ($fullLocal -and $fullLocal.ContainsKey($SecretName)) {
        $localSubset = @{}
        foreach ($kv in $fullLocal[$SecretName].GetEnumerator()) {
            $localSubset[[string]$kv.Key] = [string]$kv.Value
        }
    }

    $decision = Evaluate-SecretLifecycleDecision `
        -LocalValues $localSubset `
        -ClusterDecodedValues $clusterDecoded `
        -RequiredKeys $requiredKeys `
        -HasExistingPvcs $hasPvcs

    switch ($decision.Action) {
        'Fail' {
            Stop-Lab "Secret safety check failed for '$Namespace/$SecretName': $($decision.Reason)"
        }
        'NoOp' {
            Write-Log "Verified Kubernetes Secret '$Namespace/$SecretName' matches local instance store (no mutation)." 'OK'
            return
        }
        'GenerateAndCreate' {
            if (-not $fullLocal) { $fullLocal = [ordered]@{} }
            $generated = [ordered]@{}
            foreach ($k in $requiredKeys) {
                $generated[$k] = [string](& $KeyGenerators[$k])
            }
            $fullLocal[$SecretName] = $generated
            [void](Write-LocalSecretStore -Scope $Scope -Values $fullLocal)
            $localSubset = $generated
            Write-Log "Generated new local credentials for '$Namespace/$SecretName' in protected instance secret store." 'OK'
        }
        'CreateClusterSecretFromLocal' {
            Write-Log "Applying pre-initialized local credentials for fresh cluster Secret '$Namespace/$SecretName'."
        }
    }

    if (-not $nsExists) {
        $nsManifest = (@{
            apiVersion = 'v1'
            kind       = 'Namespace'
            metadata   = @{ name = $Namespace }
        } | ConvertTo-Json -Depth 4)
        [void](Invoke-Kubectl -Arguments @('apply', '-f', '-') -StandardInput $nsManifest -Quiet)
    }

    $b64Data = [ordered]@{}
    foreach ($k in $requiredKeys) {
        $b64Data[$k] = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$localSubset[$k]))
    }
    $secretManifest = [ordered]@{
        apiVersion = 'v1'
        kind       = 'Secret'
        metadata   = [ordered]@{
            name      = $SecretName
            namespace = $Namespace
            labels    = [ordered]@{
                'app.kubernetes.io/managed-by'  = 'private-cloud-lab'
                'private-cloud-lab.io/instance' = $script:InstanceName
            }
        }
        type = 'Opaque'
        data = $b64Data
    } | ConvertTo-Json -Depth 6

    # Use `create -f -` (never `apply` overwrite!) over stdin with -Quiet so secret material never touches argv or logs
    [void](Invoke-Kubectl -Arguments @('create', '-f', '-') -StandardInput $secretManifest -Quiet)
    Write-Log "Created Kubernetes Secret '$Namespace/$SecretName' safely (values omitted from output and logs)." 'OK'
}

function Sync-ArgoAdminSecretReference {
    <#
    .SYNOPSIS
      Synchronizes Argo CD's initial admin credential to a protected local secret file without printing the secret.
      Detects unexpected credential replacement across runs.
    #>
    $secRaw = Invoke-Kubectl -Arguments @('-n', 'argocd', 'get', 'secret', 'argocd-initial-admin-secret', '--ignore-not-found', '-o', 'json') -Quiet
    if ([string]::IsNullOrWhiteSpace($secRaw)) {
        return $null
    }
    $secObj = $secRaw | ConvertFrom-Json
    $pw = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$secObj.data.password))

    $existing = Read-LocalSecretStore -Scope 'argocd'
    if ($existing -and $existing.ContainsKey('argocd-initial-admin-secret')) {
        $savedPw = [string]$existing['argocd-initial-admin-secret']['password']
        if ($savedPw -cne $pw) {
            Stop-Lab "Secret drift detected for 'argocd/argocd-initial-admin-secret': cluster credential differs from local instance secret store."
        }
    } else {
        $store = [ordered]@{
            'argocd-initial-admin-secret' = [ordered]@{
                username = 'admin'
                password = $pw
            }
        }
        [void](Write-LocalSecretStore -Scope 'argocd' -Values $store)
    }
    return (Get-LocalSecretStorePath -Scope 'argocd')
}

function Ensure-LitmusModuleSecrets {
    # Shared passwords across the 3 Litmus secrets must remain mutually consistent when freshly generated
    $existing = Read-LocalSecretStore -Scope 'litmus'
    $sharedInitial = if ($existing -and $existing['litmus-admin-secret']) {
        [string]$existing['litmus-admin-secret']['ADMIN_PASSWORD']
    } else {
        (New-RandomSecret -Length 20) + 'Aa1'
    }
    $sharedFinal = if ($existing -and $existing['litmus-lab-credentials']) {
        [string]$existing['litmus-lab-credentials']['LITMUS_PASSWORD']
    } else {
        New-RandomSecret -Length 12 -LitmusPolicy
    }
    $sharedMongoRoot = if ($existing -and $existing['litmus-mongodb-auth']) {
        [string]$existing['litmus-mongodb-auth']['mongodb-root-password']
    } else {
        New-RandomSecret -Length 24
    }
    $sharedMongoRs = if ($existing -and $existing['litmus-mongodb-auth']) {
        [string]$existing['litmus-mongodb-auth']['mongodb-replica-set-key']
    } else {
        New-RandomSecret -Length 40
    }

    Ensure-ManagedKubernetesSecret -Scope 'litmus' -Namespace 'litmus' -SecretName 'litmus-admin-secret' -KeyGenerators @{
        'ADMIN_USERNAME' = { 'admin' }
        'ADMIN_PASSWORD' = { $sharedInitial }
    }
    Ensure-ManagedKubernetesSecret -Scope 'litmus' -Namespace 'litmus' -SecretName 'litmus-lab-credentials' -KeyGenerators @{
        'LITMUS_USERNAME' = { 'admin' }
        'LITMUS_PASSWORD' = { $sharedFinal }
    }
    Ensure-ManagedKubernetesSecret -Scope 'litmus' -Namespace 'litmus' -SecretName 'litmus-mongodb-auth' -KeyGenerators @{
        'mongodb-root-password'    = { $sharedMongoRoot }
        'mongodb-passwords'        = { $sharedMongoRoot }
        'mongodb-metrics-password' = { $sharedMongoRoot }
        'mongodb-replica-set-key'  = { $sharedMongoRs }
    }
}

function Ensure-PostgresModuleSecrets {
    # J1 PostgreSQL module (ADR-0021): admin + per-configuration role credentials, generated once by the secret
    # lifecycle engine. Students only reference j1-config-a/pcl-postgres-a and j1-config-b/pcl-postgres-b via
    # secretKeyRef; values never appear in Git, logs, or CLI output.
    $existing = Read-LocalSecretStore -Scope 'postgres'
    $pick = {
        param([string]$Secret, [string]$Key, [int]$Length)
        if ($existing -and $existing[$Secret] -and $existing[$Secret][$Key]) { return [string]$existing[$Secret][$Key] }
        return (New-RandomSecret -Length $Length)
    }
    $adminPw = & $pick 'pcl-postgres-admin' 'POSTGRES_PASSWORD' 32
    $pwA = & $pick 'pcl-postgres-roles' 'APP_A_PASSWORD' 32
    $pwB = & $pick 'pcl-postgres-roles' 'APP_B_PASSWORD' 32
    $pgHost = 'postgres.pcl-postgres.svc.cluster.local'

    Ensure-ManagedKubernetesSecret -Scope 'postgres' -Namespace 'pcl-postgres' -SecretName 'pcl-postgres-admin' -KeyGenerators @{
        'POSTGRES_PASSWORD' = { $adminPw }
    }
    Ensure-ManagedKubernetesSecret -Scope 'postgres' -Namespace 'pcl-postgres' -SecretName 'pcl-postgres-roles' -KeyGenerators @{
        'APP_A_PASSWORD' = { $pwA }
        'APP_B_PASSWORD' = { $pwB }
    }
    foreach ($cfg in @(@{ Ns = 'j1-config-a'; Name = 'pcl-postgres-a'; Db = 'app_a'; Pw = $pwA }, @{ Ns = 'j1-config-b'; Name = 'pcl-postgres-b'; Db = 'app_b'; Pw = $pwB })) {
        $c = $cfg
        Ensure-ManagedKubernetesSecret -Scope 'postgres' -Namespace $c.Ns -SecretName $c.Name -KeyGenerators @{
            'PGHOST'     = { $pgHost }
            'PGPORT'     = { '5432' }
            'PGDATABASE' = { $c.Db }
            'PGUSER'     = { $c.Db }
            'PGPASSWORD' = { $c.Pw }
        }
    }
}
