#!/usr/bin/env sh
# shellcheck disable=SC2034,SC2154

# Deploy a certificate to Alibaba Cloud VOD (Video on Demand).
# Credentials are shared with dns_ali and the Alibaba Cloud deploy hooks.
# export Ali_Key="ALIACCESSKEY"
# export Ali_Secret="ALISECRETKEY"
#
# Defaults to the certificate's main domain. For wildcard or multi-domain
# certificates, list the VOD acceleration domains separated by spaces.
# export DEPLOY_ALI_VOD_DOMAIN="vod1.example.com vod2.example.com"

# As in ali_cdn, build the encoded query in ASCII order before signing.
_ali_vod_request() {
  _vod_nonce="$(_ali_nonce)" || return 1
  query="AccessKeyId=$Ali_Key&Action=$1"
  if [ "$1" = SetVodDomainSSLCertificate ]; then
    # A unique name avoids collisions on renewal and multi-domain uploads.
    query="$query&CertName=acme-sh-$_vod_nonce&CertType=upload"
    query="$query&DomainName=$_vod_domain&Format=JSON"
    query="$query&SSLPri=$_key&SSLProtocol=on&SSLPub=$_cert"
  else
    query="$query&DomainName=$_vod_domain&Format=JSON"
  fi
  query="$query&SignatureMethod=HMAC-SHA1&SignatureNonce=$_vod_nonce"
  query="$query&SignatureVersion=1.0&Timestamp=$(_ali_timestamp)&Version=2017-03-21"

  # Keep the VOD signature in the POST body, unlike the CDN hook.
  _vod_sts="POST&%2F&$(printf "%s" "$query" | _ali_urlencode_upper)"
  signature="$(printf "%s" "$_vod_sts" |
    _hmac sha1 "$(printf "%s" "$Ali_Secret&" | _hex_dump | tr -d " ")" |
    _base64)"
  [ "$signature" ] || return 1
  signature="$(printf "%s" "$signature" | _ali_urlencode_upper)"
  printf "%s" "$query&Signature=$signature" >"$_vod_body" || return 1
  if ! _post_file "$_vod_body" "$endpoint" >/dev/null; then
    _err "VOD $1 request failed for $domain"
    return 1
  fi
  : >"$_vod_body"

  _code="$(grep '^HTTP' "$HTTP_HEADER" | _tail_n 1 | cut -d ' ' -f 2 | tr -d '\r\n')"
  response="$(printf "%s\n" "$response" | _normalizeJson)"
  if [ "$_code" != 200 ] || _contains "$response" '"Code":' || ! _contains "$response" '"RequestId":"[^"][^"]*"'; then
    _vod_error="$(printf "%s\n" "$response" | _egrep_o '"Code":"[^"]*"' | cut -d '"' -f 4)"
    _err "VOD $1 failed for $domain (HTTP $_code, ${_vod_error:-invalid response})"
    return 1
  fi
}

ali_vod_deploy() (
  _cdomain="$1"
  _ckey="$2"
  _cfullchain="$5"

  # Keep private key bytes out of _url_encode debug output and HTTP traces.
  _resethttp
  ACME_HTTP_NO_REDIRECTS=1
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

  _getdeployconf DEPLOY_ALI_VOD_DOMAIN
  if [ "$DEPLOY_ALI_VOD_DOMAIN" ]; then
    _savedeployconf DEPLOY_ALI_VOD_DOMAIN "$DEPLOY_ALI_VOD_DOMAIN" || return 1
  else
    DEPLOY_ALI_VOD_DOMAIN="$_cdomain"
  fi

  # Both VOD certificate APIs are available only in Shanghai.
  endpoint="https://vod.cn-shanghai.aliyuncs.com/"

  if ! _end="$(_enddate "$_cfullchain")" || ! _endtime="$(_ssldate2time "$_end")" || ! _expires="$(_time2str "$_endtime")"; then
    _err "Cannot determine certificate expiry from $_cfullchain"
    return 1
  fi
  _cert="$(_ali_urlencode_upper <"$_cfullchain")" || return 1
  _key="$(_ali_urlencode_upper <"$_ckey")" || return 1
  if [ -z "$_cert" ] || [ -z "$_key" ]; then
    _err "Missing VOD certificate or private key"
    return 1
  fi

  # _post_file keeps SSLPri out of the HTTP client's command line and log.
  if ! _vod_body="$(_mktemp_secure "")"; then
    _err "Cannot create a secure temporary file for VOD"
    return 1
  fi
  trap 'rm -f "$_vod_body"' EXIT
  trap 'exit 1' HUP INT TERM

  set -f
  for domain in $DEPLOY_ALI_VOD_DOMAIN; do
    _info "Deploying certificate to VOD domain: $domain"
    _vod_domain="$(printf "%s" "$domain" | _ali_urlencode_upper)"
    _ali_vod_request SetVodDomainSSLCertificate || return 1

    # HTTPS can already be on for the previous certificate during renewal.
    for _attempt in 1 2 3; do
      _ali_vod_request DescribeVodDomainCertificateInfo || return 1
      if printf "%s\n" "$response" | tr '{' '\n' |
        grep '"ServerCertificateStatus":"on"' |
        grep "\"CertExpireTime\":\"$_expires\"" >/dev/null; then
        break
      fi
      if [ "$_attempt" = 3 ]; then
        _err "VOD certificate for $domain is not active with the expected expiry $_expires"
        return 1
      fi
      _sleep 2
    done
    _info "VOD certificate deployed: $domain"
  done
)
