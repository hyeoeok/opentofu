#!/usr/bin/env bash
# Interactive OpenStack VM provisioner using OpenTofu + MinIO S3 backend.
# Each invocation creates a unique state object so the SAME instance name can
# be used multiple times (each run = a new VM with its own UUID + state):
#   s3://${TF_STATE_BUCKET}/vms/<name>-<utc_timestamp>-<rand>/terraform.tfstate

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${ROOT_DIR}"

err()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[1;33m[WARN]\033[0m  %s\n' "$*" >&2; }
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

# openrc.sh 환경변수만 가지고 Keystone에 직접 호출하는 helper.
# python-openstackclient 같은 외부 CLI 의존성 없음 (curl + python3 만 필요).
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/_openstack_api.sh"

# 한 번에 미리 조회해 변수에 캐싱(prompt 사이 매번 API 호출 회피).
HAS_OS_API=0
FLAVORS_LIST=""
IMAGES_LIST=""
NETWORKS_LIST=""
if command -v curl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1; then
  info "OpenStack 리소스 조회 중 (flavor / image / network) ..."
  # helper의 stderr는 그대로 보여서 인증 실패 원인을 즉시 확인할 수 있게 둔다.
  if os_auth; then
    HAS_OS_API=1
    FLAVORS_LIST="$(os_list_flavors)"
    IMAGES_LIST="$(os_list_images)"
    NETWORKS_LIST="$(os_list_networks)"
  else
    warn "Keystone 인증 실패 → 후보 자동 표시는 건너뜁니다."
    warn "  - openrc.sh 자격증명 / OS_AUTH_URL 확인"
    warn "  - 자체서명 CA: openrc.sh의 'export OS_CACERT=/path/to/ca.pem' 권장"
    warn "  - 빠른 우회는 'export OS_INSECURE=true' (검증 비활성, 보안 약화)"
  fi
else
  warn "curl 또는 python3 가 PATH에 없습니다. 후보 자동 표시는 건너뜁니다."
fi

# 캐싱된 목록을 prompt 직전에 들여쓰기로 출력
show_options() {
  local label="$1" list="$2"
  (( HAS_OS_API )) || return 0
  echo "  --- 사용 가능한 ${label} ---"
  if [[ -z "${list}" ]]; then
    echo "    (조회 결과 없음 또는 권한 부족)"
  else
    echo "${list}" | sed 's/^/    /'
  fi
}

prompt_required     INSTANCE_NAME "인스턴스명: "

show_options        "flavor"  "${FLAVORS_LIST}"
prompt_required     FLAVOR_NAME   "Flavor명: "

show_options        "image"   "${IMAGES_LIST}"
prompt_required     IMAGE_NAME    "이미지명: "

show_options        "network" "${NETWORKS_LIST}"
prompt_required     NETWORK_NAME  "네트워크명: "

prompt_positive_int BOOT_SIZE     "Boot volume 크기(GB): "

DATA_SIZE=0
read -rp "추가 data 디스크가 필요합니까? (y/N): " NEED_DATA
if [[ "${NEED_DATA,,}" == "y" || "${NEED_DATA,,}" == "yes" ]]; then
  prompt_positive_int DATA_SIZE "Data 디스크 크기(GB): "
fi

# ---------- cloud-init (선택) ----------
# 1) 외부 파일 경로가 있으면 그 내용을 그대로 user_data로 사용
# 2) 없으면 SSH 공개키만 받아 미니 cloud-config을 자동 생성
# 3) 둘 다 비우면 user_data 없이 진행
USER_DATA=""
read -rp "cloud-init 파일 경로 (없으면 Enter): " CI_FILE
if [[ -n "${CI_FILE}" ]]; then
  if [[ ! -f "${CI_FILE}" ]]; then
    err "cloud-init 파일을 찾을 수 없습니다: ${CI_FILE}"
    exit 1
  fi
  USER_DATA="$(cat "${CI_FILE}")"
  info "cloud-init 파일 사용: ${CI_FILE} ($(wc -l < "${CI_FILE}") lines)"
else
  read -rp "SSH 공개키 경로 또는 키 문자열 (없으면 Enter, cloud-init 미사용): " SSH_KEY_INPUT
  if [[ -n "${SSH_KEY_INPUT}" ]]; then
    if [[ -f "${SSH_KEY_INPUT}" ]]; then
      SSH_KEY="$(cat "${SSH_KEY_INPUT}")"
    else
      SSH_KEY="${SSH_KEY_INPUT}"
    fi
    USER_DATA="$(cat <<EOF
#cloud-config
hostname: ${INSTANCE_NAME}
ssh_authorized_keys:
  - ${SSH_KEY}
EOF
)"
    info "미니 cloud-config 자동 생성 (hostname=${INSTANCE_NAME}, ssh_authorized_keys 1개)"
  fi
fi

# Sanitize instance name for use in S3 key (allow letters, digits, dash, underscore, dot).
# State id = <safe_name>-<utc_timestamp>-<rand4hex>
#   → 같은 INSTANCE_NAME으로 여러 번 만들어도 state는 다른 디렉터리에 분리됨.
SAFE_NAME="$(printf '%s' "${INSTANCE_NAME}" | tr -c 'A-Za-z0-9._-' '_')"
STATE_SUFFIX="$(date -u +%Y%m%d-%H%M%S)-$(printf '%04x' "$((RANDOM))")"
STATE_ID="${SAFE_NAME}-${STATE_SUFFIX}"
STATE_KEY="vms/${STATE_ID}/terraform.tfstate"

info "Generating terraform.tfvars ..."
{
  cat <<EOF
instance_name    = "${INSTANCE_NAME}"
flavor_name      = "${FLAVOR_NAME}"
image_name       = "${IMAGE_NAME}"
network_name     = "${NETWORK_NAME}"
boot_volume_size = ${BOOT_SIZE}
data_volume_size = ${DATA_SIZE}
EOF
  if [[ -n "${USER_DATA}" ]]; then
    echo "user_data        = <<-EOT"
    printf '%s\n' "${USER_DATA}"
    echo "EOT"
  fi
} > terraform.tfvars
ok "terraform.tfvars written."

info "Initializing OpenTofu (state id = ${STATE_ID}) ..."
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
  ok "인스턴스 '${INSTANCE_NAME}' 생성 완료. (state id: ${STATE_ID})"
  echo
  tofu output
  echo
  info "삭제하려면: bash scripts/delete_vm.sh → 목록에서 '${STATE_ID}' 선택"
else
  info "사용자 취소. 변경사항이 적용되지 않았습니다."
  rm -f tfplan
  exit 0
fi
