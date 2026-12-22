# Third-Party Notices and Attribution

Private Cloud Lab does not vendor third-party Helm charts, CNI manifests, or chaos experiment catalogs inside the Git repository. Required upstream artifacts are retrieved on demand at runtime from their official upstream releases and verified by SHA-256 checksum as declared in `dependencies.lock.json`.

This notice documents the licenses, upstream origins, and project-owned patches/configurations interacting with third-party software.

## 1. Core Platform Dependencies

| Component | Version | Upstream Source | License | Obligations & Notes |
|---|---|---|---|---|
| **Project Calico** | `v3.31.7` | `https://github.com/projectcalico/calico` | Apache-2.0 | Downloaded on demand to `.work/cache/dependencies/`; no local modifications to upstream manifest. |
| **Argo CD (`argo-cd` Helm chart)** | Chart `10.20.4` / App `v3.6.4` | `https://github.com/argoproj/argo-helm` | Apache-2.0 | Downloaded on demand to `.work/cache/dependencies/`; configured via `platform/argocd/values.yaml`. |
| **Redis (bundled by Argo CD)** | `8.6.4-alpine` | `ecr-public.aws.com/docker/library/redis` | RSALv2 / SSPLv1 / AGPL-3.0-only | Consumed unmodified as an internal cache inside local Argo CD deployments; never redistributed or offered as a managed commercial service. |
| **Alpine Git (`git-source`)** | `2.47.2` | `https://hub.docker.com/r/alpine/git` | MIT (Dockerfile) / GPL-2.0-only (`git`) | Consumed unmodified as a container image for local read-only GitOps transport. |
| **git / git-daemon (dedicated `git-source` image)** | `2.49.1-r0` on `alpine:3.22@sha256:49340b34…` | Alpine Linux packages | GPL-2.0-only (`git`), MIT (Alpine base) | Built locally from `bootstrap/git-source/image/` (ADR-0017 amendment 2); never redistributed. |

## 2. Optional Capability Modules (Disabled by Default)

| Component | Version | Upstream Source | License | Obligations & Notes |
|---|---|---|---|---|
| **LitmusChaos Helm Charts (`litmus`, `litmus-agent`)** | `3.30.0` / `3.30.1` | `https://github.com/litmuschaos/litmus-helm` (`b8135ef09e9c033182f331cd40028d71dd7f54b0`) | Apache-2.0 | Retrieved only when `litmus` module is enabled. Transitive MongoDB `8.0.13` image is governed by **SSPL-1.0** (acceptable for local single-user workstation execution; must not be offered as a hosted SaaS). |
| **LitmusChaos Fault Catalog (`chaos-charts`)** | `3.30.0` | `https://github.com/litmuschaos/chaos-charts` (`3d485c7854aeabcf136118ff54b78434a1a14099`) | Apache-2.0 | Retrieved only when `litmus` module is enabled. Telemetry proxy prefix `litmuschaos.docker.scarf.sh/` is rewritten to `docker.io/` in ephemeral runtime staging. |

### J1 capability modules (`registry`, `gateway`, `postgres`, disabled by default)

| Component | Version | Upstream Source | License | Obligations & Notes |
|---|---|---|---|---|
| **CNCF Distribution (`registry`)** | `3.1.4@sha256:5899cc96…` | `https://hub.docker.com/_/registry` | Apache-2.0 | Consumed unmodified (ADR-0019). |
| **socat (`alpine/socat`, registry push relay)** | `1.8.1.3@sha256:9377a8c0…` | `https://hub.docker.com/r/alpine/socat` | GPL-2.0 (socat) | Consumed unmodified as a local per-instance relay container; never redistributed (ADR-0019). |
| **Kubernetes Gateway API CRDs** | `v1.7.1` (`standard-install.yaml`, sha256 `cf9ea2a1…`) | `https://github.com/kubernetes-sigs/gateway-api` | Apache-2.0 | Downloaded on demand and verified (ADR-0020). |
| **Traefik Proxy** | `v3.8.3@sha256:06107e29…` | `https://hub.docker.com/_/traefik` | MIT | Consumed unmodified as the shared Gateway API implementation (ADR-0020). |
| **PostgreSQL** | `17.12-alpine3.25@sha256:84962f84…` | `https://hub.docker.com/_/postgres` | PostgreSQL License | Consumed unmodified (ADR-0021). |

## 3. Optional Example Packs (Disabled by Default)

| Component | Version | Upstream Source | License | Obligations & Notes |
|---|---|---|---|---|
| **CNCF Podtato-head (`podtato-head` chart)** | `0.2.7` | `https://github.com/podtato-head/podtato-head` (`300ef723d49b950b21ddfc9f523bf547d9424c6c`) | Apache-2.0 | Retrieved only when `podtato-head` example pack is enabled. Project-owned unified diff `examples/podtato-head/patches/podtato-head-probes.patch` (Apache-2.0 compatible modification notice) is applied in untracked runtime staging to expose configurable liveness/readiness probes. |

## 4. Archived Non-Platform Sources (`archive/n8n-poc/`)

`archive/n8n-poc/` preserves historical sources for an external PoC pending extraction to a dedicated repository. It is **excluded** from Private Cloud Lab distribution, internal GitOps bundles, and deployment graphs. Note that `n8nio/n8n` is governed by the non-OSI **Sustainable Use License (SUL)**, whereas `pgvector/pgvector` and PostgreSQL 17 use the permissive **PostgreSQL License**.

## OBS-01 optional container images
Unmodified upstream images, pulled at deployment by digest (dependencies.lock.json, module:observability).
Grafana, Loki, Mimir and Tempo are AGPL-3.0 projects. Source and license files:
https://github.com/grafana/grafana, https://github.com/grafana/loki,
https://github.com/grafana/mimir, https://github.com/grafana/tempo.
OpenTelemetry Collector Contrib is Apache-2.0 (https://github.com/open-telemetry/opentelemetry-collector-contrib).
No upstream charts or binaries are redistributed.
