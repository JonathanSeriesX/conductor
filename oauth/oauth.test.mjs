import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { beforeEach, test } from "node:test";
import oauth from "./netlify/edge-functions/oauth.js";

const root = "https://conductor-auth.netlify.app/oauth/";
const credentials = {
  ATLASSIAN_CLIENT_ID: "test-id",
  ATLASSIAN_CLIENT_SECRET: "test-only",
};
const tokens = {
  access_token: "access",
  refresh_token: "rotated",
  expires_in: 3600,
  scope: "read:jira-work",
};
let requests;
beforeEach(() => {
  requests = [];
  globalThis.Netlify = { env: { get: (name) => credentials[name] } };
  globalThis.fetch = async (url, init) => {
    requests.push({ url, ...init, body: JSON.parse(init.body) });
    return Response.json({ ...tokens, unrelated: "omit" });
  };
});

async function call(path, init, cookie) {
  const res = await oauth(new Request(new URL(path, root), init), {
    cookies: {
      get: (name) => (name === "__Host-conductor-oauth" ? cookie : undefined),
    },
  });
  assert.equal(res.headers.get("cache-control"), "no-store");
  assert.equal(res.headers.get("referrer-policy"), "no-referrer");
  return res;
}

function post(path, body) {
  return call(path, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

async function start() {
  const verifier = randomBytes(32).toString("base64url");
  const challenge = createHash("sha256").update(verifier).digest("base64url");
  const response = await call("start?challenge=" + challenge);
  assert.equal(response.status, 302);
  const url = new URL(response.headers.get("location"));
  const set = response.headers.get("set-cookie");
  assert.match(
    set,
    /^__Host-conductor-oauth=.+; Path=\/; Max-Age=600; HttpOnly; Secure; SameSite=Lax$/,
  );
  const cookie = set.split(";")[0].split("=")[1];
  return { verifier, url, cookie, state: url.searchParams.get("state") };
}

async function finish(
  { cookie, state },
  query = "code=test-authorization-code",
) {
  return call("callback?state=" + state + "&" + query, {}, cookie);
}

async function handoff(session) {
  const res = await finish(session);
  assert.equal(res.status, 302);
  assert.match(res.headers.get("set-cookie"), /Max-Age=0/);
  const location = res.headers.get("location");
  assert.match(
    location,
    /^org\.evgenii\.conductor\.oauth:\/\/callback\?ticket=[a-zA-Z0-9_-]+$/,
  );
  assert.ok(!location.includes("test-authorization-code"));
  return {
    ticket: new URL(location).searchParams.get("ticket"),
    verifier: session.verifier,
  };
}

test("the browser goes to Atlassian and only the Mac redeems the ticket", async () => {
  const session = await start();
  const { url } = session;
  assert.equal(
    url.origin + url.pathname,
    "https://auth.atlassian.com/authorize",
  );
  assert.equal(url.searchParams.get("redirect_uri"), root + "callback");
  assert.equal(url.searchParams.get("client_id"), "test-id");
  assert.equal(url.searchParams.get("audience"), "api.atlassian.com");
  assert.equal(url.searchParams.get("response_type"), "code");
  assert.ok(
    url.searchParams.get("scope").split(" ").includes("offline_access"),
  );
  assert.equal(url.searchParams.has("client_secret"), false);
  const body = await handoff(session);
  assert.equal(requests.length, 0);
  const response = await post("exchange", body);
  assert.deepEqual(await response.json(), tokens);
  assert.equal(requests.length, 1);
  assert.equal(requests[0].url, "https://auth.atlassian.com/oauth/token");
  assert.equal(requests[0].method, "POST");
  assert.equal(requests[0].redirect, "error");
  assert.deepEqual(requests[0].body, {
    grant_type: "authorization_code",
    client_id: "test-id",
    client_secret: "test-only",
    code: "test-authorization-code",
    redirect_uri: root + "callback",
  });
});

test("missing and mismatched browser sessions stop before the handoff", async () => {
  const session = await start();
  assert.equal((await finish({ state: session.state })).status, 400);
  assert.equal(
    (await finish({ ...session, state: (await start()).state })).status,
    400,
  );
  assert.equal((await finish(session, "")).status, 400);
  const denied = await finish(
    session,
    "error=access_denied&error_description=private",
  );
  assert.equal(
    denied.headers.get("location"),
    "org.evgenii.conductor.oauth://callback?error=access_denied",
  );
  assert.match(denied.headers.get("set-cookie"), /Max-Age=0/);
  assert.equal(requests.length, 0);
});

test("verifier, ticket integrity, and both deadlines are enforced", async (t) => {
  const now = Date.now();
  let time = now;
  t.mock.method(Date, "now", () => time);
  const session = await start();
  const body = await handoff(session);
  const other = await start();
  assert.equal(
    (await post("exchange", { ...body, verifier: other.verifier })).status,
    400,
  );
  assert.equal(
    (await post("exchange", { ...body, ticket: body.ticket.slice(3) })).status,
    400,
  );
  time += 60000;
  assert.equal((await post("exchange", body)).status, 400);
  time = now + 600000;
  assert.equal((await finish(other)).status, 400);
  assert.equal(requests.length, 0);
});

test("refresh returns the rotated pair and sends only the fixed grant", async () => {
  const result = await post("refresh", {
    refresh_token: "previous",
    grant_type: "ignored",
    url: "ignored",
  });
  assert.deepEqual(await result.json(), tokens);
  assert.equal(requests[0].url, "https://auth.atlassian.com/oauth/token");
  assert.deepEqual(requests[0].body, {
    grant_type: "refresh_token",
    client_id: "test-id",
    client_secret: "test-only",
    refresh_token: "previous",
  });
});

test("provider errors are sanitized and distinct from a revoked grant", async () => {
  for (const [status, payload, expected, message] of [
    [
      403,
      { error: "invalid_grant", error_description: "private" },
      400,
      "invalid_grant",
    ],
    [429, {}, 429, "rate_limited"],
    [500, { error: "private" }, 502, "provider_error"],
    [200, { access_token: "partial" }, 502, "incomplete_tokens"],
  ]) {
    globalThis.fetch = async () => Response.json(payload, { status });
    const res = await post("refresh", { refresh_token: "previous" });
    assert.equal(res.status, expected);
    assert.deepEqual(await res.json(), { error: message });
  }
});

test("wrong host, methods, missing configuration, and invalid inputs fail locally", async () => {
  assert.equal((await call("https://preview.example/oauth/start")).status, 404);
  assert.equal((await call("unknown")).status, 404);
  assert.equal((await call("refresh")).status, 405);
  assert.equal((await call("start")).status, 400);
  assert.equal((await post("exchange", {})).status, 400);
  assert.equal((await post("refresh", {})).status, 400);
  assert.equal(
    (await post("refresh", { refresh_token: "x".repeat(16384) })).status,
    400,
  );
  assert.equal(
    (await call("refresh", { method: "POST", body: "{}" })).status,
    400,
  );
  assert.equal(
    (await post("refresh?query=1", { refresh_token: "previous" })).status,
    400,
  );
  Netlify.env.get = () => undefined;
  assert.equal((await call("start")).status, 503);
  assert.equal(requests.length, 0);
});
