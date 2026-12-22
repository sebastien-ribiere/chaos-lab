# Architecture Decision Records (ADR)

## Inherited `chaos-lab` Decisions (Baseline)

- [0001 Kubeconfig dédié et garde-fous de contexte](0001-kubeconfig-dedie-et-garde-fous.md) *(extended in ADR-0014)*
- [0002 Source Git locale dans le cluster](0002-source-git-locale-dans-le-cluster.md) *(hardened and separated from remote Git in ADR-0015)*
- [0003 Alignement sur Litmus 3.30.0](0003-versions-alignees-litmus-3-30-0.md) *(scoped to optional module `litmus` in ADR-0016)*
- [0004 Resource tracking par annotation et exclusions contrôlées](0004-tracking-annotation-et-exclusions.md)
- [0005 MongoDB : images bitnamilegacy, réplicaset à 1 membre](0005-mongodb-bitnamilegacy-replicaset-1.md) *(scoped to optional module `litmus` in ADR-0016)*
- [0006 Enregistrement de la Chaos Infrastructure par Job idempotent](0006-enregistrement-infra-par-job-idempotent.md)
- [0007 Publication des expériences dans ChaosCenter](0007-publication-des-experiences.md)
- [0008 Cycle de vie des ressources de chaos](0008-cycle-de-vie-chaos-et-gitops.md)
- [0009 Profils fragile / résilient](0009-profils-fragile-resilient.md) *(scoped to optional example `podtato-head`)*
- [0010 containerd et Calico vendorisé](0010-containerd-calico-vendorise.md) *(Calico vendorization superseded by ADR-0017)*
- [0011 Patch identifié du chart Podtato-head](0011-patch-podtato-sondes.md) *(relocated to `examples/podtato-head/patches/` per ADR-0017)*
- [0012 ChaosHub local depuis la copie vendorisée](0012-chaoshub-local.md) *(upstream tarball resolution per ADR-0017)*
- [0013 Catalogue générique (litmus) et expériences applicatives (podtato-head)](0013-catalogue-generique-et-experiences-applicatives.md)

## Private Cloud Lab Foundation Decisions (Mission L01)

- [0014 Instance Identity, Ownership Validation, and PowerShell 7 CLI](0014-instance-isolation-and-pwsh7.md) *(amended 2026-12-19: positive ownership proof)*
- [0015 Git Publication Safety and Hardened Internal GitOps Transport](0015-git-publication-safety.md) *(amended 2026-12-19: isolated Git env, allow-list, pinned revisions)*
- [0016 Generic Minimal Core and Optional Module Separation](0016-generic-foundation-and-modularity.md)
- [0017 Removal of Vendorization and Version-Locked Upstream Resolution](0017-remove-vendorization.md) *(amended 2026-12-19: atomic verified cache; dedicated locally built git-source image)*
- [0018 Secret Lifecycle Safety and Non-Overwriting Guardrails](0018-secret-lifecycle-safety.md)
- [0019 J1 Local OCI Registry and Digest-Based Deployment](0019-j1-local-oci-registry.md)
- [0020 J1 Shared Gateway API Gateway (Traefik)](0020-j1-shared-gateway.md)
- [0021 J1 PostgreSQL with Isolated Configurations A/B](0021-j1-postgresql-isolated-configs.md)
