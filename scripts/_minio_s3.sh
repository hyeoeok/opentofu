#!/usr/bin/env bash
# MinIO / S3-compatible client implemented with bash + curl + openssl.
# Implements AWS Signature V4 so no awscli/mc/python is required.
#
# Required environment variables:
#   MINIO_ENDPOINT          e.g. http://10.255.53.134:32009
#   AWS_ACCESS_KEY_ID
#   AWS_SECRET_ACCESS_KEY
# Optional environment variables:
#   MINIO_REGION            default: us-east-1
#   MINIO_INSECURE          true|yes|1 → curl -k (HTTPS self-signed)
#
# Public functions:
#   s3_list_prefix  BUCKET PREFIX     # CommonPrefixes (한 단계 하위 디렉터리)
#   s3_list_objects BUCKET PREFIX     # 모든 객체 key (재귀)
#   s3_delete_object BUCKET KEY
#   s3_delete_prefix BUCKET PREFIX    # prefix 아래 모든 객체 일괄 삭제

# ---------- low-level helpers ----------

_s3_hex_sha256() {
  printf '%s' "$1" | openssl dgst -sha256 | awk '{print $NF}'
}

_s3_str_to_hex() {
  if command -v xxd >/dev/null 2>&1; then
    printf '%s' "$1" | xxd -p -c 1000000 | tr -d '\n'
  else
    printf '%s' "$1" | od -An -tx1 | tr -d ' \n'
  fi
}

_s3_hex_hmac_sha256() {
  # $1 = hex key, $2 = data
  printf '%s' "$2" | openssl dgst -sha256 -mac HMAC -macopt "hexkey:$1" | awk '{print $NF}'
}

_s3_urlencode() {
  local s="$1" i c out=""
  for (( i = 0; i < ${#s}; i++ )); do
    c="${s:i:1}"
    case "$c" in
      [A-Za-z0-9._~-]) out+="$c" ;;
      *) out+=$(printf '%%%02X' "'$c") ;;
    esac
  done
  printf '%s' "$out"
}

_s3_endpoint_host() {
  local rest="${MINIO_ENDPOINT#*://}"
  printf '%s' "${rest%%/*}"
}

# Encode an object key, preserving '/' separators.
_s3_encode_key() {
  local key="$1" out="" first=1 seg
  local IFS='/'
  read -ra _segs <<< "$key"
  for seg in "${_segs[@]}"; do
    if (( first )); then first=0; else out+="/"; fi
    out+="$(_s3_urlencode "$seg")"
  done
  printf '%s' "$out"
}

# ---------- core: AWS V4-signed HTTP request ----------
# usage: _s3_signed_request METHOD CANON_URI CANON_QUERY [extra curl args...]
_s3_signed_request() {
  local method="$1" canon_uri="$2" canon_query="$3"
  shift 3

  local host region service amz_date date_stamp empty_hash
  host="$(_s3_endpoint_host)"
  region="${MINIO_REGION:-us-east-1}"
  service="s3"
  amz_date="$(date -u +%Y%m%dT%H%M%SZ)"
  date_stamp="${amz_date:0:8}"
  empty_hash="$(_s3_hex_sha256 '')"

  local canon_headers signed_headers
  canon_headers="host:${host}"$'\n'"x-amz-content-sha256:${empty_hash}"$'\n'"x-amz-date:${amz_date}"$'\n'
  signed_headers="host;x-amz-content-sha256;x-amz-date"

  local canon_request
  canon_request="${method}"$'\n'"${canon_uri}"$'\n'"${canon_query}"$'\n'"${canon_headers}"$'\n'"${signed_headers}"$'\n'"${empty_hash}"

  local credential_scope cr_hash string_to_sign
  credential_scope="${date_stamp}/${region}/${service}/aws4_request"
  cr_hash="$(_s3_hex_sha256 "${canon_request}")"
  string_to_sign="AWS4-HMAC-SHA256"$'\n'"${amz_date}"$'\n'"${credential_scope}"$'\n'"${cr_hash}"

  local k_secret_hex k_date k_region k_service k_signing signature
  k_secret_hex="$(_s3_str_to_hex "AWS4${AWS_SECRET_ACCESS_KEY}")"
  k_date="$(_s3_hex_hmac_sha256 "${k_secret_hex}" "${date_stamp}")"
  k_region="$(_s3_hex_hmac_sha256 "${k_date}" "${region}")"
  k_service="$(_s3_hex_hmac_sha256 "${k_region}" "${service}")"
  k_signing="$(_s3_hex_hmac_sha256 "${k_service}" "aws4_request")"
  signature="$(_s3_hex_hmac_sha256 "${k_signing}" "${string_to_sign}")"

  local insecure=()
  case "${MINIO_INSECURE:-false}" in
    true|yes|1|TRUE|YES) insecure=(-k) ;;
  esac

  local url
  if [[ -n "${canon_query}" ]]; then
    url="${MINIO_ENDPOINT}${canon_uri}?${canon_query}"
  else
    url="${MINIO_ENDPOINT}${canon_uri}"
  fi

  curl -sS -X "${method}" "${insecure[@]}" \
    -H "Host: ${host}" \
    -H "x-amz-content-sha256: ${empty_hash}" \
    -H "x-amz-date: ${amz_date}" \
    -H "Authorization: AWS4-HMAC-SHA256 Credential=${AWS_ACCESS_KEY_ID}/${credential_scope}, SignedHeaders=${signed_headers}, Signature=${signature}" \
    "$@" \
    "${url}"
}

# ---------- public API ----------

# List immediate subprefixes (one level deep) under BUCKET/PREFIX.
# Output: each subprefix with the input prefix and trailing slash stripped.
s3_list_prefix() {
  local bucket="$1" prefix="$2"
  local enc_prefix q body
  enc_prefix="$(_s3_urlencode "${prefix}")"
  q="delimiter=%2F&list-type=2&prefix=${enc_prefix}"
  body="$(_s3_signed_request "GET" "/${bucket}" "${q}")" || return 1

  printf '%s' "$body" \
    | grep -oE '<Prefix>[^<]+</Prefix>' \
    | sed -E 's,</?Prefix>,,g' \
    | awk -v p="$prefix" '
        BEGIN { n = length(p) }
        {
          if (substr($0, 1, n) == p) $0 = substr($0, n + 1)
          sub(/\/$/, "")
          if ($0 != "") print
        }'
}

# List all object keys (recursive) under BUCKET/PREFIX.
s3_list_objects() {
  local bucket="$1" prefix="$2"
  local enc_prefix q body
  enc_prefix="$(_s3_urlencode "${prefix}")"
  q="list-type=2&prefix=${enc_prefix}"
  body="$(_s3_signed_request "GET" "/${bucket}" "${q}")" || return 1

  printf '%s' "$body" \
    | grep -oE '<Key>[^<]+</Key>' \
    | sed -E 's,</?Key>,,g'
}

# Get a single object's content. Body goes to stdout.
# Returns non-zero (and writes [s3_get_object] line to stderr) on non-2xx response.
s3_get_object() {
  local bucket="$1" key="$2"
  local enc_key body_file code
  enc_key="$(_s3_encode_key "${key}")"
  body_file="$(mktemp)"
  code="$(_s3_signed_request "GET" "/${bucket}/${enc_key}" "" \
    -o "${body_file}" -w '%{http_code}')" || { rm -f "${body_file}"; return 1; }
  case "${code}" in
    2*)
      cat "${body_file}"
      rm -f "${body_file}"
      return 0
      ;;
    *)
      printf '[s3_get_object] %s -> HTTP %s\n' "${key}" "${code}" >&2
      rm -f "${body_file}"
      return 1
      ;;
  esac
}

# Delete a single object. Returns non-zero on non-2xx response.
s3_delete_object() {
  local bucket="$1" key="$2"
  local enc_key code
  enc_key="$(_s3_encode_key "${key}")"
  code="$(_s3_signed_request "DELETE" "/${bucket}/${enc_key}" "" \
    -o /dev/null -w '%{http_code}')" || return 1
  case "${code}" in
    2*) return 0 ;;
    *)  printf '[s3_delete_object] %s -> HTTP %s\n' "${key}" "${code}" >&2; return 1 ;;
  esac
}

# Delete every object whose key starts with PREFIX.
s3_delete_prefix() {
  local bucket="$1" prefix="$2" key
  while IFS= read -r key; do
    [[ -z "$key" ]] && continue
    s3_delete_object "$bucket" "$key" || return 1
  done < <(s3_list_objects "$bucket" "$prefix")
}
