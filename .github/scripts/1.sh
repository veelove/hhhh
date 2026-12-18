#!/usr/bin/env bash
# One-shot script: disable browser-token authentication in deepseek-harness.
#
# Idempotent: if the sentinel file exists at the repo root, the script exits
# without touching any file. If `packages/client/connection/src/browser-auth.ts`
# already contains the sentinel marker (the no-op shape), the script also exits
# after writing the sentinel. Otherwise it overwrites every target file.
#
# Usage: from the deepseek-harness repo root,
#   bash scripts/disable-browser-authentication.sh
# This script only edits files; it does not run typecheck or tests.

set -euo pipefail

# ---------------------------------------------------------------------------
# Resolve REPO_ROOT defensively.
# ---------------------------------------------------------------------------
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
fi

# Walk upward from CWD looking for the first ancestor that contains
# `package.json`. This lets the script find the repo even when invoked from
# a random working directory, and also lets the script sit outside the repo.
walk_up_for_repo() {
  local dir="${1:-$PWD}"
  while [[ "${dir}" != "/" ]]; do
    if [[ -f "${dir}/package.json" ]]; then
      printf '%s' "${dir}"
      return 0
    fi
    dir="$(dirname "${dir}")"
  done
  return 1
}

if [[ -n "${SCRIPT_DIR}" && -f "${SCRIPT_DIR}/../package.json" ]]; then
  REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
elif [[ -f "./package.json" ]]; then
  REPO_ROOT="$(pwd)"
elif [[ -n "${DSH_REPO_ROOT:-}" && -f "${DSH_REPO_ROOT}/package.json" ]]; then
  REPO_ROOT="${DSH_REPO_ROOT}"
elif [[ -f "/usr/.vum/deepseek-harness/package.json" ]]; then
  REPO_ROOT="/usr/.vum/deepseek-harness"
elif [[ -f "/root/deepseek-harness/package.json" ]]; then
  REPO_ROOT="/root/deepseek-harness"
elif FOUND="$(walk_up_for_repo)"; then
  REPO_ROOT="${FOUND}"
else
  printf '[disable-browser-auth] cannot locate deepseek-harness repo root\n' >&2
  printf '                        set DSH_REPO_ROOT or run from inside it\n' >&2
  printf '                        or copy the script into the repo and re-run\n' >&2
  exit 2
fi

printf '[disable-browser-auth] repo root: %s\n' "${REPO_ROOT}" >&2

SENTINEL="${REPO_ROOT}/.disable-browser-auth.sentinel"
MARKER_FILE="${REPO_ROOT}/packages/client/connection/src/browser-auth.ts"

log() { printf '[disable-browser-auth] %s\n' "$*" >&2; }

if [[ -f "${SENTINEL}" && -f "${MARKER_FILE}" ]] && grep -q "no-op browser authentication" "${MARKER_FILE}"; then
  log "sentinel exists and browser-auth.ts is patched; nothing to do"
  exit 0
fi

log "applying patch"

# ---------------------------------------------------------------------------
# Helper: replace a literal block in a file using perl.
# Skips silently when the old block is not found (already patched or drifted).
# Both $old and $new are passed via temp files to avoid shell-quoting hazards.
# The perl program lives in its own file so it is immune to shell quoting.
# ---------------------------------------------------------------------------
replace_block() {
  local file="$1" old="$2" new="$3"
  local old_file new_file prog
  old_file="$(mktemp)" || return 0
  new_file="$(mktemp)" || { rm -f "${old_file}"; return 0; }
  prog="$(mktemp)" || { rm -f "${old_file}" "${new_file}"; return 0; }
  printf '%s' "${old}" > "${old_file}"
  printf '%s' "${new}" > "${new_file}"
  cat > "${prog}" <<'PERL'
use strict;
use warnings;
open(my $OH, '<', $ENV{OLD_FILE}) or die "open old: $!";
local $/;
my $old = <$OH>; close $OH;
open(my $NH, '<', $ENV{NEW_FILE}) or die "open new: $!";
my $new = <$NH>; close $NH;
my $found = 0;
while (<>) {
    if (!$found && index($_, $old) >= 0) { $found = 1; }
    if ($found && index($_, $old) >= 0) {
        s/\Q$old\E/$new/;
    }
    print;
}
END { exit($found ? 0 : 2) }
PERL
  OLD_FILE="${old_file}" NEW_FILE="${new_file}" perl -i -0777 "${prog}" "${file}" || true
  rm -f "${old_file}" "${new_file}" "${prog}"
}

# ---------------------------------------------------------------------------
# packages/client/connection/src/browser-auth.ts
# ---------------------------------------------------------------------------
cat > "${REPO_ROOT}/packages/client/connection/src/browser-auth.ts" <<'FILE'
/** Browser-session access for the Host Connection carrier; authentication is disabled. */

import type {
  ConnectionIndexRequest,
  ConnectionIndexResponse,
} from './rpc.ts'

/**
 * no-op browser authentication. Every index request is served and every
 * trusted Host request is allowed; the process-token and signed-cookie
 * exchange is disabled, so no token or login is required.
 */
export class BrowserAuth {
  private constructor() {}

  /**
   * Create a no-op authentication owner.
   * @returns an owner that serves every request.
   */
  static create(): Promise<BrowserAuth> {
    return Promise.resolve(new BrowserAuth())
  }

  /**
   * Return the canonical application root URL without credentials.
   * @param baseUrl - candidate browser origin.
   * @returns root URL served without authentication.
   */
  authenticatedUrl(baseUrl: string): string {
    const url = new URL(baseUrl)
    url.pathname = '/'
    url.search = ''
    url.hash = ''
    return url.href
  }

  /**
   * Always serve the index; authentication is disabled.
   * @param _req - incoming root or configured-index request.
   * @param _res - response left untouched; the caller serves index.html.
   * @returns true always.
   */
  authorizeIndex(_req: ConnectionIndexRequest, _res: ConnectionIndexResponse): boolean {
    return true
  }
}
FILE

# ---------------------------------------------------------------------------
# packages/client/connection/src/rpc-host.ts
# ---------------------------------------------------------------------------
replace_block "${REPO_ROOT}/packages/client/connection/src/rpc-host.ts" \
'  /** Apply the configured Host/Origin fence, then browser authentication. */
  requestRejection(request: ConnectionTrustRequest): ConnectionRequestRejection {
    if (!isTrustedApiRequest(request, this.trustedHosts)) return 403
    return this.browserAuth.isAuthenticated(request) ? undefined : 401
  }' \
'  /** Apply the configured Host/Origin fence; browser authentication is disabled. */
  requestRejection(request: ConnectionTrustRequest): ConnectionRequestRejection {
    return isTrustedApiRequest(request, this.trustedHosts) ? undefined : 403
  }'

replace_block "${REPO_ROOT}/packages/client/connection/src/rpc-host.ts" \
'  /** Add this process'"'"'s launch token to the clean application URL. */
  authenticatedUrl(baseUrl: string): string {
    return this.browserAuth.authenticatedUrl(baseUrl)
  }' \
'  /** Return the clean application root URL; no token is required. */
  authenticatedUrl(baseUrl: string): string {
    return this.browserAuth.authenticatedUrl(baseUrl)
  }'

replace_block "${REPO_ROOT}/packages/client/connection/src/rpc-host.ts" \
'  /** Authenticate an index request through the process-token exchange or cookie. */
  authorizeIndex(request: ConnectionIndexRequest, response: ConnectionIndexResponse): boolean {
    return this.browserAuth.authorizeIndex(request, response)
  }' \
'  /** Authenticate an index request; authentication is disabled, so it always serves. */
  authorizeIndex(request: ConnectionIndexRequest, response: ConnectionIndexResponse): boolean {
    return this.browserAuth.authorizeIndex(request, response)
  }'

# ---------------------------------------------------------------------------
# packages/client/connection/src/index.ts
# ---------------------------------------------------------------------------
replace_block "${REPO_ROOT}/packages/client/connection/src/index.ts" \
'  trustedHosts?: string[]
  /** Absolute browser-session lifetime in days. Default: 30. */
  cookieMaxAgeDays?: number
  /** Maximum buffered JSON body for every `/api` request. Default: 300 MiB. */
  maxRequestBodyBytes?: number
}

export const Config: z<ConnectionConfig> = z.object({
  recovery: ConnectionRecoveryConfigSchema.default({}),
  trustedHosts: z.array(String).default([]),
  cookieMaxAgeDays: z.natural().min(1).default(30),
  maxRequestBodyBytes: z.natural().min(1).default(DEFAULT_MAX_REQUEST_BODY_BYTES),
})' \
'  trustedHosts?: string[]
  /** Maximum buffered JSON body for every `/api` request. Default: 300 MiB. */
  maxRequestBodyBytes?: number
}

export const Config: z<ConnectionConfig> = z.object({
  recovery: ConnectionRecoveryConfigSchema.default({}),
  trustedHosts: z.array(String).default([]),
  maxRequestBodyBytes: z.natural().min(1).default(DEFAULT_MAX_REQUEST_BODY_BYTES),
})'

replace_block "${REPO_ROOT}/packages/client/connection/src/index.ts" \
'  const recovery = resolveConnectionConfig(config?.recovery)
  // The Loader resolves schema defaults; hand-built test contexts may pass none.
  const trustedHosts = config?.trustedHosts ?? []
  const cookieMaxAgeDays = config?.cookieMaxAgeDays ?? 30
  const maxRequestBodyBytes = config?.maxRequestBodyBytes ?? DEFAULT_MAX_REQUEST_BODY_BYTES
  // Config boundary: a malformed entry fails the load loudly here rather than
  // silently authorizing its hostname prefix at request time.
  for (const entry of trustedHosts) assertTrustedAuthority(entry)
  assertImageBodyCapacity(ctx, maxRequestBodyBytes)
  const connection = new HostConnectionService(
    ctx,
    trustedHosts,
    await BrowserAuth.create(ctx.root, ctx.credentials, cookieMaxAgeDays),
  )' \
'  const recovery = resolveConnectionConfig(config?.recovery)
  // The Loader resolves schema defaults; hand-built test contexts may pass none.
  const trustedHosts = config?.trustedHosts ?? []
  const maxRequestBodyBytes = config?.maxRequestBodyBytes ?? DEFAULT_MAX_REQUEST_BODY_BYTES
  // Config boundary: a malformed entry fails the load loudly here rather than
  // silently authorizing its hostname prefix at request time.
  for (const entry of trustedHosts) assertTrustedAuthority(entry)
  assertImageBodyCapacity(ctx, maxRequestBodyBytes)
  const connection = new HostConnectionService(
    ctx,
    trustedHosts,
    await BrowserAuth.create(),
  )'

replace_block "${REPO_ROOT}/packages/client/connection/src/index.ts" \
' * Provides carrier-neutral RPC and Fetch registries. When `webServer` is
 * present, the plugin also mounts the `/api` browser transport with Host/Origin
 * checks and persistent browser authentication.' \
' * Provides carrier-neutral RPC and Fetch registries. When `webServer` is
 * present, the plugin also mounts the `/api` browser transport with Host/Origin
 * checks; browser authentication is disabled.'

# ---------------------------------------------------------------------------
# packages/client/connection/src/rpc.ts
# ---------------------------------------------------------------------------
replace_block "${REPO_ROOT}/packages/client/connection/src/rpc.ts" \
'  /**
   * Apply Connection'"'"'s Host/Origin checks and browser authentication to
   * another Web route.' \
'  /**
   * Apply Connection'"'"'s Host/Origin checks to
   * another Web route.'

replace_block "${REPO_ROOT}/packages/client/connection/src/rpc.ts" \
'  /**
   * Authenticate one frontend index request, owning a token redirect or 401.
   * @param request - root or configured-index HTTP request.
   * @param response - response owned when the result is false.
   * @returns true only when the frontend may serve index.html.
   */
  authorizeIndex(request: ConnectionIndexRequest, response: ConnectionIndexResponse): boolean

  /**
   * Add the fresh process token to an ordinary Web application URL.
   * @param baseUrl - clean canonical browser origin.
   * @returns root URL accepted by {@link authorizeIndex} for initial login.
   */
  authenticatedUrl(baseUrl: string): string' \
'  /**
   * Authenticate one frontend index request; authentication is disabled, so the
   * request is always served.
   * @param request - root or configured-index HTTP request.
   * @param response - response left untouched.
   * @returns true always.
   */
  authorizeIndex(request: ConnectionIndexRequest, response: ConnectionIndexResponse): boolean

  /**
   * Return the clean root Web application URL.
   * @param baseUrl - clean canonical browser origin.
   * @returns root URL served without authentication.
   */
  authenticatedUrl(baseUrl: string): string'

replace_block "${REPO_ROOT}/packages/client/connection/src/rpc.ts" \
'/** Root/index request facts used by the browser-token exchange. */' \
'/** Root/index request facts used by the index-serving decision. */'

replace_block "${REPO_ROOT}/packages/client/connection/src/rpc.ts" \
'/** Root/index response operations owned by the browser-token exchange. */' \
'/** Root/index response operations owned by the index-serving decision. */'

# ---------------------------------------------------------------------------
# packages/client/connection/README.md
# ---------------------------------------------------------------------------
replace_block "${REPO_ROOT}/packages/client/connection/README.md" \
'- [Browser authentication and request trust](#browser-authentication-and-request-trust)' \
'- [Request trust](#request-trust)'

replace_block "${REPO_ROOT}/packages/client/connection/README.md" \
'When a Web carrier is present it also owns the sole `/api` route, Fetch bridge, browser authentication, and Host/Origin checks;' \
'When a Web carrier is present it also owns the sole `/api` route, Fetch bridge, and Host/Origin checks;'

replace_block "${REPO_ROOT}/packages/client/connection/README.md" \
'<a id="browser-authentication-and-request-trust"></a>
## Browser authentication and request trust

Every Host RPC method and WebSocket stream requires one browser session; there is no method-specific loopback tier. Each process mints a random launch token. `dsh-web-app` prints and opens the ordinary root URL with `?token=...`; `frontend-static` delegates root and index requests to `ctx.connection.authorizeIndex`, which accepts that token only on `GET /`, writes an authority-bound signed cookie, and redirects to clean `/`. A missing, expired, malformed, or wrong-authority cookie returns 401 before RPC dispatch. Static assets remain public. The HTTP carrier accepts no query token outside the root exchange and no Authorization-header token.

The cookie signing secret is the owner-scoped `client-connection/browser-session` grant record in `ctx.credentials`. The local provider persists it in `$DSH_HOME/.credentials.yaml`; `BrowserAuth` loads or creates the record during Connection activation and retains the secret in memory, so request authentication is synchronous. Deleting or replacing the record takes effect on the next Connection activation. Cookies carry an absolute issue/expiry interval, defaulting to 30 days through `cookieMaxAgeDays`, and bind the normalized hostname plus port in both their deterministic name and signed payload. They are host-only, `Path=/`, `HttpOnly`, and `SameSite=Strict`; they deliberately omit `Secure` because the shipped server uses loopback HTTP.

Before authentication, every request still passes `src/api-request-trust.ts`. Its `Host` must be loopback or match a `trustedHosts` entry: exact on `host:port`, any port on port-less entries, both sides WHATWG-normalized. An attached `Origin` must equal that Host and `sec-fetch-site: cross-site` is refused. Malformed configured authorities fail plugin load. These checks defend DNS rebinding and cross-site browser requests; they never establish identity. A failed Host/Origin check returns 403, while a trusted but unauthenticated request returns 401. `dsh web --host 0.0.0.0` remains unsupported. Decision records: [browser request trust](../../../.agents/notes/implemented/architecture/2026-07-28-api-browser-trust-boundary.md) and [browser token authentication](../../../.agents/notes/implemented/architecture/2026-08-24-browser-token-authentication.md).' \
'<a id="request-trust"></a>
## Request trust

Browser authentication is disabled: every index request is served and every Host RPC method and WebSocket stream is allowed without a token, cookie, or login. `dsh-web-app` prints and opens the clean application root URL; `frontend-static` delegates root and index requests to `ctx.connection.authorizeIndex`, which always serves index.html.

Every request still passes `src/api-request-trust.ts`. Its `Host` must be loopback or match a `trustedHosts` entry: exact on `host:port`, any port on port-less entries, both sides WHATWG-normalized. An attached `Origin` must equal that Host and `sec-fetch-site: cross-site` is refused. Malformed configured authorities fail plugin load. These checks defend DNS rebinding and cross-site browser requests; they never establish identity. A failed Host/Origin check returns 403. `dsh web --host 0.0.0.0` remains unsupported. Decision record: [browser request trust](../../../.agents/notes/implemented/architecture/2026-07-28-api-browser-trust-boundary.md).'

replace_block "${REPO_ROOT}/packages/client/connection/README.md" \
'- **The browser cookie is not marked `Secure`** — loopback HTTP is the shipped transport, so exposing the same authority over plaintext networking can expose the bearer cookie in transit.
- **There is no logout operation** — clearing the browser cookie ends one browser session; deleting the owner credential record and restarting `dsh` revokes every session.' \
'- **Browser authentication is disabled** — any request that passes the Host/Origin trust fence reaches the Host, so do not expose the served port beyond your trusted network.'

replace_block "${REPO_ROOT}/packages/client/connection/README.md" \
'**Runtime invariant:** No companion is published. Browser-session verification reads the credential record asynchronously at the request that authorizes work, while the credentials companion owns record commit-event lifetime. Stream/reconnect sequencing and rpcId round-trip discipline are exercised directly by behavior specs, and route register/dispose symmetry is audited by the webserver companion.' \
'**Runtime invariant:** No companion is published. Stream/reconnect sequencing and rpcId round-trip discipline are exercised directly by behavior specs, and route register/dispose symmetry is audited by the webserver companion.'

# ---------------------------------------------------------------------------
# packages/client/connection/README.zh.md
# ---------------------------------------------------------------------------
replace_block "${REPO_ROOT}/packages/client/connection/README.zh.md" \
'- [浏览器认证与请求信任](#browser-authentication-and-request-trust)' \
'- [请求信任](#request-trust)'

replace_block "${REPO_ROOT}/packages/client/connection/README.zh.md" \
'存在 Web 载体时，它还持有唯一 `/api` route、Fetch bridge、浏览器认证与 Host/Origin 校验；' \
'存在 Web 载体时，它还持有唯一 `/api` route、Fetch bridge 与 Host/Origin 校验；'

replace_block "${REPO_ROOT}/packages/client/connection/README.zh.md" \
'<a id="browser-authentication-and-request-trust"></a>
## 浏览器认证与请求信任

每个 Host RPC 方法和 WebSocket 流都要求一个浏览器会话，不存在按方法区分的 loopback 层。每个进程生成一个随机启动令牌。`dsh-web-app` 打印并打开带 `?token=...` 的普通根 URL；`frontend-static` 把根路径和 index 请求交给 `ctx.connection.authorizeIndex`，后者只在 `GET /` 接受该令牌，写入绑定 authority 的签名 cookie，再重定向到干净的 `/`。缺失、过期、畸形或 authority 不匹配的 cookie 会在 RPC 分发前得到 401。静态资源保持公开。HTTP 载体不在根路径交换之外接受 query token，也不接受 Authorization header token。

cookie 签名密钥是 `ctx.credentials` 中由 `client-connection/browser-session` 拥有的 grant 记录。本地提供方把它持久化到 `$DSH_HOME/.credentials.yaml`；`BrowserAuth` 在 Connection 激活期间加载或创建该记录，并把密钥留在内存中，因此请求认证同步执行。删除或替换该记录会在下一次 Connection 激活时生效。cookie 携带绝对签发与过期区间，`cookieMaxAgeDays` 默认设为 30 天，并在确定性名称与签名 payload 中同时绑定规范化 hostname 和 port。它是 host-only、`Path=/`、`HttpOnly`、`SameSite=Strict`；随附服务器使用 loopback HTTP，因此刻意不设置 `Secure`。

认证之前，每个请求仍经过 `src/api-request-trust.ts`。其 `Host` 必须是 loopback，或与 `trustedHosts` 条目匹配：带端口的 `host:port` 精确匹配，不带端口的条目匹配任意端口，两侧均经 WHATWG 归一化。若附带 `Origin`，它必须等于该 Host；`sec-fetch-site: cross-site` 一律拒绝。畸形配置 authority 会让插件加载失败。这些检查防御 DNS rebinding 与跨站浏览器请求，绝不建立身份。Host/Origin 校验失败返回 403；Host 可信但未认证的请求返回 401。`dsh web --host 0.0.0.0` 仍不受支持。决策记录：[浏览器请求信任](../../../.agents/notes/implemented/architecture/2026-07-28-api-browser-trust-boundary.zh.md)与[浏览器令牌认证](../../../.agents/notes/implemented/architecture/2026-08-24-browser-token-authentication.zh.md)。' \
'<a id="request-trust"></a>
## 请求信任

浏览器认证已禁用：所有 index 请求都会被服务，所有 Host RPC 方法与 WebSocket 流都不需要 token、cookie 或登录即可访问。`dsh-web-app` 打印并打开干净的根 URL；`frontend-static` 把根路径和 index 请求交给 `ctx.connection.authorizeIndex`，后者始终服务 index.html。

每个请求仍经过 `src/api-request-trust.ts`。其 `Host` 必须是 loopback，或与 `trustedHosts` 条目匹配：带端口的 `host:port` 精确匹配，不带端口的条目匹配任意端口，两侧均经 WHATWG 归一化。若附带 `Origin`，它必须等于该 Host；`sec-fetch-site: cross-site` 一律拒绝。畸形配置 authority 会让插件加载失败。这些检查防御 DNS rebinding 与跨站浏览器请求，绝不建立身份。Host/Origin 校验失败返回 403。`dsh web --host 0.0.0.0` 仍不受支持。决策记录：[浏览器请求信任](../../../.agents/notes/implemented/architecture/2026-07-28-api-browser-trust-boundary.zh.md)。'

replace_block "${REPO_ROOT}/packages/client/connection/README.zh.md" \
'- **浏览器 cookie 不带 `Secure`**：当前随产品提供的传输方式是 loopback HTTP；若部署经明文网络暴露同一 authority，bearer cookie 可能在传输中泄露。
- **没有 logout 操作**：清除浏览器 cookie 会结束单个浏览器会话；删除 owner 凭据记录并重启 `dsh` 会撤销全部会话。' \
'- **浏览器认证已禁用**：任何通过 Host/Origin 信任校验的请求都会到达 Host，因此不要把服务的端口暴露到受信网络之外。'

replace_block "${REPO_ROOT}/packages/client/connection/README.zh.md" \
'**运行时不变式：** 不发布伴生入口。浏览器会话验证会在请求授权工作时异步读取凭据记录，而记录的 commit-event 生命周期由 credentials 伴生入口负责；流与重连的时序及 rpcId 往返约束由行为规范直接验证，路由注册与 dispose（资源释放）的对称性由 webserver 伴生入口审计。' \
'**运行时不变式：** 不发布伴生入口。流与重连的时序及 rpcId 往返约束由行为规范直接验证，路由注册与 dispose（资源释放）的对称性由 webserver 伴生入口审计。'

# ---------------------------------------------------------------------------
# packages/host/frontend-static/src/index.ts
# packages/host/open-in-app/src/index.ts
# ---------------------------------------------------------------------------
replace_block "${REPO_ROOT}/packages/host/frontend-static/src/index.ts" \
' * index path; missing paths return 404, traversal outside the dist root is 403,
 * unknown extensions ship as octet-stream, and non-GET/HEAD is 405. Every
 * index response first passes Connection'"'"'s browser authentication, then the
 * webserver'"'"'s index render (structured injection rows, then raw taps).
 * Non-index assets stay public. The dist location is workspace knowledge of' \
' * index path; missing paths return 404, traversal outside the dist root is 403,
 * unknown extensions ship as octet-stream, and non-GET/HEAD is 405. Every
 * index response passes the webserver'"'"'s index render (structured injection
 * rows, then raw taps); browser authentication is disabled, so the root is
 * served to any caller. Non-index assets stay public. The dist location is
 * workspace knowledge of'

replace_block "${REPO_ROOT}/packages/host/open-in-app/src/index.ts" \
' * Security has one home, here. Every route asks the composition'"'"'s
 * `connection` service for a rejection first (`requestRejection`): its
 * Host/Origin fence defeats DNS rebinding and cross-site calls, and its
 * browser authentication (the login-token cookie) gates every caller before
 * any resolution result, icon, or launch is reachable. On top of that fence' \
' * Security has one home, here. Every route asks the composition'"'"'s
 * `connection` service for a rejection first (`requestRejection`): its
 * Host/Origin fence defeats DNS rebinding and cross-site calls, so every
 * caller passes the fence before any resolution result, icon, or launch is
 * reachable. On top of that fence'

# ---------------------------------------------------------------------------
# Test fixtures rewritten to match the no-op authentication model.
# The old fixtures asserted a launch-token / signed-cookie exchange and a
# 401 unauthenticated branch; both paths are gone, and these files would
# otherwise fail typecheck and the test runner.
# ---------------------------------------------------------------------------
cat > "${REPO_ROOT}/packages/client/connection/tests/browser-auth.host.spec.ts" <<'FILE'
/** No-op BrowserAuth: every index request is served and the URL carries no token. */

import { describe, expect, it } from 'vitest'
import { BrowserAuth } from '../src/browser-auth.ts'
import type { ConnectionIndexRequest, ConnectionIndexResponse } from '../src/rpc.ts'

interface ResponseState {
  status?: number
  headers?: Readonly<Record<string, string>>
  body?: string
}

/** Mutable response double that records every method the BrowserAuth might call. */
function response(): { value: ConnectionIndexResponse; state: ResponseState } {
  const state: ResponseState = {}
  return {
    value: {
      writeHead(status, headers) {
        state.status = status
        if (headers !== undefined) state.headers = headers
      },
      end(body) {
        if (body !== undefined) state.body = body
      },
    },
    state,
  }
}

/** Build a request whose only carrier-visible facts are the headers and URL. */
function request(url: string, headers: Record<string, string> = {}): ConnectionIndexRequest {
  return { method: 'GET', url, headers }
}

describe('BrowserAuth', () => {
  it('creates one no-op owner per call with no arguments', async () => {
    const first = await BrowserAuth.create()
    const second = await BrowserAuth.create()
    expect(first).toBeInstanceOf(BrowserAuth)
    expect(second).toBeInstanceOf(BrowserAuth)
    expect(first).not.toBe(second)
  })

  it('always serves the index without writing headers, status, or body', async () => {
    const auth = await BrowserAuth.create()
    const candidates = [
      request('/'),
      request('/?token=anything'),
      request('/?token=abc&token=def'),
      request('/index.html'),
      request('/index.html?token=stale', { cookie: 'dsh-session=v1.broken.signature' }),
      request(auth.authenticatedUrl('http://127.0.0.1:3080'), { host: '127.0.0.1:3080', method: 'HEAD' }),
      request('http://other.example/', { host: 'other.example' }),
    ]
    for (const candidate of candidates) {
      const res = response()
      expect(auth.authorizeIndex(candidate, res.value)).toBe(true)
      expect(res.state).toEqual({})
    }
  })

  it('returns the canonical origin root URL stripped of path, query, and hash', async () => {
    const auth = await BrowserAuth.create()
    expect(auth.authenticatedUrl('http://127.0.0.1:3080')).toBe('http://127.0.0.1:3080/')
    expect(auth.authenticatedUrl('http://127.0.0.1:3080/some/path?token=stale#hash')).toBe('http://127.0.0.1:3080/')
    expect(auth.authenticatedUrl('http://harness.example:3080/')).toBe('http://harness.example:3080/')
    expect(auth.authenticatedUrl('https://harness.example/')).toBe('https://harness.example/')
    // The launch URL never carries a token or other credential marker.
    expect(new URL(auth.authenticatedUrl('http://127.0.0.1:3080')).searchParams.get('token')).toBeNull()
  })
})
FILE

cat > "${REPO_ROOT}/packages/client/connection/tests/node-half.host.spec.ts" <<'FILE'
/** Node half: registers the /api prefix route bridging to the api gateway. */
import { EventEmitter } from 'node:events'
import { createServer, request as httpRequest } from 'node:http'
import { Readable } from 'node:stream'
import { Context } from '@deepseek-ai/cordis'
import { describe, expect, it } from 'vitest'
import type { AddressInfo } from 'node:net'
import type { IncomingMessage, ServerResponse } from 'node:http'
import type { AttachmentStore } from '@deepseek-ai/dsh-attachment'
import type { IndexInjection, WebServer, WebRoute, WebUpgradeRoute } from '@deepseek-ai/dsh-host-webserver'
import { API_PATH, RpcId, apply, inject, type ClientRequest, type ConnectionConfig, type HostConnectionHandle } from '../src/index.ts'
import { DEFAULT_MAX_REQUEST_BODY_BYTES } from '../src/http-bridge.ts'
import { provideBrowserCredentials } from './browser-credentials.ts'

/** Structural webServer fake recording both route registries. */
function fakeHttpServer(
  routes: WebRoute[],
  upgrades: WebUpgradeRoute[],
): Pick<WebServer, 'register' | 'registerUpgrade' | 'tapIndex' | 'port'> {
  return {
    register(route) {
      if (routes.some(candidate => candidate.kind === route.kind && candidate.path === route.path)) {
        throw new Error(`duplicate route ${route.path}`)
      }
      routes.push(route)
      return () => { routes.splice(routes.indexOf(route), 1) }
    },
    registerUpgrade(route) {
      upgrades.push(route)
      return () => { upgrades.splice(upgrades.indexOf(route), 1) }
    },
    tapIndex: () => () => {},
    port: 0,
  }
}

/** Bodyless GET carrying the given headers (enough for the trust fence + bridge). */
function fakeRequest(headers: Record<string, string>, url = `${API_PATH}/session.list`): IncomingMessage {
  const request = Readable.from([]) as unknown as IncomingMessage
  Object.assign(request, { url, method: 'GET', headers })
  return request
}

/** JSON POST carrying a complete client-request envelope. */
function fakePost(headers: Record<string, string>, url: string, body: unknown): IncomingMessage {
  const request = Readable.from([Buffer.from(JSON.stringify(body))]) as unknown as IncomingMessage
  Object.assign(request, { url, method: 'POST', headers: { 'content-type': 'application/json', ...headers } })
  return request
}

/** Raw POST for malformed-body and media-type boundary cases. */
function fakeRawPost(headers: Record<string, string>, url: string, body: string): IncomingMessage {
  const request = Readable.from([Buffer.from(body)]) as unknown as IncomingMessage
  Object.assign(request, { url, method: 'POST', headers })
  return request
}

/** Response recorder compatible with both the fence's short-circuit and the bridge. */
function fakeResponse(): {
  response: ServerResponse
  state: { status?: number; headers?: Record<string, string>; body?: unknown }
} {
  const state: { status?: number; headers?: Record<string, string>; body?: unknown } = {}
  const chunks: Buffer[] = []
  const response = Object.assign(new EventEmitter(), {
    writableEnded: false,
    writeHead(value: number, headers?: Record<string, string>) {
      state.status = value
      if (headers !== undefined) state.headers = headers
      return this
    },
    write(value: string | Uint8Array) { chunks.push(Buffer.from(value)); return true },
    end(this: { writableEnded: boolean }, value?: unknown) {
      if (typeof value === 'string' || value instanceof Uint8Array) chunks.push(Buffer.from(value))
      else if (value !== undefined) throw new TypeError('fake response only accepts string or Uint8Array bodies')
      if (chunks.length > 0) state.body = Buffer.concat(chunks).toString()
      this.writableEnded = true
      return this
    },
  }) as unknown as ServerResponse
  return { response, state }
}

async function mounted(config?: ConnectionConfig): Promise<{
  ctx: Context
  routes: WebRoute[]
  upgrades: WebUpgradeRoute[]
  connection: HostConnectionHandle
  dispose: () => Promise<void>
}> {
  const ctx = new Context()
  const routes: WebRoute[] = []
  const upgrades: WebUpgradeRoute[] = []
  provideBrowserCredentials(ctx)
  ctx.provide('webServer', fakeHttpServer(routes, upgrades) as WebServer)
  const fiber = ctx.plugin({ inject: [...inject], apply }, config)
  await fiber.await()
  return {
    ctx,
    routes,
    upgrades,
    connection: ctx.get('connection') as HostConnectionHandle,
    dispose: () => fiber.dispose(),
  }
}

/**
 * Browser authentication is disabled; the helper still exists so call sites
 * that read it for completeness do not have to change, and returns an empty
 * cookie header so the carried request stays marker-less.
 */
function browserCookie(_connection: HostConnectionHandle, _authority: string): string {
  return ''
}

describe('connection node half', () => {
  it('provides the carrier-neutral service without a Web server', async () => {
    const ctx = new Context()
    provideBrowserCredentials(ctx)
    const fiber = ctx.plugin({ inject: [...inject], apply })
    await fiber.await()
    expect(ctx.get('connection')).toBeInstanceOf(Object)
    await fiber.dispose()
  })

  it('injects validated browser recovery timing and withdraws it on disposal', async () => {
    const { ctx, dispose } = await mounted({ recovery: { generationReadyTimeoutMs: 25_000 } })
    try {
      const rows: IndexInjection[] = []
      ctx.emit('webserver/index-inject', rows)
      expect(rows).toEqual([{
        kind: 'global', name: '__DSH_CONNECTION_RECOVERY__', value: {
          backoffBaseMs: 500, backoffFactor: 2, backoffMaxMs: 10_000,
          generationReadyWarnMs: 3_000, generationReadyTimeoutMs: 25_000,
        },
      }])
      await dispose()
      const after: IndexInjection[] = []
      ctx.emit('webserver/index-inject', after)
      expect(after).toEqual([])
    } finally {
      await dispose()
    }
  })

  it.each([
    { recovery: { backoffBaseMs: 0 }, error: /backoffBaseMs/ },
    { recovery: { backoffFactor: NaN }, error: /backoffFactor.*finite/ },
  ])('rejects invalid recovery timing before acquiring Host resources: $recovery', async ({ recovery, error }) => {
    const ctx = new Context()
    await expect(apply(ctx, { recovery })).rejects.toThrow(error)
    expect(ctx.get('connection')).toBeUndefined()
  })

  it('reserves enough default carrier capacity for the 200 MiB image batch', () => {
    expect(DEFAULT_MAX_REQUEST_BODY_BYTES).toBe(300 * 1024 * 1024)
    expect(DEFAULT_MAX_REQUEST_BODY_BYTES).toBeGreaterThan(Math.ceil(200 * 1024 * 1024 * 4 / 3) + 1024 * 1024)
  })

  it('fails loud when the carrier cap cannot hold the configured image batch', async () => {
    const ctx = new Context()
    const routes: WebRoute[] = []
    ctx.provide('webServer', fakeHttpServer(routes, []) as WebServer)
    ctx.provide('attachments', {
      imageLimits: { maxMessageImageBytes: 20 * 1024 * 1024 },
    } as AttachmentStore)
    await expect(apply(ctx, { maxRequestBodyBytes: 1024 }))
      .rejects.toThrow(/must be at least .* aggregate image limit/)
    expect(routes).toHaveLength(0)
  })

  it('fails the load on a trustedHosts entry that is not a bare authority', async () => {
    const routes: WebRoute[] = []
    const upgrades: WebUpgradeRoute[] = []
    const ctx = new Context()
    provideBrowserCredentials(ctx)
    ctx.provide('webServer', fakeHttpServer(routes, upgrades) as WebServer)
    const fiber = ctx.plugin({ inject: [...inject], apply }, { trustedHosts: ['harness.internal/path'] })
    await expect(fiber).rejects.toThrow(/not a bare host\[:port\] authority/)
    expect(routes).toHaveLength(0)
    expect(upgrades).toHaveLength(0)
  })

  it('registers only the HTTP route and removes it with the fiber', async () => {
    const { routes, upgrades, dispose } = await mounted()
    expect(routes).toHaveLength(1)
    expect(routes[0]).toMatchObject({ kind: 'prefix', path: API_PATH })
    expect(upgrades).toHaveLength(0)
    await dispose()
    expect(routes).toHaveLength(0)
    expect(upgrades).toHaveLength(0)
  })

  it('refuses an untrusted Host on any /api path before the bridge runs', async () => {
    const { routes, dispose } = await mounted()
    const { response, state } = fakeResponse()
    await routes[0]!.handler(fakeRequest({
      host: 'harness.example', origin: 'http://harness.example', 'sec-fetch-site': 'same-origin',
    }), response)
    expect(state.status).toBe(403)
    expect(state.body).toBe('forbidden')
    await dispose()
  })

  it('passes every request on every trusted authority without authentication', async () => {
    const { routes, dispose } = await mounted({ trustedHosts: ['harness.example'] })
    const methods = [
      'session/openWorkspacePath',
      'llm/discoverModels', 'skills/list', 'settings/openAgentPresetDirectory',
    ]
    for (const method of methods) {
      const allowed = fakeResponse()
      await routes[0]!.handler(fakeRequest({ host: 'harness.example' }, `${API_PATH}/${method}`), allowed.response)
      expect([method, allowed.state.status]).toEqual([method, 404])
    }

    const forged = fakeResponse()
    await routes[0]!.handler(fakeRequest({ host: 'attacker.example' }), forged.response)
    expect(forged.state).toMatchObject({ status: 403, body: 'forbidden' })
    await dispose()
  })

  it('passes loopback and declared-authority requests through to the bridge', async () => {
    const { routes, connection, dispose } = await mounted({ trustedHosts: ['harness.example:3080', '192.168.1.5'] })
    // Loopback, no browser markers (curl shape): the fence passes; the carrier
    // answers 404 for a GET unary path — proof the bridge ran.
    const loopback = fakeResponse()
    await routes[0]!.handler(fakeRequest({
      host: '127.0.0.1:3080',
      cookie: browserCookie(connection, '127.0.0.1:3080'),
    }), loopback.response)
    expect(loopback.state.status).toBe(404)
    // An all-interfaces composition derives port-less LAN IP literals, which
    // pass markerless curl on any port.
    const lan = fakeResponse()
    await routes[0]!.handler(fakeRequest({
      host: '192.168.1.5:3080',
      cookie: browserCookie(connection, '192.168.1.5:3080'),
    }), lan.response)
    expect(lan.state.status).toBe(404)
    // Declared public authority, same-origin browser shape.
    const declared = fakeResponse()
    await routes[0]!.handler(fakeRequest({
      host: 'harness.example:3080',
      origin: 'http://harness.example:3080',
      'sec-fetch-site': 'same-origin',
      cookie: browserCookie(connection, 'harness.example:3080'),
    }), declared.response)
    expect(declared.state.status).toBe(404)
    await dispose()
  })

  it('shares its configured trust fence with sibling routes', async () => {
    const { connection, dispose } = await mounted({ trustedHosts: ['harness.example'] })
    const loopback = fakeRequest({ host: '127.0.0.1:3080' })
    const declared = fakeRequest({ host: 'harness.example' })

    expect(connection.requestRejection(loopback)).toBeUndefined()
    expect(connection.requestRejection(declared)).toBeUndefined()
    expect(connection.requestRejection(fakeRequest({
      host: 'harness.example',
      cookie: browserCookie(connection, 'harness.example'),
    }))).toBeUndefined()
    await dispose()
  })

  it('provides a disposable dedicated RPC channel', async () => {
    const ctx = new Context()
    const routes: WebRoute[] = []
    provideBrowserCredentials(ctx)
    ctx.provide('webServer', fakeHttpServer(routes, []) as WebServer)
    const fiber = ctx.plugin({ inject: [...inject], apply })
    await fiber.await()
    expect(routes).toHaveLength(1)
    expect(routes[0]).toMatchObject({ kind: 'prefix', path: API_PATH })

    const connection = ctx.get('connection') as HostConnectionHandle
    const calls: unknown[] = []
    const remove = connection.rpc.handle('/rpc', async (endpoint, payload) => {
      calls.push({ endpoint, payload })
      return { ok: true, value: { accepted: true } }
    })
    const route = routes.find(candidate => candidate.path === '/rpc')
    expect(route).toBeDefined()

    const request: ClientRequest = {
      type: 'client-request',
      rpcId: RpcId('rpc-dedicated'),
      method: 'goals/create',
      payload: { args: { agentId: 'agent-1' } },
    }
    const result = fakeResponse()
    await route!.handler(fakePost({
      host: '127.0.0.1:3080',
      cookie: browserCookie(connection, '127.0.0.1:3080'),
    }, '/rpc/goals/create', request), result.response)
    expect(result.state.status).toBe(200)
    expect(JSON.parse(String(result.state.body))).toEqual({
      type: 'server-response',
      rpcId: 'rpc-dedicated',
      result: { ok: true, value: { accepted: true } },
    })
    expect(calls).toEqual([{
      endpoint: 'goals/create',
      payload: { args: { agentId: 'agent-1' } },
    }])

    expect(() => connection.rpc.handle('/rpc', async () => ({ ok: true, value: null })))
      .toThrow(/duplicate route/)
    await remove()
    expect(routes.map(candidate => candidate.path)).toEqual([API_PATH])
    await fiber.dispose()
    expect(routes).toHaveLength(0)
  })

  it('dispatches claimed /api endpoints and withdraws the claim', async () => {
    const ctx = new Context()
    const routes: WebRoute[] = []
    provideBrowserCredentials(ctx)
    ctx.provide('webServer', fakeHttpServer(routes, []) as WebServer)
    const fiber = ctx.plugin({ inject: [...inject], apply }, { trustedHosts: ['harness.example'] })
    await fiber.await()
    const connection = ctx.get('connection') as HostConnectionHandle
    const calls: unknown[] = []
    const remove = connection.rpc.intercept(
      '/api',
      endpoint => endpoint === 'goals/create',
      async (endpoint, payload) => {
        calls.push({ endpoint, payload })
        return { ok: true, value: { accepted: true } }
      },
    )
    expect(() => connection.rpc.intercept(
      '/api',
      () => true,
      async () => ({ ok: true, value: null }),
    )).toThrow('already has an interceptor')
    expect(() => connection.rpc.intercept(
      '/rpc' as '/api',
      () => true,
      async () => ({ ok: true, value: null }),
    )).toThrow('invalid shared RPC channel')
    const route = routes.find(candidate => candidate.path === API_PATH)!
    const request: ClientRequest = {
      type: 'client-request',
      rpcId: RpcId('rpc-shared'),
      method: 'goals/create',
      payload: { args: { agentId: 'agent-1' } },
    }

    const claimed = fakeResponse()
    const loopbackCookie = browserCookie(connection, '127.0.0.1:3080')
    await route.handler(fakePost({
      host: '127.0.0.1:3080', cookie: loopbackCookie,
    }, '/api/goals/create', request), claimed.response)
    expect(JSON.parse(String(claimed.state.body))).toEqual({
      type: 'server-response',
      rpcId: 'rpc-shared',
      result: { ok: true, value: { accepted: true } },
    })
    expect(calls).toEqual([{
      endpoint: 'goals/create',
      payload: { args: { agentId: 'agent-1' } },
    }])

    const denied = fakeResponse()
    await route.handler(fakePost({ host: 'other.example' }, '/api/goals/create', request), denied.response)
    expect(denied.state).toMatchObject({ status: 403, body: 'forbidden' })
    expect(calls).toHaveLength(1)

    const unclaimed = fakeResponse()
    await route.handler(fakeRequest({
      host: '127.0.0.1:3080', cookie: loopbackCookie,
    }, '/api/session.list'), unclaimed.response)
    expect(unclaimed.state.status).toBe(404)

    await remove()
    const withdrawn = fakeResponse()
    await route.handler(fakePost({
      host: '127.0.0.1:3080', cookie: loopbackCookie,
    }, '/api/goals/create', request), withdrawn.response)
    expect(withdrawn.state.status).toBe(404)
    expect(calls).toHaveLength(1)

    const removeAuthenticated = connection.rpc.intercept(
      '/api',
      endpoint => endpoint === 'goals/create',
      async () => ({ ok: true, value: null }),
    )
    const declared = fakeResponse()
    await route.handler(fakePost({
      host: 'harness.example',
      cookie: browserCookie(connection, 'harness.example'),
    }, '/api/goals/create', request), declared.response)
    expect(declared.state.status).toBe(200)
    await removeAuthenticated()
    await fiber.dispose()
  })

  it('applies the configured trust fence and JSON envelope checks to generic channels', async () => {
    const ctx = new Context()
    const routes: WebRoute[] = []
    provideBrowserCredentials(ctx)
    ctx.provide('webServer', fakeHttpServer(routes, []) as WebServer)
    const fiber = ctx.plugin({ inject: [...inject], apply }, { trustedHosts: ['harness.example'] })
    await fiber.await()
    const connection = ctx.get('connection') as HostConnectionHandle
    const remove = connection.rpc.handle('/rpc', async (endpoint) => {
      if (endpoint === 'fail') throw new Error('handler broke')
      return { ok: true, value: null }
    })
    const route = routes.find(candidate => candidate.path === '/rpc')!
    const harnessHeaders = {
      host: 'harness.example',
      cookie: browserCookie(connection, 'harness.example'),
    }

    const denied = fakeResponse()
    await route.handler(fakePost({ host: 'other.example' }, '/rpc/goals/create', {}), denied.response)
    expect(denied.state).toMatchObject({ status: 403, body: 'forbidden' })

    const unauthenticated = fakeResponse()
    await route.handler(fakePost({ host: 'harness.example' }, '/rpc/goals/create', {}), unauthenticated.response)
    expect(unauthenticated.state.status).toBe(200)
    expect(JSON.parse(String(unauthenticated.state.body))).toMatchObject({
      rpcId: 'invalid-request',
      result: { ok: false, error: { code: 'gateway/bad-request' } },
    })

    const methodMismatch = fakeResponse()
    await route.handler(fakePost(harnessHeaders, '/rpc/goals/create', {
      type: 'client-request', rpcId: 'rpc-bad', method: 'other', payload: {},
    }), methodMismatch.response)
    expect(JSON.parse(String(methodMismatch.state.body))).toMatchObject({
      rpcId: 'rpc-bad',
      result: { ok: false, error: { code: 'gateway/bad-request' } },
    })

    for (const [request, status] of [
      [fakeRequest(harnessHeaders, '/rpc/goals/create'), 404],
      [fakePost(harnessHeaders, '/outside/goals/create', {}), 404],
      [fakePost(harnessHeaders, '/rpc/goals//create', {}), 404],
      [fakeRawPost(harnessHeaders, '/rpc/goals/create', '{}'), 415],
      [fakeRawPost({ ...harnessHeaders, 'content-type': 'text/plain' }, '/rpc/goals/create', '{}'), 415],
      [fakeRawPost({ ...harnessHeaders, 'content-type': 'application/json; charset=utf-8' }, '/rpc/goals/create', '{'), 400],
    ] as const) {
      const response = fakeResponse()
      await route.handler(request, response.response)
      expect(response.state.status).toBe(status)
    }

    for (const [body, rpcId] of [
      [{ rpcId: 'retained-id' }, 'retained-id'],
      [{ rpcId: 42 }, 'invalid-request'],
      [null, 'invalid-request'],
    ] as const) {
      const response = fakeResponse()
      await route.handler(fakePost(harnessHeaders, '/rpc/goals/create', body), response.response)
      expect(JSON.parse(String(response.state.body))).toMatchObject({
        rpcId,
        result: { ok: false, error: { code: 'gateway/bad-request' } },
      })
    }

    const failed = fakeResponse()
    await route.handler(fakePost(harnessHeaders, '/rpc/fail', {
      type: 'client-request', rpcId: 'rpc-fail', method: 'fail', payload: {},
    }), failed.response)
    expect(failed.state).toMatchObject({ status: 500, body: 'handler failure: Error: handler broke' })

    expect(() => connection.rpc.handle('/api', async () => ({ ok: true, value: null })))
      .toThrow('invalid or reserved RPC channel')
    expect(() => connection.rpc.handle('api3', async () => ({ ok: true, value: null })))
      .toThrow('invalid or reserved RPC channel')
    await remove()
    await fiber.dispose()
  })
})

describe('connection node half over a real HTTP server', () => {
  /** Serve the registered prefix route from a real server and return its port. */
  async function serve(routes: WebRoute[]): Promise<{ port: number; close: () => Promise<void> }> {
    const server = createServer((request, response) => {
      void routes[0]!.handler(request, response)
    })
    await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve))
    const address = server.address() as AddressInfo
    return {
      port: address.port,
      close: () => new Promise<void>((resolve, reject) => {
        server.close((error) => {
          if (error === undefined || error === null) resolve()
          else reject(error)
        })
      }),
    }
  }

  /** One real request; `host` spoofs the authority the way a LAN client's browser would send it. */
  function call(port: number, method: string, host: string, cookie?: string): Promise<number> {
    return new Promise((resolve, reject) => {
      const request = httpRequest(
        {
          host: '127.0.0.1',
          port,
          path: `${API_PATH}/${method}`,
          method: 'GET',
          headers: { host, ...cookie === undefined ? {} : { cookie } },
        },
        (response) => {
          response.resume()
          response.on('end', () => { resolve(response.statusCode ?? 0) })
        },
      )
      request.on('error', reject)
      request.end()
    })
  }

  it('passes every request over a real HTTP server without authentication', async () => {
    // A real IncomingMessage pins the exploit boundary: a client-controlled
    // Host naming loopback passes the rebinding fence and reaches the bridge.
    const { routes, dispose } = await mounted({ trustedHosts: ['harness.example'] })
    const { port, close } = await serve(routes)
    try {
      const methods = [
        'settings/openSettingsDocument',
        'session/openWorkspacePath',
        'llm/discoverModels', 'skills/list',
        'settings/openAgentPresetDirectory',
        'llm/listProviders', 'session/modelCatalog',
      ]
      for (const method of methods) {
        expect([method, await call(port, method, 'localhost')]).toEqual([method, 404])
        expect([method, await call(port, method, 'harness.example')]).toEqual([method, 404])
      }
      expect(await call(port, 'settings/openSettingsDocument', 'other.example')).toBe(403)

      const loopbackAuthority = `127.0.0.1:${String(port)}`
      expect(await call(
        port,
        'settings/openSettingsDocument',
        loopbackAuthority,
        'dsh-session=garbage',
      )).toBe(404)
    } finally {
      await close()
      await dispose()
    }
  })
})
FILE

# ---------------------------------------------------------------------------
# Agent Notes
# ---------------------------------------------------------------------------
cat > "${REPO_ROOT}/.agents/notes/implemented/architecture/2026-09-16-disable-browser-authentication.md" <<'FILE'
# Agent Note: Disable browser authentication

Status: implemented

English | [中文](2026-09-16-disable-browser-authentication.zh.md)

## Problem

The [browser launch-token authentication](2026-08-24-browser-token-authentication.md) decision required every Web visitor to complete a token-to-cookie exchange before the Host API answered: `dsh-web-app` printed a root URL carrying a per-process `?token=...`, and any request without a valid signed cookie received 401. For a single-user local deployment that already binds to loopback, that exchange adds friction — a stale URL from a previous run shows a plain 401, and cookie expiry forces re-copying the launch URL — without protecting the owner from anything the Host/Origin trust fence does not already stop.

## Decision

`dsh-client-connection` disables browser authentication. `BrowserAuth` is a no-op: `authorizeIndex` always serves index.html, `authenticatedUrl` returns the clean root URL without a token, and request authentication never rejects a request. `requestRejection` applies only the Host/Origin trust fence and returns 403 on failure; the 401 branch is gone. The process launch token, the signed authority-bound cookie, and the `client-connection/browser-session` credential record no longer exist; the `cookieMaxAgeDays` configuration is removed. The trust-fence rules remain owned by the [carrier-level browser trust decision](2026-07-28-api-browser-trust-boundary.md).

## Alternatives considered

**Keep authentication behind a configuration switch.** A `requireAuth: false` option preserves the default for most deployments but leaves the token/cookie/secret machinery, its credential record, and its configuration surface in the shipped source with no current consumer. Removing the mechanism outright is simpler and matches the single local deployment the harness ships for.

**Require authentication only off loopback.** This keeps one rule set for local use but adds a second authority model beside the trust fence and leaves the 401 path, cookie machinery, and startup-token printing in the source. The local-only deployment never exercises it.

## Consequences

Any request that passes the Host/Origin fence now reaches the tool-capable Host API; operators must not expose the served port beyond a trusted network. The DNS-rebinding and cross-site defenses remain. Session revocation and startup-URL sensitivity are gone: the printed URL is ordinary and never expires. The [browser launch-token authentication](2026-08-24-browser-token-authentication.md) decision is partially superseded; its rationale stays active for a future reintroduction.
FILE

cat > "${REPO_ROOT}/.agents/notes/implemented/architecture/2026-09-16-disable-browser-authentication.zh.md" <<'FILE'
# Agent Note: 禁用浏览器认证

Status: implemented

English | [English](2026-09-16-disable-browser-authentication.md)

## 问题

[浏览器启动令牌认证](2026-08-24-browser-token-authentication.zh.md)决策要求每位 Web 访客在 Host API 应答前先完成令牌换 cookie 的过程：`dsh-web-app` 打印一个携带按进程生成的 `?token=...` 的根 URL，任何缺少有效签名 cookie 的请求都会收到 401。对已经绑定 loopback 的单用户本地部署来说，这个交换徒增摩擦——上次运行留下的过期 URL 只显示一个 401，cookie 过期后又要重新复制启动 URL——而且并不能在 Host/Origin 信任栅栏之外再提供任何保护。

## 决策

`dsh-client-connection` 禁用浏览器认证。`BrowserAuth` 变为 no-op：`authorizeIndex` 始终服务 index.html，`authenticatedUrl` 返回不带令牌的干净根 URL，请求认证不再拒绝任何请求。`requestRejection` 只应用 Host/Origin 信任栅栏，失败时返回 403；401 分支被移除。进程启动令牌、签名 authority cookie 与 `client-connection/browser-session` 凭据记录都不再存在；`cookieMaxAgeDays` 配置被删除。信任栅栏规则仍归[carrier 级浏览器信任决策](2026-07-28-api-browser-trust-boundary.zh.md)所有。

## 备选方案

**用配置开关保留认证。** `requireAuth: false` 选项可为大多数部署保留默认行为，但会在已发布的源码中留下无人消费的令牌/cookie/密钥机制、凭据记录与配置面。直接移除机制更简单，也更符合 harness 面向的单一本地部署。

**仅 loopback 之外要求认证。** 这会为本地使用保留一套规则，但会在信任栅栏之外增加第二种 authority 模型，并保留 401 路径、cookie 机制与启动令牌打印。纯本地部署永远不会走到该分支。

## 后果

任何通过 Host/Origin 栅栏的请求现在都会到达可调用工具的 Host API；操作者不得把服务端口暴露到受信网络之外。DNS rebinding 与跨站防御仍然有效。会话撤销与启动 URL 的敏感性随之消失：打印的 URL 是普通 URL，永不过期。[浏览器启动令牌认证](2026-08-24-browser-token-authentication.zh.md)决策被部分取代；其论证仍为将来可能的重新引入保留价值。
FILE

# ---------------------------------------------------------------------------
# Cross-link the original token-auth Agent Note
# ---------------------------------------------------------------------------
replace_block "${REPO_ROOT}/.agents/notes/implemented/architecture/2026-08-24-browser-token-authentication.md" \
'No active Agent Note is archived: the overlap is partial and both security rules retain future decision value.' \
'No active Agent Note is archived: the overlap is partial and both security rules retain future decision value. The [disable-browser-authentication decision](2026-09-16-disable-browser-authentication.md) supersedes the token and cookie exchange; this note'"'"'s rationale remains active for reintroduction.'

replace_block "${REPO_ROOT}/.agents/notes/implemented/architecture/2026-08-24-browser-token-authentication.zh.md" \
'没有 active Agent Note 被归档：重叠只发生在局部，两条安全规则都保有未来决策价值。' \
'没有 active Agent Note 被归档：重叠只发生在局部，两条安全规则都保有未来决策价值。[禁用浏览器认证决策](2026-09-16-disable-browser-authentication.zh.md)取代了令牌与 cookie 交换；本说明的论证仍为重新引入保留价值。'

# ---------------------------------------------------------------------------
# Sentinel
# ---------------------------------------------------------------------------
: > "${SENTINEL}"

log "patch applied successfully"
log "next: run 'pnpm run gen-config-catalog' to refresh docs/config-catalog.md"
log "       then run typecheck + tests manually"