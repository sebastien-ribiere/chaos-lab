#Requires -Version 7.0
param([string]$Instance = 'pcl', [int]$PortOffset = 0)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../scripts/lib.ps1')
[void](Initialize-LabContext -Instance $Instance -PortOffset $PortOffset)
Assert-LabContext
if ((Get-ActivationState).enabledModules -notcontains 'observability') { throw 'Module disabled' }
$opened = @()
$urls = @{}
try {
    foreach ($pair in @{otel=4318;mimir=9009;loki=3100;tempo=3200;grafana=3000}.GetEnumerator()) {
        $name = "obs-test-$($pair.Key)-$PID"
        $local = 14000 + $pair.Value + $PortOffset
        Start-PortForward -Name $name -Namespace pcl-observability -Service $pair.Key -LocalPort $local -RemotePort $pair.Value
        $opened += $name
        $urls[$pair.Key] = "http://127.0.0.1:$local"
    }
    $id = [guid]::NewGuid().ToString('N')
    $span = $id.Substring(0,16)
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() * 1000000
    $resource = @{attributes=@(@{key='service.name';value=@{stringValue='obs-smoke'}})}
    $payloads = @{
        logs = @{resourceLogs=@(@{resource=$resource;scopeLogs=@(@{logRecords=@(@{timeUnixNano="$now";traceId=$id;spanId=$span;body=@{stringValue="obs-$id"}})})})}
        traces = @{resourceSpans=@(@{resource=$resource;scopeSpans=@(@{spans=@(@{name='obs-test';traceId=$id;spanId=$span;startTimeUnixNano="$($now-1000000)";endTimeUnixNano="$now"})})})}
        metrics = @{resourceMetrics=@(@{resource=$resource;scopeMetrics=@(@{metrics=@(@{name='pcl_smoke';gauge=@{dataPoints=@(@{timeUnixNano="$now";asDouble=1;attributes=@(@{key='run';value=@{stringValue=$id}})})}})})})}
    }
    foreach ($signal in $payloads.Keys) {
        $body = ConvertTo-Json $payloads[$signal] -Depth 20 -Compress
        $null = Invoke-RestMethod "$($urls.otel)/v1/$signal" -Method Post -ContentType application/json -Body $body -TimeoutSec 5
    }
    $metric = [uri]::EscapeDataString('pcl_smoke{run="' + $id + '"}')
    $log = [uri]::EscapeDataString('{service_name="obs-smoke"} |= "obs-' + $id + '"')
    $pending = @{
        grafana = "$($urls.grafana)/api/health"
        mimir = "$($urls.mimir)/prometheus/api/v1/query?query=$metric"
        loki = "$($urls.loki)/loki/api/v1/query_range?query=$log"
        tempo = "$($urls.tempo)/api/traces/$id"
    }
    $deadline = [DateTime]::UtcNow.AddSeconds(90)
    while ($pending.Count -and [DateTime]::UtcNow -lt $deadline) {
        Start-Sleep -Seconds 3
        foreach ($backend in @($pending.Keys)) {
            try {
                $r = Invoke-RestMethod $pending[$backend] -Headers @{Accept='application/json'} -TimeoutSec 4
                $ok = switch ($backend) {
                    grafana { $r.database -eq 'ok' }
                    tempo { $r.batches.Count -gt 0 }
                    default { $r.data.result.Count -gt 0 }
                }
                if ($ok) { $pending.Remove($backend) }
            } catch { Write-Verbose $_.Exception.Message }
        }
    }
    if ($pending.Count) { throw "Missing evidence for $($pending.Keys -join ', '), trace $id" }
    Write-Host "PASS Grafana health and three signals. Trace $id"
} finally {
    foreach ($name in $opened) { Stop-PortForward -Name $name }
}
