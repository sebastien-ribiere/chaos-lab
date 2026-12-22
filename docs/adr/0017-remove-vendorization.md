# ADR-0017: Removal of Vendorization and Version-Locked Upstream Resolution

- Status: Accepted
- Date: 2026-12-12
- Context: Mission L01 (`D05`, `L01.7`)

## Context

The inherited `vendor/` directory stored full third-party Helm charts, Calico manifests, and the 53-fault `chaos-charts` catalog in Git, alongside a fragile `versions.lock.yaml` tree-hasher that broke on Windows CRLF checkouts and misparsed YAML keys as image names.

## Decision

1. Discontinue `vendor/`, `versions.lock.yaml`, `lab.ps1 vendor`, `tools/gen_lock.py`, and `tools/gen_litmus_catalog.py`.
2. Track explicit upstream versions, HTTPS release/archive URLs, SHA-256 checksums, license metadata, and project-owned patches in `dependencies.lock.json` and `THIRD_PARTY_NOTICES.md`.
3. Download and verify dependencies on demand into untracked `.work/cache/dependencies/` (`scripts/dependencies.ps1`), applying `examples/podtato-head/patches/podtato-head-probes.patch` and `chaos-charts` transformations in runtime staging, and publishing verified charts to internal `upstream-charts.git` (and `chaos-charts.git` when `litmus` is enabled).

## Consequences

- Fresh checkouts resolve all dependencies without a `vendor/` directory; floating `latest` versions are rejected by lockfile validation.
- Internet connectivity is an explicit installation prerequisite; air-gapped installation is out of scope.

## Amendment 1 (2026-12-19, L01.1 hardening)

Review finding (P1): extracted trees were reused when a single file (`Chart.yaml`) or a marker existed, the marker
content was never compared with the lockfile, extraction happened in place in a cache shared by all instances
(concurrent runs could delete each other's trees), and checksum failures were detected by matching message text.

Evolved decision:

1. Downloads and extractions are serialized per cache entry by an exclusive cross-process lock file
   (`.work/cache/dependencies/locks/`).
2. Each tree is built in a private `*.tmp-<guid>` directory, gets a `.pcl-cache.json` marker holding
   `artifactSha256` (from the lockfile), `treeSha256` (SHA-256 over every file path and content) and a recipe version,
   and is published by an atomic rename. Before every reuse the marker must match the lockfile checksum and the tree
   digest is recomputed; any mismatch, link or stale recipe triggers a rebuild. A failed build never publishes a tree.
3. Integrity failures raise a typed `System.IO.InvalidDataException`, leave no final or partial file, and are never
   matched on message text.
4. Project patches are applied by `git apply` with `GIT_CEILING_DIRECTORIES` and a sanitized environment, so the
   user repository enclosing `.work/` is never discovered.

Open item (owner decision C, pending at the time of Amendment 1): the `git-source` bootstrap still installed `git-daemon`
at runtime (`apk fetch` + `apk add --allow-untrusted`) from `alpine/git:2.47.2` pinned by tag. Resolved by Amendment 2.

## Amendment 2 (2026-12-19, L01.2 — owner decision C: dedicated locally built git-source image)

1. **Dedicated image, local build only.** `bootstrap/git-source/image/` holds the build context: a `Dockerfile` whose base
   (`alpine:3.22@sha256:49340b34…`) is pinned by digest, and `packages.sha256` locking the complete package set
   (git and git-daemon `2.49.1-r0` plus 16 dependencies) by name, version and SHA-256. At build time the fetched set must
   match the lock exactly; the SHA-256 checksums and the `.apk` signatures (`apk verify`, Alpine keys of the pinned base)
   are checked. `--allow-untrusted` is never used. Nothing is installed when the pod starts.
2. **Content-addressed identity, no registry.** The tag is `pcl/git-source:2.49.1-<first 16 hex of SHA-256(Dockerfile +
   packages.sha256)>`, and the image carries the full hash in label `io.private-cloud-lab.content-sha256`. `lab.ps1 install`
   builds it with the local Docker engine (only when no local image with that tag and label exists), loads it into the
   instance node with `minikube image load --overwrite=true`, and checks with `crictl inspecti` that the node image carries
   the expected label. After rollout, the running container `imageID` must equal the verified node image ID.
3. **Stale images cannot be used.** `bootstrap/git-source/git-source.yaml` must reference exactly the content tag of the build
   context from the **same snapshot** (otherwise installation stops), with `imagePullPolicy: Never`. Any change to the
   Dockerfile or the lock produces a new tag. The build context is allow-listed in GitOps snapshots.
4. Rebuild limitation: the Alpine repositories drop superseded package versions. When that happens, the build fails
   loudly on the lock check (never silently drifts), and the lock must be refreshed deliberately.
