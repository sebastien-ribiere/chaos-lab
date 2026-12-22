# ADR-0015: Git Publication Safety and Hardened Internal GitOps Transport

- Status: Accepted
- Date: 2026-12-12
- Context: Mission L01 (`D06`, `L01.1`)

## Context

The legacy `Publish-Source` function executed `git add -A`, created automated commits in the user's working repository, and pushed `HEAD:main` to `origin` during `install`, `publish`, `sync -Publish`, and `profile`. It also exposed `git://git-source:9418` with `--enable=receive-pack` and no `NetworkPolicy`.

## Decision

1. Remove all working-tree mutations (`git add`, `git commit`, `git push`, history rewrites) from lifecycle commands.
2. Publish to the internal `git-source` service exclusively from an isolated Git bundle created from an explicit Git revision (default `HEAD` via `git archive`), or from an isolated staging directory (`GIT_DIR` / `GIT_WORK_TREE` inside `.work/instances/<id>/tmp/`) when `-IncludeWorkingTree` is explicitly specified.
3. Harden `bootstrap/git-source/git-source.yaml` by removing `--enable=receive-pack` and enforcing ingress `NetworkPolicy` (`argocd` and `litmus` namespaces only).

## Consequences

- `install`, `start`, `stop`, `verify`, `publish`, `sync`, and `destroy` leave the user's Git working tree, `.git/index`, `HEAD`, and external remotes bit-for-bit untouched.
- External GitHub publication remains an explicit human Git operation outside the platform CLI.

## Amendment 1 (2026-12-19, L01.1 hardening)

Review findings: (P0) staging Git calls overrode only `GIT_DIR`/`GIT_WORK_TREE`, so inherited `GIT_INDEX_FILE`,
`GIT_OBJECT_DIRECTORY`, `GIT_COMMON_DIR`, `GIT_CONFIG_*` or user hooks could reach the user repository; (P1)
`-IncludeWorkingTree` copied almost the whole working tree (including `.env`, `*.secrets.json`, notes); (P1) only the
`platform` bundle honoured `-Revision` while bootstrap manifests and AppProjects were read from the working tree, and
Applications followed the floating branch `main` without any reconciled-revision check.

Evolved decisions (owner-approved options B and D):

1. **Isolated Git environment, child processes only.** All inherited `GIT_*` variables are removed from the child
   environment (never from the calling process); staging repositories use an explicit `GIT_DIR`, `GIT_WORK_TREE` and
   `GIT_INDEX_FILE` outside the staged tree, `GIT_CONFIG_NOSYSTEM`, an empty `GIT_CONFIG_GLOBAL`, empty hooks and
   template directories, no signing, and a positive `rev-parse --absolute-git-dir` check. Reads of the user repository
   use `GIT_OPTIONAL_LOCKS=0` (no index refresh).
2. **Strict allow-list.** A snapshot contains only the bootstrap files, `gitops/projects`, and the paths referenced by
   the Applications that will actually be deployed (root App-of-Apps + enabled modules/examples: `path:` of
   `platform.git` sources and `$repo/...` value files). Everything else is refused by default. Secret-like names
   inside allow-listed paths, links/reparse points and secret content signatures fail closed. In
   `-IncludeWorkingTree` mode only tracked and untracked-not-ignored files are candidates.
3. **Pinned revisions, single source.** Upstream repositories are bundled first; their SHAs are written into the
   Applications. The platform snapshot is committed twice: commit A (content) then commit B, where child Applications
   reference `platform.git@A`. The root Application is applied by the CLI pinned to B. `git-source` bootstrap,
   Argo CD values and AppProjects are read from the same staged snapshot. Each publication is recorded in
   `.work/instances/<id>/state/publication.json`, and `install`, `start`, `sync` and `verify` check that every
   Application source targets and reports (`status.sync.revision(s)`) exactly the published SHA. The previous `main`
   is kept reachable as `refs/pcl/previous` during the transition.
4. A future branch-tracking GitOps mode stays possible: pinning is applied by `Set-ApplicationTargetRevisions` during
   staging only and is not baked into the tracked manifests, which still say `targetRevision: main`.
5. Limitation: the Litmus ChaosHub (`modules/litmus/chaoshub`) still follows branch `main` of `chaos-charts.git`,
   because the ChaosCenter API takes a branch, not a commit.
