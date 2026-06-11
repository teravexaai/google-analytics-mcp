#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$SCRIPT_DIR/.env"

usage() {
  cat <<'MSG'
Usage:
  ./list-private-subnets.sh [vpc-id]

If vpc-id is omitted, the script tries to discover the VPC from the CDK stack
name in infra/.env, STACK_NAME, or the default GaMcpStack.

The script prints subnets whose effective route table does not route directly
to an internet gateway. For Lambda internet access, use rows with
InternetEgress=nat.
MSG
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

load_env_file() {
  if [[ -f "$ENV_FILE" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    set +a
  fi
}

discover_stack_vpc_id() {
  aws cloudformation describe-stack-resources \
    --stack-name "$STACK_NAME" \
    --query "StackResources[?ResourceType=='AWS::EC2::VPC'].PhysicalResourceId | [0]" \
    --output text
}

route_table_for_subnet() {
  local vpc_id="$1"
  local subnet_id="$2"
  local route_table_id

  route_table_id="$(
    aws ec2 describe-route-tables \
      --filters "Name=vpc-id,Values=$vpc_id" "Name=association.subnet-id,Values=$subnet_id" \
      --query 'RouteTables[0].RouteTableId' \
      --output text
  )"

  if [[ "$route_table_id" == "None" || -z "$route_table_id" ]]; then
    route_table_id="$(
      aws ec2 describe-route-tables \
        --filters "Name=vpc-id,Values=$vpc_id" "Name=association.main,Values=true" \
        --query 'RouteTables[0].RouteTableId' \
        --output text
    )"
  fi

  printf '%s\n' "$route_table_id"
}

route_kind() {
  local route_table_id="$1"

  aws ec2 describe-route-tables \
    --route-table-ids "$route_table_id" \
    --query "RouteTables[0].Routes[].{
      DestinationCidrBlock: DestinationCidrBlock,
      DestinationIpv6CidrBlock: DestinationIpv6CidrBlock,
      GatewayId: GatewayId,
      NatGatewayId: NatGatewayId,
      InstanceId: InstanceId,
      NetworkInterfaceId: NetworkInterfaceId,
      TransitGatewayId: TransitGatewayId,
      VpcPeeringConnectionId: VpcPeeringConnectionId
    }" \
    --output json |
    python3 -c '
import json
import sys

routes = json.load(sys.stdin)
has_igw = False
has_nat = False
has_other_default = False

for route in routes:
    is_default = (
        route.get("DestinationCidrBlock") == "0.0.0.0/0"
        or route.get("DestinationIpv6CidrBlock") == "::/0"
    )
    if not is_default:
        continue

    gateway_id = route.get("GatewayId") or ""
    if gateway_id.startswith("igw-"):
        has_igw = True
    elif route.get("NatGatewayId"):
        has_nat = True
    elif (
        route.get("InstanceId")
        or route.get("NetworkInterfaceId")
        or route.get("TransitGatewayId")
        or route.get("VpcPeeringConnectionId")
        or gateway_id
    ):
        has_other_default = True

if has_igw:
    print("public")
elif has_nat:
    print("nat")
elif has_other_default:
    print("private-other-egress")
else:
    print("isolated")
'
}

main() {
  local vpc_id="${1:-}"
  local subnet_ids
  local private_subnet_ids=()

  if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    usage
    exit 0
  fi

  need_cmd aws
  load_env_file

  STACK_NAME="${STACK_NAME:-GaMcpStack}"
  CDK_DEFAULT_REGION="${CDK_DEFAULT_REGION:-${AWS_REGION:-us-east-1}}"
  export AWS_REGION="$CDK_DEFAULT_REGION"

  if [[ -z "$vpc_id" ]]; then
    vpc_id="$(discover_stack_vpc_id)"
  fi

  [[ "$vpc_id" != "None" && -n "$vpc_id" ]] || die "Could not determine VPC ID"

  subnet_ids="$(
    aws ec2 describe-subnets \
      --filters "Name=vpc-id,Values=$vpc_id" \
      --query 'Subnets[].SubnetId' \
      --output text
  )"

  for subnet_id in $subnet_ids; do
    route_table_id="$(route_table_for_subnet "$vpc_id" "$subnet_id")"
    kind="$(route_kind "$route_table_id")"
    if [[ "$kind" != "public" ]]; then
      private_subnet_ids+=("$subnet_id")
    fi
  done

  if [[ "${#private_subnet_ids[@]}" -eq 0 ]]; then
    printf 'No private subnets found for VPC %s\n' "$vpc_id"
    exit 0
  fi

  printf 'Private subnets for VPC %s:\n\n' "$vpc_id"
  printf '%-24s %-32s %-16s %-18s %-22s %-12s\n' \
    "SubnetId" "Name" "AZ" "CIDR" "EffectiveRouteTable" "InternetEgress"
  printf '%-24s %-32s %-16s %-18s %-22s %-12s\n' \
    "--------" "----" "--" "----" "-------------------" "--------------"

  for subnet_id in "${private_subnet_ids[@]}"; do
    route_table_id="$(route_table_for_subnet "$vpc_id" "$subnet_id")"
    kind="$(route_kind "$route_table_id")"
    subnet_info="$(
      aws ec2 describe-subnets \
        --subnet-ids "$subnet_id" \
        --query "Subnets[0].[Tags[?Key=='Name'].Value | [0], AvailabilityZone, CidrBlock]" \
        --output text
    )"
    read -r name az cidr <<< "$subnet_info"
    [[ "$name" == "None" ]] && name="-"
    printf '%-24s %-32s %-16s %-18s %-22s %-12s\n' \
      "$subnet_id" "$name" "$az" "$cidr" "$route_table_id" "$kind"
  done
}

main "$@"
