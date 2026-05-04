#!/usr/bin/env bash
# OpenStack REST API helper. openrc.sh 환경변수만 가지고 Keystone에 토큰을 받고
# Nova/Glance/Neutron의 list 엔드포인트를 직접 호출한다. python-openstackclient 같은
# CLI 의존성을 제거하기 위함.
#
# Required environment variables (from openrc.sh):
#   OS_AUTH_URL                e.g. https://10.255.10.10:15000/v3 (trailing slash 무관)
#   OS_USERNAME / OS_PASSWORD
#   OS_PROJECT_NAME
#   OS_USER_DOMAIN_NAME        (default: Default)
#   OS_PROJECT_DOMAIN_NAME     (default: Default)
# Optional:
#   OS_CACERT=/path/to/ca.pem  사설 CA 번들 PEM 경로 → curl --cacert 사용 (권장)
#   OS_INSECURE=true           HTTPS + 자체서명 CA → curl -k 사용 (검증 비활성)
#
# Public functions (모두 stdout 한 줄에 하나씩 name 출력):
#   os_list_flavors
#   os_list_images
#   os_list_networks

# 캐싱: 한 번 인증하면 동일 셸에서 재사용
OS_TOKEN=""
OS_NOVA_URL=""
OS_GLANCE_URL=""
OS_NEUTRON_URL=""

_os_curl() {
  local tls_args=()
  # 우선순위:
  #   1) OS_INSECURE=true  → -k (명시적 검증 비활성, 최우선)
  #   2) OS_CACERT 파일 존재 → --cacert (사설 CA 번들로 검증)
  #   3) 그 외 → 시스템 trust store (Linux ca-trust / Windows schannel)
  case "${OS_INSECURE:-false}" in
    true|yes|1|TRUE|YES)
      tls_args=(-k)
      ;;
    *)
      if [[ -n "${OS_CACERT:-}" && -f "${OS_CACERT}" ]]; then
        tls_args=(--cacert "${OS_CACERT}")
      fi
      ;;
  esac
  curl -sS --max-time 30 "${tls_args[@]}" "$@"
}

# JSON 응답 catalog에서 service URL 3개 추출 (compute, image, network 순서, public→internal 우선)
# 주의: 함수에 파일을 stdin 으로 흘려주려면 python3 -c '...' 인라인 형태여야 한다.
# heredoc(<<'PY') 형태로 쓰면 그게 stdin을 차지해서 외부 입력이 닿지 못함.
_os_extract_endpoints() {
  python3 -c '
import json, sys
d = json.load(sys.stdin)
catalog = d.get("token", {}).get("catalog", [])
def pick(svc_type):
    for s in catalog:
        if s.get("type") != svc_type:
            continue
        for iface in ("public", "internal", "admin"):
            for e in s.get("endpoints", []):
                if e.get("interface") == iface:
                    return e.get("url", "")
        if s.get("endpoints"):
            return s["endpoints"][0].get("url", "")
    return ""
print(pick("compute"))
print(pick("image"))
print(pick("network"))
'
}

# ---------- 인증 ----------
os_auth() {
  [[ -n "${OS_TOKEN}" ]] && return 0

  command -v curl    >/dev/null 2>&1 || { echo "[_openstack_api] curl not found"    >&2; return 1; }
  command -v python3 >/dev/null 2>&1 || { echo "[_openstack_api] python3 not found" >&2; return 1; }

  local auth_url="${OS_AUTH_URL%/}"
  local user_domain="${OS_USER_DOMAIN_NAME:-Default}"
  local proj_domain="${OS_PROJECT_DOMAIN_NAME:-Default}"

  local body
  body=$(cat <<EOF
{
  "auth": {
    "identity": {
      "methods": ["password"],
      "password": {
        "user": {
          "name": "${OS_USERNAME}",
          "password": "${OS_PASSWORD}",
          "domain": { "name": "${user_domain}" }
        }
      }
    },
    "scope": {
      "project": {
        "name": "${OS_PROJECT_NAME}",
        "domain": { "name": "${proj_domain}" }
      }
    }
  }
}
EOF
)

  local hdr_file body_file
  hdr_file="$(mktemp)"
  body_file="$(mktemp)"

  # stderr는 그대로 살려서 curl(-sS)이 알려주는 진짜 원인을 사용자에게 보여준다.
  if ! _os_curl -D "${hdr_file}" -o "${body_file}" \
        -H 'Content-Type: application/json' \
        -X POST "${auth_url}/auth/tokens" -d "${body}" >/dev/null; then
    rm -f "${hdr_file}" "${body_file}"
    echo "[_openstack_api] keystone POST 실패 (위 curl 에러 참고)" >&2
    return 1
  fi

  OS_TOKEN="$(grep -i '^X-Subject-Token:' "${hdr_file}" | tr -d '\r' | awk '{print $2}')"
  if [[ -z "${OS_TOKEN}" ]]; then
    echo "[_openstack_api] 토큰 발급 실패. body:" >&2
    head -n 5 "${body_file}" >&2
    rm -f "${hdr_file}" "${body_file}"
    return 1
  fi

  local urls
  urls="$(_os_extract_endpoints < "${body_file}")"
  OS_NOVA_URL="$(   sed -n '1p' <<< "${urls}")"
  OS_GLANCE_URL="$( sed -n '2p' <<< "${urls}")"
  OS_NEUTRON_URL="$(sed -n '3p' <<< "${urls}")"

  rm -f "${hdr_file}" "${body_file}"

  if [[ -z "${OS_NOVA_URL}" || -z "${OS_GLANCE_URL}" || -z "${OS_NEUTRON_URL}" ]]; then
    echo "[_openstack_api] catalog에 compute/image/network endpoint 누락" >&2
    return 1
  fi
  return 0
}

_os_get() {
  os_auth || return 1
  _os_curl -H "X-Auth-Token: ${OS_TOKEN}" -H 'Accept: application/json' "$1"
}

# ---------- list 함수: 항상 stdout 한 줄에 name 하나씩, 정렬됨 ----------
os_list_flavors() {
  _os_get "${OS_NOVA_URL%/}/flavors?limit=1000" 2>/dev/null \
    | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    for f in d.get("flavors", []):
        n = f.get("name")
        if n:
            print(n)
except Exception:
    pass
' | sort
}

os_list_images() {
  _os_get "${OS_GLANCE_URL%/}/v2/images?status=active&limit=1000" 2>/dev/null \
    | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    for x in d.get("images", []):
        n = x.get("name")
        if n:
            print(n)
except Exception:
    pass
' | sort
}

os_list_networks() {
  _os_get "${OS_NEUTRON_URL%/}/v2.0/networks" 2>/dev/null \
    | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    for x in d.get("networks", []):
        n = x.get("name")
        if n:
            print(n)
except Exception:
    pass
' | sort
}
