#!/bin/bash
#
# Download an RHCOS VMDK, upload it to S3, import it as a snapshot and
# register it as an AMI.
#
# Progress goes to stderr and the AMI ID is the last line on stdout, so:
#   rhcos_ami_id=$(./rhcos_ami.sh --version 4.20.13 --bucket my-bucket)
#
# DRY_RUN=1 (or --dry-run): print the aws/curl/gunzip commands instead of
#                           running them (placeholder snapshot/AMI ids)
# DEBUG=1: enable shell tracing (set -x)

set -euo pipefail

if [[ "${DEBUG:-0}" == "1" ]]; then
  set -x
fi

DRY_RUN="${DRY_RUN:-0}"
RHCOS_VERSION="${RHCOS_VERSION:-}"
S3_BUCKET="${S3_BUCKET:-}"
RHCOS_TMP="${RHCOS_TMP:-/tmp}"
STORAGE_CLASS="${STORAGE_CLASS:-gp3}"
AMI_NAME="${AMI_NAME:-}"

usage() {
  cat >&2 <<EOF
Usage: $(basename "$0") [options]

  --version VERSION      RHCOS version, e.g. 4.20.13 (required, or RHCOS_VERSION)
  --bucket BUCKET        S3 bucket to upload the VMDK to (required, or S3_BUCKET)
  --tmp DIR              Working directory for the download and containers.json
                         (default: /tmp, or RHCOS_TMP)
  --storage-class TYPE   EBS volume type for the AMI (default: gp3, or STORAGE_CLASS)
  --name NAME            AMI name (default: rhcos-<version>-x86_64-aws.x86_64, or AMI_NAME)
  --dry-run              Print aws/curl/gunzip commands instead of running them
                         (or DRY_RUN=1)
  -h, --help             Show this help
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

# Require that a value follows the flag passed as $1
need_value() {
  if [[ $# -lt 2 ]]; then
    echo "ERROR: ${1} requires a value" >&2
    usage
    exit 1
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)       need_value "$@"; RHCOS_VERSION="$2"; shift 2 ;;
    --bucket)        need_value "$@"; S3_BUCKET="$2"; shift 2 ;;
    --tmp)           need_value "$@"; RHCOS_TMP="$2"; shift 2 ;;
    --storage-class) need_value "$@"; STORAGE_CLASS="$2"; shift 2 ;;
    --name)          need_value "$@"; AMI_NAME="$2"; shift 2 ;;
    --dry-run)       DRY_RUN=1; shift ;;
    -h|--help)       usage; exit 0 ;;
    *) echo "ERROR: unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

if [[ -z "${RHCOS_VERSION}" || -z "${S3_BUCKET}" ]]; then
  echo "ERROR: --version and --bucket are required" >&2
  usage
  exit 1
fi

AMI_NAME="${AMI_NAME:-rhcos-${RHCOS_VERSION}-x86_64-aws.x86_64}"

VMDK="rhcos-${RHCOS_VERSION}-x86_64-aws.x86_64.vmdk"
VMDK_GZ="${VMDK}.gz"
TMP_DIR="${RHCOS_TMP%/}"
VMDK_PATH="${TMP_DIR}/${VMDK}"
VMDK_GZ_PATH="${TMP_DIR}/${VMDK_GZ}"
CONTAINERS_JSON="${TMP_DIR}/containers.json"
# Version folder, not latest/: latest/ only holds the newest build, so older versions would 404.
RHCOS_MINOR="$(printf %s "${RHCOS_VERSION}" | cut -d. -f1-2)"
URL="https://mirror.openshift.com/pub/openshift-v4/x86_64/dependencies/rhcos/${RHCOS_MINOR}/${RHCOS_VERSION}/${VMDK_GZ}"

mkdir -p "${TMP_DIR}"

# Download the VMDK only when it is not already present (disconnected use:
# copy the .vmdk.gz or the unpacked .vmdk into the tmp directory by hand)
if [[ -f "${VMDK_PATH}" ]]; then
  echo "Using existing ${VMDK_PATH}" >&2
elif [[ -f "${VMDK_GZ_PATH}" ]]; then
  echo "Using existing ${VMDK_GZ_PATH}" >&2
  run gunzip "${VMDK_GZ_PATH}"
else
  run curl -fo "${VMDK_GZ_PATH}" "${URL}"
  run gunzip "${VMDK_GZ_PATH}"
fi

write_containers_json() {
  cat <<EOF
{
    "Description": "${AMI_NAME}",
    "Format": "VMDK",
    "UserBucket": {
        "S3Bucket": "${S3_BUCKET}",
        "S3Key": "${VMDK}"
    }
}
EOF
}

if [[ "${DRY_RUN}" == "1" ]]; then
  echo "DRY_RUN: would write ${CONTAINERS_JSON}:" >&2
  write_containers_json >&2
else
  write_containers_json > "${CONTAINERS_JSON}"
fi

# Copy the raw disk to the bucket root: the default snapshot import role does
# not work well with sub paths
run aws s3 cp "${VMDK_PATH}" "s3://${S3_BUCKET}/${VMDK}" >&2  # progress must not reach stdout

# Import the image as a snapshot
IMPORT_ID="$(run aws ec2 import-snapshot \
    --description "${AMI_NAME}" \
    --disk-container "file://${CONTAINERS_JSON}" \
    --output text --query 'ImportTaskId')"

if [[ "${DRY_RUN}" == "1" ]]; then
  IMPORT_ID="import-ami-0123456789abcdef0"
  SNAPSHOT_ID="snap-0123456789abcdef0"
else
  echo "Import ID: ${IMPORT_ID}" >&2
  echo "Monitor with: aws ec2 describe-import-snapshot-tasks --import-task-ids ${IMPORT_ID}" >&2
  echo "Waiting until the import completes" >&2

  STATUS="unknown"
  until [[ "${STATUS}" == "completed" || "${STATUS}" == "deleted" ]]; do
    STATUS="$(aws ec2 describe-import-snapshot-tasks --import-task-ids "${IMPORT_ID}" \
        --output text --query 'ImportSnapshotTasks[*].SnapshotTaskDetail.Status')"
    [[ -n "${STATUS}" ]] || STATUS="unknown"
    echo "Status: ${STATUS}" >&2
    sleep 30
  done

  # "deleted" means the import task failed: do not register an image
  if [[ "${STATUS}" == "deleted" ]]; then
    echo "ERROR: import task ${IMPORT_ID} ended in status 'deleted'" >&2
    exit 1
  fi

  SNAPSHOT_ID="$(aws ec2 describe-import-snapshot-tasks --import-task-ids "${IMPORT_ID}" \
      --output text --query 'ImportSnapshotTasks[*].SnapshotTaskDetail.SnapshotId')"
  if [[ -z "${SNAPSHOT_ID}" ]]; then
    echo "ERROR: snapshot ID is empty for import task ${IMPORT_ID}" >&2
    exit 1
  fi
fi

# Register the image
REGISTER_ARGS=(
  aws ec2 register-image
  --name "${AMI_NAME}"
  --ena-support
  --block-device-mappings
  "[{\"DeviceName\": \"/dev/xvda\",\"Ebs\":{\"VolumeSize\":16,\"VolumeType\":\"${STORAGE_CLASS}\",\"DeleteOnTermination\":true,\"SnapshotId\":\"${SNAPSHOT_ID}\"}}]"
  --root-device-name "/dev/xvda"
  --architecture x86_64
  --description "${AMI_NAME}"
  --virtualization-type hvm
  --query ImageId
  --output text
)
AMI_ID="$(run "${REGISTER_ARGS[@]}")"

if [[ "${DRY_RUN}" == "1" ]]; then
  AMI_ID="ami-0123456789abcdef0"
fi

echo "Waiting for image ${AMI_ID} to become available" >&2
run aws ec2 wait image-available --image-ids "${AMI_ID}"

echo "${AMI_ID}"
