import {
  assertEquals,
  assertRejects,
  assertStringIncludes,
  assertThrows,
} from "@std/assert";
import {
  buildGuardedSystemPrompt,
  detectImageMime,
  ProxyError,
  publicErrorMessage,
  readRequestBodyLimited,
  resolveUpstreamConfig,
  validateProxyRequestBody,
} from "./index.ts";

function base64(bytes: number[]): string {
  return btoa(String.fromCharCode(...bytes));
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
