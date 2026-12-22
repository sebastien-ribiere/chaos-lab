# Private Cloud Lab — dedicated git-source image (ADR-0017 amendment, owner decision C).
# Built LOCALLY by `lab.ps1 install` (docker build) and loaded into the instance's Minikube node
# (`minikube image load`); no registry, no runtime package installation.
# - Base image pinned by immutable digest.
# - git / git-daemon at an exact version; the complete package set (with dependencies) must match
#   packages.sha256 exactly (names, versions, SHA-256) and every .apk signature is verified by apk
#   against the Alpine keys shipped in the pinned base image (no --allow-untrusted).
FROM alpine:3.22@sha256:49340b346798875b5592e5d420241f2f9cfba5f47e62ebb1446a1b34734e898f

ARG GIT_VERSION=2.49.1-r0
COPY packages.sha256 /tmp/pkg/packages.sha256

RUN set -eu; \
    cd /tmp/pkg; \
    apk update -q; \
    apk fetch -q -R --no-cache -o /tmp/pkg git git-daemon; \
    test -f "git-${GIT_VERSION}.apk"; \
    test -f "git-daemon-${GIT_VERSION}.apk"; \
    ls -1 *.apk | sort > fetched.txt; \
    awk '{print $2}' packages.sha256 | sort > expected.txt; \
    diff -u expected.txt fetched.txt; \
    sha256sum -c packages.sha256; \
    apk verify *.apk; \
    apk add --no-network --no-cache *.apk; \
    test "$(git --version)" = "git version ${GIT_VERSION%-r*}"; \
    test -x /usr/libexec/git-core/git-daemon; \
    cd /; rm -rf /tmp/pkg /var/cache/apk/*

EXPOSE 9418
