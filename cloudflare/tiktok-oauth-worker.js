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
const ALLOWED_REDIRECT_URI = "https://ustago-app.github.io/ustago/";
const FIREBASE_PROJECT_ID = "ustago-6a961";

function isOriginAllowed(origin) {
  if (!origin) return false;
  return ALLOWED_ORIGINS.includes(origin) || /^http:\/\/localhost:\d+$/.test(origin);
}

function corsHeaders(origin) {
  const allowed = isOriginAllowed(origin) ? origin : "https://ustago-app.github.io";
  return {
    "Access-Control-Allow-Origin": allowed,
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type, Authorization",
    "Content-Type": "application/json; charset=utf-8",
  };
}

let cachedCertificates = null;
let cacheExpiresAt = 0;

async function getGooglePublicKeys() {
  const now = Date.now();
  if (cachedCertificates && now < cacheExpiresAt) {
    return cachedCertificates;
  }
  const response = await fetch(
    "https://www.googleapis.com/robot/v1/metadata/x509/securetoken@system.gserviceaccount.com"
  );
  if (!response.ok) {
    throw new Error("Failed to fetch Google X509 certificates");
  }
  const cacheControl = response.headers.get("Cache-Control") || "";
  const maxAgeMatch = cacheControl.match(/max-age=(\d+)/);
  const maxAgeSeconds = maxAgeMatch ? parseInt(maxAgeMatch[1], 10) : 3600;
  cachedCertificates = await response.json();
  cacheExpiresAt = now + maxAgeSeconds * 1000;
  return cachedCertificates;
}

function base64UrlDecode(str) {
  let b64 = str.replace(/-/g, "+").replace(/_/g, "/");
  while (b64.length % 4) b64 += "=";
  return atob(b64);
}

function base64UrlToUint8Array(str) {
  const binary = base64UrlDecode(str);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

function extractSpkiFromCert(certDer) {
  let pos = 0;
  function readTagAndLength() {
    const tag = certDer[pos++];
    let length = certDer[pos++];
    if (length & 0x80) {
      const numBytes = length & 0x7f;
      length = 0;
      for (let i = 0; i < numBytes; i++) {
        length = (length << 8) | certDer[pos++];
      }
    }
    return { tag, length };
  }
  readTagAndLength();
  readTagAndLength();
  if (certDer[pos] === 0xa0) {
    const v = readTagAndLength();
    pos += v.length;
  }
  const serial = readTagAndLength();
  pos += serial.length;
  const sigAlg = readTagAndLength();
  pos += sigAlg.length;
  const issuer = readTagAndLength();
  pos += issuer.length;
  const validity = readTagAndLength();
  pos += validity.length;
  const subject = readTagAndLength();
  pos += subject.length;
  const spkiStart = pos;
  const spki = readTagAndLength();
  return certDer.slice(spkiStart, pos + spki.length);
}

async function importX509CertToCryptoKey(pem) {
  try {
    const cleanPem = pem
      .replace("-----BEGIN CERTIFICATE-----", "")
      .replace("-----END CERTIFICATE-----", "")
      .replace(/\s+/g, "");
    const derBytes = Uint8Array.from(atob(cleanPem), (c) => c.charCodeAt(0));
    const spkiDer = extractSpkiFromCert(derBytes);
    return await crypto.subtle.importKey(
      "spki",
      spkiDer,
      { name: "RSASSA-PKCS1-v1_5", hash: { name: "SHA-256" } },
      false,
      ["verify"]
    );
  } catch {
    return null;
  }
}

async function verifyFirebaseToken(token, projectId) {
  try {
    if (!token || typeof token !== "string") return null;
    const parts = token.split(".");
    if (parts.length !== 3) return null;
    const [headerB64, payloadB64, signatureB64] = parts;
    const header = JSON.parse(base64UrlDecode(headerB64));
    const payload = JSON.parse(base64UrlDecode(payloadB64));
    if (header.alg !== "RS256" || !header.kid) return null;
    const nowSeconds = Math.floor(Date.now() / 1000);
    if (!payload.exp || payload.exp < nowSeconds) return null;
    if (!payload.iat || payload.iat > nowSeconds + 5) return null;
    if (!payload.auth_time || payload.auth_time > nowSeconds + 5) return null;
    if (payload.iss !== `https://securetoken.google.com/${projectId}`) return null;
    if (payload.aud !== projectId) return null;
    if (!payload.sub || typeof payload.sub !== "string" || payload.sub.trim() === "") return null;

    const publicKeys = await getGooglePublicKeys();
    const certPem = publicKeys[header.kid];
    if (!certPem) return null;
    const cryptoKey = await importX509CertToCryptoKey(certPem);
    if (!cryptoKey) return null;

    const signedData = new TextEncoder().encode(`${headerB64}.${payloadB64}`);
    const signatureBytes = base64UrlToUint8Array(signatureB64);
    const valid = await crypto.subtle.verify(
      { name: "RSASSA-PKCS1-v1_5", hash: { name: "SHA-256" } },
      cryptoKey,
      signatureBytes,
      signedData
    );
    return valid ? payload : null;
  } catch {
    return null;
  }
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
      const authHeader = request.headers.get("Authorization") || "";
      if (!authHeader.startsWith("Bearer ")) {
        return new Response(JSON.stringify({ error: "Missing Firebase authorization token" }), {
          status: 401,
          headers,
        });
      }
      const idToken = authHeader.slice(7).trim();
      const projectId = env.FIREBASE_PROJECT_ID || FIREBASE_PROJECT_ID;
      const decoded = await verifyFirebaseToken(idToken, projectId);
      if (!decoded || !decoded.sub) {
        return new Response(JSON.stringify({ error: "Invalid Firebase token" }), {
          status: 401,
          headers,
        });
      }

      const body = await request.json();
      const code = (body.code || "").trim();
      const rawRedirectUri = body.redirect_uri ? String(body.redirect_uri).trim() : ALLOWED_REDIRECT_URI;
      if (rawRedirectUri !== ALLOWED_REDIRECT_URI) {
        return new Response(JSON.stringify({ error: "Invalid redirect_uri" }), {
          status: 400,
          headers,
        });
      }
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
        redirect_uri: ALLOWED_REDIRECT_URI,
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
