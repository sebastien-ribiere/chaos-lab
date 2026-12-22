# OBS-01 — Local observability (experimental)

Run from the repository root on this revision. Use a fresh isolated instance.
8192 MB is a trial allocation. RAM on 16 GB laptops remains unqualified.

```powershell
$env:PCL_MEMORY_MB = '8192'
pwsh ./lab.ps1 module enable observability -Instance obs01
pwsh ./lab.ps1 install -Instance obs01 -PortOffset 100
pwsh ./lab.ps1 grafana -Instance obs01 -PortOffset 100
pwsh ./tests/observability.ps1 -Instance obs01 -PortOffset 100
```

For an existing adequately sized instance use sync -Publish after enabling.
Grafana runs at http://127.0.0.1:3100 with the example offset. Use admin and
grafana-admin.password from the protected per-instance observability.secrets.json.
Do not paste credentials into reports. Only label trusted workload namespaces
pcl-otlp=enabled. Send OTLP HTTP to http://otel.pcl-observability.svc:4318
or gRPC to otel.pcl-observability.svc:4317. No TLS or tenant isolation.
Only backend process metrics are scraped. Applications must send their own signals.
GuildOps instrumentation is out of scope.

The smoke test checks backend responses and Grafana health. In Explore select
Loki and query {service_name="obs-smoke"}. Follow TraceID to Tempo and check
the obs-test span. In Mimir query pcl_smoke. Repeat after stop/start and
check the earlier trace within retention. Retention targets 24h, deletion is
asynchronous. Monitor PVC usage. Restart workloads after config changes.
Disabling stops inclusion in new snapshots. Do not assume it prunes live
resources or PVCs. Use an isolated disposable instance.

Before release compare core alone and core plus OBS on the same host and RAM
allocation. Sample pod and node working sets every 15s over 10 min idle and
10 min representative load, recording host free memory, peak, restarts,
evictions and dropped signals. Require no OOM or missing signals. Repeat on
Linux and Windows with J1 regression and a clean minimal installation.
