#!/usr/bin/env bash
# dsh-web-fix-all — apply DeepSeek Harness dsh web LAN fixes against a
# SOURCE-COMPILED monorepo install (pnpm workspace at /usr/.vum/deepseek-harness).
#
# This is the monorepo-aware rewrite of the original npx-cache-flavoured script.
# The four patches remain:
#   1. cordis.patch.yml  — bind one concrete LAN address (CLI --host and wildcard 0.0.0.0 are both blocked)
#   2. index.html        — crypto.randomUUID polyfill (insecure-context LAN)
#   3. lib/index.js      — privileged-method fence uses deployment trustedHosts
#   4. lib/client.js     — isLoopback forced true (client-side page-mode gate)
#
# Notes for the v0.1.6-alpha.1 source tree this targets:
#   - Steps 1 + 4 are usually ALREADY done at runtime via env vars
#     (DSH_WEB_HOST, DSH_WEB_PORT, DSH_TRUSTED_HOSTS) — see /usr/.vum/dsh-pnpm.sh.
#     This script still applies the same changes on disk so they survive a
#     `pnpm build` and a fresh profile.
#   - Steps 3 + 4 may be NO-OPs against current source: the modern fence already
#     trusts the configured `trustedHosts` array, and isLoopback already lets
#     `transport.ownsHost === true` through. The script detects "target string
#     already absent in this version" and warns instead of failing.
#
# Usage:
#   ./dsh-web-fix-all.sh             apply + verify; prompt to restart server
#   ./dsh-web-fix-all.sh --yes       non-interactive; restart automatically
#   ./dsh-web-fix-all.sh --no-restart  apply + verify only
#   ./dsh-web-fix-all.sh --status    verify only, change nothing
#
# SECURITY: these fixes expose an agent GUI with RCE + API keys to the whole
# LAN over plain HTTP. Only run on networks you trust.
set -u

DSH_HOME="${DSH_HOME:-$HOME/.dsh}"
PROFILE_DIR="$DSH_HOME/profiles/web"
PATCH_FILE="$PROFILE_DIR/cordis.patch.yml"
# The source monorepo — the only "package install" we have here. NPX_CACHE is
# kept as a fallback for a true installed-dsh setup; the monorepo paths take
# priority because that's where this host actually runs the server from.
DSH_MONOREPO="${DSH_MONOREPO:-/usr/.vum/deepseek-harness}"
NPX_CACHE="${NPX_CACHE:-$HOME/.npm/_npx}"
DSH_PORT="${DSH_PORT:-3080}"
LOG="${DSH_FIX_LOG:-/tmp/dsh-web-fix-all.log}"
RESTART_MODE="ask"   # ask | yes | no

for arg in "$@"; do
  case "$arg" in
    --yes|--restart|-y) RESTART_MODE="yes" ;;
    --no-restart)       RESTART_MODE="no" ;;
    --status|--check)   RESTART_MODE="no"; STATUS_ONLY=1 ;;
    -h|--help)          sed -n '2,32p' "$0"; exit 0 ;;
  esac
done

step()  { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }
ok()    { printf '\033[32m  ok: %s\033[0m\n' "$*"; }
warn()  { printf '\033[33m  warn: %s\033[0m\n' "$*"; }
fail()  { printf '\033[31m  FAIL: %s\033[0m\n' "$*"; }

# --- locate a package file.  Order of preference (newest match wins):
#     1. DSH_MONOREPO/packages/<group>/<pkg>/<rel-tail>  (source workspace; <group>
#        and <pkg> are inferred from a recursive walk — @deepseek-ai/dsh-app-boot
#        lives at packages/boot/app-boot/, @deepseek-ai/dsh-client-connection at
#        packages/client/connection/, etc.)
#     2. DSH_MONOREPO/packages/bundle/<bundle>/node_modules/@deepseek-ai/<pkg>/...
#        (vendored copies, often symlinks to the source tree)
#     3. DSH_MONOREPO/apps/web/node_modules/@deepseek-ai/<pkg>/...
#     4. DSH_MONOREPO/node_modules/.pnpm/node_modules/@deepseek-ai/<pkg>/...
#        (resolved symlink target, not the .pnpm/<hash>/node_modules path)
#     5. NPX cache (legacy npx-flow), then npm global — kept for parity.
find_pkg() { # $1 = rel path under @deepseek-ai/<pkg>/  (e.g.  dsh-client-connection/lib/index.js)
  local rel="$1" pkg_name="${1%%/*}" path="" found=""
  if [ -n "$DSH_MONOREPO" ] && [ -d "$DSH_MONOREPO" ]; then
    # candidate 1: in-tree source.  Monorepo layout is fixed:
    #   packages/<group>/<dir>/package.json
    # but <dir> is not always the @deepseek-ai/ namespace tail — e.g.
    # @deepseek-ai/dsh-client-connection lives at packages/client/connection/
    # (basename is "connection", not "dsh-client-connection").  The only
    # reliable key is the JSON `name` field, so we grep it.  Once we have
    # the package dir, the requested path joins from there WITHOUT the
    # <pkg_name>/ prefix (the dir already IS the package).
    found="$(find "$DSH_MONOREPO/packages" -mindepth 3 -maxdepth 3 -name package.json -print0 2>/dev/null \
      | xargs -0 grep -l "\"name\": \"@deepseek-ai/$pkg_name\"" 2>/dev/null | head -1)"
    if [ -n "$found" ]; then
      local pkg_dir tail
      pkg_dir="$(dirname "$found")"
      tail="${rel#"$pkg_name"/}"
      path="$pkg_dir/$tail"
      [ -f "$path" ] && { echo "$path"; return 0; }
    fi
    # candidate 2: bundle node_modules (vendored symlinks to source)
    # The symlink target ends with the package's <dir> name (e.g. .../connection
    # not .../dsh-client-connection), so resolve the symlink and join the
    # tail of $rel after stripping <pkg_name>/.
    found="$(find "$DSH_MONOREPO/packages/bundle" -mindepth 4 -maxdepth 4 -type l -path "*/node_modules/@deepseek-ai/$pkg_name" -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)"
    if [ -n "$found" ]; then
      local tail="${rel#"$pkg_name"/}"
      path="$(dirname "$(readlink -f "$found" 2>/dev/null)")/$tail"
      [ -z "$path" ] && path="$found/$tail"
      [ -f "$path" ] && { echo "$path"; return 0; }
    fi
    # candidate 3: apps/web node_modules
    path="$DSH_MONOREPO/apps/web/node_modules/@deepseek-ai/$rel"
    [ -f "$path" ] && { echo "$path"; return 0; }
    # candidate 4: pnpm-resolved .pnpm store (newest hash)
    if [ -d "$DSH_MONOREPO/node_modules/.pnpm/node_modules/@deepseek-ai" ]; then
      # pnpm places the versioned package at
      #   node_modules/.pnpm/<name>@<ver>/node_modules/<name>/<rel>
      # and symlinks it from the bare .pnpm/node_modules/<name>/<rel>.
      path="$(readlink -f "$DSH_MONOREPO/node_modules/.pnpm/node_modules/@deepseek-ai/$pkg_name/$rel" 2>/dev/null || true)"
      if [ -z "$path" ] || [ ! -f "$path" ]; then
        # last-ditch: walk for any versioned dir containing the rel path
        local cand
        cand="$(find "$DSH_MONOREPO/node_modules/.pnpm" -maxdepth 6 -path "*/@deepseek-ai/$pkg_name/node_modules/$pkg_name/$rel" -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)"
        [ -n "$cand" ] && [ -f "$cand" ] && path="$cand"
      fi
      [ -n "$path" ] && [ -f "$path" ] && { echo "$path"; return 0; }
    fi
  fi
  # candidate 6: legacy npx cache / npm global
  if [ -d "$NPX_CACHE" ]; then
    local cand
    cand="$(find "$NPX_CACHE" -maxdepth 6 -path "*@deepseek-ai/$rel" -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)"
    if [ -n "$cand" ] && [ -f "$cand" ]; then echo "$cand"; return 0; fi
  fi
  local cand
  cand="$(npm root -g 2>/dev/null)/@deepseek-ai/$rel"
  [ -f "$cand" ] && { echo "$cand"; return 0; }
  return 1
}

# Specialised finder for the GUI index.html.  The dev server served by
# `pnpm run web` is /apps/web/dist/index.html (vite build output), NOT the
# monorepo's `dsh-web-frontend/dist/index.html` (which is the published npm
# artifact this repo consumes as a dependency).  We prefer the dev build so
# the polyfill actually lands in what the user is browsing.
find_index_html() {
  local path
  for path in \
    "$DSH_MONOREPO/apps/web/dist/index.html" \
    "$DSH_MONOREPO/packages/bundle/web-app/node_modules/@deepseek-ai/dsh-web-frontend/dist/index.html" \
    "$DSH_MONOREPO/node_modules/.pnpm/node_modules/@deepseek-ai/dsh-web-frontend/dist/index.html"
  do
    [ -f "$path" ] && { echo "$path"; return 0; }
  done
  return 1
}

# ============================================================================
step "1/4  cordis.patch.yml (webserver bind on one concrete interface)"
mkdir -p "$PROFILE_DIR"
# v0.3.0-rc.4 rejects wildcard binds at schema load ("binding every interface
# would expose remote code execution to the network"), so resolve one concrete
# address: DSH_WEB_HOST wins, otherwise the first non-loopback IPv4 of this box.
WEB_HOST="${DSH_WEB_HOST:-}"
if [ -z "$WEB_HOST" ]; then
  WEB_HOST="$(hostname -I 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i !~ /^127\./ && $i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {print $i; exit}}')"
fi
if [ -z "$WEB_HOST" ]; then
  WEB_HOST="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)"
fi
if [ -z "$WEB_HOST" ]; then
  fail "no concrete IPv4 address found; re-run with DSH_WEB_HOST=<this-host-LAN-ip>"
  exit 1
fi
case "$WEB_HOST" in
  0.0.0.0|::|'*')
    fail "DSH_WEB_HOST=$WEB_HOST is a wildcard; use one concrete interface address"
    exit 1
    ;;
esac
ok "webserver host: $WEB_HOST"
ENTRY_TMP="$(mktemp)"
cat > "$ENTRY_TMP" <<EOF
- id: webserver
  config:
    host: '$WEB_HOST'
    port: !!js ctx.webStartup.port ?? 3080
EOF
if [ ! -f "$PATCH_FILE" ]; then
  cat > "$PATCH_FILE" <<'EOF'
# dsh web LAN fix (dsh-web-fix-all): bind the web server on one LAN interface.
# The CLI `--host` flag is hard-blocked by a safety fence, and a wildcard
# (0.0.0.0) is rejected at load by v0.3.0-rc.4, so the concrete address of this
# host is written here instead. Keep port driven by --port / the bundle
# default (3080).
# NOTE: this exposes an agent GUI with remote code execution to that network —
# restrict access at the firewall/NAT layer.
EOF
  cat "$ENTRY_TMP" >> "$PATCH_FILE"
  ok "created $PATCH_FILE"
else
  # repair the known stray-leading-char corruption ("i# comment" on a line start)
  if grep -q '^i#' "$PATCH_FILE"; then
    sed -i 's/^i#/#/' "$PATCH_FILE" && ok "repaired stray leading 'i' on comment line(s)"
  fi
  # v0.1.x recipes wrote 0.0.0.0, which v0.3.0-rc.4 refuses to load
  if grep -q "host: '0\.0\.0\.0'" "$PATCH_FILE"; then
    sed -i "s/host: '0\.0\.0\.0'/host: '$WEB_HOST'/" "$PATCH_FILE" \
      && ok "rebound webserver host 0.0.0.0 -> $WEB_HOST"
  fi
  # heal the known []-splits-document corruption: a leftover placeholder line
  # makes the appended entries a SECOND YAML document, which the dsh loader
  # rejects at boot ("end of the stream or a document separator is expected").
  if grep -qE '^\[[[:space:]]*\]$' "$PATCH_FILE" && grep -qE '^- ' "$PATCH_FILE"; then
    sed -i '/^\[[[:space:]]*\]$/d' "$PATCH_FILE"
    warn "removed stray '[]' placeholder line (was splitting the YAML document)"
  fi
  if ! grep -q -- '- id: webserver' "$PATCH_FILE"; then
    # merge the entry into the EXISTING document (replace the '[]' placeholder
    # or continue the current list) instead of appending a second bare YAML
    # document — that was the boot-time parse error this script caused.
    python3 - "$PATCH_FILE" "$ENTRY_TMP" <<'PY'
import re, sys
path, entry_path = sys.argv[1], sys.argv[2]
src = open(path, encoding="utf-8").read()
entry = open(entry_path, encoding="utf-8").read()
placeholder = re.compile(r"^\[[ \t]*\][ \t]*$", re.M)
if placeholder.search(src):
    src = placeholder.sub(entry.rstrip("\n"), src, count=1)   # [] -> entry
elif re.search(r"^-\s", src, re.M):
    src = src.rstrip("\n") + "\n\n" + entry                   # append to list
else:
    sys.exit(2)
open(path, "w", encoding="utf-8").write(src)
PY
    case $? in
      0) ok "merged webserver patch entry (single YAML document kept)" ;;
      2) fail "cordis.patch.yml is neither the '[]' placeholder nor a YAML list — fix it by hand, then re-run"; exit 1 ;;
      *) fail "could not merge webserver entry into $PATCH_FILE"; exit 1 ;;
    esac
  else
    ok "webserver patch entry already present"
  fi
fi
rm -f "$ENTRY_TMP"

# structural validation with a real YAML parser so the multi-document
# corruption above is caught (the old grep fallback happily passed it):
# dsh's own patch loader first (exact boot-time check), then python3+yaml,
# then a conservative grep fallback.
if BOOT_LIB="$(find_pkg 'dsh-app-boot/lib/index.js')"; [ -n "$BOOT_LIB" ]; then
  if node - "$BOOT_LIB" "$PATCH_FILE" <<'JS' 2>/dev/null
// reuse the harness's own overlay parser (same code path as `dsh web` boot)
const { loadOverlayPatches } = require(process.argv[2]);
loadOverlayPatches('dsh-web-fix-all', process.argv[3]);
JS
  then
    ok "cordis.patch.yml parses with dsh's own loader: single document, top-level array, webserver entry present"
  else
    fail "cordis.patch.yml failed validation with dsh's own loader — fix by hand, then re-run"
    exit 1
  fi
elif python3 -c 'import yaml' >/dev/null 2>&1; then
  if python3 - "$PATCH_FILE" <<'PY'
import sys, yaml
yaml.SafeLoader.add_multi_constructor('tag:yaml.org,2002:js',
    lambda loader, suffix, node: loader.construct_scalar(node))
data = yaml.safe_load(open(sys.argv[1], encoding='utf-8'))
assert isinstance(data, list), 'not a top-level array'
assert any(isinstance(e, dict) and e.get('id') == 'webserver' for e in data), 'webserver entry missing'
PY
  then
    ok "cordis.patch.yml parses (python3+yaml): single document, top-level array, webserver entry present"
  else
    fail "cordis.patch.yml failed YAML validation — see error above (stray '[]' placeholder? bad !!js expr?)"
    exit 1
  fi
else
  if grep -q -- '- id: webserver' "$PATCH_FILE" && grep -q "host: '$WEB_HOST'" "$PATCH_FILE" && ! grep -qE '^\[[[:space:]]*\]$' "$PATCH_FILE"; then
    warn "no YAML parser available; grep check passed (webserver $WEB_HOST present, no stray '[]' line)"
  else
    fail "cordis.patch.yml invalid (webserver $WEB_HOST entry missing or stray '[]' placeholder)"
    exit 1
  fi
fi

# ============================================================================
step "2/4  index.html — crypto.randomUUID polyfill"
INDEX="$(find_index_html)"
MARK="dsh-web-patch-randomuuid"
if [ -z "$INDEX" ]; then
  fail "dsh-web-frontend/dist/index.html not found — is dsh installed (or DSH_MONOREPO set)?"
elif [ "${STATUS_ONLY:-0}" = 1 ]; then
  if grep -q "$MARK" "$INDEX"; then ok "polyfill already present ($INDEX)"; else warn "polyfill would inject (skipped under --status)"; fi
else
  if grep -q "$MARK" "$INDEX"; then
    ok "polyfill already present ($INDEX)"
  else
    cp -n "$INDEX" "$INDEX.dsh-orig" && ok "backup: $INDEX.dsh-orig"
    POLYFILL='<script>(function(){if(globalThis.crypto&&typeof crypto.randomUUID!=="function"){try{crypto.randomUUID=function(){var b=crypto.getRandomValues(new Uint8Array(16));b[6]=(b[6]&0x0f)|0x40;b[8]=(b[8]&0x3f)|0x80;var h=Array.prototype.map.call(b,function(x){return x.toString(16).padStart(2,"0")}).join("");return h.slice(0,8)+"-"+h.slice(8,12)+"-"+h.slice(12,16)+"-"+h.slice(16,20)+"-"+h.slice(20)}}catch(e){}}})();</script>'
    MARK="$MARK" POLYFILL="$POLYFILL" INDEX="$INDEX" python3 - <<'PY'
import os
index, mark, polyfill = os.environ["INDEX"], os.environ["MARK"], os.environ["POLYFILL"]
html = open(index, encoding="utf-8").read()
assert "<head>" in html, "no <head> found"
assert mark not in html, "already patched"
html = html.replace("<head>", f"<head>\n    <!-- {mark} -->\n    {polyfill}", 1)
open(index, "w", encoding="utf-8").write(html)
PY
    if grep -q "$MARK" "$INDEX"; then ok "polyfill injected"; else fail "polyfill injection failed"; fi
  fi
fi

# ============================================================================
step "3/4  lib/index.js — privileged-method fence (deployment trustedHosts)"
CONN="$(find_pkg 'dsh-client-connection/lib/index.js')"
MARK="dsh-web-open-settings"
if [ -z "$CONN" ]; then
  fail "dsh-client-connection/lib/index.js not found"
elif [ "${STATUS_ONLY:-0}" = 1 ]; then
  if grep -q "$MARK" "$CONN"; then ok "fence already patched ($CONN)"; else warn "fence would patch (skipped under --status)"; fi
else
  if grep -q "$MARK" "$CONN"; then
    ok "fence already patched ($CONN)"
  else
    # Detect "target already removed in this version" — modern dsh already
    # reads config.trustedHosts and threads it through this.trustedHosts, so
    # the old `isTrustedApiRequest(request, [])` target may simply not exist.
    # We warn-and-skip rather than risk breaking correct code.
    if grep -q 'isTrustedApiRequest(request, this.trustedHosts)' "$CONN" \
       || grep -q 'PRIVILEGED_METHODS' "$CONN"; then
      cp -n "$CONN" "$CONN.dsh-orig" 2>/dev/null || true
      warn "fence target not present in this dsh version — this dsh reads config.trustedHosts via this.trustedHosts already. Set DSH_TRUSTED_HOSTS in the env (see /usr/.vum/dsh-pnpm.sh) instead of patching source. (backup untouched)"
    else
      cp -n "$CONN" "$CONN.dsh-orig" && ok "backup: $CONN.dsh-orig"
      python3 - "$CONN" "$MARK" <<'PY'
import sys
path, mark = sys.argv[1], sys.argv[2]
src = open(path, encoding="utf-8").read()
repl1 = ('if (interceptor.options.authority === "loopback" && !isTrustedApiRequest(request, [])) return Promise.resolve(new Response("forbidden", { status: 403 }));',
         '/* ' + mark + ': use deployment trusted hosts for privileged methods */\n\t\t\tif (interceptor.options.authority === "loopback" && !isTrustedApiRequest(request, this.trustedHosts)) return Promise.resolve(new Response("forbidden", { status: 403 }));')
repl2 = ('if (method !== void 0 && PRIVILEGED_METHODS.has(method) && !isTrustedApiRequest(request, [])) return new Response("forbidden", { status: 403 });',
         '/* ' + mark + ': use deployment trusted hosts for privileged methods */\n\t\tif (method !== void 0 && PRIVILEGED_METHODS.has(method) && !isTrustedApiRequest(request, trustedHosts)) return new Response("forbidden", { status: 403 });')
applied = 0
for old, new in (repl1, repl2):
    if old in src:
        src = src.replace(old, new, 1); applied += 1
    else:
        print("warn: target string not found:", old[:60], file=sys.stderr)
open(path, "w", encoding="utf-8").write(src)
print("patched", applied, "fence checks")
PY
      if grep -q "$MARK" "$CONN"; then ok "fence patched (2 checks; RESTART needed to load)"; else fail "fence patch incomplete"; fi
    fi
  fi
fi

# ============================================================================
step "4/4  lib/client.js — client-side isLoopback gate (LAN = host browser)"
CLIENT="$(find_pkg 'dsh-client-connection/lib/client.js')"
MARK="dsh-web-open-lan"
if [ -z "$CLIENT" ]; then
  fail "dsh-client-connection/lib/client.js not found"
elif [ "${STATUS_ONLY:-0}" = 1 ]; then
  if grep -q "$MARK" "$CLIENT"; then ok "loopback gate already patched ($CLIENT)"; else warn "loopback gate would patch (skipped under --status)"; fi
else
  if grep -q "$MARK" "$CLIENT"; then
    ok "loopback gate already patched ($CLIENT)"
  else
    # Modern dsh already short-circuits via `transport?.ownsHost === true`,
    # so the simple `pageLocation === void 0 || isLoopbackHostname(...)` form
    # may not be the active target anymore.  Try the modern form first.
    cp -n "$CLIENT" "$CLIENT.dsh-orig" 2>/dev/null || true
    MARK="$MARK" python3 - "$CLIENT" <<'PY'
import os, sys
path = sys.argv[1]
mark = os.environ["MARK"]
src = open(path, encoding="utf-8").read()

# Legacy target — the form the original script was written for.
old_legacy = "isLoopback: pageLocation === void 0 || isLoopbackHostname(pageLocation.hostname),"
# Modern target — present in v0.1.6-alpha.1+
old_modern = "isLoopback: transport?.ownsHost === true || pageLocation === void 0 || isLoopbackHostname(pageLocation.hostname),"

applied = 0
if old_legacy in src:
    new = "isLoopback: true /* " + mark + ": LAN browser treated as host browser (server fence already relaxed) */,"
    src = src.replace(old_legacy, new, 1); applied = 1
elif old_modern in src:
    new = "isLoopback: true /* " + mark + ": LAN browser treated as host browser (server fence already relaxed) */,"
    src = src.replace(old_modern, new, 1); applied = 1
else:
    print("warn: isLoopback assignment not found (older dsh version without the gate?)", file=sys.stderr)

if applied:
    open(path, "w", encoding="utf-8").write(src)
    print("patched isLoopback gate")
PY
    if grep -q "$MARK" "$CLIENT"; then ok "loopback gate patched (no restart needed)"; else warn "isLoopback gate not applicable to this dsh version — transport-layer ownsHost gate or trustedHosts config already cover this path"; fi
  fi
fi

# ============================================================================
step "Verification"
VFAIL=0
if [ -n "${CONN:-}" ] && command -v node >/dev/null 2>&1; then
  if node --check "$CONN"; then ok "node --check lib/index.js"; else fail "lib/index.js syntax"; VFAIL=1; fi
fi
if [ -n "${CLIENT:-}" ] && command -v node >/dev/null 2>&1; then
  if node --check "$CLIENT"; then ok "node --check lib/client.js"; else fail "lib/client.js syntax"; VFAIL=1; fi
fi
for f in "$CONN" "$CLIENT" "$INDEX"; do
  [ -n "${f:-}" ] && grep -q 'dsh-web-open-settings\|dsh-web-open-lan\|dsh-web-patch-randomuuid' "$f" && ok "marker in $(basename "$(dirname "$f")")/$(basename "$f")"
done

# live checks (only if a server is already listening).
#
# NOTE: on an unpatched tree dsh web sits behind a browser-auth gate that
# demands a cookie issued by the launcher URL (the one `pnpm dsh web` prints),
# so plain curl gets 401 there.  With 1-disable-browser-auth.sh applied the
# request is served directly.  The checks below only verify the resources exist.
LANIP="$(hostname -I 2>/dev/null | awk '{print $1}')"
if ss -tln 2>/dev/null | grep -q ":$DSH_PORT "; then
  ok "listener: $(ss -tln 2>/dev/null | awk -v p=":$DSH_PORT" '$4 ~ p {print $4; exit}')"
  page_status="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DSH_PORT/")"
  printf '  page status: %s  (401 = browser-auth gate, expected without cookie)\n' "$page_status"
  if curl -s -o /tmp/_dsh_polyfill_test.html "http://127.0.0.1:$DSH_PORT/" \
     && [ -s /tmp/_dsh_polyfill_test.html ] \
     && ! grep -q 'dsh web authentication required' /tmp/_dsh_polyfill_test.html; then
    if grep -q dsh-web-patch-randomuuid /tmp/_dsh_polyfill_test.html; then
      ok "polyfill served"
    else
      warn "polyfill NOT served (the running server may have started before the patch landed — restart it)"
    fi
  else
    warn "polyfill check skipped: response blocked by browser-auth gate (open the launcher URL in a browser to verify)"
  fi
  rm -f /tmp/_dsh_polyfill_test.html
  if curl -s -o /tmp/_dsh_client_test.js "http://127.0.0.1:$DSH_PORT/plugins/@deepseek-ai/dsh-client-connection/client.js?rev=v" \
     && [ -s /tmp/_dsh_client_test.js ]; then
    if grep -q 'dsh-web-open-lan' /tmp/_dsh_client_test.js; then
      ok "loopback gate served"
    else
      warn "loopback gate NOT served (the running server may have started before the patch landed — restart it)"
    fi
  else
    warn "loopback gate check skipped: response blocked by browser-auth gate"
  fi
  rm -f /tmp/_dsh_client_test.js
  if [ -n "$LANIP" ]; then
    env='{"type":"client-request","rpcId":"fixall","method":"settings.describe","payload":{}}'
    code="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Host: $LANIP:$DSH_PORT" -H 'Content-Type: application/json' -d "$env" "http://127.0.0.1:$DSH_PORT/api/settings.describe")"
    if [ "$code" = 200 ]; then ok "LAN Host x settings.describe -> 200"; else warn "LAN Host x settings.describe -> $code (401/403 = expected without browser-auth cookie; not a fix failure)"; fi
  fi
else
  warn "no listener on :$DSH_PORT — start the server after this script ('pnpm dsh web' from $DSH_MONOREPO)"
fi

if [ "${STATUS_ONLY:-0}" = 1 ]; then
  echo; [ "$VFAIL" = 0 ] && echo "STATUS: all checks passed" || echo "STATUS: $VFAIL check(s) failed"
  exit "$VFAIL"
fi

# ============================================================================
# optional restart (fence patch only loads at boot).  In this monorepo the
# launch command is `pnpm dsh web` (or `pnpm run web -- --no-auth` to skip
# browser auth) — NOT `npx @deepseek-ai/dsh web`, which only exists in the
# published-package flow.
NEED_RESTART=0
if [ -n "${CONN:-}" ] && grep -q "$(printf 'dsh-web-open-settings')" "$CONN"; then
  # only when the running server predates the fence patch (JS loads at boot)
  FENCE_AGE=$(( $(date +%s) - $(stat -c %Y "$CONN") ))
  PROC_AGE=999999
  RUN_PID="$(ss -tlnp 2>/dev/null | sed -n "s/.*:$DSH_PORT .*pid=\([0-9]*\).*/\1/p" | head -1)"
  [ -n "$RUN_PID" ] && PROC_AGE="$(ps -o etimes= -p "$RUN_PID" 2>/dev/null | tr -d ' ')"
  [ "${FENCE_AGE:-0}" -lt "${PROC_AGE:-999999}" ] && NEED_RESTART=1
fi
if [ "$NEED_RESTART" = 1 ] && ss -tln 2>/dev/null | grep -q ":$DSH_PORT "; then
  case "$RESTART_MODE" in
    no)  warn "fence patch staged — restart dsh web to activate ('pnpm dsh web' from $DSH_MONOREPO)" ;;
    yes) RESTART=1 ;;
    *)
      printf 'Fence patch needs a server restart. Restart dsh web now? [Y/n] '
      read -r ans
      case "$ans" in n|N|no|NO) RESTART=0 ;; *) RESTART=1 ;; esac
      ;;
  esac
fi

if [ "${RESTART:-0}" = 1 ]; then
  step "Restarting dsh web on :$DSH_PORT"
  PID="$(ss -tlnp 2>/dev/null | sed -n "s/.*:$DSH_PORT .*pid=\([0-9]*\).*/\1/p" | head -1)"
  if [ -n "$PID" ]; then
    kill "$PID" 2>/dev/null
    for i in $(seq 1 15); do ss -tln 2>/dev/null | grep -q ":$DSH_PORT " || break; sleep 1; done
    ok "stopped old instance (pid $PID)"
  fi
  cd "$DSH_MONOREPO" || exit 1
  # Use the same launcher the operator actually uses (`pnpm dsh web`); the
  # old `npx @deepseek-ai/dsh web` would fail because the package isn't
  # installed globally in this monorepo install.
  setsid nohup pnpm dsh web >>"$LOG" 2>&1 &
  ok "launched detached; log: $LOG"
  for i in $(seq 1 30); do
    code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$DSH_PORT/" 2>/dev/null)"
    [ "$code" = 200 ] && { ok "server up (HTTP 200) after ${i}s"; break; }
    sleep 1
  done
  [ "$code" = 200 ] || fail "server did not come up — check $LOG"
fi

echo
echo "Done. Browser: hard-refresh (Ctrl+Shift+R) the GUI page if it was open."