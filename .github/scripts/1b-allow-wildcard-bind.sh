#!/usr/bin/env bash
# Allow DeepSeek Harness to bind 0.0.0.0 (every interface).
#
# WARNING — this removes two deliberate safety fences, at the deployment owner's
# explicit request:
#   1. `packages/host/webserver/src/index.ts` rejects a wildcard bind at config
#      load because "binding every interface would expose remote code execution
#      to the network". After this patch the listener accepts 0.0.0.0 / ::.
#   2. `packages/client/connection/src/api-request-trust.ts` only accepts a Host
#      that is loopback, the bind address, or a configured trusted host (the
#      DNS-rebinding fence). With a wildcard bind no concrete address exists, so
#      every Host is accepted.
#
# Combined with 1-disable-browser-auth.sh there is NO authentication in front of
# an agent that can run shell commands: anything that can reach the port owns the
# machine. Restrict access at the firewall / put an authenticating reverse proxy
# in front.
#
# Idempotent: the sentinel file at the repo root short-circuits a second run.
# Usage: DSH_REPO_ROOT=<repo> bash 1b-allow-wildcard-bind.sh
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
  printf '[allow-wildcard-bind] cannot locate the repository root\n' >&2
  exit 2
fi

WEB_TARGET="${REPO_ROOT}/packages/host/webserver/src/index.ts"
TRUST_TARGET="${REPO_ROOT}/packages/client/connection/src/api-request-trust.ts"
SENTINEL="${REPO_ROOT}/.ci-allow-wildcard-bind.sentinel"

log() { printf '[allow-wildcard-bind] %s\n' "$*" >&2; }

log "repo root: ${REPO_ROOT}"

for file in "${WEB_TARGET}" "${TRUST_TARGET}"; do
  if [[ ! -f "${file}" ]]; then
    log "missing ${file} — this script targets deepseek-harness v0.3.0-rc.4"
    exit 1
  fi
done

if grep -q 'CI: wildcard bind allowed' "${WEB_TARGET}" \
  && grep -q 'CI: wildcard bind allowed' "${TRUST_TARGET}"; then
  log "already patched; nothing to do"
  : > "${SENTINEL}"
  exit 0
fi

log "applying patches"

WEB_TARGET="${WEB_TARGET}" TRUST_TARGET="${TRUST_TARGET}" python3 - <<'PY'
import os
import sys

marker = "CI: wildcard bind allowed"

web = os.environ["WEB_TARGET"]
trust = os.environ["TRUST_TARGET"]

patches = []

# 1. Config schema: stop rejecting the unspecified address.
patches.append((web, """      if (isWildcardAddress(parsed)) {
        throw new Error(`webserver: host ${JSON.stringify(value)} is an unspecified (wildcard) address, which is not supported: binding every interface would expose remote code execution to the network; bind one concrete IPv4 or IPv6 address of a local interface instead`)
      }""", """      /* """ + marker + """ — 0.0.0.0 / :: is accepted on purpose (see 1b script header). */"""))

# 2. Host fence: with a wildcard bind every Host belongs to this listener.
patches.append((trust, """function isBindAddressAuthority(hostUrl: URL, bindHost: string | undefined): boolean {
  if (bindHost === undefined) return false""", """function isBindAddressAuthority(hostUrl: URL, bindHost: string | undefined): boolean {
  if (bindHost === undefined) return false
  /* """ + marker + """ — a wildcard bind serves every interface, so any Host is ours. */
  if (bindHost === '0.0.0.0' || bindHost === '::') return true"""))

sources = {}
missing = []
for path, old, new in patches:
    src = sources.get(path)
    if src is None:
        src = open(path, encoding="utf-8").read()
    if old in src:
        sources[path] = src.replace(old, new, 1)
    else:
        missing.append((path, old.splitlines()[0].strip()))

if missing:
    print("[allow-wildcard-bind] upstream shape changed, cannot patch:", file=sys.stderr)
    for path, line in missing:
        print("  missing in", os.path.relpath(path), "->", line, file=sys.stderr)
    sys.exit(1)

for path, src in sources.items():
    open(path, "w", encoding="utf-8").write(src)
print("[allow-wildcard-bind] patched", len(patches), "fences", file=sys.stderr)
PY

for file in "${WEB_TARGET}" "${TRUST_TARGET}"; do
  if ! grep -q 'CI: wildcard bind allowed' "${file}"; then
    log "patch verification failed for ${file}"
    exit 1
  fi
done

: > "${SENTINEL}"
log "patch applied — 0.0.0.0 is now bindable, access control is the firewall's job"
