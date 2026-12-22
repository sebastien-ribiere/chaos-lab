# ADR-0021: J1 PostgreSQL with Isolated Configurations A/B

- Status: Accepted
- Date: 2026-12-19
- Context: J1 exercises

## Decision

1. Optional module `postgres`: a single PostgreSQL 17 StatefulSet (`postgres:17.12-alpine3.25@sha256:84962f84…`) in
   `pcl-postgres` with a PVC (`data-postgres-0`) and Service `postgres.pcl-postgres.svc.cluster.local:5432` (ClusterIP).
2. Configurations A and B: student namespaces `j1-config-a` and `j1-config-b`, databases and roles `app_a` and `app_b`.
   Each role owns only its database. `CONNECT` is revoked from `PUBLIC` on `postgres`, `template1`, `app_a` and `app_b`.
   A NetworkPolicy admits only namespaces labelled `private-cloud-lab.io/postgres-client: "true"`. Roles and databases
   are created by an init script on an **empty** data directory only, so existing data is never re-initialized.
3. Credentials: created by `lab.ps1` through the existing lifecycle engine (`scripts/secrets.ps1`,
   `Ensure-PostgresModuleSecrets`, ADR-0018). Local protected store scope `postgres`; Kubernetes Secrets are created
   with `create`, never overwritten, and refused on drift or orphan PVCs. Students receive the Secrets
   `pcl-postgres-a` and `pcl-postgres-b` (keys `PGHOST`, `PGPORT`, `PGDATABASE`, `PGUSER`, `PGPASSWORD`) **in their own
   namespace** and reference them (`secretKeyRef`/`envFrom`). Values never appear in Git, logs or CLI output.
4. Error contract (libpq): a wrong port gives `connection to server at "…", port <p> failed: Connection refused`; a
   foreign database gives `FATAL: permission denied for database "<db>"` (`User does not have CONNECT privilege`); a
   namespace without the label gets a timeout (NetworkPolicy).

## Consequences

- No host access to PostgreSQL by default (in-cluster only). Backups and credential rotation are out of J1 scope.
