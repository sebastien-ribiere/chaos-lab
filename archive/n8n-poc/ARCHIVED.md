# Archived PoC — `n8n` + PostgreSQL (`pgvector`)

Per architectural decision **D03 (Platform and workload separation)** in Mission L01:

- This `n8n` proof-of-concept is **not** part of the generic **Private Cloud Lab** product.
- Its source files (`n8n.ps1`, `apps/n8n/`, `gitops/n8n/`) are preserved here solely to retain historical sources until human authorization is granted to extract them into an independent workload repository.
- Everything under `archive/` is excluded from internal `git-source` snapshot bundles, `lab.ps1` commands, and active Argo CD deployment graphs.
- Licensing note: `n8n` (`docker.n8n.io/n8nio/n8n`) is governed by the non-OSI **Sustainable Use License (SUL)**; PostgreSQL 17 and `pgvector` use the permissive **PostgreSQL License**.
