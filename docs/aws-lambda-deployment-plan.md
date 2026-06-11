# Deploy Google Analytics MCP server on AWS Lambda (remote, per-user Google OAuth)

> Implementation plan for exposing this server as a remote MCP endpoint that Claude
> and ChatGPT can connect to. API specifics below were **verified against the
> installed `fastmcp==3.4.2`** (see "Verified API facts").

## Context

`analytics-mcp` (v0.6.0) is currently a **stdio-only** MCP server (`analytics_mcp/server.py` →
low-level `coordinator.app`) exposing 9 read-only GA4 tools, authenticating to Google via
local **ADC/`gcloud`** (`analytics_mcp/tools/client.py`). It can only run as a local
subprocess next to a desktop client.

Goal: run it as a **remote MCP server on AWS Lambda** that Claude (custom connector) and
ChatGPT (connector) reach over the internet, where **each end user authenticates with their
own Google account** and GA data is queried as *that* user. Three capabilities are missing
today: an HTTP (Streamable HTTP) transport, OAuth 2.1 protection, and per-request (not
global) Google credentials.

**Chosen approach:** per-user Google OAuth + OAuth 2.1 endpoint auth + container image on
Lambda Web Adapter behind a Function URL, an existing **Valkey** cache for OAuth state,
and **AWS CDK (TypeScript)** for infra.

Key enabler: **FastMCP's `GoogleProvider`** is an OAuth *proxy* — it presents the Dynamic
Client Registration interface Claude/ChatGPT expect, federates login to Google (which lacks
DCR), publishes `.well-known` metadata, issues its own signed JWT to the MCP client, and
stores the upstream Google token (with `analytics.readonly`) in Valkey. In a tool we read that
Google token and call GA as the user.

## Design principle: additive, stdio path untouched

`server.py` and `coordinator.py` stay **unchanged** so existing PyPI/stdio usage and tests
keep working. The remote server is a **new, parallel FastMCP app** reusing the same tool
functions from `analytics_mcp/tools/...`. The only shared-code edit is a small,
backward-compatible change in `client.py`.

## Architecture

```
Claude / ChatGPT connector
        │  Streamable HTTP + OAuth 2.1 (DCR, /authorize, /token, JWT bearer)
        ▼
Lambda Function URL (AuthType: NONE, InvokeMode: RESPONSE_STREAM)
        ▼
Lambda container ── Lambda Web Adapter (extension) ──▶ uvicorn :8080
        │                                                   │
        │  FastMCP http_app (stateless_http, json_response) │
        │   ├── GoogleProvider (OAuth proxy) ──federates──▶ Google OAuth (analytics.readonly)
        │   │      client_storage = Fernet(RedisStore) ◀──▶ Valkey (DCR clients + encrypted Google tokens)
        │   └── 9 GA tools (reused from analytics_mcp/tools/*)
        │           │ middleware sets per-request Google creds (contextvar)
        ▼           ▼
   Secrets Manager   GA Data/Admin API  (called with the *user's* Google token)
```

Per request: FastMCP validates the client JWT → middleware reads `get_access_token().token`
(the upstream Google access token) → builds `google.oauth2.credentials.Credentials(token=...)`
→ sets a `contextvar` → existing `create_*_api_client()` uses it. Tool signatures/schemas are
unchanged.

## Verified API facts (`fastmcp==3.4.2`)

- `from fastmcp.server.auth.providers.google import GoogleProvider` — kwargs used:
  `client_id`, `client_secret`, `base_url`, `required_scopes`, `valid_scopes` (optional),
  `redirect_path` (default `/auth/callback`), `client_storage` (`AsyncKeyValue`),
  `jwt_signing_key`. `required_scopes` are both requested from Google and enforced by the
  verifier; `"email"`/`"profile"` shorthands auto-normalize to full URIs.
- `from fastmcp.server.dependencies import get_access_token` → returns `AccessToken | None`.
  For `GoogleProvider`, `AccessToken.token` **is the user's Google access token**
  (`google.py` `GoogleTokenVerifier.verify_token` → `AccessToken(token=token, scopes=...)`),
  and `.scopes` contains the granted scopes.
- `mcp.http_app(json_response=True, stateless_http=True)` returns the ASGI app. With `auth`
  set it auto-mounts: `/.well-known/oauth-authorization-server`,
  `/.well-known/oauth-protected-resource/mcp`, `/authorize`, `/token`, `/register`,
  `/auth/callback`, `/consent`, `/mcp`.
- Storage: `key_value.aio.stores.memory.MemoryStore` (local dev, bundled);
  `key_value.aio.stores.redis.RedisStore` needs `py-key-value-aio[redis]` and is used
  against Valkey via the Redis protocol;
  `key_value.aio.wrappers.encryption.FernetEncryptionWrapper` (bundled) for encryption at rest.
- Middleware: subclass `fastmcp.server.middleware.Middleware`, override
  `async def on_call_tool(self, context, call_next)`.

## New files

- **`analytics_mcp/remote_server.py`** — FastMCP app: load config/secrets, build
  `GoogleProvider` (Valkey-backed `FernetEncryptionWrapper` in prod, `MemoryStore` locally),
  register the 9 tool funcs, add credential-injection middleware, expose
  `app = mcp.http_app(json_response=True, stateless_http=True)`.
- **`Dockerfile`** — Lambda Web Adapter container, `python:3.13-slim` base, uvicorn on 8080.
- **`requirements-remote.txt`** — `fastmcp==3.4.2`, GA libs, `google-auth`, `uvicorn`,
  `py-key-value-aio[redis]`, `cryptography`, `boto3`. (Drops `google-adk`.)
- **`infra/`** — AWS CDK (TypeScript: `bin/ga-mcp.ts`, `lib/ga-mcp-stack.ts`,
  `package.json`, `tsconfig.json`, `cdk.json`): import an existing VPC, attach
  Lambda to explicitly configured private subnet IDs or create Lambda-only
  private subnets routed to an existing NAT gateway, connect to an existing
  Valkey endpoint, Secrets Manager (Google id/secret, `JWT_SIGNING_KEY`,
  `STORAGE_ENCRYPTION_KEY`), `DockerImageFunction` in VPC, Function URL
  (`authType=NONE`, `invokeMode=RESPONSE_STREAM`).
- **`docs/REMOTE_DEPLOYMENT.md`** — operator runbook.

## Modified file (only shared-code change)

- **`analytics_mcp/tools/client.py`** — add `ContextVar` holding per-request `Credentials`
  + setter; `_get_credentials()` prefers it, else falls back to existing ADC path
  (stdio unchanged).

## External setup (one-time, manual)

1. Google Cloud: enable Analytics Admin + Data APIs; create an OAuth **Web application**
   client; set redirect URI `<BASE_URL>/auth/callback`.
2. Consent screen scopes: `openid`, `email`, `https://www.googleapis.com/auth/analytics.readonly`.
   Sensitive-scope public use needs Google verification; "Testing" mode limits to test users.
3. AWS: provide an existing VPC, either private subnet IDs or free CIDR blocks
   for Lambda-only private subnets, an existing NAT gateway, and an existing
   Valkey endpoint reachable from those subnets.
4. Function URL host is unknown until first deploy → deploy once, set `BASE_URL` + Google
   redirect URI to the issued URL, redeploy (or front with a stable custom domain).
5. Populate Secrets Manager; generate `JWT_SIGNING_KEY` and a Fernet `STORAGE_ENCRYPTION_KEY`.

## Verification

1. Stdio regression: `python -m unittest discover -s tests -p '*_test.py'`; `analytics-mcp`
   still starts over stdio.
2. Local HTTP: `uvicorn analytics_mcp.remote_server:app --port 8080` with a `MemoryStore`
   fallback; `GET /.well-known/oauth-protected-resource/mcp` returns metadata; MCP Inspector
   runs the Google OAuth flow, lists 9 tools, and `get_account_summaries` returns the test
   user's GA accounts.
3. Deploy: `cd infra && npm install && npx cdk deploy`; capture Function URL; set
   `BASE_URL` + redirect; redeploy.
4. Connect Claude and ChatGPT connectors to `<BASE_URL>/mcp`; verify OAuth + a report.
5. Multi-user: a second Google user sees only their GA accounts (request-scoped creds).

## Risks / notes

- Streaming + VPC: Function URL `RESPONSE_STREAM` works with VPC Lambdas (first 6 MB uncapped,
  then 2 MB/s) — fine for GA JSON.
- Cost: the stack no longer creates NAT or cache resources; those remain shared existing costs.
- Security: Function URL is public by design; protection is the FastMCP JWT/OAuth layer +
  Fernet-encrypted Valkey storage. No GA service-account key exists anywhere (per-user tokens only).
