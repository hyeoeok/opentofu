#!/usr/bin/env bash
# Interactive OpenStack VM provisioner using OpenTofu + MinIO S3 backend.
# Each instance gets its own state object: s3://${TF_STATE_BUCKET}/vms/<name>/terraform.tfstate

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${ROOT_DIR}"

err()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; }
info() { printf '\033[1;34m[INFO]\033[0m  %s\n' "$*"; }
ok()   { printf '\033[1;32m[ OK ]\033[0m  %s\n' "$*"; }

require_env() {
  local missing=()
  for v in "$@"; do
    if [[ -z "${!v:-}" ]]; then
      missing+=("$v")
    fi
  done
  if (( ${#missing[@]} > 0 )); then
    err "Missing required environment variables: ${missing[*]}"
    err "Please export them before running this script (see README.md)."
    exit 1
  fi
}

require_env \
  MINIO_ENDPOINT TF_STATE_BUCKET \
  AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY \
  OS_AUTH_URL OS_USERNAME OS_PASSWORD OS_PROJECT_NAME

command -v tofu >/dev/null 2>&1 || { err "'tofu' CLI not found in PATH."; exit 1; }

prompt_required() {
  local var_name="$1" prompt_text="$2" value=""
  while [[ -z "${value}" ]]; do
    read -rp "${prompt_text}" value
    [[ -z "${value}" ]] && err "값을 비워둘 수 없습니다."
  done
  printf -v "${var_name}" '%s' "${value}"
}

prompt_positive_int() {
  local var_name="$1" prompt_text="$2" value=""
  while true; do
    read -rp "${prompt_text}" value
    if [[ "${value}" =~ ^[1-9][0-9]*$ ]]; then
      printf -v "${var_name}" '%s' "${value}"
      return
    fi
    err "양의 정수를 입력하세요."
  done
}

echo "=============================================="
echo " OpenStack VM 생성 도구 (OpenTofu + MinIO)"
echo "=============================================="

prompt_required     INSTANCE_NAME "인스턴스명: "
prompt_required     FLAVOR_NAME   "Flavor명 (openstack flavor list): "
prompt_required     IMAGE_NAME    "이미지명 (openstack image list): "
prompt_required     NETWORK_NAME  "네트워크명 (openstack network list): "
prompt_positive_int BOOT_SIZE     "Boot volume 크기(GB): "

DATA_SIZE=0
read -rp "추가 data 디스크가 필요합니까? (y/N): " NEED_DATA
if [[ "${NEED_DATA,,}" == "y" || "${NEED_DATA,,}" == "yes" ]]; then
  prompt_positive_int DATA_SIZE "Data 디스크 크기(GB): "
fi

# Sanitize instance name for use in S3 key (allow letters, digits, dash, underscore, dot)
SAFE_NAME="$(printf '%s' "${INSTANCE_NAME}" | tr -c 'A-Za-z0-9._-' '_')"
STATE_KEY="vms/${SAFE_NAME}/terraform.tfstate"

info "Generating terraform.tfvars ..."
cat > terraform.tfvars <<EOF
instance_name    = "${INSTANCE_NAME}"
flavor_name      = "${FLAVOR_NAME}"
image_name       = "${IMAGE_NAME}"
network_name     = "${NETWORK_NAME}"
boot_volume_size = ${BOOT_SIZE}
data_volume_size = ${DATA_SIZE}
EOF
ok "terraform.tfvars written."

info "Initializing OpenTofu (state key = ${STATE_KEY}) ..."
tofu init -reconfigure -input=false \
  -backend-config="bucket=${TF_STATE_BUCKET}" \
  -backend-config="key=${STATE_KEY}" \
  -backend-config="endpoints={s3=\"${MINIO_ENDPOINT}\"}" \
  -backend-config="access_key=${AWS_ACCESS_KEY_ID}" \
  -backend-config="secret_key=${AWS_SECRET_ACCESS_KEY}"

info "Running tofu plan ..."
tofu plan -input=false -out=tfplan

echo
read -rp "위 계획대로 인스턴스를 생성할까요? (y/N): " CONFIRM
if [[ "${CONFIRM,,}" == "y" || "${CONFIRM,,}" == "yes" ]]; then
  info "Applying ..."
  tofu apply -input=false tfplan
  ok "인스턴스 '${INSTANCE_NAME}' 생성 완료."
  echo
  tofu output
else
  info "사용자 취소. 변경사항이 적용되지 않았습니다."
  rm -f tfplan
  exit 0
fi
