#!/usr/bin/env sh
# shellcheck disable=SC2154

# Upload a certificate to Alibaba Cloud CAS and optionally update OSS CNAMEs.
# Credentials are shared with dns_ali. Export Ali_Key and Ali_Secret once.
# acme.sh --deploy -d example.com --deploy-hook ali_cas
# Use exact OSS CNAMEs only. Separate multiple bindings with whitespace.
# Unset restores saved targets on renewal. An explicit empty value disables OSS.
# export ALIYUN_OSS_BINDINGS="bucket@oss-cn-hangzhou.aliyuncs.com:static.example.com"
# To replace a deleted certificate or verify changed credentials on a cache hit:
# Ali_CAS_ForceUpload=1 acme.sh --deploy -d example.com --deploy-hook ali_cas
#
# acme.sh passes domain, key, leaf certificate, CA file and full chain.
ali_cas_deploy() (
  set +x
  set -f
  export LC_ALL=C
  umask 077
  unset SAVED_ALIYUN_OSS_BINDINGS SAVED_Ali_CAS_Certificate
  _ali_cas_run "$1" "$2" "$5"
)

_ali_cas_run() {
  _cdomain="$1"
  _ckey="$2"
  _cfullchain="$3"

  if [ ! -s "$_ckey" ] || [ ! -s "$_cfullchain" ]; then
    _err "Missing CAS private key or full chain"
    return 1
  fi

  # As in ali_vod, keep request diagnostics but avoid tracing private key bytes.
  _resethttp
  export ACME_HTTP_NO_REDIRECTS=1
  if [ "${DEBUG:-0}" -ge 2 ]; then
    DEBUG=1
  fi
  if [ "${LOG_LEVEL:-0}" -ge 3 ]; then
    LOG_LEVEL=2
  fi
  if [ "${SYS_LOG:-0}" -ge "$SYSLOG_LEVEL_DEBUG_3" ]; then
    SYS_LOG=$SYSLOG_LEVEL_DEBUG_2
  fi

  dnsapi_ali="$(_findHook "$_cdomain" "$_SUB_FOLDER_DNSAPI" dns_ali)" || return 1
  # shellcheck source=/dev/null
  if [ -z "$dnsapi_ali" ] || ! . "$dnsapi_ali"; then
    _err "Unable to load dns_ali.sh"
    return 1
  fi
  _prepare_ali_credentials || return 1
  # The shared helper can mask a failed write when clearing legacy keys.
  if [ "$(_readaccountconf_mutable Ali_Key)" != "$Ali_Key" ] ||
    [ "$(_readaccountconf_mutable Ali_Secret)" != "$Ali_Secret" ]; then
    _err "Could not save Alibaba Cloud credentials for renewal"
    return 1
  fi

  if [ -z "${ALIYUN_OSS_BINDINGS+x}" ]; then
    _getdeployconf ALIYUN_OSS_BINDINGS
  fi
  HTTP_HEADER=$(_mktemp_secure "") || return 1
  trap 'rm -f "$HTTP_HEADER"' EXIT
  trap 'exit 1' HUP INT TERM
  _ali_cas_oss_preflight || return 1
  _ali_cas_ensure_certificate || return 1
  # Retain the targets for renewal even if the first OSS write fails.
  _ali_cas_store ALIYUN_OSS_BINDINGS "$_oss_targets" || return 1
  _ali_cas_oss_bind
}

_ali_cas_store() {
  if [ -n "$2" ]; then
    _savedeployconf "$1" "$2" || return 1
  else
    _cleardeployconf "$1" || return 1
  fi
  if [ "$(_readdomainconf "SAVED_$1")" != "$2" ]; then
    _err "Could not save $1"
    return 1
  fi
  return 0
}

_ali_cas_sha() {
  _digest sha256 hex | _ali_cas_check_hash
}

_ali_cas_hex() {
  _hex_dump | tr -d ' '
}

_ali_cas_mac() {
  _hmac sha256 "$1" hex | _ali_cas_check_hash
}

_ali_cas_check_hash() {
  _hex=$(_egrep_o '^[a-f0-9]*$') || return 1
  [ "${#_hex}" = 64 ] || return 1
  printf '%s' "$_hex"
}

_ali_cas_http() (
  # Never reuse an earlier success status if the next request fails.
  : >"$HTTP_HEADER" || exit 1
  if [ "$1" = GET ]; then
    _data=$(_get "$2") || exit 1
  else
    _bodyfile=$(_mktemp_secure "") || {
      _err "Cannot create secure request file"
      exit 1
    }
    trap 'rm -f "$_bodyfile"' EXIT
    trap 'exit 1' HUP INT TERM
    printf '%s' "$3" >"$_bodyfile" || exit 1
    _data=$(_post_file "$_bodyfile" "$2" "" POST "$4") || exit 1
  fi
  _status=$(awk '/^HTTP\// {sub(/\r$/, ""); code=$2} END {print code}' "$HTTP_HEADER")
  case "$_status" in
  2[0-9][0-9]) printf '%s' "$_data" ;;
  *)
    _code=$(printf '%s\n' "$_data" | _normalizeJson | _egrep_o '"(Code|RequestId)":"[a-zA-Z0-9._-]+"' | cut -d '"' -f 4 | tr '\n' ' ')
    if [ -z "$_code" ]; then
      _code=$(printf '%s' "$_data" | sed -n 's/.*<Code>\([^<]*\)<\/Code>.*/\1/p')
    fi
    _err "Aliyun HTTP $_status $(printf '%s' "$_code" | tr -cd 'A-Za-z0-9._ -' | cut -c1-120)" >&2
    exit 1
    ;;
  esac
)

# Save the upload before updating OSS so partial failures can be retried.
# Keep the account, region and chain digest together with the ID in one entry.
_ali_cas_ensure_certificate() {
  _chain_hash=$(_ali_cas_sha <"$_cfullchain") || return 1
  _scope_hash=$(printf '%s' "$Ali_Key/cn-hangzhou/$_cdomain/$_chain_hash" | _ali_cas_sha) || return 1
  _upload_token=$_scope_hash
  if [ "${Ali_CAS_ForceUpload:-0}" = 1 ]; then
    # Both Name and ClientToken must change for an explicit new upload.
    _upload_token=$(_ali_nonce) || return 1
  elif _ali_cas_cached_id; then
    _info "Reusing cached CAS certificate $_cas_cert_id"
    return 0
  fi

  _cas_cert_id=$(_ali_cas_upload) || return 1
  _info "Uploaded CAS certificate $_cas_cert_id"
  _ali_cas_store Ali_CAS_Certificate "$_scope_hash:$_cas_cert_id"
}

_ali_cas_cached_id() {
  _cached=$(_readdomainconf SAVED_Ali_CAS_Certificate)
  _cas_cert_id=${_cached#"$_scope_hash:"}
  [ "$_cas_cert_id" != "$_cached" ] || return 1
  case "$_cas_cert_id" in
  '' | 0* | *[!0-9]*) return 1 ;;
  esac
  return 0
}

_ali_cas_upload() (
  _name=$(printf '%s' "$_cdomain" | sed 's/\*/wildcard/g;s/[^a-zA-Z0-9]/_/g')
  _cert=$(_ali_urlencode_upper <"$_cfullchain") || exit 1
  _key=$(_ali_urlencode_upper <"$_ckey") || exit 1
  [ -n "$_cert" ] && [ -n "$_key" ] || exit 1

  # RPC parameters must be in ASCII order. Keep the signature in the POST body.
  _nonce=$(_ali_nonce) || exit 1
  _query="AccessKeyId=$Ali_Key&Action=UploadUserCertificate&Cert=$_cert"
  _query="$_query&$(printf 'ClientToken=%.32s' "$_upload_token")&Format=JSON&Key=$_key"
  _query="$_query&$(printf 'Name=%.33s-%.12s' "$_name" "$_upload_token")"
  _query="$_query&SignatureMethod=HMAC-SHA1&SignatureNonce=$_nonce"
  _query="$_query&SignatureVersion=1.0&Timestamp=$(_ali_timestamp)&Version=2020-04-07"
  _secret=$(printf '%s&' "$Ali_Secret" | _ali_cas_hex)
  _sts="POST&%2F&$(printf '%s' "$_query" | _ali_urlencode_upper)"
  _signature=$(printf '%s' "$_sts" |
    _hmac sha1 "$_secret" | _base64)
  [ "$_signature" ] || exit 1
  _signature=$(printf '%s' "$_signature" | _ali_urlencode_upper) || exit 1
  unset _H1 _H2 _H3 _H4 _H5
  _response=$(_ali_cas_http POST https://cas.aliyuncs.com/ "$_query&Signature=$_signature" application/x-www-form-urlencoded) || exit 1
  if ! printf '%s\n' "$_response" | _normalizeJson | _ali_cas_cert_id; then
    _err "Invalid UploadUserCertificate response" >&2
    exit 1
  fi
)

# Only accept a single positive CertId in the flat upload response.
_ali_cas_cert_id() {
  awk '
    { s=$0 }
    END {
      if (s !~ /^[ \t]*\{/) exit 1
      sub(/^[ \t]*\{[ \t]*/, "", s)
      while (match(s, /^"[^"\\]+"[ \t]*:[ \t]*("([^"\\]|\\.)*"|[0-9]+|true|false|null)/)) {
        field=substr(s,1,RLENGTH)
        s=substr(s,RLENGTH+1)
        if (field ~ /^"Code"/) exit 1
        if (field ~ /^"RequestId":"[^"]+"$/) request=1
        if (field ~ /^"CertId"/) {
          if (id!="") exit 1
          sub(/^[^:]+:[ \t]*/, "", field)
          if (field ~ /^"[1-9][0-9]*"$/) field=substr(field,2,length(field)-2)
          if (field !~ /^[1-9][0-9]*$/) exit 1
          id=field
        }
        if (s ~ /^[ \t]*}[ \t]*$/ && request && id!="") { print id; exit 0 }
        if (!sub(/^[ \t]*,[ \t]*/, "", s)) exit 1
      }
      exit 1
    }'
}

# Read every CNAME before uploading. Each plan entry ends in /previous-id.
_ali_cas_oss_preflight() {
  _oss_plan=
  _oss_seen=
  _oss_targets=
  _bindings=$(printf '%s' "$ALIYUN_OSS_BINDINGS" | tr '\r\n\t\013\014' ' ') || return 1
  for _item in $_bindings; do
    _ali_cas_oss_parse "$_item" || return 1
    _item=$(printf "%s" "$_item" | _lower_case) || return 1
    # Public and internal endpoints share a CNAME. Keep the first endpoint.
    _binding_id="$_oss_bucket@$_oss_region:${_item#*:}"
    case " $_oss_seen " in *" $_binding_id "*) continue ;; esac
    _oss_seen="$_oss_seen $_binding_id"
    _oss_targets="${_oss_targets:+$_oss_targets }$_item"
    _info "Checking OSS $_oss_domain"
    _xml=$(_ali_cas_oss_cname_request GET '') || return 1
    _prev=$(printf '%s' "$_xml" | _ali_cas_oss_previous "$_oss_domain") ||
      {
        _err "Missing OSS CNAME or invalid response for $_oss_domain"
        return 1
      }
    _oss_plan="$_oss_plan $_item/$_prev"
  done
  return 0
}

# Stop on the first failed write. Earlier targets may already use the new ID.
_ali_cas_oss_bind() {
  for _entry in $_oss_plan; do
    _ali_cas_oss_parse "${_entry%/*}" || return 1
    _prev=${_entry##*/}
    _new="$_cas_cert_id-cn-hangzhou"
    [ "$_prev" != "$_new" ] || continue
    if [ -n "$_prev" ]; then
      _guard="<PreviousCertId>$_prev</PreviousCertId>"
    else
      # PutCname requires Force when there is no previous certificate.
      _guard='<Force>true</Force>'
    fi
    _xml="<BucketCnameConfiguration><Cname><Domain>$_oss_domain</Domain>"
    _xml="$_xml<CertificateConfiguration><CertId>$_new</CertId>$_guard"
    _xml="$_xml</CertificateConfiguration></Cname></BucketCnameConfiguration>"
    _ali_cas_oss_cname_request POST "$_xml" >/dev/null ||
      {
        _err "OSS update failed for $_oss_domain. Retaining CAS $_cas_cert_id"
        return 1
      }
    _info "Updated OSS $_oss_domain"
  done
  return 0
}

_ali_cas_oss_parse() {
  # Keep the expression compatible with both egrep and the sed fallback.
  _target=$(printf '%s\n' "$1" | _egrep_o '^[a-z0-9][a-z0-9-][a-z0-9-]*[a-z0-9]@oss-[a-z0-9-][a-z0-9-]*[.]aliyuncs[.]com:[A-Za-z0-9-][A-Za-z0-9.-]*[.][A-Za-z0-9-][A-Za-z0-9-]*$') || _target=
  _oss_bucket=${1%%@*}
  _oss_endpoint=${1#*@}
  _oss_endpoint=${_oss_endpoint%%:*}
  _oss_region=${_oss_endpoint#oss-}
  _oss_region=${_oss_region%.aliyuncs.com}
  _oss_region=${_oss_region%-internal}
  _oss_domain=${1#*:}
  case "$_oss_domain" in
  -* | *- | *..* | *.-* | *-.*) _target= ;;
  esac
  case "$_oss_region" in
  '' | -* | *-) _target= ;;
  esac
  if [ -z "$_target" ] || [ "${#_oss_bucket}" -gt 63 ]; then
    _err "Expected bucket@oss-REGION.aliyuncs.com:exact.domain"
    return 1
  fi
}

_ali_cas_oss_previous() {
  # Only a complete ListCname response may authorize a first binding with Force.
  _xml=$(tr '\r\n\t' ' ') || return 1
  _xml=$(printf '%s\n' "$_xml" | sed '
    s/^ *//;s/^<?xml [^>]*?> *//;s/ *$//;s/> *</></g
    s|<IsWildCard> *\([a-z]*\) *</IsWildCard>|<IsWildCard>\1</IsWildCard>|g
    s/^<ListCnameResult xmlns="[^"]*">/<ListCnameResult>/
  ') || return 1
  case "$_xml" in
  '<ListCnameResult>'*'</ListCnameResult>') ;;
  *) return 1 ;;
  esac

  # Strip complete leaf elements, then the two containers in the OSS schema.
  _rest=$(printf '%s\n' "$_xml" | sed '
    s|<\([A-Za-z][A-Za-z0-9_]*\)>[^<]*</\1>||g
    s|<Certificate></Certificate>||g
    s|<Cname></Cname>||g
  ') || return 1
  [ "$_rest" = '<ListCnameResult></ListCnameResult>' ] || return 1

  _domain_pattern=$(printf '%s' "$1" | sed 's/[.]/[.]/g')
  _cname=$(printf '%s\n' "$_xml" | sed 's/<Cname>/\
&/g' | grep -i "<Domain>$_domain_pattern</Domain>.*</Cname>" |
    grep -v '<IsWildCard>true</IsWildCard>') || return 1
  case "$_cname" in
  *'<Cname>'*'<Cname>'* | *'<Domain>'*'<Domain>'* | *'<IsWildCard>'*'<IsWildCard>'*) return 1 ;;
  '<Cname>'*'</Cname>'*) ;;
  *) return 1 ;;
  esac
  _cname=${_cname%%</Cname>*}
  case "$_cname" in
  *'<IsWildCard>false</IsWildCard>'*) ;;
  *'<IsWildCard>'*) return 1 ;;
  esac
  case "$_cname" in
  *'<Certificate>'*'<Certificate>'* | *'<CertId>'*'<CertId>'*) return 1 ;;
  *'<Certificate>'*'<CertId>'*'</CertId>'*'</Certificate>'*)
    _id=$(printf '%s\n' "$_cname" | sed -n 's|.*<CertId>\([^<]*\)</CertId>.*|\1|p')
    case "$_id" in
    '' | *[!a-zA-Z0-9_-]*) return 1 ;;
    esac
    printf '%s' "$_id"
    ;;
  *'<Certificate>'* | *'<CertId>'*) return 1 ;;
  esac
}

# OSS V4 derives the signing key from the date and bucket region.
_ali_cas_oss_cname_request() (
  _stamp=$(date -u +%Y%m%dT%H%M%SZ) || exit 1
  _day=${_stamp%T*}
  _scope="$_day/$_oss_region/oss/aliyun_v4_request"
  _method=$1
  _payload=$2
  _query=cname
  _ct=
  if [ "$_method" = POST ]; then
    _query='cname&comp=add'
    _ct='content-type:application/xml
'
  fi
  _raw="$_method
/$_oss_bucket/
$_query
${_ct}x-oss-content-sha256:UNSIGNED-PAYLOAD
x-oss-date:$_stamp


UNSIGNED-PAYLOAD"
  _rh=$(printf '%s' "$_raw" | _ali_cas_sha) || exit 1
  _key=$(printf 'aliyun_v4%s' "$Ali_Secret" | _ali_cas_hex)
  for _part in "$_day" "$_oss_region" oss aliyun_v4_request; do
    _key=$(printf '%s' "$_part" | _ali_cas_mac "$_key") || exit 1
  done
  _sig=$(printf 'OSS4-HMAC-SHA256\n%s\n%s\n%s' "$_stamp" "$_scope" "$_rh" | _ali_cas_mac "$_key") || exit 1
  _H1="x-oss-date: $_stamp"
  _H2="x-oss-content-sha256: UNSIGNED-PAYLOAD"
  _H3="Authorization: OSS4-HMAC-SHA256 Credential=$Ali_Key/$_scope,Signature=$_sig"
  _H4=
  _H5=
  _ali_cas_http "$_method" "https://$_oss_bucket.$_oss_endpoint/?$_query" "$_payload" application/xml
)
