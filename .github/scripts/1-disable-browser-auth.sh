#!/usr/bin/env bash
# Disable browser (token/cookie) authentication for DeepSeek Harness.
#
# Rewritten for the v0.3.0-rc.4 request-admission model:
#   - `packages/client/connection/src/browser-auth.ts` no longer exists; the
#     token provider moved to `packages/host/authentication-token/`.
#   - `HostConnectionHandle.requestRejection()` is gone. Connection now answers
#     `webserver/authorize` and `admit()`, both returning a PeerAdmission:
#     either `{ peer }` or `{ rejection }`.
#
# So the whole patch is three call sites:
#   1-2. `packages/client/connection/src/rpc-host.ts` — `webserver/authorize`
#        and `admit()` borrow Connection's owner Peer (`browserPeer`) instead of
#        denying a request whose credential exchange failed.
#   3.   `packages/client/remote-connection/src/index.ts` — the exact `/` route
#        calls the provider registry directly (bypassing the hook above) and
#        renders the login page on rejection; it takes the owner Peer instead.
#
# The Host/Origin trust fence (`isTrustedRequest`) is untouched, so DNS-rebinding
# and cross-site defenses still apply.
#
# Idempotent: the sentinel file at the repo root short-circuits a second run.
# Usage: DSH_REPO_ROOT=<repo> bash 1-disable-browser-auth.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

if [[ -n "${DSH_REPO_ROOT:-}" && -f "${DSH_REPO_ROOT}/package.json" ]]; then
  REPO_ROOT="${DSH_REPO_ROOT}"
elif [[ -f "${SCRIPT_DIR}/../package.json" ]]; then
  REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
elif [[ -f "${SCRIPT_DIR}/../../package.json" ]]; then
  REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
elif [[ -f "./package.json" ]]; then
  REPO_ROOT="$(pwd)"
else
  printf '[disable-browser-auth] cannot locate the repository root\n' >&2
  exit 2
fi

HOST_TARGET="${REPO_ROOT}/packages/client/connection/src/rpc-host.ts"
WEB_TARGET="${REPO_ROOT}/packages/client/remote-connection/src/index.ts"
SENTINEL="${REPO_ROOT}/.ci-disable-browser-auth.sentinel"

log() { printf '[disable-browser-auth] %s\n' "$*" >&2; }

log "repo root: ${REPO_ROOT}"

for file in "${HOST_TARGET}" "${WEB_TARGET}"; do
  if [[ ! -f "${file}" ]]; then
    log "missing ${file} — this script targets deepseek-harness v0.3.0-rc.4"
    exit 1
  fi
done

if grep -q 'CI: browser authentication disabled' "${HOST_TARGET}" \
  && grep -q 'CI: browser authentication disabled' "${WEB_TARGET}"; then
  log "already patched; nothing to do"
  : > "${SENTINEL}"
  exit 0
fi

log "applying patches"

HOST_TARGET="${HOST_TARGET}" WEB_TARGET="${WEB_TARGET}" python3 - <<'PY'
import os
import sys

marker = "CI: browser authentication disabled"

# (path, old block, new block)
patches = []

host = os.environ["HOST_TARGET"]
web = os.environ["WEB_TARGET"]

# 1. `webserver/authorize`: keep the provider call, drop the deny branch.
patches.append((host, """      const admission = this.authentication.authenticate(facts)
      return 'rejection' in admission
        ? { kind: 'deny', status: admission.rejection }
        : { kind: 'allow', peer: admission.peer }""", """      const admission = this.authentication.authenticate(facts)
      /* """ + marker + """ — a rejected exchange borrows the owner Peer. */
      return 'rejection' in admission
        ? { kind: 'allow', peer: this.browserPeer }
        : { kind: 'allow', peer: admission.peer }"""))

# 2. `admit()`: same shape for callers that ask Connection directly.
patches.append((host, """    if (this.disposed) return { rejection: 401 }
    return this.authentication.authenticate(request)""", """    if (this.disposed) return { rejection: 401 }
    const admission = this.authentication.authenticate(request)
    /* """ + marker + """ — a rejected exchange borrows the owner Peer. */
    return 'rejection' in admission ? { peer: this.browserPeer } : admission"""))

# 3. The exact `/` route asks the provider registry directly. The annotation
#    keeps `provider.rejection` typed as 401 | 403 | 503 for the caller below.
patches.append((web, """    const admission = admitted === undefined
      ? this.owner.connection.authentication.authenticate({
        headers: request.headers, method: request.method, url: request.url, signal: AbortSignal.any([signal, reading]),
      })
      : { peer: admitted }""", """    const provider: { peer: PeerScope } | { rejection: 401 | 403 | 503 } = admitted === undefined
      ? this.owner.connection.authentication.authenticate({
        headers: request.headers, method: request.method, url: request.url, signal: AbortSignal.any([signal, reading]),
      })
      : { peer: admitted }
    /* """ + marker + """ — a rejected exchange borrows the owner Peer. */
    const admission: { peer: PeerScope } | { rejection: 401 | 403 | 503 } =
      'rejection' in provider ? { peer: this.owner.connection.browserPeer } : provider"""))

sources = {}
missing = []
for path, old, new in patches:
    src = sources.get(path)
    if src is None:
        src = open(path, encoding="utf-8").read()
    if old in src:
        src = src.replace(old, new, 1)
        sources[path] = src
    else:
        missing.append((path, old.splitlines()[0].strip()))

if missing:
    print("[disable-browser-auth] upstream shape changed, cannot patch:", file=sys.stderr)
    for path, line in missing:
        print("  missing in", os.path.relpath(path), "->", line, file=sys.stderr)
    sys.exit(1)

for path, src in sources.items():
    open(path, "w", encoding="utf-8").write(src)
print("[disable-browser-auth] patched", len(patches), "admission call sites", file=sys.stderr)
PY

for file in "${HOST_TARGET}" "${WEB_TARGET}"; do
  if ! grep -q 'CI: browser authentication disabled' "${file}"; then
    log "patch verification failed for ${file}"
    exit 1
  fi
done

: > "${SENTINEL}"
log "patch applied"
