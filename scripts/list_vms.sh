#!/usr/bin/env bash
# OpenTofu + MinIO 로 관리 중인 인스턴스 목록 조회.
#
# 동작:
#   1) MinIO 의 vms/<state-id>/ prefix 들을 모두 가져온다 (state-id 목록)
#   2) 각 state-id 의 terraform.tfstate 객체를 직접 GET (tofu init 안 함)
#   3) outputs 섹션에서 input_*, instance_access_ip 등을 파싱
#   4) state-id 의 timestamp 파트를 파싱해 생성시각 함께 표시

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
  AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY

command -v curl    >/dev/null 2>&1 || { err "'curl' not found in PATH.";    exit 1; }
command -v openssl >/dev/null 2>&1 || { err "'openssl' not found in PATH."; exit 1; }
command -v python3 >/dev/null 2>&1 || { err "'python3' not found in PATH."; exit 1; }

# shellcheck disable=SC1091
source "${SCRIPT_DIR}/_minio_s3.sh"

# ---------- 1) state-id 목록 ----------
LIST_OUTPUT=""
if ! LIST_OUTPUT="$(s3_list_prefix "${TF_STATE_BUCKET}" "vms/")"; then
  err "MinIO API 호출 실패 (s3://${TF_STATE_BUCKET}/vms/ 조회)."
  err "  - MINIO_ENDPOINT / 자격증명 확인"
  err "  - HTTPS + 자체서명 CA 라면 'export MINIO_INSECURE=true' 후 재시도"
  exit 1
fi

STATE_IDS=()
if [[ -n "${LIST_OUTPUT}" ]]; then
  mapfile -t STATE_IDS <<< "${LIST_OUTPUT}"
fi

if (( ${#STATE_IDS[@]} == 0 )); then
  info "MinIO(s3://${TF_STATE_BUCKET}/vms/) 에 관리 중인 인스턴스가 없습니다."
  exit 0
fi

info "총 ${#STATE_IDS[@]} 개의 state 발견. 정보를 가져오는 중 ..."
echo

# ---------- 2) terraform.tfstate 다운로드 + outputs 파싱 ----------
# stdin 으로 state JSON 을 받아 한 줄에 탭 구분으로 출력:
#   instance_name<TAB>access_ip<TAB>flavor<TAB>image<TAB>network<TAB>boot_size<TAB>data_size
parse_state() {
  python3 -c '
import json, sys
def get(d, k):
    return ((d.get("outputs") or {}).get(k) or {}).get("value", "")
try:
    d = json.load(sys.stdin)
    name   = get(d, "input_instance_name") or get(d, "instance_name") or ""
    ip     = get(d, "instance_access_ip") or ""
    flavor = get(d, "input_flavor_name") or ""
    image  = get(d, "input_image_name") or ""
    net    = get(d, "input_network_name") or ""
    boot   = get(d, "input_boot_volume_size")
    data   = get(d, "input_data_volume_size")
    def s(v):
        return "" if v is None else str(v)
    print("\t".join([s(name), s(ip), s(flavor), s(image), s(net), s(boot), s(data)]))
except Exception as e:
    print("\t".join(["(parse error)"] * 7))
'
}

# state-id 의 timestamp 파트를 사람이 읽을 수 있는 UTC 시각으로 변환
parse_created() {
  local sid="$1"
  local m
  # 마지막 토큰 형태: YYYYMMDD-HHMMSS-XXXX (X = hex)
  m="$(echo "${sid}" | grep -oE '[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$' || true)"
  if [[ -z "${m}" ]]; then
    echo "(unknown)"
    return
  fi
  printf '%s-%s-%s %s:%s:%s UTC' \
    "${m:0:4}" "${m:4:2}" "${m:6:2}" \
    "${m:9:2}" "${m:11:2}" "${m:13:2}"
}

# ---------- 3) 표 출력 ----------
# 컬럼: STATE_ID | INSTANCE | IP | FLAVOR | IMAGE | NETWORK | BOOT | DATA | CREATED_UTC
HFMT='%-46s  %-14s  %-15s  %-10s  %-18s  %-18s  %4s  %4s  %s\n'
RFMT='%-46s  %-14s  %-15s  %-10s  %-18s  %-18s  %4s  %4s  %s\n'

# shellcheck disable=SC2059
printf "${HFMT}" \
  "STATE_ID" "INSTANCE" "IP" "FLAVOR" "IMAGE" "NETWORK" "BOOT" "DATA" "CREATED_UTC"
printf '%s\n' "------------------------------------------------------------------------------------------------------------------------------------------------------"

for sid in "${STATE_IDS[@]}"; do
  state_key="vms/${sid}/terraform.tfstate"

  state_body="$(s3_get_object "${TF_STATE_BUCKET}" "${state_key}" 2>/dev/null || true)"
  if [[ -z "${state_body}" ]]; then
    # state object 가 비어있거나 GET 실패 (lock 파일만 있는 케이스 등)
    # shellcheck disable=SC2059
    printf "${RFMT}" \
      "${sid}" "(no state)" "(n/a)" "(n/a)" "(n/a)" "(n/a)" "(n/a)" "(n/a)" "$(parse_created "${sid}")"
    continue
  fi

  parsed="$(printf '%s' "${state_body}" | parse_state)"
  IFS=$'\t' read -r p_name p_ip p_flavor p_image p_net p_boot p_data <<< "${parsed}"

  # 빈 값 (n/a) 으로 치환 + 너무 긴 값 자르기
  trim() { local v="${1:-}"; v="${v:-}"; [[ -z "${v}" ]] && v='(n/a)'; printf '%s' "${v:0:30}"; }

  # shellcheck disable=SC2059
  printf "${RFMT}" \
    "${sid}" "$(trim "${p_name}")" "$(trim "${p_ip}")" \
    "$(trim "${p_flavor}")" "$(trim "${p_image}")" "$(trim "${p_net}")" \
    "${p_boot:-n/a}" "${p_data:-0}" \
    "$(parse_created "${sid}")"
done

echo
ok "조회 완료 (${#STATE_IDS[@]} 개)"
