# AWS deployment guide

This guide walks through deploying this project as a remote Google Analytics MCP
server on AWS. It is based on the current CDK stack in `infra/`.

If you want the scripted path, run:

```bash
cd infra
./deploy.sh
```

The script performs the AWS/CDK steps in this guide and pauses for the Google
Cloud OAuth actions that must be done in the Google console.

The deployment uses your existing networking/cache resources and creates:

- an imported VPC, with Lambda private subnets either supplied or created by
  this stack and routed through your existing NAT gateway
- an existing Valkey cache for OAuth client registrations and encrypted Google
  user tokens
- a Secrets Manager secret for Google OAuth and FastMCP signing/encryption keys
- a Docker-image Lambda built from the repository `Dockerfile`
- a public Lambda Function URL using response streaming

The Function URL is intentionally public because MCP clients cannot sign AWS
SigV4 requests. The FastMCP OAuth layer protects the application endpoint.

## 1. Choose account, region, and names

Pick the AWS account and region where the server should run.

```bash
export AWS_PROFILE=<your-aws-profile>
export AWS_REGION=us-east-1
export CDK_DEFAULT_REGION=$AWS_REGION
```

Check that your CLI is using the intended account.

```bash
aws sts get-caller-identity
```

Optional: choose a custom stack name. If you skip this, CDK uses `GaMcpStack`.

```bash
export STACK_NAME=GaMcpStack
```

The CDK app also loads `infra/.env` through `dotenv`. You can copy the example
file and keep repeatable CDK settings there:

```bash
cp infra/.env.example infra/.env
```

Useful values:

```dotenv
STACK_NAME=GaMcpStack
CDK_DEFAULT_REGION=us-east-1
EXISTING_VPC_ID=<your-vpc-id>
# Option A: use existing private subnets with NAT egress.
# EXISTING_LAMBDA_SUBNET_IDS=<your-private-subnet-id-1>,<your-private-subnet-id-2>
# Option B: create Lambda-only private subnets in the existing VPC.
EXISTING_NAT_GATEWAY_ID=<your-nat-gateway-id>
LAMBDA_SUBNET_CIDR_BLOCKS=<your-lambda-subnet-cidr-1>,<your-lambda-subnet-cidr-2>
VALKEY_HOST=<your-valkey-endpoint>
VALKEY_PORT=6379
VALKEY_SSL=false
# Optional: lets CDK add Lambda ingress to the existing cache security group.
# VALKEY_SECURITY_GROUP_ID=<your-valkey-security-group-id>
# BASE_URL is added after the first deploy.
# BASE_URL=<your-function-url-origin>
```

Values passed with `npx cdk ... -c stack_name=...` or `-c base_url=...` take
precedence over `.env`. The `.env` file is for the CDK app; keep exporting
`AWS_PROFILE` in your shell, or pass `--profile`, for AWS CLI commands that run
outside CDK.

## 2. Prepare Google Cloud OAuth

In the Google Cloud project that owns your OAuth client:

1. Enable these APIs:
   - Google Analytics Admin API
   - Google Analytics Data API
2. Configure the OAuth consent screen.
3. Add these OAuth scopes:
   - `openid`
   - `email`
   - `https://www.googleapis.com/auth/analytics.readonly`
4. Create an OAuth client ID with type `Web application`.
5. Save the client ID and client secret.

Do not add the redirect URI yet unless you already know the final public URL.
The Lambda Function URL is created during the first CDK deploy.

Google treats `analytics.readonly` as a sensitive scope. While the OAuth app is
in testing mode, add every user who needs to log in as a test user.

## 3. Install local deployment dependencies

Before deploying, confirm the AWS account already has:

- a VPC and NAT gateway
- either private subnet IDs for `EXISTING_LAMBDA_SUBNET_IDS`, or free VPC CIDR
  ranges for `LAMBDA_SUBNET_CIDR_BLOCKS` so this stack can create Lambda-only
  private subnets
- a Valkey cache reachable from the Lambda subnets
- either a Valkey security group rule that allows the Lambda security group, or
  `VALKEY_SECURITY_GROUP_ID` set so CDK can add the rule

From the repository root:

```bash
cd infra
npm install
```

You also need Docker running locally because CDK builds the Lambda container
image from the repo root.

If the VPC has no private subnets, set `EXISTING_NAT_GATEWAY_ID` and
`LAMBDA_SUBNET_CIDR_BLOCKS`. Choose CIDR blocks inside the VPC CIDR that do not
overlap any existing subnet. Lambda functions attached to public subnets do not
receive public IP addresses, so public subnet IDs are not a substitute for NAT
egress.

## 4. Bootstrap CDK once

Run this once per AWS account and region.

```bash
npx cdk bootstrap
```

With a custom stack name, keep passing `-c stack_name=$STACK_NAME` to later CDK
commands. Bootstrap itself does not need the stack name.

## 5. First deploy

Deploy once to create the Function URL and the placeholder Secrets Manager
secret.

```bash
npx cdk deploy -c stack_name=$STACK_NAME
```

If you did not set `STACK_NAME`, use:

```bash
npx cdk deploy
```

Record these CDK outputs:

- `FunctionUrl`
- `McpEndpoint`
- `SecretArn`
- `ValkeyEndpoint`

At this point the endpoint is not ready. The secret still contains its generated
placeholder value, the Lambda has no valid Google OAuth config yet, and
`BASE_URL` is still empty.

## 6. Populate Secrets Manager

Generate the FastMCP signing key and Fernet-compatible storage encryption key.

```bash
JWT_SIGNING_KEY=$(python3 -c "import secrets; print(secrets.token_urlsafe(48))")
STORAGE_ENCRYPTION_KEY=$(python3 -c "import base64, os; print(base64.urlsafe_b64encode(os.urandom(32)).decode())")
```

Populate the secret from the `SecretArn` output.

```bash
aws secretsmanager put-secret-value \
  --secret-id "<SecretArn>" \
  --secret-string '{
    "google_client_id": "<YOUR_GOOGLE_CLIENT_ID>",
    "google_client_secret": "<YOUR_GOOGLE_CLIENT_SECRET>",
    "jwt_signing_key": "'"$JWT_SIGNING_KEY"'",
    "storage_encryption_key": "'"$STORAGE_ENCRYPTION_KEY"'"
  }'
```

Keep both generated keys stable:

- changing `jwt_signing_key` invalidates issued MCP client tokens
- changing `storage_encryption_key` makes existing Valkey token records
  undecryptable, so users must reconnect

## 7. Add the Google redirect URI

In the Google Cloud OAuth client, add this authorized redirect URI:

```text
<FunctionUrl>auth/callback
```

Example:

```text
<FunctionUrl>auth/callback
```

Use the exact Function URL origin from CDK. Keep the trailing slash before
`auth/callback` exactly as shown.

## 8. Redeploy with BASE_URL

Redeploy with `base_url` set to the Function URL origin. Do not append `/mcp`.

```bash
npx cdk deploy \
  -c stack_name=$STACK_NAME \
  -c base_url=<FunctionUrlWithoutPath>
```

Without a custom stack name:

```bash
npx cdk deploy -c base_url=<FunctionUrlWithoutPath>
```

Or put it in `infra/.env`:

```dotenv
BASE_URL=<FunctionUrlWithoutPath>
```

Then redeploy:

```bash
npx cdk deploy
```

`BASE_URL` must match the public origin that users and MCP clients reach. If you
later put CloudFront, API Gateway, or a custom domain in front of Lambda, update
both `base_url` and the Google OAuth redirect URI to that public domain.

## 9. Verify the deployed endpoint

Check the OAuth metadata endpoints.

```bash
curl -s <FunctionUrl>.well-known/oauth-protected-resource/mcp | python3 -m json.tool
curl -s <FunctionUrl>.well-known/oauth-authorization-server | python3 -m json.tool
```

Both should return JSON.

Then test MCP with the inspector:

```bash
npx @modelcontextprotocol/inspector
```

Use:

- transport: Streamable HTTP
- URL: `<McpEndpoint>`

Complete the Google login. The server should list the Google Analytics tools.
Start with `get_account_summaries` because it is the simplest end-to-end check.

## 10. Connect clients

Use the `McpEndpoint` output, not the bare Function URL.

```text
<McpEndpoint>
```

For Claude, add a custom connector and paste the MCP endpoint.

For ChatGPT, add a connector pointing at the same MCP endpoint if connectors are
enabled for your workspace/account.

Each user authorizes with their own Google account. Tool calls run against the
Analytics accounts and properties that user can access.

## 11. Day-two operations

View Lambda logs:

```bash
LAMBDA_FUNCTION_NAME=$(aws cloudformation describe-stack-resources \
  --stack-name "${STACK_NAME:-GaMcpStack}" \
  --logical-resource-id Server \
  --query 'StackResources[0].PhysicalResourceId' \
  --output text)

aws logs tail "/aws/lambda/$LAMBDA_FUNCTION_NAME" --follow
```

Find stack outputs again:

```bash
aws cloudformation describe-stacks \
  --stack-name "${STACK_NAME:-GaMcpStack}" \
  --query 'Stacks[0].Outputs'
```

Redeploy code or infrastructure changes:

```bash
cd infra
npx cdk deploy -c stack_name=$STACK_NAME -c base_url=<FunctionUrlWithoutPath>
```

Run the infra type check:

```bash
cd infra
npm run typecheck
```

## Troubleshooting

| Symptom | Likely cause and fix |
| --- | --- |
| `redirect_uri_mismatch` during Google login | The Google OAuth redirect URI must exactly equal `<BASE_URL>/auth/callback`. |
| OAuth metadata shows the wrong host | Redeploy with the correct `-c base_url=...`. |
| Lambda cold start fails with missing config | The secret is not populated or `GA_MCP_SECRET_ID` is wrong. Re-run the secret step using the `SecretArn` output. |
| Tools list, but GA calls fail with permission errors | The Google user lacks access to the requested GA account/property, or did not grant `analytics.readonly`. |
| Lambda cannot reach Google | Check that Lambda is in imported private-with-egress subnets and that those subnets route through your existing NAT. |
| Lambda cannot reach Valkey | Check that the Valkey endpoint is routable from the imported VPC and that its security group allows the Lambda security group. Set `VALKEY_SECURITY_GROUP_ID` if you want CDK to add that ingress rule. |
| Existing users must reconnect after a secret update | This is expected if you changed `jwt_signing_key` or `storage_encryption_key`. |

## Cost notes

The stack no longer creates always-on networking or cache resources. Lambda cost
is request-based; your existing VPC NAT and Valkey resources keep their normal
shared costs.

## Teardown

Destroy the stack when you no longer need the deployment.

Guided script:

```bash
cd infra
./destroy.sh
```

Or direct CDK:

```bash
cd infra
npx cdk destroy -c stack_name=$STACK_NAME
```

If you deployed without a custom stack name:

```bash
cd infra
npx cdk destroy
```

CDK deletion removes the Lambda, Function URL, Lambda security group, and
Secrets Manager secret created by this stack. It does not delete the existing
VPC, NAT resources, or Valkey cache.
