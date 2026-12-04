#!/bin/bash
#
# Create the vmimport IAM role and its bucket-scoped policy.
# The AWS partition is detected from the caller identity ARN, so this works
# in the commercial (aws), GovCloud (aws-us-gov) and secret-region (aws-iso,
# aws-iso-b, ...) partitions.
#
# Usage: create-role.sh [--dry-run] <s3_bucket>
#   DRY_RUN=1 (or --dry-run): print the aws commands and the generated policy
#                             instead of running them (assumes partition aws)
#   DEBUG=1: enable shell tracing (set -x)

set -euo pipefail

if [[ "${DEBUG:-0}" == "1" ]]; then
  set -x
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DRY_RUN="${DRY_RUN:-0}"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [--dry-run] <s3_bucket>
EOF
}

# Print (dry run) or execute the given command
run() {
  if [[ "${DRY_RUN}" == "1" ]]; then
    printf 'DRY_RUN: %s\n' "$*" >&2
  else
    "$@"
  fi
}

# Parse arguments: optional flags, one positional bucket name
ARGS=()
for arg in "$@"; do
  case "${arg}" in
    --dry-run) DRY_RUN=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "ERROR: unknown option: ${arg}" >&2; usage; exit 1 ;;
    *) ARGS+=("${arg}") ;;
  esac
done

if [[ ${#ARGS[@]} -ne 1 ]]; then
  usage
  exit 1
fi
S3_BUCKET="${ARGS[0]}"

# Determine the AWS partition from the caller identity ARN
# (arn:<partition>:service:region:account:resource)
if [[ "${DRY_RUN}" == "1" ]]; then
  PARTITION="aws"
else
  CALLER_ARN="$(run aws sts get-caller-identity --query Arn --output text)"
  PARTITION="$(printf '%s' "${CALLER_ARN}" | cut -d: -f2)"
fi

if [[ -z "${PARTITION}" ]]; then
  echo "ERROR: unable to determine the AWS partition from '${CALLER_ARN:-<empty>}'" >&2
  exit 1
fi
echo "AWS partition: ${PARTITION}" >&2

# Generate the bucket policy, substituting the bucket name and the partition
# into every arn:aws: ARN so all partitions work.
POLICY_FILE="$(mktemp "${TMPDIR:-/tmp}/vmimport-role-policy.XXXXXX")"
trap 'rm -f "${POLICY_FILE}"' EXIT

sed -e "s|amzn-s3-demo-import-bucket|${S3_BUCKET}|g" \
    -e "s|amzn-s3-demo-export-bucket|${S3_BUCKET}|g" \
    -e "s|arn:aws:|arn:${PARTITION}:|g" \
    "${SCRIPT_DIR}/role-policy.json" > "${POLICY_FILE}"

if [[ "${DRY_RUN}" == "1" ]]; then
  echo "DRY_RUN: generated role policy (${POLICY_FILE}):" >&2
  cat "${POLICY_FILE}"
fi

# Create the role (kept as vmimport: the VMIE service looks it up by name)
run aws iam create-role --role-name vmimport \
    --assume-role-policy-document "file://${SCRIPT_DIR}/trust-policy.json"

# Attach the generated policy
run aws iam put-role-policy --role-name vmimport --policy-name vmimport \
    --policy-document "file://${POLICY_FILE}"
