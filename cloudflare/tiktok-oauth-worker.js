/**
 * UstaGo TikTok OAuth + Display API (user.info.basic & video.list) Worker
 * Secrets required in Cloudflare Worker Settings -> Variables & Secrets:
 *   - TIKTOK_CLIENT_KEY       (Production Client key: awpb26awety2fr61)
 *   - TIKTOK_CLIENT_SECRET    (Production Client secret)
 *   - SANDBOX_CLIENT_KEY      (Optional Sandbox Client key: sbaw8e3o1bgxt1g1lv)
 *   - SANDBOX_CLIENT_SECRET   (Optional Sandbox Client secret)
 */

const ALLOWED_ORIGINS = [
  "https://ustago-app.github.io",
  "http://localhost",
];

function corsHeaders(origin) {
  const allowed = ALLOWED_ORIGINS.some((o) => origin && origin.startsWith(o))
    ? origin
    : "https://ustago-app.github.io";
  return {
    "Access-Control-Allow-Origin": allowed,
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type",
    "Content-Type": "application/json; charset=utf-8",
  };
}

export default {
  async fetch(request, env) {
    const origin = request.headers.get("Origin") || "";
    const headers = corsHeaders(origin);

    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers });
    }

    if (request.method !== "POST") {
      return new Response(JSON.stringify({ error: "Method not allowed" }), {
        status: 405,
        headers,
      });
    }

    try {
      const body = await request.json();
      const code = (body.code || "").trim();
      const redirectUri = (body.redirect_uri || "https://ustago-app.github.io/ustago/").trim();
      const useSandbox = body.sandbox === true;

      if (!code) {
        return new Response(JSON.stringify({ error: "Missing OAuth code" }), {
          status: 400,
          headers,
        });
      }

      const clientKey = useSandbox && env.SANDBOX_CLIENT_KEY
        ? env.SANDBOX_CLIENT_KEY
        : env.TIKTOK_CLIENT_KEY;
      const clientSecret = useSandbox && env.SANDBOX_CLIENT_SECRET
        ? env.SANDBOX_CLIENT_SECRET
        : env.TIKTOK_CLIENT_SECRET;

      if (!clientKey || !clientSecret) {
        return new Response(JSON.stringify({ error: "Worker secrets not configured" }), {
          status: 500,
          headers,
        });
      }

      // 1. Exchange authorization code for access_token
      const tokenParams = new URLSearchParams({
        client_key: clientKey,
        client_secret: clientSecret,
        code,
        grant_type: "authorization_code",
        redirect_uri: redirectUri,
      });

      const tokenRes = await fetch("https://open.tiktokapis.com/v2/oauth/token/", {
        method: "POST",
        headers: { "Content-Type": "application/x-www-form-urlencoded" },
        body: tokenParams.toString(),
      });
      const tokenData = await tokenRes.json();

      if (!tokenRes.ok || !tokenData.access_token) {
        return new Response(
          JSON.stringify({ error: "Token exchange failed", details: tokenData }),
          { status: 400, headers }
        );
      }

      const accessToken = tokenData.access_token;

      // 2. Fetch user.info.basic
      const userRes = await fetch(
        "https://open.tiktokapis.com/v2/user/info/?fields=open_id,union_id,avatar_url,display_name",
        {
          method: "GET",
          headers: { Authorization: `Bearer ${accessToken}` },
        }
      );
      const userData = await userRes.json();

      // 3. Fetch video.list (up to 20 public videos; storage remains on TikTok)
      const videoRes = await fetch(
        "https://open.tiktokapis.com/v2/video/list/?fields=id,title,video_description,cover_image_url,share_url,embed_link,embed_html,duration,create_time",
        {
          method: "POST",
          headers: {
            Authorization: `Bearer ${accessToken}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({ max_count: 20 }),
        }
      );
      const videoData = await videoRes.json();

      return new Response(
        JSON.stringify({
          ok: true,
          scope: tokenData.scope || "",
          user: userData?.data?.user || null,
          videos: videoData?.data?.videos || [],
          videoError: videoData?.error?.code && videoData.error.code !== "ok" ? videoData.error : null,
        }),
        { status: 200, headers }
      );
    } catch (err) {
      return new Response(
        JSON.stringify({ error: "Internal error", message: String(err) }),
        { status: 500, headers }
      );
    }
  },
};
