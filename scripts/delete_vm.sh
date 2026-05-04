#!/usr/bin/env bash
# Interactive OpenStack VM deletion using OpenTofu + MinIO S3 backend.
# 1) MinIO에서 vms/<state-id>/ prefix 목록을 읽어 후보를 보여준다.
#    state-id 형식: <인스턴스명>-<utc_timestamp>-<rand>
#    (같은 OpenStack 인스턴스명이라도 state-id는 항상 unique)
# 2) 사용자가 선택한 state-id의 state 키로 backend init.
# 3) state outputs(input_*)에서 변수값과 실제 인스턴스명을 자동 복원
#    (없으면 prompt fallback).
# 4) tofu destroy 후 (선택) MinIO의 state object까지 정리.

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
    [[ -z "${!v:-}" ]] && missing+=("$v")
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

command -v tofu    >/dev/null 2>&1 || { err "'tofu' CLI not found in PATH.";    exit 1; }
command -v curl    >/dev/null 2>&1 || { err "'curl' not found in PATH.";        exit 1; }
command -v openssl >/dev/null 2>&1 || { err "'openssl' not found in PATH.";     exit 1; }

# Load the bash+curl+openssl MinIO helper (uses MINIO_ENDPOINT + AWS_* env vars).
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/_minio_s3.sh"

# ---------- 1) MinIO에서 인스턴스 후보 목록 조회 (V4 직접 서명) ----------
# 외부 클라이언트(awscli/mc/kubectl) 의존성 없이 openrc.sh의
# MINIO_ENDPOINT + AWS_ACCESS_KEY_ID + AWS_SECRET_ACCESS_KEY 만으로 처리.
list_instances() {
  s3_list_prefix "${TF_STATE_BUCKET}" "vms/"
}

remove_state_object() {
  local key="$1"
  local prefix="${key%/terraform.tfstate}/"
  s3_delete_prefix "${TF_STATE_BUCKET}" "${prefix}"
}

echo "=============================================="
echo " OpenStack VM 삭제 도구 (OpenTofu + MinIO)"
echo "=============================================="

# MinIO 호출이 실패한 경우와 결과가 빈 경우를 구분한다.
LIST_OUTPUT=""
if ! LIST_OUTPUT="$(list_instances)"; then
  err "MinIO API 호출에 실패했습니다 (s3://${TF_STATE_BUCKET}/vms/ 조회 실패)."
  err "  - MINIO_ENDPOINT / 자격증명 / 네트워크를 확인하세요."
  err "  - HTTPS endpoint + 자체서명 CA라면 'export MINIO_INSECURE=true' 후 재시도하세요."
  exit 1
fi

INSTANCES=()
if [[ -n "${LIST_OUTPUT}" ]]; then
  mapfile -t INSTANCES <<< "${LIST_OUTPUT}"
fi

if (( ${#INSTANCES[@]} == 0 )); then
  info "MinIO(s3://${TF_STATE_BUCKET}/vms/) 에 등록된 인스턴스가 없습니다. 삭제할 항목 없음."
  info "먼저 ./scripts/create_vm.sh 로 인스턴스를 생성하세요."
  exit 0
fi

echo
echo "MinIO(s3://${TF_STATE_BUCKET}/vms/) 에 저장된 state 목록:"
for i in "${!INSTANCES[@]}"; do
  printf "  [%2d] %s\n" "$((i+1))" "${INSTANCES[$i]}"
done
echo
read -rp "삭제할 state 번호 또는 state id: " CHOICE
if [[ "${CHOICE}" =~ ^[0-9]+$ ]]; then
  IDX=$((CHOICE - 1))
  if (( IDX < 0 || IDX >= ${#INSTANCES[@]} )); then
    err "잘못된 번호입니다."
    exit 1
  fi
  STATE_ID="${INSTANCES[$IDX]}"
else
  STATE_ID="${CHOICE}"
fi

[[ -z "${STATE_ID:-}" ]] && { err "state id가 비어 있습니다."; exit 1; }

# state id는 이미 sanitize된 prefix이므로 그대로 사용한다.
STATE_KEY="vms/${STATE_ID}/terraform.tfstate"

# ---------- 2) backend init ----------
info "Initializing OpenTofu (state key = ${STATE_KEY}) ..."
tofu init -reconfigure -input=false \
  -backend-config="bucket=${TF_STATE_BUCKET}" \
  -backend-config="key=${STATE_KEY}" \
  -backend-config="endpoints={s3=\"${MINIO_ENDPOINT}\"}" \
  -backend-config="access_key=${AWS_ACCESS_KEY_ID}" \
  -backend-config="secret_key=${AWS_SECRET_ACCESS_KEY}"

# ---------- 2-1) state가 비어있으면(생성 진행 중이거나 이미 비워진 state) 안전 분기 ----------
STATE_RESOURCES="$(tofu state list 2>/dev/null || true)"
if [[ -z "${STATE_RESOURCES}" ]]; then
  warn "선택한 state(${STATE_ID})에 등록된 리소스가 없습니다."
  warn "  - 다른 셸에서 create_vm.sh가 진행 중인 인스턴스이거나, 이미 destroy된 빈 state일 수 있습니다."
  warn "  - 이 시점에 destroy를 시도하면 변수가 복원되지 않아 실패합니다."
  echo
  read -rp "MinIO에서 빈 state object만 정리할까요? (y/N): " RM_ONLY
  if [[ "${RM_ONLY,,}" == "y" || "${RM_ONLY,,}" == "yes" ]]; then
    if remove_state_object "${STATE_KEY}"; then
      ok "MinIO state object 정리 완료 (s3://${TF_STATE_BUCKET}/vms/${STATE_ID}/)."
    else
      err "MinIO 객체 삭제에 실패했습니다."
    fi
  else
    info "사용자 취소. 변경사항 없음."
  fi
  rm -f tfplan terraform.tfvars
  exit 0
fi

# ---------- 3) state outputs로부터 var 값 복원 ----------
# tofu output 이 비정상 출력(다중 라인 / ANSI / Warning 텍스트)을 stdout으로 흘릴 수 있으므로
# 그런 케이스는 빈 값으로 간주한다 → fallback prompt로 떨어지게 함.
get_output() {
  local out
  out="$(tofu output -raw "$1" 2>/dev/null)" || return 0
  if [[ "$out" == *$'\n'* ]] || [[ "$out" == *$'\033'* ]] || [[ "$out" == *"Warning:"* ]]; then
    return 0
  fi
  printf '%s' "${out}"
}

INSTANCE_NAME="$(get_output input_instance_name)"
FLAVOR_NAME="$(get_output input_flavor_name)"
IMAGE_NAME="$(get_output input_image_name)"
NETWORK_NAME="$(get_output input_network_name)"
BOOT_SIZE="$(get_output input_boot_volume_size)"
DATA_SIZE="$(get_output input_data_volume_size)"

if [[ -z "${FLAVOR_NAME}" || -z "${IMAGE_NAME}" || -z "${NETWORK_NAME}" || -z "${BOOT_SIZE}" ]]; then
  warn "state에 input_* outputs가 없습니다. (구버전 state 또는 빈 state)"
  warn "destroy에 필요한 변수를 직접 입력해 주세요."
  [[ -z "${INSTANCE_NAME}" ]] && read -rp "OpenStack 인스턴스명: " INSTANCE_NAME
  [[ -z "${FLAVOR_NAME}"   ]] && read -rp "Flavor명: "             FLAVOR_NAME
  [[ -z "${IMAGE_NAME}"    ]] && read -rp "이미지명: "             IMAGE_NAME
  [[ -z "${NETWORK_NAME}"  ]] && read -rp "네트워크명: "           NETWORK_NAME
  [[ -z "${BOOT_SIZE}"     ]] && read -rp "Boot volume(GB): "      BOOT_SIZE
  [[ -z "${DATA_SIZE}"     ]] && read -rp "Data volume(GB) [없으면 0]: " DATA_SIZE
  DATA_SIZE="${DATA_SIZE:-0}"
fi

# ---------- 4) terraform.tfvars 생성 + 사용자 확인 + destroy ----------
info "Generating terraform.tfvars (destroy용) ..."
cat > terraform.tfvars <<EOF
instance_name    = "${INSTANCE_NAME}"
flavor_name      = "${FLAVOR_NAME}"
image_name       = "${IMAGE_NAME}"
network_name     = "${NETWORK_NAME}"
boot_volume_size = ${BOOT_SIZE}
data_volume_size = ${DATA_SIZE}
EOF

echo
echo "삭제 대상:"
echo "  state id         = ${STATE_ID}"
echo "  instance_name    = ${INSTANCE_NAME}    (OpenStack 실제 인스턴스명)"
echo "  flavor_name      = ${FLAVOR_NAME}"
echo "  image_name       = ${IMAGE_NAME}"
echo "  network_name     = ${NETWORK_NAME}"
echo "  boot_volume_size = ${BOOT_SIZE}"
echo "  data_volume_size = ${DATA_SIZE}"
echo "  state object     = s3://${TF_STATE_BUCKET}/${STATE_KEY}"
echo
warn "이 작업은 되돌릴 수 없습니다. 인스턴스와 연결된 볼륨이 영구 삭제됩니다."
warn "동일 이름의 다른 인스턴스(다른 state id)는 영향받지 않습니다."
read -rp "정말 삭제하려면 'yes' 를 정확히 입력하세요: " CONFIRM
if [[ "${CONFIRM}" != "yes" ]]; then
  info "사용자 취소. 변경사항 없음."
  exit 0
fi

info "Running tofu destroy ..."
tofu destroy -auto-approve -input=false

ok "state '${STATE_ID}' (instance: ${INSTANCE_NAME}) 삭제 완료."

# ---------- 5) MinIO state object 정리 (선택) ----------
echo
read -rp "MinIO에 남아있는 state object(${STATE_KEY})도 함께 삭제할까요? (y/N): " RM_STATE
if [[ "${RM_STATE,,}" == "y" || "${RM_STATE,,}" == "yes" ]]; then
  if remove_state_object "${STATE_KEY}"; then
    ok "MinIO state object 정리 완료 (s3://${TF_STATE_BUCKET}/vms/${STATE_ID}/)."
  else
    warn "MinIO 객체 삭제 호출이 실패했습니다."
    warn "MinIO 콘솔에서 s3://${TF_STATE_BUCKET}/vms/${STATE_ID}/ 를 직접 삭제해 주세요."
  fi
fi

# 로컬 임시 파일 정리
rm -f tfplan terraform.tfvars
