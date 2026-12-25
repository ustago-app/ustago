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

function base64UrlEncode(uint8Array) {
  let binary = "";
  for (let i = 0; i < uint8Array.byteLength; i++) {
    binary += String.fromCharCode(uint8Array[i]);
  }
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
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

async function deriveAesKey(secret, uid) {
  const keyMaterial = await crypto.subtle.digest(
    "SHA-256",
    new TextEncoder().encode(`${secret}:${uid}`)
  );
  return crypto.subtle.importKey(
    "raw",
    keyMaterial,
    { name: "AES-GCM" },
    false,
    ["encrypt", "decrypt"]
  );
}

async function encryptSyncToken(payload, secret, uid) {
  const key = await deriveAesKey(secret, uid);
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const encoded = new TextEncoder().encode(JSON.stringify(payload));
  const cipherBuf = await crypto.subtle.encrypt({ name: "AES-GCM", iv }, key, encoded);
  const cipherBytes = new Uint8Array(cipherBuf);
  const combined = new Uint8Array(iv.length + cipherBytes.length);
  combined.set(iv, 0);
  combined.set(cipherBytes, iv.length);
  return base64UrlEncode(combined);
}

async function decryptSyncToken(token, secret, uid) {
  try {
    const combined = base64UrlToUint8Array(token);
    if (combined.length < 13) return null;
    const iv = combined.slice(0, 12);
    const cipherBytes = combined.slice(12);
    const key = await deriveAesKey(secret, uid);
    const plainBuf = await crypto.subtle.decrypt({ name: "AES-GCM", iv }, key, cipherBytes);
    const parsed = JSON.parse(new TextDecoder().decode(plainBuf));
    if (!parsed || parsed.uid !== uid || !parsed.refresh_token) return null;
    return parsed;
  } catch {
    return null;
  }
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

async function fetchUserAndVideos(accessToken) {
  const userRes = await fetch(
    "https://open.tiktokapis.com/v2/user/info/?fields=open_id,union_id,avatar_url,display_name",
    {
      method: "GET",
      headers: { Authorization: `Bearer ${accessToken}` },
    }
  );
  const userData = await userRes.json();

  const allVideos = [];
  let cursor = undefined;
  let videoError = null;
  const maxPages = 40; // up to 800 videos

  for (let page = 0; page < maxPages; page++) {
    const reqBody = cursor !== undefined ? { max_count: 20, cursor } : { max_count: 20 };
    const videoRes = await fetch(
      "https://open.tiktokapis.com/v2/video/list/?fields=id,title,video_description,cover_image_url,share_url,embed_link,embed_html,duration,create_time",
      {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accessToken}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify(reqBody),
      }
    );
    const videoData = await videoRes.json();
    const pageVideos = videoData?.data?.videos || [];
    allVideos.push(...pageVideos);

    if (videoData?.error?.code && videoData.error.code !== "ok") {
      videoError = videoData.error;
      break;
    }

    const hasMore = videoData?.data?.has_more === true;
    const nextCursor = videoData?.data?.cursor;
    if (!hasMore || nextCursor === undefined || nextCursor === null || pageVideos.length === 0) {
      break;
    }
    cursor = nextCursor;
  }

  return {
    user: userData?.data?.user || null,
    videos: allVideos,
    videoError,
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
      const action = (body.action || "exchange").trim();
      const useSandbox = body.sandbox === true;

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

      if (action === "sync") {
        const rawSyncToken = (body.sync_token || "").trim();
        if (!rawSyncToken) {
          return new Response(JSON.stringify({ error: "Missing sync_token" }), {
            status: 400,
            headers,
          });
        }
        const tokenPayload = await decryptSyncToken(rawSyncToken, clientSecret, decoded.sub);
        if (!tokenPayload) {
          return new Response(JSON.stringify({ error: "Invalid sync_token" }), {
            status: 401,
            headers,
          });
        }

        const refreshParams = new URLSearchParams({
          client_key: clientKey,
          client_secret: clientSecret,
          grant_type: "refresh_token",
          refresh_token: tokenPayload.refresh_token,
        });
        const refreshRes = await fetch("https://open.tiktokapis.com/v2/oauth/token/", {
          method: "POST",
          headers: { "Content-Type": "application/x-www-form-urlencoded" },
          body: refreshParams.toString(),
        });
        const refreshData = await refreshRes.json();
        if (!refreshRes.ok || !refreshData.access_token) {
          return new Response(
            JSON.stringify({ error: "Token refresh failed", details: refreshData }),
            { status: 400, headers }
          );
        }

        const { user, videos, videoError } = await fetchUserAndVideos(refreshData.access_token);
        const nextRefreshToken = refreshData.refresh_token || tokenPayload.refresh_token;
        const nextSyncToken = await encryptSyncToken(
          { uid: decoded.sub, refresh_token: nextRefreshToken },
          clientSecret,
          decoded.sub
        );

        return new Response(
          JSON.stringify({
            ok: true,
            scope: refreshData.scope || "",
            user,
            videos,
            videoError,
            sync_token: nextSyncToken,
          }),
          { status: 200, headers }
        );
      }

      const code = (body.code || "").trim();
      const rawRedirectUri = body.redirect_uri ? String(body.redirect_uri).trim() : ALLOWED_REDIRECT_URI;
      if (rawRedirectUri !== ALLOWED_REDIRECT_URI) {
        return new Response(JSON.stringify({ error: "Invalid redirect_uri" }), {
          status: 400,
          headers,
        });
      }

      if (!code) {
        return new Response(JSON.stringify({ error: "Missing OAuth code" }), {
          status: 400,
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

      const { user, videos, videoError } = await fetchUserAndVideos(tokenData.access_token);
      const syncToken = tokenData.refresh_token
        ? await encryptSyncToken(
            { uid: decoded.sub, refresh_token: tokenData.refresh_token },
            clientSecret,
            decoded.sub
          )
        : null;

      return new Response(
        JSON.stringify({
          ok: true,
          scope: tokenData.scope || "",
          user,
          videos,
          videoError,
          sync_token: syncToken,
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
