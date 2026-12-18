#!/usr/bin/env bash
# Disable browser (token/cookie) authentication for DeepSeek Harness.
#
# Rewritten for the v0.3.0-rc.4 request-admission model:
#   - `packages/client/connection/src/browser-auth.ts` no longer exists; the
#     token provider moved to `packages/host/authentication-token/`.
#   - Admission is a provider registry: `ConnectionAuthentication.authenticate`
#     tries providers until one returns a Peer, and only then does a request
#     get a 401.
#
# So the whole patch is one expression in the token plugin's registered
# provider: a request with no usable credential yields Connection's owner Peer
# (`browserPeer`) instead of `undefined`. Everything above it — the
# `webserver/authorize` hook, `admit()`, and the exact `/` route that renders
# the login page — calls that provider, so no login page and no cookie are
# needed. Requests that DO carry a credential still get their own Peer.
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

TARGET="${REPO_ROOT}/packages/host/authentication-token/src/index.ts"
SENTINEL="${REPO_ROOT}/.ci-disable-browser-auth.sentinel"

log() { printf '[disable-browser-auth] %s\n' "$*" >&2; }

log "repo root: ${REPO_ROOT}"

if [[ ! -f "${TARGET}" ]]; then
  log "missing ${TARGET} — this script targets deepseek-harness v0.3.0-rc.4"
  exit 1
fi

if grep -q 'CI: browser authentication disabled' "${TARGET}"; then
  log "already patched; nothing to do"
  : > "${SENTINEL}"
  exit 0
fi

log "applying patch to ${TARGET}"

TARGET="${TARGET}" python3 - <<'PY'
import os
import sys

path = os.environ["TARGET"]
src = open(path, encoding="utf-8").read()

old = "      return id === undefined ? undefined : apiPeers.get(id)"
new = """      /* CI: browser authentication disabled — a credential-less request is the owner. */
      return id === undefined ? ctx.connection.browserPeer : apiPeers.get(id)"""

if new in src:
    print("[disable-browser-auth] already patched", file=sys.stderr)
    sys.exit(0)

if old not in src:
    print("[disable-browser-auth] upstream shape changed, cannot patch:", file=sys.stderr)
    print("  missing:", old.strip(), file=sys.stderr)
    sys.exit(1)

src = src.replace(old, new, 1)
open(path, "w", encoding="utf-8").write(src)
print("[disable-browser-auth] patched the token provider fallback", file=sys.stderr)
PY

if ! grep -q 'CI: browser authentication disabled' "${TARGET}"; then
  log "patch verification failed"
  exit 1
fi

: > "${SENTINEL}"
log "patch applied"
