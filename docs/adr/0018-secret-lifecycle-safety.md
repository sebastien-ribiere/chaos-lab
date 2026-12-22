# ADR-0018: Secret Lifecycle Safety and Non-Overwriting Guardrails

- Status: Accepted
- Date: 2026-12-12
- Context: Mission L01 (`D06`, `L01.6`)

## Context

The legacy `Apply-Secrets` helper blindly regenerated random credentials and ran `kubectl apply` whenever `.work/secrets.json` was missing, risking silent credential overwrite against an initialized MongoDB PVC, and `lab.ps1 argocd|portal` printed plaintext passwords to the terminal.

## Decision

1. Enforce a deterministic secret lifecycle decision engine (`Evaluate-SecretLifecycleDecision` in `scripts/secrets.ps1`) that generates credentials only on fresh installations where neither the Kubernetes `Secret` nor persistent PVCs exist, uses `kubectl create -f -` over stdin, and fails safely on local/cluster drift or orphan PVCs.
2. Store local secret files per instance under `.work/instances/<id>/secrets/` with user-only filesystem permissions (Windows ACL via `icacls` / `chmod 600` on Linux).
3. Redact secret material from logs, errors, verification reports, and CLI output; reference local secret file paths instead of printing passwords.

## Consequences

- Persistent database/service credentials cannot be silently overwritten across repeated installations or missing local backups.
- Recovery of lost local secret backups and future credential rotation are explicit manual procedures documented in `docs/architecture/lifecycle.md`.
