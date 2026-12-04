// 简课表 v3 · 官方托管 AI 统一代理 Edge Function (Deno / Supabase)
// 职责：
// 1. 验证客户端 Supabase JWT（未登录返回 401）
// 2. 基于 public.ai_usage_logs 强制按自然日 (UTC) 校验免费额度（超额返回 429）
// 3. 在服务端持有 DEEPSEEK_API_KEY（及可选独立视觉模型地址），转发文本出题与课表识图请求
// 4. 永远不向客户端暴露任何上游密钥

import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

const corsHeaders: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers":
    "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

interface ProxyImageItem {
  base64?: string;
  mimeType?: string;
}

interface ProxyRequestBody {
  systemPrompt?: string;
  userPrompt?: string;
  temperature?: number;
  imageBase64?: string;
  imageMimeType?: string;
  imagesBase64?: ProxyImageItem[];
}

function jsonResponse(payload: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: {
      ...corsHeaders,
      "Content-Type": "application/json; charset=utf-8",
    },
  });
}

Deno.serve(async (req: Request): Promise<Response> => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  try {
    const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
    const supabaseAnonKey = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
    const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";

    if (!supabaseUrl || !supabaseAnonKey || !serviceRoleKey) {
      return jsonResponse({ error: "服务端 Supabase 环境变量未配置完整" }, 500);
    }

    const authHeader = req.headers.get("Authorization") ?? "";
    if (!authHeader.startsWith("Bearer ")) {
      return jsonResponse({ error: "缺少登录凭证" }, 401);
    }

    // 1. 验证调用者身份
    const userClient = createClient(supabaseUrl, supabaseAnonKey, {
      global: { headers: { Authorization: authHeader } },
      auth: { persistSession: false },
    });
    const {
      data: { user },
      error: authError,
    } = await userClient.auth.getUser();
    if (authError || !user) {
      return jsonResponse({ error: "登录凭证无效或已过期" }, 401);
    }

    // 2. 解析并校验请求体
    const body = (await req.json()) as ProxyRequestBody;
    const systemPrompt = (body.systemPrompt ?? "").trim();
    const userPrompt = (body.userPrompt ?? "").trim();
    const rawImages: Array<{ base64: string; mimeType: string }> = [];
    if (Array.isArray(body.imagesBase64) && body.imagesBase64.length > 0) {
      for (const item of body.imagesBase64.slice(0, 3)) {
        if (typeof item?.base64 === "string" && item.base64.trim().length > 0) {
          rawImages.push({
            base64: item.base64.trim(),
            mimeType: item.mimeType || "image/jpeg",
          });
        }
      }
    } else if (
      typeof body.imageBase64 === "string" &&
      body.imageBase64.trim().length > 0
    ) {
      rawImages.push({
        base64: body.imageBase64.trim(),
        mimeType: body.imageMimeType ?? "image/jpeg",
      });
    }
    const hasImage = rawImages.length > 0;
    const totalImageBase64Len = rawImages.reduce(
      (sum, item) => sum + item.base64.length,
      0,
    );
    const temperature =
      typeof body.temperature === "number"
        ? Math.min(Math.max(body.temperature, 0), 1.2)
        : 0.2;

    if (!userPrompt || userPrompt.length > 24000) {
      return jsonResponse({ error: "请求内容为空或超过长度限制" }, 400);
    }
    if (hasImage && totalImageBase64Len > 8 * 1024 * 1024) {
      return jsonResponse({ error: "上传图片总大小过大，请裁剪或减少页数后重试" }, 400);
    }

    // 3. 按自然日检查每日免费额度
    const dailyQuota = Math.max(
      1,
      Number.parseInt(Deno.env.get("DAILY_AI_QUOTA") ?? "20", 10) || 20,
    );
    const adminClient = createClient(supabaseUrl, serviceRoleKey, {
      auth: { persistSession: false },
    });

    const todayUtcStart = new Date();
    todayUtcStart.setUTCHours(0, 0, 0, 0);

    const { count: usedToday, error: countError } = await adminClient
      .from("ai_usage_logs")
      .select("id", { count: "exact", head: true })
      .eq("owner_id", user.id)
      .gte("created_at", todayUtcStart.toISOString());

    if (countError) {
      return jsonResponse({ error: `配额校验失败: ${countError.message}` }, 500);
    }
    if ((usedToday ?? 0) >= dailyQuota) {
      return jsonResponse(
        {
          error: "今日官方免费 AI 额度已用完，明日 UTC 0 点自动重置",
          dailyQuota,
          remainingQuota: 0,
        },
        429,
      );
    }

    // 4. 选择上游接口（支持文本走 DeepSeek，视觉可选配独立多模态模型）
    const upstreamApiUrl = hasImage
      ? Deno.env.get("DEEPSEEK_VISION_API_URL") ??
        Deno.env.get("DEEPSEEK_API_URL") ??
        "https://api.deepseek.com/chat/completions"
      : Deno.env.get("DEEPSEEK_API_URL") ??
        "https://api.deepseek.com/chat/completions";
    const upstreamApiKey = hasImage
      ? Deno.env.get("DEEPSEEK_VISION_API_KEY") ??
        Deno.env.get("DEEPSEEK_API_KEY") ??
        ""
      : Deno.env.get("DEEPSEEK_API_KEY") ?? "";
    const upstreamModel = hasImage
      ? Deno.env.get("DEEPSEEK_VISION_MODEL") ??
        Deno.env.get("DEEPSEEK_MODEL") ??
        "deepseek-chat"
      : Deno.env.get("DEEPSEEK_MODEL") ?? "deepseek-chat";

    if (!upstreamApiKey) {
      return jsonResponse({ error: "服务端尚未配置 DEEPSEEK_API_KEY" }, 503);
    }

    const userContent = hasImage
      ? [
          { type: "text", text: userPrompt },
          ...rawImages.map((img) => ({
            type: "image_url",
            image_url: {
              url: `data:${img.mimeType};base64,${img.base64}`,
            },
          })),
        ]
      : userPrompt;

    const upstreamRes = await fetch(upstreamApiUrl, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Authorization: `Bearer ${upstreamApiKey}`,
      },
      body: JSON.stringify({
        model: upstreamModel,
        temperature,
        messages: [
          ...(systemPrompt ? [{ role: "system", content: systemPrompt }] : []),
          { role: "user", content: userContent },
        ],
      }),
    });

    if (!upstreamRes.ok) {
      const errText = await upstreamRes.text();
      return jsonResponse(
        {
          error: `上游 AI 接口异常 (${upstreamRes.status}): ${errText.slice(0, 200)}`,
        },
        upstreamRes.status === 429 ? 429 : 502,
      );
    }

    const upstreamJson = await upstreamRes.json();
    const rawContent = upstreamJson?.choices?.[0]?.message?.content;
    const content =
      typeof rawContent === "string"
        ? rawContent.trim()
        : Array.isArray(rawContent)
          ? rawContent
              .map((part: { text?: string }) => part?.text ?? "")
              .join("\n")
              .trim()
          : "";

    if (!content) {
      return jsonResponse({ error: "上游模型返回了空内容" }, 502);
    }

    // 5. 写入配额使用日志
    await adminClient.from("ai_usage_logs").insert({
      owner_id: user.id,
      kind: hasImage ? "vision" : "text",
      model: upstreamModel,
    });

    return jsonResponse({
      content,
      model: upstreamModel,
      dailyQuota,
      remainingQuota: Math.max(0, dailyQuota - ((usedToday ?? 0) + 1)),
    });
  } catch (err) {
    const message = err instanceof Error ? err.message : String(err);
    return jsonResponse({ error: `AI 代理内部异常: ${message}` }, 500);
  }
});
