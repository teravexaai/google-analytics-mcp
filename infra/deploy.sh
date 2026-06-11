#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

ENV_FILE="$SCRIPT_DIR/.env"
ENV_EXAMPLE="$SCRIPT_DIR/.env.example"

log() {
  printf '\n==> %s\n' "$*"
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

prompt() {
  local var_name="$1"
  local label="$2"
  local default_value="${3:-}"
  local value

  if [[ -n "${!var_name:-}" ]]; then
    return
  fi

  if [[ -n "$default_value" ]]; then
    read -r -p "$label [$default_value]: " value
    printf -v "$var_name" '%s' "${value:-$default_value}"
  else
    read -r -p "$label: " value
    [[ -n "$value" ]] || die "$label is required"
    printf -v "$var_name" '%s' "$value"
  fi
}

prompt_secret() {
  local var_name="$1"
  local label="$2"
  local value

  if [[ -n "${!var_name:-}" ]]; then
    return
  fi

  read -r -s -p "$label: " value
  printf '\n'
  [[ -n "$value" ]] || die "$label is required"
  printf -v "$var_name" '%s' "$value"
}

prompt_optional() {
  local var_name="$1"
  local label="$2"
  local value

  if [[ -n "${!var_name:-}" ]]; then
    return
  fi

  read -r -p "$label [optional]: " value
  printf -v "$var_name" '%s' "$value"
}

write_env_var() {
  local key="$1"
  local value="$2"
  local tmp_file

  touch "$ENV_FILE"
  tmp_file="$(mktemp)"

  awk -v key="$key" -v value="$value" '
    BEGIN { written = 0 }
    $0 ~ "^[#[:space:]]*" key "=" {
      print key "=" value
      written = 1
      next
    }
    { print }
    END {
      if (!written) {
        print key "=" value
      }
    }
  ' "$ENV_FILE" > "$tmp_file"

  mv "$tmp_file" "$ENV_FILE"
}

stack_output() {
  local output_key="$1"

  aws cloudformation describe-stacks \
    --stack-name "$STACK_NAME" \
    --query "Stacks[0].Outputs[?OutputKey=='$output_key'].OutputValue | [0]" \
    --output text
}

ensure_env_file() {
  if [[ ! -f "$ENV_FILE" ]]; then
    if [[ -f "$ENV_EXAMPLE" ]]; then
      cp "$ENV_EXAMPLE" "$ENV_FILE"
    else
      touch "$ENV_FILE"
    fi
  fi
}

load_env_file() {
  if [[ -f "$ENV_FILE" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    set +a
  fi
}

log "Checking local prerequisites"
need_cmd aws
need_cmd curl
need_cmd docker
need_cmd npm
need_cmd npx
need_cmd python3

ensure_env_file
load_env_file

prompt STACK_NAME "CloudFormation/CDK stack name" "GaMcpStack"
prompt CDK_DEFAULT_REGION "AWS region" "${AWS_REGION:-us-east-1}"
prompt EXISTING_VPC_ID "Existing VPC ID"
prompt_optional EXISTING_LAMBDA_SUBNET_IDS "Existing private subnet IDs for Lambda, comma-separated"
if [[ -z "${EXISTING_LAMBDA_SUBNET_IDS:-}" ]]; then
  prompt EXISTING_NAT_GATEWAY_ID "Existing NAT gateway ID for Lambda private subnets"
  prompt LAMBDA_SUBNET_CIDR_BLOCKS "New Lambda private subnet CIDR blocks, comma-separated"
fi
prompt VALKEY_HOST "Existing Valkey endpoint hostname"
prompt VALKEY_PORT "Existing Valkey port" "6379"
prompt VALKEY_SSL "Use TLS for Valkey connections (true/false)" "false"
prompt_optional VALKEY_SECURITY_GROUP_ID "Existing Valkey security group ID for automatic ingress"

export STACK_NAME
export CDK_DEFAULT_REGION
export AWS_REGION="$CDK_DEFAULT_REGION"
export EXISTING_VPC_ID
export EXISTING_LAMBDA_SUBNET_IDS
export EXISTING_NAT_GATEWAY_ID
export LAMBDA_SUBNET_CIDR_BLOCKS
export VALKEY_HOST
export VALKEY_PORT
export VALKEY_SSL
export VALKEY_SECURITY_GROUP_ID

CDK_DEFAULT_ACCOUNT="${CDK_DEFAULT_ACCOUNT:-$(aws sts get-caller-identity --query Account --output text)}"
export CDK_DEFAULT_ACCOUNT

write_env_var STACK_NAME "$STACK_NAME"
write_env_var CDK_DEFAULT_REGION "$CDK_DEFAULT_REGION"
write_env_var CDK_DEFAULT_ACCOUNT "$CDK_DEFAULT_ACCOUNT"
write_env_var EXISTING_VPC_ID "$EXISTING_VPC_ID"
if [[ -n "${EXISTING_LAMBDA_SUBNET_IDS:-}" ]]; then
  write_env_var EXISTING_LAMBDA_SUBNET_IDS "$EXISTING_LAMBDA_SUBNET_IDS"
else
  write_env_var EXISTING_NAT_GATEWAY_ID "$EXISTING_NAT_GATEWAY_ID"
  write_env_var LAMBDA_SUBNET_CIDR_BLOCKS "$LAMBDA_SUBNET_CIDR_BLOCKS"
fi
write_env_var VALKEY_HOST "$VALKEY_HOST"
write_env_var VALKEY_PORT "$VALKEY_PORT"
write_env_var VALKEY_SSL "$VALKEY_SSL"
if [[ -n "$VALKEY_SECURITY_GROUP_ID" ]]; then
  write_env_var VALKEY_SECURITY_GROUP_ID "$VALKEY_SECURITY_GROUP_ID"
fi

log "Using AWS account $CDK_DEFAULT_ACCOUNT in region $CDK_DEFAULT_REGION"
aws sts get-caller-identity

log "Before continuing, make sure Google Cloud is ready"
cat <<'MSG'
In Google Cloud:
  1. Enable Google Analytics Admin API.
  2. Enable Google Analytics Data API.
  3. Configure the OAuth consent screen.
  4. Add scopes: openid, email, https://www.googleapis.com/auth/analytics.readonly.
  5. Create an OAuth client ID with type "Web application".

You will add the Authorized redirect URI after the first AWS deploy prints it.
MSG
read -r -p "Press Enter when the Google OAuth client exists..."

prompt GOOGLE_CLIENT_ID "Google OAuth client ID"
prompt_secret GOOGLE_CLIENT_SECRET "Google OAuth client secret"

log "Installing CDK dependencies"
npm install

log "Bootstrapping CDK"
npx cdk bootstrap

log "Deploying first pass to create Function URL and Secrets Manager secret"
npx cdk deploy --require-approval never

FUNCTION_URL="$(stack_output FunctionUrl)"
MCP_ENDPOINT="$(stack_output McpEndpoint)"
SECRET_ARN="$(stack_output SecretArn)"
VALKEY_ENDPOINT="$(stack_output ValkeyEndpoint)"

[[ "$FUNCTION_URL" != "None" && -n "$FUNCTION_URL" ]] || die "Could not read FunctionUrl stack output"
[[ "$SECRET_ARN" != "None" && -n "$SECRET_ARN" ]] || die "Could not read SecretArn stack output"

log "First deploy outputs"
printf 'FunctionUrl:   %s\n' "$FUNCTION_URL"
printf 'McpEndpoint:   %s\n' "$MCP_ENDPOINT"
printf 'SecretArn:     %s\n' "$SECRET_ARN"
printf 'ValkeyEndpoint: %s\n' "$VALKEY_ENDPOINT"

log "Writing OAuth configuration to Secrets Manager"
JWT_SIGNING_KEY="${JWT_SIGNING_KEY:-$(python3 -c "import secrets; print(secrets.token_urlsafe(48))")}"
STORAGE_ENCRYPTION_KEY="${STORAGE_ENCRYPTION_KEY:-$(python3 -c "import base64, os; print(base64.urlsafe_b64encode(os.urandom(32)).decode())")}"

SECRET_JSON="$(
  GOOGLE_CLIENT_ID="$GOOGLE_CLIENT_ID" \
  GOOGLE_CLIENT_SECRET="$GOOGLE_CLIENT_SECRET" \
  JWT_SIGNING_KEY="$JWT_SIGNING_KEY" \
  STORAGE_ENCRYPTION_KEY="$STORAGE_ENCRYPTION_KEY" \
  python3 -c 'import json, os
print(json.dumps({
    "google_client_id": os.environ["GOOGLE_CLIENT_ID"],
    "google_client_secret": os.environ["GOOGLE_CLIENT_SECRET"],
    "jwt_signing_key": os.environ["JWT_SIGNING_KEY"],
    "storage_encryption_key": os.environ["STORAGE_ENCRYPTION_KEY"],
}))'
)"

aws secretsmanager put-secret-value \
  --secret-id "$SECRET_ARN" \
  --secret-string "$SECRET_JSON" >/dev/null

log "Add this Authorized redirect URI to the Google OAuth client"
printf '%sauth/callback\n' "$FUNCTION_URL"
read -r -p "Press Enter after the Google OAuth redirect URI is saved..."

BASE_URL="${FUNCTION_URL%/}"
export BASE_URL
write_env_var BASE_URL "$BASE_URL"

log "Redeploying with BASE_URL=$BASE_URL"
npx cdk deploy --require-approval never

FUNCTION_URL="$(stack_output FunctionUrl)"
MCP_ENDPOINT="$(stack_output McpEndpoint)"

log "Verifying OAuth metadata endpoints"
curl -fsS "${FUNCTION_URL}.well-known/oauth-protected-resource/mcp" >/dev/null
curl -fsS "${FUNCTION_URL}.well-known/oauth-authorization-server" >/dev/null

log "Deployment complete"
printf 'Function URL: %s\n' "$FUNCTION_URL"
printf 'MCP endpoint: %s\n' "$MCP_ENDPOINT"

cat <<'MSG'

Next manual verification:
  npx @modelcontextprotocol/inspector

Use:
  Transport: Streamable HTTP
  URL: the MCP endpoint printed above

After Google login, call get_account_summaries first.
MSG
