# ADR-0019: J1 Local OCI Registry and Digest-Based Deployment

- Status: Accepted
- Date: 2026-12-19
- Context: J1 exercises (J1.2, J1.3), mission L02

## Context

Students build images on Windows, publish them, and deploy them by digest. Constraints: no remote publication, no new
distribution infrastructure, no global Docker/Minikube configuration change, minimal network exposure, pinned images.
Measured facts on the reference host (Docker Desktop, WSL2 engine): the Docker daemon runs in its own VM. Neither the
Windows loopback (`kubectl port-forward`) nor the node ports published by the Minikube docker driver are reachable
from the daemon's network namespace. HTTP registries are accepted only for `127.0.0.0/8` and `::1`
(`insecure-registries` defaults).

## Decision

1. Optional capability module `registry` (disabled by default, ADR-0016) deploys CNCF Distribution
   `registry:3.1.4@sha256:5899cc96…` via GitOps. It runs in namespace `pcl-registry` as a hostNetwork pod on the node's
   port 5000 with a PVC (`registry-data`). Node containerd pulls `localhost:5000/<repo>@sha256:<digest>` over plain HTTP
   (localhost). No NodePort, LoadBalancer or hostPort.
2. Push path from Windows: `lab.ps1 registry` starts a **per-instance relay container** in the Docker engine
   (`alpine/socat:1.8.1.3@sha256:9377a8c0…`, host network of the Docker VM). It listens on `127.0.0.1:<Ports.Registry>`
   (default 5050 + PortOffset) of the daemon's own loopback and forwards to this instance's node IP:5000. The relay
   carries the labels `io.private-cloud-lab.instance` and `io.private-cloud-lab.instance-uid`. It is created only after
   ownership proof (container ID + in-cluster marker + kube-system UID), recreated only when owned, and removed by
   `stop`/`destroy`. A container with the same name but another UID is refused and left untouched.
3. Contract: `docker push 127.0.0.1:<Ports.Registry>/<repo>:<tag>` prints `digest: sha256:…`; Pods reference
   `localhost:5000/<repo>@sha256:<digest>`. An unknown digest never starts (`ErrImagePull`/`ImagePullBackOff`).
4. `verify` builds a run-specific image, pushes it, runs it by digest (checking the reported `imageID`), and checks
   that an unknown digest is refused.

## Consequences

- Exposure: Docker VM loopback (relay), the node's own interfaces, and the published node port on the Windows
  loopback (docker driver default). Inside the cluster, pods can reach `<nodeIP>:5000` **without authentication**.
  This is accepted for a single-user lab and documented as a limitation.
- Single node only (`minimal` profile): pulls on other nodes of a `multinode` profile are not supported.
- `lab.ps1 registry` exits immediately (the relay is a detached container). `lab.ps1 gateway` keeps a port-forward
  process alive; when scripting it, do not pipe its output (the port-forward keeps the inherited output handle open).
