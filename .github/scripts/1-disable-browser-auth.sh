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
# So the whole patch is two branches in `packages/client/connection/src/rpc-host.ts`:
# a request that fails the credential exchange borrows Connection's owner Peer
# (`browserPeer`) instead of being denied with 401. The Host/Origin trust fence
# (`isTrustedRequest`) is untouched, so DNS-rebinding and cross-site defenses
# still apply. The provider is still called, which keeps device binding and
# login bookkeeping running.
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

TARGET="${REPO_ROOT}/packages/client/connection/src/rpc-host.ts"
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
marker = "CI: browser authentication disabled"

# 1. `webserver/authorize`: keep the provider call, drop the deny branch.
authorize_old = """      const admission = this.authentication.authenticate(facts)
      return 'rejection' in admission
        ? { kind: 'deny', status: admission.rejection }
        : { kind: 'allow', peer: admission.peer }"""
authorize_new = """      const admission = this.authentication.authenticate(facts)
      /* """ + marker + """ — a rejected exchange borrows the owner Peer. */
      return 'rejection' in admission
        ? { kind: 'allow', peer: this.browserPeer }
        : { kind: 'allow', peer: admission.peer }"""

# 2. `admit()`: same shape for callers that ask Connection directly.
admit_old = """    if (this.disposed) return { rejection: 401 }
    return this.authentication.authenticate(request)"""
admit_new = """    if (this.disposed) return { rejection: 401 }
    const admission = this.authentication.authenticate(request)
    /* """ + marker + """ — a rejected exchange borrows the owner Peer. */
    return 'rejection' in admission ? { peer: this.browserPeer } : admission"""

missing = []
for old, new in ((authorize_old, authorize_new), (admit_old, admit_new)):
    if old in src:
        src = src.replace(old, new, 1)
    else:
        missing.append(old.splitlines()[0].strip())

if missing:
    print("[disable-browser-auth] upstream shape changed, cannot patch:", file=sys.stderr)
    for line in missing:
        print("  missing:", line, file=sys.stderr)
    sys.exit(1)

open(path, "w", encoding="utf-8").write(src)
print("[disable-browser-auth] patched 2 admission branches", file=sys.stderr)
PY

if ! grep -q 'CI: browser authentication disabled' "${TARGET}"; then
  log "patch verification failed"
  exit 1
fi

: > "${SENTINEL}"
log "patch applied"
