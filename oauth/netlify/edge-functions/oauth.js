// Only OAuth traffic belongs here. The Mac talks directly to api.atlassian.com.
const origin = "https://conductor-auth.netlify.app";
const callback = origin + "/oauth/callback";
const app = "org.evgenii.conductor.oauth://callback";
const scopes = [
  "read:jira-work",
  "read:jira-user",
  "write:jira-work",
  "read:board-scope.admin:jira-software",
  "read:board-scope:jira-software",
  "read:sprint:jira-software",
  "write:issue:jira-software",
  "read:project:jira",
  "read:issue-details:jira",
  "read:jql:jira",
  "offline_access",
];

export const config = {
  path: "/oauth/*",
  rateLimit: {
    windowLimit: 100,
    windowSize: 60,
    aggregateBy: ["ip", "domain"],
  },
};

const headers = {
  "Cache-Control": "no-store",
  "Referrer-Policy": "no-referrer",
  "Strict-Transport-Security": "max-age=31536000",
  "X-Content-Type-Options": "nosniff",
  "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'",
};

function failure(status, error) {
  return Response.json({ error }, { status, headers });
}

const cookie = "__Host-conductor-oauth";
function redirect(location, value = "") {
  return new Response(null, {
    status: 302,
    headers: {
      ...headers,
      Location: location,
      "Set-Cookie": `${cookie}=${value}; Path=/; Max-Age=${value ? 600 : 0}; HttpOnly; Secure; SameSite=Lax`,
    },
  });
}

const utf8 = new TextEncoder();
const proof = /^[A-Za-z0-9_-]{43}$/;
function base64url(bytes) {
  return btoa(String.fromCharCode(...new Uint8Array(bytes)))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/, "");
}

// Keep sign-in stateless. Bind the browser cookie to the OAuth state, then
// bind the short-lived handoff to SHA-256 of the Mac's private verifier.
async function handoffKey(secret) {
  const key = await crypto.subtle.importKey(
    "raw",
    utf8.encode(secret),
    "HKDF",
    false,
    ["deriveKey"],
  );
  return crypto.subtle.deriveKey(
    {
      name: "HKDF",
      hash: "SHA-256",
      salt: utf8.encode(origin),
      info: utf8.encode("conductor-oauth-v1"),
    },
    key,
    { name: "AES-GCM", length: 256 },
    false,
    ["encrypt", "decrypt"],
  );
}

async function seal(secret, binding, value, seconds) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const data = await crypto.subtle.encrypt(
    { name: "AES-GCM", iv, additionalData: utf8.encode(binding) },
    await handoffKey(secret),
    utf8.encode(
      JSON.stringify({ value, expires: Date.now() + seconds * 1000 }),
    ),
  );
  return base64url(new Uint8Array([...iv, ...new Uint8Array(data)]));
}

async function open(secret, binding, envelope) {
  if (
    typeof envelope !== "string" ||
    !/^[A-Za-z0-9_-]{40,8192}$/.test(envelope)
  )
    return null;
  try {
    const bytes = Uint8Array.from(
      atob(envelope.replaceAll("-", "+").replaceAll("_", "/")),
      (c) => c.charCodeAt(0),
    );
    const data = await crypto.subtle.decrypt(
      {
        name: "AES-GCM",
        iv: bytes.slice(0, 12),
        additionalData: utf8.encode(binding),
      },
      await handoffKey(secret),
      bytes.slice(12),
    );
    const { value, expires } = JSON.parse(new TextDecoder().decode(data));
    return Date.now() < expires ? value : null;
  } catch {
    return null;
  }
}

async function start(params, clientID, secret) {
  const challenge = params.get("challenge");
  if (!proof.test(challenge)) return failure(400, "invalid_challenge");
  const state = base64url(crypto.getRandomValues(new Uint8Array(32)));
  const query = new URLSearchParams({
    audience: "api.atlassian.com",
    client_id: clientID,
    scope: scopes.join(" "),
    redirect_uri: callback,
    state,
    response_type: "code",
    prompt: "consent",
  });
  const session = await seal(secret, "state:" + state, challenge, 600);
  return redirect("https://auth.atlassian.com/authorize?" + query, session);
}

async function finish(params, session, secret) {
  const state = params.get("state");
  const challenge =
    proof.test(state) && (await open(secret, "state:" + state, session));
  if (!challenge) {
    // Keep the cookie: it may belong to a newer sign-in still in progress.
    return new Response(null, {
      status: 302,
      headers: { ...headers, Location: app + "?error=invalid_state" },
    });
  }
  // The Mac treats access_denied as a cancel and shows any other error.
  if (params.has("error")) {
    const denied = params.get("error") === "access_denied";
    return redirect(
      app + "?error=" + (denied ? "access_denied" : "provider_error"),
    );
  }
  const code = params.get("code");
  if (!code || code.length > 4096) return redirect(app + "?error=invalid_code");
  // Atlassian consumes the authorization code once, at exchange time.
  const ticket = await seal(secret, "ticket:" + challenge, code, 60);
  return redirect(app + "?ticket=" + ticket);
}

async function token(client_id, client_secret, grant) {
  try {
    const response = await fetch("https://auth.atlassian.com/oauth/token", {
      method: "POST",
      redirect: "error",
      signal: AbortSignal.timeout(10000),
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ client_id, client_secret, ...grant }),
    });
    if (response.status === 429) return failure(429, "rate_limited");
    const data = await response.json();
    if (!response.ok) {
      return data.error === "invalid_grant"
        ? failure(400, "invalid_grant")
        : failure(502, "provider_error");
    }
    const { access_token, refresh_token, expires_in, scope } = data;
    if (!access_token || !refresh_token || !(expires_in > 0))
      return failure(502, "incomplete_tokens");
    return Response.json(
      { access_token, refresh_token, expires_in, scope },
      { headers },
    );
  } catch {
    return failure(502, "provider_error");
  }
}

async function readBody(request) {
  if (!request.body) return null;
  const decoder = new TextDecoder();
  let text = "";
  let size = 0;
  for await (const chunk of request.body) {
    size += chunk.length;
    if (size > 16384) return null;
    text += decoder.decode(chunk, { stream: true });
  }
  return JSON.parse(text + decoder.decode());
}

export default async function oauth(request, context) {
  const { origin: host, pathname, searchParams, search } = new URL(request.url);
  const get = pathname === "/oauth/start" || pathname === "/oauth/callback";
  if (
    host !== origin ||
    (!get && pathname !== "/oauth/exchange" && pathname !== "/oauth/refresh")
  ) {
    return failure(404, "not_found");
  }
  if (request.method !== (get ? "GET" : "POST"))
    return failure(405, "wrong_method");
  const clientID = Netlify.env.get("ATLASSIAN_CLIENT_ID");
  const secret = Netlify.env.get("ATLASSIAN_CLIENT_SECRET");
  if (!clientID || !secret) return failure(503, "not_configured");
  if (pathname === "/oauth/start") return start(searchParams, clientID, secret);
  if (pathname === "/oauth/callback")
    return finish(searchParams, context.cookies.get(cookie), secret);

  if (
    search ||
    !/^application\/json(?:;|$)/i.test(request.headers.get("content-type"))
  )
    return failure(400, "expected_json");
  const body = await readBody(request).catch(() => null);
  if (pathname === "/oauth/refresh") {
    const refresh_token = body?.refresh_token;
    if (!refresh_token || typeof refresh_token !== "string")
      return failure(400, "invalid_request");
    return token(clientID, secret, {
      grant_type: "refresh_token",
      refresh_token,
    });
  }
  if (typeof body?.verifier !== "string" || !proof.test(body.verifier))
    return failure(400, "invalid_request");
  const challenge = base64url(
    await crypto.subtle.digest("SHA-256", utf8.encode(body.verifier)),
  );
  const code = await open(secret, "ticket:" + challenge, body.ticket);
  if (!code) return failure(400, "invalid_ticket");
  return token(clientID, secret, {
    grant_type: "authorization_code",
    code,
    redirect_uri: callback,
  });
}
