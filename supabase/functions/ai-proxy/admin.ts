// 简课表 V3 · 私有运维管理后台 API（零额外容器，寄生于 Deno ai-proxy，默认 Fail-Closed）
// 安全设计：
//   1. 未配置 >= 12 位 ADMIN_PASSWORD 时，全部 /admin/api/* 返回 404（Fail-Closed）。
//   2. 登录校验采用 SHA-256 恒定时间比对 + 按来源 IP 滑动窗口防暴力破解（15 分钟最多 5 次失败）。
//   3. 认证态采用 HMAC-SHA256 签名的 HttpOnly + Secure + SameSite=Strict Cookie，绝不向浏览器暴露 SERVICE_ROLE_KEY。
//   4. 所有写操作强制校验 X-Requested-With: fetch 防 CSRF；所有响应带 Cache-Control: no-store 与 X-Robots-Tag: noindex。

import { createClient } from "@supabase/supabase-js";

const ADMIN_COOKIE_NAME = "ss_admin_session";
const SESSION_TTL_SECONDS = 12 * 3600; // 12 小时
const RATE_LIMIT_WINDOW_MS = 15 * 60 * 1000;
const RATE_LIMIT_MAX_FAILURES = 5;
const GLOBAL_RATE_LIMIT_KEY = "__global__";
const GLOBAL_RATE_LIMIT_MAX_FAILURES = 60;
const MAX_ADMIN_BODY_BYTES = 16 * 1024; // BE-02: 防超大未认证 POST OOM 杀掉 256MB 容器
export const MAX_RATE_LIMIT_IPS = 2048;
const UUID_REGEX =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

async function readAdminJsonLimited(
  req: Request,
): Promise<{ ok: true; data: unknown } | { ok: false; status: number; error: string }> {
  const cl = Number.parseInt(req.headers.get("content-length") ?? "", 10);
  if (Number.isFinite(cl) && cl > MAX_ADMIN_BODY_BYTES) {
    return { ok: false, status: 413, error: "请求体过大" };
  }
  if (!req.body) {
    return { ok: false, status: 400, error: "请求体不能为空" };
  }
  const reader = req.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > MAX_ADMIN_BODY_BYTES) {
        try {
          await reader.cancel();
        } catch {
          // ignore
        }
        return { ok: false, status: 413, error: "请求体过大" };
      }
      chunks.push(value);
    }
  } catch {
    return { ok: false, status: 400, error: "读取请求体失败" };
  } finally {
    try {
      reader.releaseLock();
    } catch {
      // ignore
    }
  }
  const merged = new Uint8Array(total);
  let off = 0;
  for (const c of chunks) {
    merged.set(c, off);
    off += c.byteLength;
  }
  try {
    const text = new TextDecoder("utf-8", { fatal: true }).decode(merged);
    return { ok: true, data: JSON.parse(text) };
  } catch {
    return { ok: false, status: 400, error: "请求体不是有效 JSON" };
  }
}

export interface AdminRpcClient {
  rpc(
    name: string,
    args?: Record<string, unknown>,
  ): PromiseLike<{ data?: unknown; error: unknown }>;
}

export interface BackupFileEntry {
  name: string;
  sizeBytes: number;
  modifiedAt: string;
}

export interface AdminDeps {
  getEnv?: (key: string) => string | undefined;
  createAdminClient?: (
    supabaseUrl: string,
    serviceRoleKey: string,
  ) => AdminRpcClient;
  fetchFn?: typeof fetch;
  listBackupsFn?: (dir: string) => Promise<BackupFileEntry[]>;
  nowMs?: () => number;
  rateLimitMap?: Map<string, number[]>;
}

const defaultRateLimitMap = new Map<string, number[]>();

const encoder = new TextEncoder();
const decoder = new TextDecoder();

function adminJson(
  payload: Record<string, unknown>,
  status = 200,
  extraHeaders: Record<string, string> = {},
): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store, max-age=0",
      "X-Robots-Tag": "noindex, nofollow",
      "X-Content-Type-Options": "nosniff",
      ...extraHeaders,
    },
  });
}

function toBase64Url(bytes: Uint8Array): string {
  let binary = "";
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function fromBase64Url(input: string): Uint8Array | null {
  try {
    const padded = input.replace(/-/g, "+").replace(/_/g, "/") +
      "=".repeat((4 - (input.length % 4)) % 4);
    const binary = atob(padded);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) {
      bytes[i] = binary.charCodeAt(i);
    }
    return bytes;
  } catch {
    return null;
  }
}

function timingSafeEqualBytes(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff === 0;
}

export async function timingSafeEqualText(a: string, b: string): Promise<boolean> {
  const [ha, hb] = await Promise.all([
    crypto.subtle.digest("SHA-256", encoder.encode(a)),
    crypto.subtle.digest("SHA-256", encoder.encode(b)),
  ]);
  return timingSafeEqualBytes(new Uint8Array(ha), new Uint8Array(hb));
}

async function importHmacKey(secret: string): Promise<CryptoKey> {
  return await crypto.subtle.importKey(
    "raw",
    encoder.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign", "verify"],
  );
}

export async function signAdminSession(
  username: string,
  secret: string,
  nowMs = Date.now(),
): Promise<string> {
  const payload = {
    u: username,
    iat: Math.floor(nowMs / 1000),
    exp: Math.floor(nowMs / 1000) + SESSION_TTL_SECONDS,
  };
  const payloadPart = toBase64Url(encoder.encode(JSON.stringify(payload)));
  const key = await importHmacKey(secret);
  const sig = new Uint8Array(
    await crypto.subtle.sign("HMAC", key, encoder.encode(payloadPart)),
  );
  return `${payloadPart}.${toBase64Url(sig)}`;
}

export async function verifyAdminSession(
  token: string,
  secret: string,
  nowMs = Date.now(),
): Promise<{ username: string; exp: number } | null> {
  const dot = token.indexOf(".");
  if (dot <= 0 || dot === token.length - 1) return null;
  const payloadPart = token.slice(0, dot);
  const sigPart = token.slice(dot + 1);
  const sigBytes = fromBase64Url(sigPart);
  if (!sigBytes) return null;

  const key = await importHmacKey(secret);
  const expectedSig = new Uint8Array(
    await crypto.subtle.sign("HMAC", key, encoder.encode(payloadPart)),
  );
  if (!timingSafeEqualBytes(sigBytes, expectedSig)) return null;

  const payloadBytes = fromBase64Url(payloadPart);
  if (!payloadBytes) return null;
  try {
    const parsed = JSON.parse(decoder.decode(payloadBytes));
    if (
      typeof parsed !== "object" ||
      parsed === null ||
      typeof parsed.u !== "string" ||
      typeof parsed.exp !== "number"
    ) {
      return null;
    }
    if (parsed.exp <= Math.floor(nowMs / 1000)) return null;
    return { username: parsed.u, exp: parsed.exp };
  } catch {
    return null;
  }
}

function readCookie(req: Request, name: string): string {
  const raw = req.headers.get("cookie") ?? "";
  if (!raw) return "";
  for (const part of raw.split(";")) {
    const eq = part.indexOf("=");
    if (eq < 0) continue;
    const k = part.slice(0, eq).trim();
    if (k === name) return part.slice(eq + 1).trim();
  }
  return "";
}

function buildCookieHeader(value: string, maxAgeSeconds: number, secure: boolean): string {
  const attrs = [
    `${ADMIN_COOKIE_NAME}=${value}`,
    "Path=/admin",
    `Max-Age=${maxAgeSeconds}`,
    "HttpOnly",
    "SameSite=Strict",
  ];
  if (secure) attrs.push("Secure");
  return attrs.join("; ");
}

export function clientIpFromRequest(req: Request): string {
  // 优先读取受信任反向代理（Caddy `header_up X-Real-IP {remote_host}`）覆盖注入的真实对端 IP，
  // 杜绝客户端伪造 X-Forwarded-For 最左侧地址绕过防暴力破解并撑爆内存。
  const realIp = req.headers.get("x-real-ip")?.trim();
  if (realIp) return realIp.slice(0, 64);

  const xff = req.headers.get("x-forwarded-for");
  if (xff) {
    const parts = xff.split(",").map((s) => s.trim()).filter(Boolean);
    if (parts.length > 0) {
      return parts[parts.length - 1].slice(0, 64);
    }
  }
  return "unknown";
}

function sweepRateLimitMap(
  map: Map<string, number[]>,
  cutoff: number,
): void {
  for (const [k, timestamps] of map.entries()) {
    const valid = timestamps.filter((ts) => ts > cutoff);
    if (valid.length > 0) {
      map.set(k, valid);
    } else {
      map.delete(k);
    }
  }
  while (map.size >= MAX_RATE_LIMIT_IPS) {
    let evicted = false;
    for (const k of map.keys()) {
      if (k !== GLOBAL_RATE_LIMIT_KEY) {
        map.delete(k);
        evicted = true;
        break;
      }
    }
    if (!evicted) break;
  }
}

function pruneFailures(
  map: Map<string, number[]>,
  key: string,
  nowMs: number,
): number[] {
  const cutoff = nowMs - RATE_LIMIT_WINDOW_MS;
  if (map.size >= MAX_RATE_LIMIT_IPS) {
    sweepRateLimitMap(map, cutoff);
  }
  const recent = (map.get(key) ?? []).filter((ts) => ts > cutoff);
  if (recent.length > 0) {
    map.delete(key);
    map.set(key, recent);
  } else {
    map.delete(key);
  }
  return recent;
}

async function defaultListBackups(dir: string): Promise<BackupFileEntry[]> {
  // INFRA-01：优先读取 backup-db.sh 单独导出的安全元数据清单（backups-manifest.json），
  // ai-proxy 容器完全不挂载也不接触 .sql.gz 备份正文文件。
  try {
    const raw = await Deno.readTextFile(`${dir}/backups-manifest.json`);
    const parsed = JSON.parse(raw);
    if (Array.isArray(parsed)) {
      return parsed
        .filter((e) =>
          typeof e === "object" && e !== null &&
          typeof e.name === "string" &&
          typeof e.sizeBytes === "number" &&
          typeof e.modifiedAt === "string"
        )
        .slice(0, 20);
    }
  } catch {
    // 若尚未生成 manifest（兼容旧挂载目录），降级为仅列出文件名与 stat 元信息
  }
  const items: BackupFileEntry[] = [];
  try {
    for await (const entry of Deno.readDir(dir)) {
      if (!entry.isFile || !entry.name.endsWith(".sql.gz")) continue;
      try {
        const info = await Deno.stat(`${dir}/${entry.name}`);
        items.push({
          name: entry.name,
          sizeBytes: info.size,
          modifiedAt: (info.mtime ?? new Date(0)).toISOString(),
        });
      } catch {
        // skip unreadable entry
      }
    }
  } catch {
    return [];
  }
  items.sort((a, b) => b.modifiedAt.localeCompare(a.modifiedAt));
  return items.slice(0, 20);
}

async function probeService(
  fetchFn: typeof fetch,
  url: string,
  headers?: Record<string, string>,
): Promise<{ ok: boolean; status: number; latencyMs: number }> {
  const start = performance.now();
  try {
    const res = await fetchFn(url, {
      method: "GET",
      headers,
      signal: AbortSignal.timeout(4000),
    });
    const latencyMs = Math.round(performance.now() - start);
    try {
      await res.body?.cancel();
    } catch {
      // ignore
    }
    return { ok: res.ok, status: res.status, latencyMs };
  } catch {
    return {
      ok: false,
      status: 0,
      latencyMs: Math.round(performance.now() - start),
    };
  }
}

export async function handleAdminRequest(
  req: Request,
  deps: AdminDeps = {},
): Promise<Response> {
  const getEnv = deps.getEnv ?? ((k: string) => Deno.env.get(k));
  const fetchFn = deps.fetchFn ?? fetch;
  const listBackupsFn = deps.listBackupsFn ?? defaultListBackups;
  const nowMs = deps.nowMs ?? (() => Date.now());
  const rateLimitMap = deps.rateLimitMap ?? defaultRateLimitMap;

  const adminPassword = (getEnv("ADMIN_PASSWORD") ?? "").trim();
  const adminUsername = (getEnv("ADMIN_USERNAME") ?? "admin").trim() || "admin";
  // Fail-Closed：未配置强口令（>= 12 位）时完全隐藏后台接口
  if (adminPassword.length < 12) {
    return adminJson({ error: "Not Found" }, 404);
  }

  // BE-06：docker-compose `${ADMIN_SESSION_SECRET:-}` 未配置时会注入空字符串 ""，
  // 使用 trim() || fallback 而非 ?? 避免被空字符串击穿导致后台静默 404。
  const explicitSessionSecret = (getEnv("ADMIN_SESSION_SECRET") ?? "").trim();
  const serviceRoleFallback = (getEnv("SUPABASE_SERVICE_ROLE_KEY") ?? "").trim();
  const sessionSecret = explicitSessionSecret ||
    (serviceRoleFallback ? `${serviceRoleFallback}:${adminPassword}` : "");
  if (sessionSecret.length < 16) {
    return adminJson({ error: "Not Found" }, 404);
  }

  const url = new URL(req.url);
  const path = url.pathname.replace(/\/+$/, "");
  const isSecureReq =
    url.protocol === "https:" ||
    (req.headers.get("x-forwarded-proto") ?? "").toLowerCase() === "https";

  if (req.method === "POST" && path === "/admin/api/login") {
    if ((req.headers.get("x-requested-with") ?? "").toLowerCase() !== "fetch") {
      return adminJson({ error: "缺少安全请求头" }, 400);
    }

    const ip = clientIpFromRequest(req);
    const now = nowMs();
    const recentFailures = pruneFailures(rateLimitMap, ip, now);
    const globalFailures = pruneFailures(
      rateLimitMap,
      GLOBAL_RATE_LIMIT_KEY,
      now,
    );
    if (
      recentFailures.length >= RATE_LIMIT_MAX_FAILURES ||
      globalFailures.length >= GLOBAL_RATE_LIMIT_MAX_FAILURES
    ) {
      return adminJson(
        { error: "尝试次数过多，请 15 分钟后再试" },
        429,
      );
    }

    const parsedBody = await readAdminJsonLimited(req);
    if (!parsedBody.ok) {
      return adminJson({ error: parsedBody.error }, parsedBody.status);
    }
    const body = parsedBody.data;
    const rec =
      typeof body === "object" && body !== null
        ? (body as Record<string, unknown>)
        : {};
    const inputUser = typeof rec.username === "string" ? rec.username.trim() : "";
    const inputPass = typeof rec.password === "string" ? rec.password : "";

    const [userOk, passOk] = await Promise.all([
      timingSafeEqualText(inputUser, adminUsername),
      timingSafeEqualText(inputPass, adminPassword),
    ]);

    if (!userOk || !passOk) {
      recentFailures.push(now);
      rateLimitMap.set(ip, recentFailures);
      globalFailures.push(now);
      rateLimitMap.set(GLOBAL_RATE_LIMIT_KEY, globalFailures);
      return adminJson({ error: "管理员账号或密码错误" }, 401);
    }

    rateLimitMap.delete(ip);
    const token = await signAdminSession(adminUsername, sessionSecret, now);
    return adminJson(
      { ok: true, username: adminUsername },
      200,
      { "Set-Cookie": buildCookieHeader(token, SESSION_TTL_SECONDS, isSecureReq) },
    );
  }

  if (req.method === "POST" && path === "/admin/api/logout") {
    if ((req.headers.get("x-requested-with") ?? "").toLowerCase() !== "fetch") {
      return adminJson({ error: "缺少安全请求头" }, 400);
    }
    return adminJson(
      { ok: true },
      200,
      { "Set-Cookie": buildCookieHeader("", 0, isSecureReq) },
    );
  }

  // 读取并校验登录 Cookie
  const rawToken = readCookie(req, ADMIN_COOKIE_NAME);
  const session = rawToken
    ? await verifyAdminSession(rawToken, sessionSecret, nowMs())
    : null;

  if (req.method === "GET" && path === "/admin/api/session") {
    return adminJson({
      authenticated: session !== null,
      username: session?.username ?? null,
    });
  }

  if (!session) {
    return adminJson({ error: "未登录或登录已过期" }, 401);
  }

  // 所有写操作要求 CSRF 自定义头
  if (
    req.method !== "GET" &&
    (req.headers.get("x-requested-with") ?? "").toLowerCase() !== "fetch"
  ) {
    return adminJson({ error: "缺少安全请求头" }, 400);
  }

  const supabaseUrl = (getEnv("SUPABASE_URL") ?? "").replace(/\/+$/, "");
  const supabaseAnonKey = getEnv("SUPABASE_ANON_KEY") ?? "";
  const serviceRoleKey = getEnv("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  if (!supabaseUrl || !serviceRoleKey) {
    return adminJson({ error: "服务端 Supabase 配置不完整" }, 503);
  }

  const createAdminClient = deps.createAdminClient ??
    ((sbUrl: string, key: string): AdminRpcClient =>
      createClient(sbUrl, key, { auth: { persistSession: false } }));
  const adminClient = createAdminClient(supabaseUrl, serviceRoleKey);

  if (req.method === "GET" && path === "/admin/api/overview") {
    const [overviewRes, authHealth, restHealth, backups] = await Promise.all([
      adminClient.rpc("admin_dashboard_overview"),
      probeService(fetchFn, `${supabaseUrl}/auth/v1/health`),
      probeService(
        fetchFn,
        `${supabaseUrl}/rest/v1/`,
        supabaseAnonKey
          ? { apikey: supabaseAnonKey, Authorization: `Bearer ${supabaseAnonKey}` }
          : undefined,
      ),
      listBackupsFn(getEnv("BACKUPS_DIR") ?? "/backups"),
    ]);

    if (overviewRes.error) {
      return adminJson({ error: "读取数据库统计失败" }, 502);
    }

    const dailyQuota = Number.parseInt(getEnv("DAILY_AI_QUOTA") ?? "20", 10) || 20;
    const rawGlobal = getEnv("GLOBAL_DAILY_AI_QUOTA");
    const globalQuota = rawGlobal === undefined || rawGlobal.trim() === ""
      ? 300
      : Number.parseInt(rawGlobal, 10);

    return adminJson({
      overview: overviewRes.data,
      services: {
        auth: authHealth,
        rest: restHealth,
        ai_proxy: { ok: true, status: 200, latencyMs: 1 },
      },
      backups,
      config: {
        api_domain: getEnv("API_DOMAIN") ?? "",
        deepseek_model: getEnv("DEEPSEEK_MODEL") ?? "deepseek-flash",
        daily_ai_quota: dailyQuota,
        global_daily_ai_quota:
          Number.isFinite(globalQuota) && globalQuota > 0 ? globalQuota : null,
        upstream_max_tokens:
          Number.parseInt(getEnv("UPSTREAM_MAX_TOKENS") ?? "8192", 10) || 8192,
        mailer_autoconfirm: (getEnv("MAILER_AUTOCONFIRM") ?? "true") === "true",
        smtp_configured: (getEnv("SMTP_HOST") ?? "").trim().length > 0,
        smtp_host: (getEnv("SMTP_HOST") ?? "").trim(),
        disable_signup: (getEnv("DISABLE_SIGNUP") ?? "false") === "true",
      },
    });
  }

  if (req.method === "GET" && path === "/admin/api/balance") {
    const deepseekKey = (getEnv("DEEPSEEK_API_KEY") ?? "").trim();
    if (!deepseekKey || deepseekKey.startsWith("REPLACE_WITH_")) {
      return adminJson({ configured: false, supported: false, balances: [] });
    }
    const upstreamRaw = (
      getEnv("DEEPSEEK_API_URL") ?? "https://api.deepseek.com/chat/completions"
    ).trim();
    let upstreamOrigin = "";
    try {
      upstreamOrigin = new URL(upstreamRaw).origin;
    } catch {
      return adminJson({
        configured: true,
        supported: false,
        error: "DEEPSEEK_API_URL 格式无效",
        balances: [],
      }, 400);
    }
    // 严格同源保护：仅当上游确为 api.deepseek.com 时才发送密钥查询余额，防止切至第三方兼容网关时跨源泄露密钥。
    if (upstreamOrigin !== "https://api.deepseek.com") {
      return adminJson({
        configured: true,
        supported: false,
        providerOrigin: upstreamOrigin,
        balances: [],
      });
    }
    try {
      const res = await fetchFn("https://api.deepseek.com/user/balance", {
        headers: { Authorization: `Bearer ${deepseekKey}` },
        signal: AbortSignal.timeout(10_000),
      });
      if (!res.ok) {
        try {
          await res.body?.cancel();
        } catch {
          // ignore
        }
        return adminJson({
          configured: true,
          supported: true,
          error: `上游返回 HTTP ${res.status}`,
        }, 502);
      }
      const data = await res.json();
      return adminJson({
        configured: true,
        supported: true,
        is_available: Boolean(data?.is_available),
        balances: Array.isArray(data?.balance_infos) ? data.balance_infos : [],
      });
    } catch {
      return adminJson({
        configured: true,
        supported: true,
        error: "查询 DeepSeek 余额超时或失败",
      }, 502);
    }
  }

  if (req.method === "GET" && path === "/admin/api/users") {
    const q = (url.searchParams.get("q") ?? "").trim().slice(0, 120);
    const limit = Math.min(
      Math.max(Number.parseInt(url.searchParams.get("limit") ?? "50", 10) || 50, 1),
      200,
    );
    const offset = Math.max(
      Number.parseInt(url.searchParams.get("offset") ?? "0", 10) || 0,
      0,
    );
    const { data, error } = await adminClient.rpc("admin_list_users", {
      p_query: q,
      p_limit: limit,
      p_offset: offset,
    });
    if (error) {
      return adminJson({ error: "读取用户列表失败" }, 502);
    }
    return adminJson({ users: Array.isArray(data) ? data : [] });
  }

  if (req.method === "POST" && path === "/admin/api/users/ban") {
    const parsedBody = await readAdminJsonLimited(req);
    if (!parsedBody.ok) {
      return adminJson({ error: parsedBody.error }, parsedBody.status);
    }
    const body = parsedBody.data;
    const rec =
      typeof body === "object" && body !== null
        ? (body as Record<string, unknown>)
        : {};
    const userId = typeof rec.userId === "string" ? rec.userId.trim() : "";
    const banned = rec.banned === true;
    if (!UUID_REGEX.test(userId)) {
      return adminJson({ error: "无效的用户 ID" }, 400);
    }

    try {
      const res = await fetchFn(
        `${supabaseUrl}/auth/v1/admin/users/${userId}`,
        {
          method: "PUT",
          headers: {
            "Content-Type": "application/json",
            apikey: serviceRoleKey,
            Authorization: `Bearer ${serviceRoleKey}`,
          },
          body: JSON.stringify({
            ban_duration: banned ? "876000h" : "none",
          }),
          signal: AbortSignal.timeout(10_000),
        },
      );
      try {
        await res.body?.cancel();
      } catch {
        // ignore
      }
      if (!res.ok) {
        return adminJson({ error: `操作用户状态失败（HTTP ${res.status}）` }, 502);
      }
      return adminJson({ ok: true, userId, banned });
    } catch {
      return adminJson({ error: "连接认证服务失败" }, 502);
    }
  }

  if (req.method === "GET" && path === "/admin/api/ai-logs") {
    const statusParam = (url.searchParams.get("status") ?? "").trim();
    const kindParam = (url.searchParams.get("kind") ?? "").trim();
    const q = (url.searchParams.get("q") ?? "").trim().slice(0, 120);
    const statusFilter = ["reserved", "succeeded", "refunded"].includes(statusParam)
      ? statusParam
      : null;
    const kindFilter = ["text", "vision"].includes(kindParam) ? kindParam : null;
    const limit = Math.min(
      Math.max(Number.parseInt(url.searchParams.get("limit") ?? "100", 10) || 100, 1),
      300,
    );
    const offset = Math.max(
      Number.parseInt(url.searchParams.get("offset") ?? "0", 10) || 0,
      0,
    );
    let { data, error } = await adminClient.rpc("admin_list_ai_logs", {
      p_status: statusFilter,
      p_kind: kindFilter,
      p_limit: limit,
      p_offset: offset,
      p_query: q,
    });
    if (error && offset === 0 && !q) {
      // 兼容尚未执行 5 参数 RPC 升级的过渡期实例
      const fallback = await adminClient.rpc("admin_list_ai_logs", {
        p_status: statusFilter,
        p_kind: kindFilter,
        p_limit: limit,
      });
      data = fallback.data;
      error = fallback.error;
    }
    if (error) {
      return adminJson({ error: "读取 AI 审计日志失败" }, 502);
    }
    return adminJson({ logs: Array.isArray(data) ? data : [] });
  }

  if (req.method === "POST" && path === "/admin/api/ai-logs/cleanup-stuck") {
    const { data, error } = await adminClient.rpc(
      "admin_refund_stuck_ai_reservations",
      { p_older_than_minutes: 15 },
    );
    if (error) {
      return adminJson({ error: "清理卡死预占记录失败" }, 502);
    }
    return adminJson({
      ok: true,
      refundedCount: typeof data === "number" ? data : 0,
    });
  }

  return adminJson({ error: "Not Found" }, 404);
}
