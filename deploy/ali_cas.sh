#!/usr/bin/env sh

# Upload a certificate to Alibaba Cloud CAS and optionally update OSS CNAMEs.
# Requires mktemp and curl or GNU Wget. Run: acme.sh --deploy -d example.com --deploy-hook ali_cas
# Use exact OSS CNAMEs only. Separate multiple bindings with whitespace.
# Unset restores saved targets on renewal. An explicit empty value disables OSS.
# export ALIYUN_OSS_BINDINGS="bucket@oss-cn-hangzhou.aliyuncs.com:static.example.com"
# Ali_Key and Ali_Secret are read-only. For renewals, supply both in the
# scheduler environment or account.conf, or use the overrides below.
# Optional per-domain override: Ali_CAS_Key and Ali_CAS_Secret.
# Set both overrides to empty to restore shared credentials before OSS updates.
# To replace a deleted certificate or verify changed credentials on a cache hit:
# Ali_CAS_ForceUpload=1 acme.sh --deploy -d example.com --deploy-hook ali_cas
#
# acme.sh passes domain, key, leaf certificate, CA file and full chain.
ali_cas_deploy() (
  set +x
  set -f
  export LC_ALL=C
  unset SAVED_ALIYUN_OSS_BINDINGS SAVED_Ali_CAS_Key SAVED_Ali_CAS_Secret SAVED_Ali_CAS_Certificate
  _ali_cas_run "$1" "$2" "$5"
)

_ali_cas_run() {
  _cdomain="$1"
  _ckey="$2"
  _cfullchain="$3"

  _ali_cas_credentials || return 1
  if [ -z "${ALIYUN_OSS_BINDINGS+x}" ]; then
    _getdeployconf ALIYUN_OSS_BINDINGS
  fi
  _pub=$("${ACME_OPENSSL_BIN:-openssl}" pkey -in "$_ckey" -passin pass: -pubout) || return 1
  _leaf=$("${ACME_OPENSSL_BIN:-openssl}" x509 -in "$_cfullchain" -pubkey -noout) || return 1
  [ "$_pub" = "$_leaf" ] || {
    _err "Private key mismatch"
    return 1
  }

  _ali_cas_init_http || return 1
  _ali_cas_oss_preflight || return 1
  _ali_cas_ensure_certificate || return 1
  # Persist validated targets and credentials before the first OSS write.
  _ali_cas_save_config || return 1
  _ali_cas_oss_bind
}

# Select a complete pair from one source without changing shared credentials.
_ali_cas_credentials() {
  # Keep credentials local to this subshell, including environment overrides.
  _cas_key=${Ali_Key:-}
  _cas_secret=${Ali_Secret:-}
  _override_key=${Ali_CAS_Key:-}
  _override_secret=${Ali_CAS_Secret:-}
  _override_set=${Ali_CAS_Key+x}${Ali_CAS_Secret+x}
  unset Ali_Key Ali_Secret Ali_CAS_Key Ali_CAS_Secret SAVED_Ali_Key SAVED_Ali_Secret

  _credentials_changed=
  case "$_override_set" in
  '')
    _override_key=$(_readdomainconf SAVED_Ali_CAS_Key) || return 1
    _override_secret=$(_readdomainconf SAVED_Ali_CAS_Secret) || return 1
    ;;
  xx)
    if [ "$_override_key" != "$(_readdomainconf SAVED_Ali_CAS_Key)" ] ||
      [ "$_override_secret" != "$(_readdomainconf SAVED_Ali_CAS_Secret)" ]; then
      _credentials_changed=1
    fi
    ;;
  *)
    _err "Set or clear Ali_CAS_Key and Ali_CAS_Secret together"
    return 1
    ;;
  esac

  if [ -n "$_override_key$_override_secret" ]; then
    _cas_key=$_override_key
    _cas_secret=$_override_secret
    _pair="Ali_CAS_Key and Ali_CAS_Secret"
  else
    _pair="Ali_Key and Ali_Secret"
    if [ -z "$_cas_key$_cas_secret" ]; then
      _cas_key=$(_readaccountconf_mutable Ali_Key)
      _cas_secret=$(_readaccountconf_mutable Ali_Secret)
    fi
  fi
  if [ -z "$_cas_key" ] || [ -z "$_cas_secret" ]; then
    _err "Provide both $_pair"
    return 1
  fi
  return 0
}

# Stage both credentials together so a failed second write cannot mix pairs.
_ali_cas_save_config() (
  if [ -z "$_credentials_changed" ]; then
    _ali_cas_store ALIYUN_OSS_BINDINGS "$_oss_targets"
    exit $?
  fi

  _original_conf=$DOMAIN_CONF
  _original_text=$(cat "$_original_conf") || exit 1
  DOMAIN_CONF=$(_mktemp_secure "") || exit 1
  trap 'rm -f "$DOMAIN_CONF"' EXIT
  trap 'exit 1' HUP INT TERM
  printf '%s\n' "$_original_text" >"$DOMAIN_CONF" || exit 1
  _ali_cas_store Ali_CAS_Key "$_override_key" || exit 1
  _ali_cas_store Ali_CAS_Secret "$_override_secret" || exit 1
  _ali_cas_store ALIYUN_OSS_BINDINGS "$_oss_targets" || exit 1
  _updated_text=$(cat "$DOMAIN_CONF") || exit 1
  if [ "$(cat "$_original_conf")" != "$_original_text" ] ||
    ! _write_conf "$_original_conf" "$_updated_text"; then
    _err "Could not update CAS settings. Check the domain configuration and retry."
    exit 1
  fi
)

# _setopt logs the saved line at debug level 3. Verify the actual saved value
# because _savedeployconf also clears a legacy key after the write.
_ali_cas_store() {
  if [ -n "$2" ]; then
    DEBUG=0 LOG_LEVEL=0 SYS_LOG=0 _savedeployconf "$1" "$2" || return 1
  else
    _cleardeployconf "$1" || return 1
  fi
  if [ "$(_readdomainconf "SAVED_$1")" != "$2" ]; then
    _err "Could not save $1"
    return 1
  fi
  return 0
}

# _url_encode logs its hex input at debug level 3. Restrict only this subshell.
_ali_cas_encode() (
  DEBUG=0 LOG_LEVEL=0 SYS_LOG=0 _url_encode upper-hex
)

_ali_cas_sha() {
  _digest sha256 hex | grep -E '^[a-f0-9]{64}$'
}

_ali_cas_hex() {
  _hex_dump | tr -d ' '
}

_ali_cas_mac() {
  _hmac sha256 "$1" hex | grep -E '^[a-f0-9]{64}$'
}

# Initialize once in the deploy subshell. Discard any inherited HTTP trace
# and require verified TLS without redirects for the private key upload.
_ali_cas_init_http() {
  umask 077
  _resethttp
  export ACME_HTTP_NO_REDIRECTS=1
  unset HTTPS_INSECURE
  HTTP_HEADER=$(_mktemp_secure "") || {
    _err "Cannot create secure HTTP header file"
    return 1
  }
  trap 'rm -f "$HTTP_HEADER"' EXIT
  trap 'exit 1' HUP INT TERM
  DEBUG=0 _inithttp || return 1

  # Disable client configuration only for the selected transport. curl
  # requires -q as its first option. Preserve the core-generated arguments.
  if [ "$_ACME_CURL" ] && [ "${ACME_USE_WGET:-0}" = 0 ]; then
    case "$HTTP_HEADER" in
    *[[:space:]]*)
      _err "Use a TMPDIR without spaces for curl"
      return 1
      ;;
    esac
    _cas_client=${_ACME_CURL%% *}
    case "$_cas_client" in
    curl | */curl) _ACME_CURL="$_cas_client -q ${_ACME_CURL#* } --connect-timeout 10 --max-time 60" ;;
    *)
      _err "Unexpected curl command from _inithttp"
      return 1
      ;;
    esac
  elif [ "$_ACME_WGET" ]; then
    _cas_client=wget
    _ACME_WGET="$_ACME_WGET --no-config --timeout=60 --tries=1"
  else
    _err "Missing curl or GNU Wget"
    return 1
  fi
}

_ali_cas_http() (
  # Never reuse an earlier success status if the next request fails.
  : >"$HTTP_HEADER" || exit 1
  export DEBUG=0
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
  _scope_hash=$(printf '%s' "$_cas_key/cn-hangzhou/$_cdomain/$_chain_hash" | _ali_cas_sha) || return 1
  _upload_token=$_scope_hash
  if [ "${Ali_CAS_ForceUpload:-0}" = 1 ]; then
    # Both Name and ClientToken must change for an explicit new upload.
    _upload_token=$("${ACME_OPENSSL_BIN:-openssl}" rand -hex 16) || return 1
  elif _ali_cas_cached_id; then
    # Only an authenticated OSS preflight has checked the new credentials.
    if [ -n "$_credentials_changed" ] && [ -z "$_oss_plan" ]; then
      _err "Cannot verify changed CAS credentials from cache. Retry once with Ali_CAS_ForceUpload=1."
      return 1
    fi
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
  _cert=$(_ali_cas_encode <"$_cfullchain") || exit 1
  _key=$(_ali_cas_encode <"$_ckey") || exit 1
  [ -n "$_cert" ] && [ -n "$_key" ] || exit 1
  _body=$(printf 'Name=%.33s-%.12s&ClientToken=%.32s' "$_name" "$_upload_token" "$_upload_token")
  _body="$_body&Cert=$_cert&Key=$_key"

  # ACS3 signs the form body hash. Preserve the blank lines in the canonical request.
  _hash=$(printf '%s' "$_body" | _ali_cas_sha) || exit 1
  _stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ) || exit 1
  _nonce=$("${ACME_OPENSSL_BIN:-openssl}" rand -hex 16) || exit 1
  _names='content-type;host;x-acs-action;x-acs-content-sha256;x-acs-date;x-acs-signature-nonce;x-acs-version'
  _type=application/x-www-form-urlencoded
  _raw="POST
/

content-type:$_type
host:cas.aliyuncs.com
x-acs-action:UploadUserCertificate
x-acs-content-sha256:$_hash
x-acs-date:$_stamp
x-acs-signature-nonce:$_nonce
x-acs-version:2020-04-07

$_names
$_hash"
  _rh=$(printf '%s' "$_raw" | _ali_cas_sha) || exit 1
  _sig=$(printf 'ACS3-HMAC-SHA256\n%s' "$_rh" | _ali_cas_mac "$(printf '%s' "$_cas_secret" | _ali_cas_hex)") || exit 1
  _H1="x-acs-action: UploadUserCertificate"
  _H2="x-acs-content-sha256: $_hash"
  _H3="x-acs-date: $_stamp"
  _H4="x-acs-signature-nonce: $_nonce"
  _H5="Authorization: ACS3-HMAC-SHA256 Credential=$_cas_key,SignedHeaders=$_names,Signature=$_sig"
  # _post_file has five header slots. Append only fixed headers here,
  # scoped to this upload so they cannot reach OSS.
  _extra="--header x-acs-version:2020-04-07 --header Accept:application/json"
  if [ "$_cas_client" = wget ]; then
    _ACME_WGET="$_ACME_WGET $_extra"
  else
    _ACME_CURL="$_ACME_CURL $_extra"
  fi
  _response=$(_ali_cas_http POST https://cas.aliyuncs.com/ "$_body" "$_type") || exit 1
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
      if (s !~ /^[[:space:]]*\{/) exit 1
      sub(/^[[:space:]]*\{[[:space:]]*/, "", s)
      while (match(s, /^"[^"\\]+"[[:space:]]*:[[:space:]]*("([^"\\]|\\.)*"|[0-9]+|true|false|null)/)) {
        field=substr(s,1,RLENGTH)
        s=substr(s,RLENGTH+1)
        if (field ~ /^"Code"/) exit 1
        if (field ~ /^"RequestId":"[^"]+"$/) request=1
        if (field ~ /^"CertId"/) {
          if (id!="") exit 1
          sub(/^[^:]+:[[:space:]]*/, "", field)
          if (field ~ /^"[1-9][0-9]*"$/) field=substr(field,2,length(field)-2)
          if (field !~ /^[1-9][0-9]*$/) exit 1
          id=field
        }
        if (s ~ /^[[:space:]]*}[[:space:]]*$/ && request && id!="") { print id; exit 0 }
        if (!sub(/^[[:space:]]*,[[:space:]]*/, "", s)) exit 1
      }
      exit 1
    }'
}

# Read every CNAME before uploading. Each plan entry ends in /previous-id.
_ali_cas_oss_preflight() {
  _oss_plan=
  _oss_seen=
  _oss_targets=
  _bindings=$(printf '%s' "$ALIYUN_OSS_BINDINGS" | tr '[:space:]' ' ') || return 1
  for _item in $_bindings; do
    _ali_cas_oss_parse "$_item" || return 1
    _item=$(printf "%s" "$_item" | tr "[:upper:]" "[:lower:]") || return 1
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
  printf '%s\n' "$1" | grep -Eq '^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]@oss-[a-z0-9-]+\.aliyuncs\.com:[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$' ||
    {
      _err "Expected bucket@oss-REGION.aliyuncs.com:exact.domain"
      return 1
    }
  _oss_bucket=${1%%@*}
  _oss_endpoint=${1#*@}
  _oss_endpoint=${_oss_endpoint%%:*}
  _oss_region=${_oss_endpoint#oss-}
  _oss_region=${_oss_region%.aliyuncs.com}
  _oss_region=${_oss_region%-internal}
  _oss_domain=${1#*:}
}

_ali_cas_oss_previous() {
  # Only a complete, unambiguous CNAME without Certificate permits Force.
  awk -v domain="$1" '
    BEGIN { RS="<"; FS=">" }
    function fail() { bad=1; exit 1 }
    NR==1 && $0 ~ /^[[:space:]]*$/ { next }
    !root && $1 ~ /^\?xml[[:space:]].*\?$/ { next }
    {
      if (NF!=2) fail()
      tag=$1
      if (tag ~ /^\//) {
        if (!depth || substr(tag,2)!=stack[depth]) fail()
        if (tag=="/Cname") {
          if (domains!=1) fail()
          if (tolower(name)==tolower(domain)) {
            if (++found>1 || certs!=ids || ids>1) fail()
            previous=id
          }
        }
        depth--
        next
      }
      if (!depth) {
        if (root++ || tag !~ /^ListCnameResult([[:space:]]+xmlns="[^"]+")?$/) fail()
        tag="ListCnameResult"
      }
      if (tag !~ /^[A-Za-z_][A-Za-z0-9_.-]*$/) fail()
      parent=stack[depth]
      if (tag=="Cname") {
        if (parent!="ListCnameResult") fail()
        domains=certs=ids=0
        name=id=""
      } else if (tag=="Domain") {
        if (parent!="Cname") fail()
        domains++
        name=$2
      } else if (tag=="Certificate") {
        if (parent!="Cname") fail()
        certs++
      } else if (tag=="CertId") {
        if (parent!="Certificate" || $2 !~ /^[a-zA-Z0-9_-]+$/) fail()
        ids++
        id=$2
      }
      stack[++depth]=tag
    }
    END {if (bad || depth || root!=1 || found!=1) exit 1; print previous}'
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
  _key=$(printf 'aliyun_v4%s' "$_cas_secret" | _ali_cas_hex)
  for _part in "$_day" "$_oss_region" oss aliyun_v4_request; do
    _key=$(printf '%s' "$_part" | _ali_cas_mac "$_key") || exit 1
  done
  _sig=$(printf 'OSS4-HMAC-SHA256\n%s\n%s\n%s' "$_stamp" "$_scope" "$_rh" | _ali_cas_mac "$_key") || exit 1
  _H1="x-oss-date: $_stamp"
  _H2="x-oss-content-sha256: UNSIGNED-PAYLOAD"
  _H3="Authorization: OSS4-HMAC-SHA256 Credential=$_cas_key/$_scope,Signature=$_sig"
  _H4=
  _H5=
  _ali_cas_http "$_method" "https://$_oss_bucket.$_oss_endpoint/?$_query" "$_payload" application/xml
)
