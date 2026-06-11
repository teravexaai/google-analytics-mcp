#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

ENV_FILE="$SCRIPT_DIR/.env"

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

  read -r -p "$label [$default_value]: " value
  printf -v "$var_name" '%s' "${value:-$default_value}"
}

load_env_file() {
  if [[ -f "$ENV_FILE" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    set +a
  fi
}

stack_exists() {
  aws cloudformation describe-stacks \
    --stack-name "$STACK_NAME" >/dev/null 2>&1
}

find_stack_owned_network_or_cache_resources() {
  aws cloudformation list-stack-resources \
    --stack-name "$STACK_NAME" \
    --query 'StackResourceSummaries[].[LogicalResourceId,ResourceType,PhysicalResourceId]' \
    --output text |
    awk '$2 == "AWS::EC2::VPC" || $2 == "AWS::EC2::NatGateway" || $2 ~ /^AWS::ElastiCache::/ { print }'
}

log "Checking local prerequisites"
need_cmd aws
need_cmd npm
need_cmd npx
need_cmd awk

load_env_file

prompt STACK_NAME "CloudFormation/CDK stack name" "GaMcpStack"
prompt CDK_DEFAULT_REGION "AWS region" "${AWS_REGION:-us-east-1}"

export STACK_NAME
export CDK_DEFAULT_REGION
export AWS_REGION="$CDK_DEFAULT_REGION"

CDK_DEFAULT_ACCOUNT="${CDK_DEFAULT_ACCOUNT:-$(aws sts get-caller-identity --query Account --output text)}"
export CDK_DEFAULT_ACCOUNT

log "Using AWS account $CDK_DEFAULT_ACCOUNT in region $CDK_DEFAULT_REGION"
aws sts get-caller-identity

if ! stack_exists; then
  die "CloudFormation stack '$STACK_NAME' was not found in region '$CDK_DEFAULT_REGION'"
fi

PROTECTED_RESOURCES="$(find_stack_owned_network_or_cache_resources)"
if [[ -n "$PROTECTED_RESOURCES" ]]; then
  cat >&2 <<MSG
ERROR: Stack '$STACK_NAME' still owns networking/cache resources that would be
deleted by CloudFormation destroy:

$PROTECTED_RESOURCES

Abort. This destroy script is only safe after the stack has been deployed with
the existing VPC/NAT/Valkey version, where those resources are imported/shared
and do not appear as stack-owned resources.
MSG
  exit 1
fi

log "Stack outputs before destroy"
aws cloudformation describe-stacks \
  --stack-name "$STACK_NAME" \
  --query 'Stacks[0].Outputs' \
  --output table || true

cat <<MSG

This will destroy stack '$STACK_NAME' in account '$CDK_DEFAULT_ACCOUNT',
region '$CDK_DEFAULT_REGION'.

Resources created by the CDK stack, including Lambda, Function URL, Lambda
security group, Lambda private subnets and route tables if this stack created
them, and its Secrets Manager secret, will be deleted. The existing VPC, NAT
gateway, and Valkey cache are imported/shared resources and will not be deleted
by this stack.
MSG

read -r -p "Type the stack name to confirm destroy: " CONFIRM_STACK_NAME
[[ "$CONFIRM_STACK_NAME" == "$STACK_NAME" ]] || die "Confirmation did not match '$STACK_NAME'"

log "Destroying CDK stack"
npx cdk destroy --force

log "Destroy complete"
