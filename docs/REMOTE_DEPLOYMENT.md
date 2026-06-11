# Remote deployment runbook (AWS Lambda + per-user Google OAuth)

This guide deploys the Google Analytics MCP server as a **remote**, OAuth-protected
endpoint on AWS Lambda that Claude and ChatGPT can connect to. Each end user logs in
with **their own Google account**, and reports run against the Analytics properties
*that user* can access.

For the design rationale, see [`aws-lambda-deployment-plan.md`](./aws-lambda-deployment-plan.md).

> The local stdio server (`README.md`) is unaffected by any of this.

## How it works

```
Claude / ChatGPT ──OAuth 2.1 + Streamable HTTP──▶ Lambda Function URL (streaming)
                                                        │
                                          Lambda Web Adapter → uvicorn → FastMCP
                                                        │
                          GoogleProvider (OAuth proxy) ─┴─ federates login to Google
                          Valkey: DCR clients + encrypted Google tokens
                                                        │
                          GA tool runs as the user (their Google access token)
```

The server uses FastMCP's `GoogleProvider`. To the MCP client it looks like a normal
OAuth 2.1 server with Dynamic Client Registration; behind the scenes it forwards login
to Google and stores each user's Google token (with the `analytics.readonly` scope) in
Valkey. A per-request middleware feeds that token into the GA API clients.

## Prerequisites

- An AWS account, the AWS CLI configured, Docker running, and Node.js 20+.
- The CDK CLI is installed locally by `npm install` (use it via `npx cdk`).
- Python 3.10+ (for the server itself / local development).
- An existing VPC and existing NAT gateway.
- Existing private subnets with NAT egress, or free VPC CIDR ranges where this
  stack can create Lambda-only private subnets.
- An existing Valkey cache reachable from the Lambda subnets.

## Step 1 — Google Cloud setup

1. In a Google Cloud project, enable:
   - **Google Analytics Admin API**
   - **Google Analytics Data API**
2. Configure the **OAuth consent screen**. Add scopes:
   - `openid`
   - `.../auth/userinfo.email`
   - `https://www.googleapis.com/auth/analytics.readonly`  ← **sensitive scope**
3. Create an **OAuth client ID** of type **Web application**. You'll set its redirect
   URI in Step 4 (you need the deployed URL first). Save the **client ID** and
   **client secret**.

> **Verification note:** `analytics.readonly` is a *sensitive* scope. While the consent
> screen is in **Testing** mode, only users you add as **test users** can log in — fine
> for internal/team use. To open it to anyone, submit the app for Google verification.

## Step 2 — Deploy the infrastructure (first pass)

```bash
cd infra
npm install            # installs aws-cdk-lib + the CDK CLI locally

npx cdk bootstrap      # once per account/region
npx cdk deploy         # builds the Docker image and creates Lambda/Function URL
```

Before deploying, set the existing VPC and Valkey settings in `infra/.env` or pass
them as CDK context. If your VPC has no private subnets, use option B:

```dotenv
EXISTING_VPC_ID=<your-vpc-id>

# Option A: use existing private subnets with NAT egress.
# EXISTING_LAMBDA_SUBNET_IDS=<your-private-subnet-id-1>,<your-private-subnet-id-2>

# Option B: create Lambda-only private subnets in the existing VPC and route
# them through an existing NAT gateway.
EXISTING_NAT_GATEWAY_ID=<your-nat-gateway-id>
LAMBDA_SUBNET_CIDR_BLOCKS=<your-lambda-subnet-cidr-1>,<your-lambda-subnet-cidr-2>

VALKEY_HOST=<your-valkey-endpoint>
VALKEY_PORT=6379
VALKEY_SSL=false
# Optional: lets CDK add Lambda ingress to the existing cache security group.
VALKEY_SECURITY_GROUP_ID=<your-valkey-security-group-id>
```

For option B, choose CIDR blocks inside the VPC CIDR that do not overlap any existing
subnet. Lambda functions attached to public subnets do not receive public IP
addresses, so public subnet IDs are not a substitute for NAT egress.

Note the stack outputs:

- `FunctionUrl` — the Lambda Function URL origin
- `McpEndpoint` — the same URL with `mcp` appended (what you give the clients)
- `SecretArn` — the Secrets Manager secret to populate
- `ValkeyEndpoint`

> The endpoint won't work yet: `BASE_URL` is empty and the secret is unpopulated. Fix
> both next.

## Step 3 — Populate the secret

Generate the signing/encryption keys and store everything in the secret from `SecretArn`:

```bash
JWT_SIGNING_KEY=$(python3 -c "import secrets; print(secrets.token_urlsafe(48))")
STORAGE_ENCRYPTION_KEY=$(python3 -c "from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())")

aws secretsmanager put-secret-value \
  --secret-id "<SecretArn>" \
  --secret-string "$(cat <<JSON
{
  "google_client_id": "<YOUR_GOOGLE_CLIENT_ID>",
  "google_client_secret": "<YOUR_GOOGLE_CLIENT_SECRET>",
  "jwt_signing_key": "$JWT_SIGNING_KEY",
  "storage_encryption_key": "$STORAGE_ENCRYPTION_KEY"
}
JSON
)"
```

- `jwt_signing_key` — signs the FastMCP JWTs issued to MCP clients. Keep stable; rotating
  it invalidates issued tokens (clients re-auth).
- `storage_encryption_key` — **must be a valid Fernet key** (use the command above). It
  encrypts the Google tokens at rest in Valkey.

## Step 4 — Wire up the URL and redeploy

1. In Google Cloud, set the OAuth client's **Authorized redirect URI** to:
   ```
   <FunctionUrl>auth/callback
   ```
   Use the exact Function URL origin from the CDK output.
2. Redeploy with `BASE_URL` set to the Function URL (no trailing path), so the OAuth
   metadata advertises the correct origin:
   ```bash
   npx cdk deploy -c base_url=<FunctionUrlWithoutPath>
   ```

> **Stable URL (optional but recommended):** Function URL hostnames are stable per
> function but ugly. To use a custom domain, put CloudFront or API Gateway in front and
> set `BASE_URL` + the Google redirect URI to that domain instead.

## Step 5 — Verify the endpoint

```bash
curl -s <FunctionUrl>.well-known/oauth-protected-resource/mcp | python3 -m json.tool
curl -s <FunctionUrl>.well-known/oauth-authorization-server     | python3 -m json.tool
```

Both should return JSON metadata. Then run the full OAuth flow with the MCP Inspector:

```bash
npx @modelcontextprotocol/inspector
# Transport: Streamable HTTP   URL: <McpEndpoint>
# It will open Google's login; approve, then list tools and call get_account_summaries.
```

## Step 6 — Connect Claude

Claude → **Settings → Connectors → Add custom connector** → paste the **`McpEndpoint`**
(`.../mcp`) → **Connect**. Complete the Google login. The 9 GA tools should appear; ask
Claude to "list my Google Analytics accounts".

## Step 7 — Connect ChatGPT

ChatGPT (with connectors enabled) → add a connector pointing at the **`McpEndpoint`** →
authorize with Google → confirm a tool call works.

## Local development

Run the server without AWS (in-memory OAuth store, no encryption):

```bash
python3 -m venv .venv && source .venv/bin/activate   # or uv venv
pip install -r requirements-remote.txt

export GOOGLE_CLIENT_ID=...                 # a Web OAuth client
export GOOGLE_CLIENT_SECRET=...
export JWT_SIGNING_KEY=$(python3 -c "import secrets;print(secrets.token_urlsafe(48))")
export BASE_URL=http://localhost:8080       # add http://localhost:8080/auth/callback to the Google client
uvicorn analytics_mcp.remote_server:app --host 0.0.0.0 --port 8080
```

`REDIS_HOST` unset ⇒ in-memory store (state resets on restart — fine for local testing).
In AWS, `REDIS_HOST` is intentionally set to the Valkey endpoint because the storage
client uses Redis protocol APIs.

## Troubleshooting

| Symptom | Cause / fix |
| --- | --- |
| `redirect_uri_mismatch` from Google | The Google client's redirect URI must be exactly `<BASE_URL>/auth/callback`. |
| Client connects but every tool errors with auth | `BASE_URL` doesn't match the public origin, so issued tokens have the wrong audience. Redeploy with the correct `-c base_url=...`. |
| `Missing required configuration` on cold start | The secret isn't populated, or `GA_MCP_SECRET_ID` isn't set. Re-do Step 3. |
| Tools list but reports return permission errors | The logged-in Google user lacks access to that GA property, or the `analytics.readonly` scope wasn't granted (re-consent). |
| Lambda times out / can't reach Google | NAT gateway/egress issue — confirm the Lambda subnets route through the existing NAT gateway. |
| Lambda cannot reach Valkey | Confirm the Valkey endpoint is in the same VPC or routable from it, and that the Valkey security group allows inbound traffic from the Lambda security group. Set `VALKEY_SECURITY_GROUP_ID` to have CDK add that rule. |
| `InvalidToken` reading Valkey | `storage_encryption_key` changed. Existing stored tokens can't be decrypted; users must re-authenticate. |

## Cost notes

The stack no longer creates a NAT gateway or cache node. Lambda itself is
pay-per-request; your existing VPC NAT and Valkey resources carry their normal shared
costs.

## Teardown

```bash
cd infra && npx cdk destroy
```
