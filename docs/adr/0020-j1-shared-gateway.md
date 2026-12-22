# ADR-0020: J1 Shared Gateway API Gateway (Traefik)

- Status: Accepted
- Date: 2026-12-19
- Context: J1 exercises, mission L03

## Context

Students must expose HTTP applications by host name through a platform-administered gateway, creating only
`HTTPRoute`s. Candidates: Envoy Gateway, NGINX Gateway Fabric, Traefik.

## Decision

1. Implementation: **Traefik v3.8.3** (`traefik:v3.8.3@sha256:06107e29…`), Gateway API provider only. Choice: a single
   static Deployment (control and data plane in one pod) with no generated data-plane deployments, no certificate
   generation job and no Helm chart. That gives the smallest footprint and the fewest images to pin on a 16 GB laptop.
   Envoy Gateway and NGINX Gateway Fabric create extra data-plane deployments and jobs at runtime.
2. CRDs: Gateway API **v1.7.1 standard channel** (`standard-install.yaml`), locked by SHA-256 in
   `dependencies.lock.json` (artifact `gateway-api`). They are downloaded and verified by the existing cache and
   published unchanged to `upstream-charts.git/manifests/gateway-api`, pinned by SHA (ADR-0015).
3. Optional module `gateway` (namespace `pcl-gateway`) owns GatewayClass `pcl-gateway` and Gateway `pcl-gateway/shared`.
   The Gateway has one listener `http`:8000 with `allowedRoutes.namespaces.from: Selector` on
   `private-cloud-lab.io/gateway-access: "true"`. Routes from other namespaces are refused (`NotAllowedByListeners`).
   ClusterRole `pcl-httproute-editor` grants HTTPRoute management and read-only access to Gateways.
4. Access from Windows: `lab.ps1 gateway` opens a loopback port-forward `127.0.0.1:<Ports.Gateway>` (default
   8088 + PortOffset). Host names follow `<app>.<instance>.localtest.me`, which resolves to 127.0.0.1 through public
   DNS; alternatively send a `Host:` header. The global hosts file is never modified. The Service is ClusterIP only.

## Consequences

- HTTP only (no TLS) in J1. The `localtest.me` resolution depends on public DNS; the `Host:` header works offline.
- RBAC per student is provided as a ClusterRole to bind; the lab itself runs as a single kubeconfig user.
