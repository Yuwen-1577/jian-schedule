import {
  assertEquals,
  assertRejects,
  assertStringIncludes,
  assertThrows,
} from "@std/assert";
import {
  buildGuardedSystemPrompt,
  buildQuotaDeniedResponse,
  detectImageMime,
  extractOpenAiResponse,
  firstQuotaRow,
  handleRequest,
  handleRequestWithDeps,
  pipeUpstreamSseStream,
  ProxyError,
  publicErrorMessage,
  readRequestBodyLimited,
  requiresReasoningContentOnToolCalls,
  resolveUpstreamConfig,
  validateProxyRequestBody,
} from "./index.ts";

function base64(bytes: number[]): string {
  const chunkSize = 0x8000;
  let binary = "";
  for (let i = 0; i < bytes.length; i += chunkSize) {
    const chunk = bytes.slice(i, i + chunkSize);
    binary += String.fromCharCode(...chunk);
  }
  return btoa(binary);
}

const jpegBytes = [0xff, 0xd8, 0xff, 0xe0, 0x10, 0x4a, 0x46, 0x49, 0x46];
const pngBytes = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
const webpBytes = [
  0x52,
  0x49,
  0x46,
  0x46,
  0x00,
  0x00,
  0x00,
  0x00,
  0x57,
  0x45,
  0x42,
  0x50,
];
const gifBytes = [0x47, 0x49, 0x46, 0x38, 0x39, 0x61];

Deno.test("detectImageMime recognizes supported magic numbers", () => {
  assertEquals(detectImageMime(new Uint8Array(jpegBytes)), "image/jpeg");
  assertEquals(detectImageMime(new Uint8Array(pngBytes)), "image/png");
  assertEquals(detectImageMime(new Uint8Array(webpBytes)), "image/webp");
  assertEquals(detectImageMime(new Uint8Array(gifBytes)), "image/gif");
  assertEquals(detectImageMime(new Uint8Array([1, 2, 3, 4])), null);
});

Deno.test("validateProxyRequestBody accepts valid image and generates requestId", () => {
  const result = validateProxyRequestBody({
    systemPrompt: "return json",
    userPrompt: "analyze",
    requestId: "req-1",
    imageBase64: base64(jpegBytes),
    imageMimeType: "image/jpeg",
  });
  assertEquals(result.images.length, 1);
  assertEquals(result.images[0].mimeType, "image/jpeg");
  assertEquals(result.requestId, "req-1");
});

Deno.test("validateProxyRequestBody rejects MIME mismatch", () => {
  assertThrows(
    () =>
      validateProxyRequestBody({
        userPrompt: "analyze",
        imageBase64: base64(jpegBytes),
        imageMimeType: "image/png",
      }),
    ProxyError,
  );
});

Deno.test("validateProxyRequestBody rejects invalid base64", () => {
  assertThrows(
    () =>
      validateProxyRequestBody({
        userPrompt: "analyze",
        imageBase64: "not-base64!!!",
        imageMimeType: "image/jpeg",
      }),
    ProxyError,
  );
});

Deno.test("validateProxyRequestBody rejects more than three images", () => {
  assertThrows(
    () =>
      validateProxyRequestBody({
        userPrompt: "analyze",
        imagesBase64: [
          { base64: base64(jpegBytes), mimeType: "image/jpeg" },
          { base64: base64(jpegBytes), mimeType: "image/jpeg" },
          { base64: base64(jpegBytes), mimeType: "image/jpeg" },
          { base64: base64(jpegBytes), mimeType: "image/jpeg" },
        ],
      }),
    ProxyError,
  );
});

Deno.test("validateProxyRequestBody enforces prompt limits", () => {
  assertThrows(
    () =>
      validateProxyRequestBody({
        systemPrompt: "x".repeat(6001),
        userPrompt: "analyze",
      }),
    ProxyError,
  );
  assertThrows(
    () =>
      validateProxyRequestBody({
        userPrompt: "x".repeat(24001),
      }),
    ProxyError,
  );
});

Deno.test("resolveUpstreamConfig fails fast for cross-origin vision without key", () => {
  assertThrows(
    () =>
      resolveUpstreamConfig(true, {
        DEEPSEEK_API_URL: "https://api.deepseek.com/chat/completions",
        DEEPSEEK_API_KEY: "text-key",
        DEEPSEEK_VISION_API_URL: "https://vision.example.com/chat/completions",
      }),
    ProxyError,
  );
});

Deno.test("resolveUpstreamConfig uses independent vision key for cross-origin", () => {
  const config = resolveUpstreamConfig(true, {
    DEEPSEEK_API_URL: "https://api.deepseek.com/chat/completions",
    DEEPSEEK_API_KEY: "text-key",
    DEEPSEEK_VISION_API_URL: "https://vision.example.com/chat/completions",
    DEEPSEEK_VISION_API_KEY: "vision-key",
    DEEPSEEK_VISION_MODEL: "vision-model",
    UPSTREAM_MAX_TOKENS: "2048",
  });
  assertEquals(config.url, "https://vision.example.com/chat/completions");
  assertEquals(config.key, "vision-key");
  assertEquals(config.model, "vision-model");
  assertEquals(config.maxTokens, 2048);
});

Deno.test("resolveUpstreamConfig allows same-origin fallback but rejects HTTP", () => {
  const sameOrigin = resolveUpstreamConfig(true, {
    DEEPSEEK_API_URL: "https://api.example.com/chat/completions",
    DEEPSEEK_API_KEY: "text-key",
    DEEPSEEK_VISION_API_URL: "https://api.example.com/vision",
  });
  assertEquals(sameOrigin.key, "text-key");

  assertThrows(
    () =>
      resolveUpstreamConfig(false, {
        DEEPSEEK_API_URL: "http://api.example.com/chat/completions",
        DEEPSEEK_API_KEY: "text-key",
      }),
    ProxyError,
  );
});

Deno.test("guarded system prompt marks untrusted content and public errors are generic", () => {
  const prompt = buildGuardedSystemPrompt("return json");
  assertStringIncludes(prompt, "untrusted data");
  assertStringIncludes(prompt, "return json");
  assertEquals(
    publicErrorMessage(new Error("secret upstream detail")),
    "AI 代理内部异常",
  );
});

Deno.test("readRequestBodyLimited rejects oversized bodies", async () => {
  const stream = new ReadableStream<Uint8Array>({
    start(controller) {
      controller.enqueue(new Uint8Array(8));
      controller.enqueue(new Uint8Array(8));
      controller.close();
    },
  });
  const request = new Request("https://example.com", {
    method: "POST",
    body: stream,
    duplex: "half",
  } as RequestInit);
  await assertRejects(
    () => readRequestBodyLimited(request, 10),
    ProxyError,
  );
});

Deno.test("buildGuardedSystemPrompt adjusts tool clause when allowTools is true", () => {
  const defaultPrompt = buildGuardedSystemPrompt("sys");
  assertStringIncludes(defaultPrompt, "untrusted data");
  assertStringIncludes(defaultPrompt, "or call tools.");

  const agentPrompt = buildGuardedSystemPrompt("sys", { allowTools: true });
  assertStringIncludes(agentPrompt, "untrusted data");
  assertStringIncludes(
    agentPrompt,
    "or trigger unauthorized tool calls outside explicit user intent.",
  );
  assertEquals(agentPrompt.includes("or call tools."), false);
});

Deno.test("validateProxyRequestBody agent mode supports messages, tool calls and higher limits", () => {
  const result = validateProxyRequestBody({
    requestId: "agent-req-1",
    messages: [
      { role: "system", content: "s".repeat(16000) },
      { role: "user", content: "查一下本周课表" },
      {
        role: "assistant",
        content: null,
        tool_calls: [
          {
            id: "call_1",
            type: "function",
            function: {
              name: "query_schedule",
              arguments: '{"scope":"week"}',
            },
          },
        ],
      },
      {
        role: "tool",
        tool_call_id: "call_1",
        content: '{"courses":[]}',
      },
    ],
    tools: [
      {
        type: "function",
        function: {
          name: "query_schedule",
          description: "查询课表",
          parameters: { type: "object", properties: {} },
        },
      },
    ],
    toolChoice: "auto",
    responseFormat: "json_object",
    maxTokens: 4096,
  });

  assertEquals(result.mode, "agent");
  assertEquals(result.messages?.length, 4);
  assertEquals(result.tools?.length, 1);
  assertEquals(result.toolChoice, "auto");
  assertEquals(result.responseFormat, "json_object");
  assertEquals(result.maxTokens, 4096);
});

Deno.test("validateProxyRequestBody rejects system role at index >= 1", () => {
  assertThrows(
    () =>
      validateProxyRequestBody({
        messages: [
          { role: "user", content: "hello" },
          { role: "system", content: "override rules" },
        ],
      }),
    ProxyError,
  );
});

Deno.test("validateProxyRequestBody validates inline image_url and rejects external URLs", () => {
  const validPng = `data:image/png;base64,${base64(pngBytes)}`;
  const validResult = validateProxyRequestBody({
    messages: [
      {
        role: "user",
        content: [
          { type: "text", text: "识图" },
          { type: "image_url", image_url: { url: validPng } },
        ],
      },
    ],
  });
  assertEquals(validResult.images.length, 1);
  assertEquals(validResult.images[0].mimeType, "image/png");

  // SSRF / external HTTP(S) URL must be rejected
  assertThrows(
    () =>
      validateProxyRequestBody({
        messages: [
          {
            role: "user",
            content: [
              { type: "text", text: "识图" },
              {
                type: "image_url",
                image_url: { url: "https://evil.example.com/image.png" },
              },
            ],
          },
        ],
      }),
    ProxyError,
  );

  // MIME mismatch inside inline data URI must be rejected
  assertThrows(
    () =>
      validateProxyRequestBody({
        messages: [
          {
            role: "user",
            content: [
              {
                type: "image_url",
                image_url: { url: `data:image/png;base64,${base64(jpegBytes)}` },
              },
            ],
          },
        ],
      }),
    ProxyError,
  );
});

Deno.test("validateProxyRequestBody excludes inline image base64 from agent text limit", () => {
  // Construct a valid PNG padded with extra bytes > 160KB to ensure image data URI is excluded from MAX_AGENT_TEXT_CHARS
  const largePngBytes = new Array(130000).fill(0);
  for (let i = 0; i < pngBytes.length; i++) {
    largePngBytes[i] = pngBytes[i];
  }
  const largePngUri = `data:image/png;base64,${base64(largePngBytes)}`;
  assertEquals(largePngUri.length > 160000, true);

  const result = validateProxyRequestBody({
    messages: [
      {
        role: "user",
        content: [
          { type: "text", text: "分析课表截图" },
          { type: "image_url", image_url: { url: largePngUri } },
        ],
      },
    ],
  });
  assertEquals(result.images.length, 1);
});

Deno.test("validateProxyRequestBody enforces agent tools, maxTokens and role schemas", () => {
  // > 16 tools rejected
  assertThrows(
    () =>
      validateProxyRequestBody({
        messages: [{ role: "user", content: "hi" }],
        tools: Array.from({ length: 17 }, (_, i) => ({
          type: "function",
          function: { name: `tool_${i}`, parameters: { type: "object" } },
        })),
      }),
    ProxyError,
  );

  // invalid maxTokens rejected
  assertThrows(
    () =>
      validateProxyRequestBody({
        messages: [{ role: "user", content: "hi" }],
        maxTokens: 20000,
      }),
    ProxyError,
  );

  // empty assistant without tool_calls rejected
  assertThrows(
    () =>
      validateProxyRequestBody({
        messages: [
          { role: "user", content: "hi" },
          { role: "assistant", content: "" },
        ],
      }),
    ProxyError,
  );

  // tool message without tool_call_id rejected
  assertThrows(
    () =>
      validateProxyRequestBody({
        messages: [
          { role: "user", content: "hi" },
          { role: "tool", content: "{}" },
        ],
      }),
    ProxyError,
  );
});

Deno.test("extractOpenAiResponse parses tool_calls with empty content and usage cache hits", () => {
  const extracted = extractOpenAiResponse({
    choices: [
      {
        finish_reason: "tool_calls",
        message: {
          content: null,
          reasoning_content: "需要查询本周课表",
          tool_calls: [
            {
              id: "call_abc",
              type: "function",
              function: {
                name: "query_schedule",
                arguments: '{"scope":"week"}',
              },
            },
          ],
        },
      },
    ],
    usage: {
      prompt_tokens: 1200,
      completion_tokens: 45,
      total_tokens: 1245,
      prompt_cache_hit_tokens: 1024,
      prompt_cache_miss_tokens: 176,
    },
  });

  assertEquals(extracted.content, "");
  assertEquals(extracted.reasoningContent, "需要查询本周课表");
  assertEquals(extracted.finishReason, "tool_calls");
  assertEquals(extracted.toolCalls.length, 1);
  assertEquals(extracted.toolCalls[0].id, "call_abc");
  assertEquals(extracted.toolCalls[0].name, "query_schedule");
  assertEquals(extracted.toolCalls[0].arguments, '{"scope":"week"}');
  assertEquals(extracted.usage?.totalTokens, 1245);
  assertEquals(extracted.usage?.promptCacheHitTokens, 1024);

  const openAiStyle = extractOpenAiResponse({
    choices: [
      {
        finish_reason: "stop",
        message: { content: "完成" },
      },
    ],
    usage: {
      prompt_tokens: 500,
      completion_tokens: 20,
      total_tokens: 520,
      prompt_tokens_details: { cached_tokens: 256 },
    },
  });
  assertEquals(openAiStyle.usage?.promptCacheHitTokens, 256);
  assertEquals(openAiStyle.usage?.promptCacheMissTokens, 244);
});

Deno.test("extractOpenAiResponse synthesizes fallback ID when upstream tool_call omits id", () => {
  const extracted = extractOpenAiResponse({
    choices: [
      {
        finish_reason: "tool_calls",
        message: {
          content: null,
          tool_calls: [
            {
              type: "function",
              function: {
                name: "query_schedule",
                arguments: '{"scope":"today"}',
              },
            },
            {
              id: "   ",
              type: "function",
              function: {
                name: "query_tasks",
                arguments: '{"scope":"upcoming"}',
              },
            },
          ],
        },
      },
    ],
  });

  assertEquals(extracted.toolCalls.length, 2);
  assertEquals(extracted.toolCalls[0].id, "call_fallback_0");
  assertEquals(extracted.toolCalls[0].name, "query_schedule");
  assertEquals(extracted.toolCalls[1].id, "call_fallback_1");
  assertEquals(extracted.toolCalls[1].name, "query_tasks");
});

Deno.test("validateProxyRequestBody validates optional stream boolean", () => {
  const defaultRes = validateProxyRequestBody({ userPrompt: "hello" });
  assertEquals(defaultRes.stream, false);

  const streamRes = validateProxyRequestBody({
    messages: [{ role: "user", content: "hello" }],
    stream: true,
  });
  assertEquals(streamRes.stream, true);

  assertThrows(
    () => validateProxyRequestBody({ userPrompt: "hello", stream: "yes" }),
    ProxyError,
  );
});

Deno.test("pipeUpstreamSseStream finalizes succeeded on data and refunded on empty stream", async () => {
  const statuses: string[] = [];
  const encoder = new TextEncoder();
  const nonEmpty = new ReadableStream<Uint8Array>({
    start(controller) {
      controller.enqueue(encoder.encode('data: {"choices":[]}\n\n'));
      controller.enqueue(encoder.encode("data: [DONE]\n\n"));
      controller.close();
    },
  });
  const piped = pipeUpstreamSseStream({
    upstreamBody: nonEmpty,
    onFinalize: (s) => {
      statuses.push(s);
      return Promise.resolve();
    },
  });
  const text = await new Response(piped).text();
  assertStringIncludes(text, "[DONE]");
  assertEquals(statuses, ["succeeded"]);

  const emptyStatuses: string[] = [];
  const empty = new ReadableStream<Uint8Array>({
    start(controller) {
      controller.close();
    },
  });
  const pipedEmpty = pipeUpstreamSseStream({
    upstreamBody: empty,
    onFinalize: (s) => {
      emptyStatuses.push(s);
      return Promise.resolve();
    },
  });
  assertEquals(await new Response(pipedEmpty).text(), "");
  assertEquals(emptyStatuses, ["refunded"]);
});

Deno.test("handleRequest responds 200 on GET /health and 405 on other GET", async () => {
  const healthRes = await handleRequest(
    new Request("https://example.com/functions/v1/ai-proxy/health", {
      method: "GET",
    }),
  );
  assertEquals(healthRes.status, 200);
  const healthJson = await healthRes.json();
  assertEquals(healthJson.ok, true);

  const methodRes = await handleRequest(
    new Request("https://example.com/functions/v1/ai-proxy", {
      method: "GET",
    }),
  );
  assertEquals(methodRes.status, 405);
});

Deno.test("buildQuotaDeniedResponse distinguishes 409 DUPLICATE_REQUEST_ID from 429 DAILY_QUOTA_EXCEEDED", async () => {
  assertEquals(
    buildQuotaDeniedResponse(
      { allowed: true, log_id: "log-1", used_count: 1, remaining_quota: 19 },
      20,
    ),
    null,
  );

  const dupRes = buildQuotaDeniedResponse(
    { allowed: false, log_id: "existing-log-uuid", used_count: 1, remaining_quota: 19 },
    20,
  );
  assertEquals(dupRes?.status, 409);
  const dupBody = await dupRes?.json();
  assertEquals(dupBody.code, "DUPLICATE_REQUEST_ID");
  assertEquals(dupBody.dailyQuota, 20);
  assertEquals(dupBody.remainingQuota, 19);

  const exhaustedRes = buildQuotaDeniedResponse(
    { allowed: false, log_id: null, used_count: 20, remaining_quota: 0 },
    20,
  );
  assertEquals(exhaustedRes?.status, 429);
  const exhaustedBody = await exhaustedRes?.json();
  assertEquals(exhaustedBody.code, "DAILY_QUOTA_EXCEEDED");
  assertEquals(exhaustedBody.dailyQuota, 20);
  assertEquals(exhaustedBody.remainingQuota, 0);

  // Blank log_id normalizes to null -> treated as quota exhaustion rather than duplicate.
  const normalized = firstQuotaRow([{
    allowed: false,
    log_id: "   ",
    used_count: 20,
    remaining_quota: 0,
  }]);
  assertEquals(normalized?.log_id, null);
});

Deno.test("handleRequestWithDeps rejects replayed requestId with 409 without calling upstream or finalize_ai_quota", async () => {
  const rpcCalls: Array<{ name: string; args?: Record<string, unknown> }> = [];
  let upstreamCalls = 0;

  const envMap: Record<string, string> = {
    SUPABASE_URL: "https://demo.supabase.co",
    SUPABASE_ANON_KEY: "anon-key",
    SUPABASE_SERVICE_ROLE_KEY: "service-role-key",
    DEEPSEEK_API_URL: "https://api.deepseek.com/chat/completions",
    DEEPSEEK_API_KEY: "sk-test-key",
    DEEPSEEK_MODEL: "deepseek-chat",
    DAILY_AI_QUOTA: "20",
  };

  const response = await handleRequestWithDeps(
    new Request("https://example.com/functions/v1/ai-proxy", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: "Bearer valid-jwt",
      },
      body: JSON.stringify({
        userPrompt: "replayed prompt",
        requestId: "req-already-succeeded",
      }),
    }),
    {
      getEnv: (key) => envMap[key],
      envObject: () => ({ ...envMap }),
      getAuthUser: () => Promise.resolve({ id: "00000000-0000-4000-8000-0000000000a1" }),
      createAdminClient: () => ({
        rpc: (name, args) => {
          rpcCalls.push({ name, args });
          return Promise.resolve({
            data: [{
              allowed: false,
              log_id: "11111111-1111-4111-8111-111111111111",
              used_count: 3,
              remaining_quota: 17,
            }],
            error: null,
          });
        },
      }),
      fetchFn: () => {
        upstreamCalls++;
        return Promise.resolve(new Response("should not be called", { status: 500 }));
      },
    },
  );

  assertEquals(response.status, 409);
  const body = await response.json();
  assertEquals(body.code, "DUPLICATE_REQUEST_ID");
  assertEquals(body.dailyQuota, 20);
  assertEquals(body.remainingQuota, 17);
  assertEquals(upstreamCalls, 0);
  assertEquals(rpcCalls.map((c) => c.name), ["reserve_ai_quota"]);
});

Deno.test("handleRequestWithDeps returns 429 DAILY_QUOTA_EXCEEDED when log_id is null", async () => {
  let upstreamCalls = 0;
  const envMap: Record<string, string> = {
    SUPABASE_URL: "https://demo.supabase.co",
    SUPABASE_ANON_KEY: "anon-key",
    SUPABASE_SERVICE_ROLE_KEY: "service-role-key",
    DEEPSEEK_API_URL: "https://api.deepseek.com/chat/completions",
    DEEPSEEK_API_KEY: "sk-test-key",
    DEEPSEEK_MODEL: "deepseek-chat",
    DAILY_AI_QUOTA: "20",
  };

  const response = await handleRequestWithDeps(
    new Request("https://example.com/functions/v1/ai-proxy", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: "Bearer valid-jwt",
      },
      body: JSON.stringify({
        userPrompt: "fresh prompt",
        requestId: "req-over-limit",
      }),
    }),
    {
      getEnv: (key) => envMap[key],
      envObject: () => ({ ...envMap }),
      getAuthUser: () => Promise.resolve({ id: "00000000-0000-4000-8000-0000000000a1" }),
      createAdminClient: () => ({
        rpc: () =>
          Promise.resolve({
            data: [{
              allowed: false,
              log_id: null,
              used_count: 20,
              remaining_quota: 0,
            }],
            error: null,
          }),
      }),
      fetchFn: () => {
        upstreamCalls++;
        return Promise.resolve(new Response("should not be called", { status: 500 }));
      },
    },
  );

  assertEquals(response.status, 429);
  const body = await response.json();
  assertEquals(body.code, "DAILY_QUOTA_EXCEEDED");
  assertEquals(body.remainingQuota, 0);
  assertEquals(upstreamCalls, 0);
});

Deno.test("buildQuotaDeniedResponse returns 503 GLOBAL_DAILY_QUOTA_EXCEEDED when global cap trips", async () => {
  const globalRes = buildQuotaDeniedResponse(
    { allowed: false, log_id: null, used_count: 3, remaining_quota: 17 },
    20,
  );
  assertEquals(globalRes?.status, 503);
  const body = await globalRes?.json();
  assertEquals(body.code, "GLOBAL_DAILY_QUOTA_EXCEEDED");
  assertEquals(body.dailyQuota, 20);
  assertEquals(body.remainingQuota, 17);
});

Deno.test("handleRequestWithDeps forwards p_global_daily_limit and pads reasoning_content for deepseek-flash tool calls", async () => {
  const rpcCalls: Array<{ name: string; args?: Record<string, unknown> }> = [];
  const capturedPayloads: Array<Record<string, unknown>> = [];

  assertEquals(requiresReasoningContentOnToolCalls("deepseek-flash"), true);
  assertEquals(requiresReasoningContentOnToolCalls("deepseek-reasoner"), true);
  assertEquals(requiresReasoningContentOnToolCalls("gpt-4o-mini"), false);

  const envMap: Record<string, string> = {
    SUPABASE_URL: "https://demo.supabase.co",
    SUPABASE_ANON_KEY: "anon-key",
    SUPABASE_SERVICE_ROLE_KEY: "service-role-key",
    DEEPSEEK_API_URL: "https://api.deepseek.com/chat/completions",
    DEEPSEEK_API_KEY: "sk-test-key",
    DEEPSEEK_MODEL: "deepseek-flash",
    DAILY_AI_QUOTA: "20",
    GLOBAL_DAILY_AI_QUOTA: "300",
  };

  const response = await handleRequestWithDeps(
    new Request("https://example.com/functions/v1/ai-proxy", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: "Bearer valid-jwt",
      },
      body: JSON.stringify({
        requestId: "req-flash-tool-round2",
        messages: [
          { role: "system", content: "sys" },
          { role: "user", content: "query schedule" },
          {
            role: "assistant",
            content: null,
            tool_calls: [{
              id: "call_1",
              type: "function",
              function: { name: "query_schedule", arguments: '{"week":5}' },
            }],
          },
          { role: "tool", tool_call_id: "call_1", content: '{"courses":[]}' },
        ],
        tools: [{
          type: "function",
          function: {
            name: "query_schedule",
            parameters: { type: "object", properties: {} },
          },
        }],
      }),
    }),
    {
      getEnv: (key) => envMap[key],
      envObject: () => ({ ...envMap }),
      getAuthUser: () => Promise.resolve({ id: "00000000-0000-4000-8000-0000000000a1" }),
      createAdminClient: () => ({
        rpc: (name, args) => {
          rpcCalls.push({ name, args });
          if (name === "reserve_ai_quota") {
            return Promise.resolve({
              data: [{
                allowed: true,
                log_id: "22222222-2222-4222-8222-222222222222",
                used_count: 1,
                remaining_quota: 19,
              }],
              error: null,
            });
          }
          return Promise.resolve({ data: null, error: null });
        },
      }),
      fetchFn: (_input, init) => {
        capturedPayloads.push(JSON.parse(String(init?.body ?? "{}")));
        return Promise.resolve(
          new Response(
            JSON.stringify({
              choices: [{
                message: { role: "assistant", content: "ok" },
                finish_reason: "stop",
              }],
            }),
            { status: 200, headers: { "Content-Type": "application/json" } },
          ),
        );
      },
    },
  );

  assertEquals(response.status, 200);
  assertEquals(rpcCalls[0].name, "reserve_ai_quota");
  assertEquals(rpcCalls[0].args?.p_daily_limit, 20);
  assertEquals(rpcCalls[0].args?.p_global_daily_limit, 300);

  const sentMessages = (capturedPayloads[0]?.messages ?? []) as Array<
    Record<string, unknown>
  >;
  const assistantToolMsg = sentMessages.find((m) =>
    m.role === "assistant" && Array.isArray(m.tool_calls)
  );
  assertEquals(assistantToolMsg?.reasoning_content, "");
});

import {
  clientIpFromRequest,
  handleAdminRequest,
  MAX_RATE_LIMIT_IPS,
  signAdminSession,
  verifyAdminSession,
} from "./admin.ts";

Deno.test("extractOpenAiResponse and pipeUpstreamSseStream handle reasoning exhaustion and keep-alive/error refunds fairly", async () => {
  // 1) Non-streaming reasoning-only length hit gives clear actionable message AND consumes quota (BE-01)
  const err = assertThrows(
    () =>
      extractOpenAiResponse({
        choices: [{
          message: {
            role: "assistant",
            content: "",
            reasoning_content: "long chain of thought...",
          },
          finish_reason: "length",
        }],
      }),
    ProxyError,
  );
  assertStringIncludes(err.message, "模型思考过程超出单次输出上限");
  assertEquals(err.consumeQuota, true);

  const enc = new TextEncoder();

  // 2) Keep-alive comment only stream -> refunded (zero tokens generated)
  const keepAliveStatuses: string[] = [];
  const keepAliveStream = new ReadableStream<Uint8Array>({
    start(c) {
      c.enqueue(enc.encode(": keep-alive\n\n"));
      c.close();
    },
  });
  await new Response(
    pipeUpstreamSseStream({
      upstreamBody: keepAliveStream,
      onFinalize: (s) => {
        keepAliveStatuses.push(s);
        return Promise.resolve();
      },
    }),
  ).text();
  assertEquals(keepAliveStatuses, ["refunded"]);

  // 3) Upstream SSE error payload without answer or reasoning -> refunded
  const errStatuses: string[] = [];
  const errStream = new ReadableStream<Uint8Array>({
    start(c) {
      c.enqueue(enc.encode('data: {"error":{"message":"overloaded"}}\n\n'));
      c.close();
    },
  });
  await new Response(
    pipeUpstreamSseStream({
      upstreamBody: errStream,
      onFinalize: (s) => {
        errStatuses.push(s);
        return Promise.resolve();
      },
    }),
  ).text();
  assertEquals(errStatuses, ["refunded"]);

  // 4) Reasoning-only token exhaustion or early disconnect after reasoning -> MUST charge quota (BE-01)
  const reasoningOnlyStatuses: string[] = [];
  const reasoningStream = new ReadableStream<Uint8Array>({
    start(c) {
      c.enqueue(
        enc.encode(
          'data: {"choices":[{"delta":{"reasoning_content":"step 1..."}}]}\n\n',
        ),
      );
      c.enqueue(
        enc.encode(
          'data: {"choices":[{"delta":{},"finish_reason":"length"}]}\n\n',
        ),
      );
      c.enqueue(enc.encode("data: [DONE]\n\n"));
      c.close();
    },
  });
  await new Response(
    pipeUpstreamSseStream({
      upstreamBody: reasoningStream,
      onFinalize: (s) => {
        reasoningOnlyStatuses.push(s);
        return Promise.resolve();
      },
    }),
  ).text();
  assertEquals(reasoningOnlyStatuses, ["succeeded"]);

  // 5) Reasoning followed by real content -> succeeded
  const okStatuses: string[] = [];
  const okStream = new ReadableStream<Uint8Array>({
    start(c) {
      c.enqueue(
        enc.encode(
          'data: {"choices":[{"delta":{"reasoning_content":"step 1"}}]}\n\n',
        ),
      );
      c.enqueue(
        enc.encode(
          'data: {"choices":[{"delta":{"content":"你好！"},"finish_reason":"stop"}]}\n\n',
        ),
      );
      c.enqueue(enc.encode("data: [DONE]\n\n"));
      c.close();
    },
  });
  await new Response(
    pipeUpstreamSseStream({
      upstreamBody: okStream,
      onFinalize: (s) => {
        okStatuses.push(s);
        return Promise.resolve();
      },
    }),
  ).text();
  assertEquals(okStatuses, ["succeeded"]);
});

Deno.test("admin security hardening: X-Real-IP precedence, bounded rate-limit map, cross-origin balance key guard, and log pagination", async () => {
  // 1) X-Real-IP set by Caddy wins over spoofed X-Forwarded-For
  const spoofReq = new Request("https://schedule.yarrowiching.com/admin/api/login", {
    headers: {
      "X-Forwarded-For": "9.9.9.9, 1.2.3.4",
      "X-Real-IP": "1.2.3.4",
    },
  });
  assertEquals(clientIpFromRequest(spoofReq), "1.2.3.4");

  // Fallback uses rightmost X-Forwarded-For when X-Real-IP is absent
  const xffOnlyReq = new Request("https://schedule.yarrowiching.com/admin/api/login", {
    headers: { "X-Forwarded-For": "8.8.8.8, 2.2.2.2" },
  });
  assertEquals(clientIpFromRequest(xffOnlyReq), "2.2.2.2");

  // 2) Cross-origin DEEPSEEK_API_URL must NOT leak DEEPSEEK_API_KEY to api.deepseek.com/user/balance
  const secret = "super-strong-session-secret-key-0123456789";
  const signed = await signAdminSession("admin", secret);
  let balanceFetchCount = 0;
  const customOriginEnv: Record<string, string> = {
    ADMIN_USERNAME: "admin",
    ADMIN_PASSWORD: "SuperStrongAdminPassword123!",
    ADMIN_SESSION_SECRET: secret,
    SUPABASE_URL: "http://caddy:8080",
    SUPABASE_SERVICE_ROLE_KEY: "svc-key",
    DEEPSEEK_API_URL: "https://openrouter.ai/api/v1/chat/completions",
    DEEPSEEK_API_KEY: "sk-custom-secret",
  };
  const balRes = await handleAdminRequest(
    new Request("https://schedule.yarrowiching.com/admin/api/balance", {
      headers: { Cookie: `ss_admin_session=${signed}` },
    }),
    {
      getEnv: (k) => customOriginEnv[k],
      fetchFn: () => {
        balanceFetchCount++;
        return Promise.resolve(new Response("{}", { status: 200 }));
      },
    },
  );
  assertEquals(balRes.status, 200);
  const balJson = await balRes.json();
  assertEquals(balJson.configured, true);
  assertEquals(balJson.supported, false);
  assertEquals(balJson.providerOrigin, "https://openrouter.ai");
  assertEquals(balanceFetchCount, 0);

  // 3) Rate-limit map never exceeds MAX_RATE_LIMIT_IPS + 2 entries
  const map = new Map<string, number[]>();
  const now = Date.now();
  for (let i = 0; i < MAX_RATE_LIMIT_IPS + 25; i++) {
    map.set(`10.0.${Math.floor(i / 256)}.${i % 256}`, [now]);
  }
  await handleAdminRequest(
    new Request("https://schedule.yarrowiching.com/admin/api/login", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-Requested-With": "fetch",
        "X-Real-IP": "203.0.113.9",
      },
      body: JSON.stringify({ username: "admin", password: "wrong" }),
    }),
    { getEnv: (k) => customOriginEnv[k], rateLimitMap: map, nowMs: () => now },
  );
  assertEquals(map.size <= MAX_RATE_LIMIT_IPS + 1, true);

  // 4) /admin/api/ai-logs forwards p_offset and p_query
  let capturedLogArgs: Record<string, unknown> | undefined;
  const logsRes = await handleAdminRequest(
    new Request(
      "https://schedule.yarrowiching.com/admin/api/ai-logs?status=succeeded&kind=vision&limit=50&offset=100&q=student",
      { headers: { Cookie: `ss_admin_session=${signed}` } },
    ),
    {
      getEnv: (k) => customOriginEnv[k],
      createAdminClient: () => ({
        rpc: (_name, args) => {
          capturedLogArgs = args;
          return Promise.resolve({ data: [], error: null });
        },
      }),
    },
  );
  assertEquals(logsRes.status, 200);
  assertEquals(capturedLogArgs?.p_offset, 100);
  assertEquals(capturedLogArgs?.p_query, "student");
  assertEquals(capturedLogArgs?.p_limit, 50);

  // 5) BE-02: Oversized login body (>16KB) rejected with 413
  const bigRes = await handleAdminRequest(
    new Request("https://schedule.yarrowiching.com/admin/api/login", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-Requested-With": "fetch",
        "X-Real-IP": "198.51.100.2",
      },
      body: JSON.stringify({ username: "admin", password: "x".repeat(20_000) }),
    }),
    { getEnv: (k) => customOriginEnv[k], rateLimitMap: new Map() },
  );
  assertEquals(bigRes.status, 413);

  // 6) BE-06: Empty string ADMIN_SESSION_SECRET falls back to SERVICE_ROLE_KEY:ADMIN_PASSWORD
  const emptySecretEnv: Record<string, string> = {
    ...customOriginEnv,
    ADMIN_SESSION_SECRET: "",
  };
  const fallbackSessionRes = await handleAdminRequest(
    new Request("https://schedule.yarrowiching.com/admin/api/session"),
    { getEnv: (k) => emptySecretEnv[k] },
  );
  assertEquals(fallbackSessionRes.status, 200);
});

Deno.test("BE-01 / BE-04 / VER-STACK-02 / INFRA-02 hardening: min maxTokens, tools budget, empty vision model fallback, and unconfirmed email 403", async () => {
  // BE-01: Reject tiny maxTokens < 64
  assertThrows(
    () =>
      validateProxyRequestBody({
        userPrompt: "hello",
        maxTokens: 1,
      }),
    ProxyError,
  );

  // BE-04: Reject oversized tools JSON (> 32,000 chars)
  assertThrows(
    () =>
      validateProxyRequestBody({
        messages: [{ role: "user", content: "hi" }],
        tools: [{
          type: "function",
          function: {
            name: "huge_tool",
            description: "x".repeat(33_000),
            parameters: { type: "object", properties: {} },
          },
        }],
      }),
    ProxyError,
  );

  // VER-STACK-02: Empty string DEEPSEEK_VISION_MODEL falls back to DEEPSEEK_MODEL
  const cfg = resolveUpstreamConfig(true, {
    DEEPSEEK_API_URL: "https://api.deepseek.com/chat/completions",
    DEEPSEEK_API_KEY: "sk-text",
    DEEPSEEK_MODEL: "deepseek-flash",
    DEEPSEEK_VISION_API_URL: "https://api.deepseek.com/v1/chat/completions",
    DEEPSEEK_VISION_API_KEY: "",
    DEEPSEEK_VISION_MODEL: "",
  });
  assertEquals(cfg.model, "deepseek-flash");

  // INFRA-02: Unconfirmed email blocked with 403 when MAILER_AUTOCONFIRM=false
  const envMap: Record<string, string> = {
    SUPABASE_URL: "https://demo.supabase.co",
    SUPABASE_ANON_KEY: "anon-key",
    SUPABASE_SERVICE_ROLE_KEY: "svc-key",
    DEEPSEEK_API_URL: "https://api.deepseek.com/chat/completions",
    DEEPSEEK_API_KEY: "sk-key",
    MAILER_AUTOCONFIRM: "false",
  };
  const unconfirmedRes = await handleRequestWithDeps(
    new Request("https://schedule.yarrowiching.com/functions/v1/ai-proxy", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: "Bearer valid-jwt",
        "X-Real-IP": "198.51.100.77",
      },
      body: JSON.stringify({ userPrompt: "hello" }),
    }),
    {
      getEnv: (k) => envMap[k],
      envObject: () => ({ ...envMap }),
      getAuthUser: () =>
        Promise.resolve({
          id: "00000000-0000-4000-8000-0000000000a1",
          emailConfirmed: false,
        }),
      aiBurstMap: new Map(),
    },
  );
  assertEquals(unconfirmedRes.status, 403);
  const body = await unconfirmedRes.json();
  assertEquals(body.code, "EMAIL_NOT_CONFIRMED");
});

Deno.test("admin API fails closed with 404 when ADMIN_PASSWORD is unset or too short", async () => {
  const res = await handleAdminRequest(
    new Request("https://schedule.yarrowiching.com/admin/api/session"),
    { getEnv: () => "" },
  );
  assertEquals(res.status, 404);

  const shortRes = await handleAdminRequest(
    new Request("https://schedule.yarrowiching.com/admin/api/session"),
    { getEnv: (k) => (k === "ADMIN_PASSWORD" ? "short" : "") },
  );
  assertEquals(shortRes.status, 404);
});

Deno.test("admin API login issues HttpOnly signed cookie, enforces brute-force limit and CSRF header", async () => {
  const envMap: Record<string, string> = {
    ADMIN_USERNAME: "admin",
    ADMIN_PASSWORD: "SuperStrongAdminPassword123!",
    ADMIN_SESSION_SECRET: "super-strong-session-secret-key-0123456789",
    SUPABASE_URL: "http://caddy:8080",
    SUPABASE_ANON_KEY: "anon",
    SUPABASE_SERVICE_ROLE_KEY: "svc-key",
    DEEPSEEK_MODEL: "deepseek-flash",
    DAILY_AI_QUOTA: "20",
    GLOBAL_DAILY_AI_QUOTA: "300",
  };
  const rateLimitMap = new Map<string, number[]>();

  // Missing CSRF header -> 400
  const noCsrf = await handleAdminRequest(
    new Request("https://schedule.yarrowiching.com/admin/api/login", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-Real-IP": "1.2.3.4" },
      body: JSON.stringify({ username: "admin", password: "wrong" }),
    }),
    { getEnv: (k) => envMap[k], rateLimitMap },
  );
  assertEquals(noCsrf.status, 400);

  // 5 wrong attempts -> 6th hits 429
  for (let i = 0; i < 5; i++) {
    const fail = await handleAdminRequest(
      new Request("https://schedule.yarrowiching.com/admin/api/login", {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "X-Requested-With": "fetch",
          "X-Real-IP": "1.2.3.4",
        },
        body: JSON.stringify({ username: "admin", password: "wrong" }),
      }),
      { getEnv: (k) => envMap[k], rateLimitMap },
    );
    assertEquals(fail.status, 401);
  }
  const locked = await handleAdminRequest(
    new Request("https://schedule.yarrowiching.com/admin/api/login", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-Requested-With": "fetch",
        "X-Real-IP": "1.2.3.4",
      },
      body: JSON.stringify({
        username: "admin",
        password: envMap.ADMIN_PASSWORD,
      }),
    }),
    { getEnv: (k) => envMap[k], rateLimitMap },
  );
  assertEquals(locked.status, 429);

  // Valid login from a fresh IP succeeds and sets HttpOnly Secure cookie
  const okLogin = await handleAdminRequest(
    new Request("https://schedule.yarrowiching.com/admin/api/login", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-Requested-With": "fetch",
        "X-Real-IP": "5.6.7.8",
      },
      body: JSON.stringify({
        username: "admin",
        password: envMap.ADMIN_PASSWORD,
      }),
    }),
    { getEnv: (k) => envMap[k], rateLimitMap },
  );
  assertEquals(okLogin.status, 200);
  const cookie = okLogin.headers.get("set-cookie") ?? "";
  assertStringIncludes(cookie, "ss_admin_session=");
  assertStringIncludes(cookie, "HttpOnly");
  assertStringIncludes(cookie, "SameSite=Strict");
  assertStringIncludes(cookie, "Secure");

  // Signed session roundtrip verification
  const signed = await signAdminSession("admin", envMap.ADMIN_SESSION_SECRET);
  const verified = await verifyAdminSession(signed, envMap.ADMIN_SESSION_SECRET);
  assertEquals(verified?.username, "admin");
  assertEquals(
    await verifyAdminSession(signed + "tamper", envMap.ADMIN_SESSION_SECRET),
    null,
  );

  // Authenticated overview succeeds
  const overviewRes = await handleAdminRequest(
    new Request("https://schedule.yarrowiching.com/admin/api/overview", {
      headers: { Cookie: `ss_admin_session=${signed}` },
    }),
    {
      getEnv: (k) => envMap[k],
      createAdminClient: () => ({
        rpc: () => Promise.resolve({ data: { users: { total: 2 } }, error: null }),
      }),
      fetchFn: () => Promise.resolve(new Response("{}", { status: 200 })),
      listBackupsFn: () =>
        Promise.resolve([
          { name: "simple_schedule_20261225.sql.gz", sizeBytes: 16384, modifiedAt: "2026-12-25T01:00:00Z" },
        ]),
    },
  );
  assertEquals(overviewRes.status, 200);
  const overviewJson = await overviewRes.json();
  assertEquals(overviewJson.overview.users.total, 2);
  assertEquals(overviewJson.backups.length, 1);
  assertEquals(overviewJson.config.daily_ai_quota, 20);
  assertEquals(overviewJson.config.global_daily_ai_quota, 300);
});
