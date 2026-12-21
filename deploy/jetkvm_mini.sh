#!/usr/bin/env sh
# Deploy an ACME certificate to a JetKVM Mini using its HTTPS JSON-RPC API.
#
# API: https://github.com/jetkvm/mini/blob/main/docs/api.md
# Required: DEPLOY_JETKVM_MINI_TOKEN (Admin API token).
# Optional: DEPLOY_JETKVM_MINI_URL (default https://<certificate domain>).
# For a device with a private CA, use acme.sh's --ca-bundle or --ca-path.
# The token is saved in the domain configuration for unattended renewals.
# Protect the acme.sh configuration directory and its backups.
# Verification requires a direct TLS connection to the device (OpenSSL).
# When using a custom CA bundle, include both the existing and new trust roots.

jetkvm_mini_deploy() (
  # The core JSON encoder, HTTP helpers and config writer can log secrets
  # at higher debug levels. Keep the suppression scoped to this hook.
  # shellcheck disable=SC2034
  DEBUG=0
  # shellcheck disable=SC2034
  LOG_LEVEL=0
  # shellcheck disable=SC2034
  SYS_LOG=0

  _jkm_domain="$1"
  _jkm_key="$2"
  _jkm_cert="$3"
  _jkm_chain="$5"

  _getdeployconf DEPLOY_JETKVM_MINI_URL
  _getdeployconf DEPLOY_JETKVM_MINI_TOKEN
  DEPLOY_JETKVM_MINI_URL="${DEPLOY_JETKVM_MINI_URL:-https://$_jkm_domain}"
  DEPLOY_JETKVM_MINI_URL="${DEPLOY_JETKVM_MINI_URL%/}"

  case "$DEPLOY_JETKVM_MINI_URL" in
  https://?*) ;;
  *)
    _err "JetKVM Mini requires an HTTPS URL."
    return 1
    ;;
  esac
  case "${DEPLOY_JETKVM_MINI_URL#https://}" in
  */* | *@* | *[[:space:]]* | *\?* | *\#*)
    _err "JetKVM Mini URL must contain only an HTTPS host and optional port."
    return 1
    ;;
  esac

  case "$DEPLOY_JETKVM_MINI_TOKEN" in
  "" | *[!A-Za-z0-9._~-]*)
    _err "Set DEPLOY_JETKVM_MINI_TOKEN to a valid Admin API token."
    return 1
    ;;
  esac

  if [ ! -s "$_jkm_chain" ] || [ ! -s "$_jkm_key" ] || [ ! -s "$_jkm_cert" ]; then
    _err "JetKVM Mini certificate chain or key is missing."
    return 1
  fi
  # The firmware's maximum PEM sizes are 8192 and 4096 bytes respectively.
  if [ "$(wc -c <"$_jkm_chain")" -gt 8192 ] || [ "$(wc -c <"$_jkm_key")" -gt 4096 ]; then
    _err "JetKVM Mini certificate chain or key exceeds the firmware's PEM size limit."
    return 1
  fi

  _jkm_expected="$("${ACME_OPENSSL_BIN:-openssl}" x509 -in "$_jkm_cert" -noout -fingerprint -sha256)" || return 1

  _jkm_endpoint="${DEPLOY_JETKVM_MINI_URL#https://}"
  case "$_jkm_endpoint" in
  \[*\]) _jkm_endpoint="$_jkm_endpoint:443" ;;
  *:*) ;;
  *) _jkm_endpoint="$_jkm_endpoint:443" ;;
  esac

  _jkm_cert_json="$(_json_encode <"$_jkm_chain")" || return 1
  _jkm_key_json="$(_json_encode <"$_jkm_key")" || return 1
  if [ -z "$_jkm_cert_json" ] || [ -z "$_jkm_key_json" ]; then
    _err "JetKVM Mini failed to encode the certificate or key."
    return 1
  fi
  _jkm_body="{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"setTLSState\",\"params\":{\"state\":{\"mode\":\"custom\",\"certificate\":\"$_jkm_cert_json\",\"privateKey\":\"$_jkm_key_json\"}}}"

  # Reinitialize the standard HTTP helpers without redirects or inherited
  # debug tracing. Preserve acme.sh's proxy and TLS configuration.
  _resethttp
  # shellcheck disable=SC2034
  ACME_HTTP_NO_REDIRECTS=1
  HTTP_HEADER="$(_mktemp)" || return 1
  trap 'rm -f "$HTTP_HEADER"' 0
  _H1="Authorization: Bearer $DEPLOY_JETKVM_MINI_TOKEN"
  _H2=""
  _H3=""
  _H4=""
  _H5=""

  _info "Deploying JetKVM Mini certificate for $_jkm_domain."
  _jkm_rc=0
  _jkm_response="$(_post "$_jkm_body" "$DEPLOY_JETKVM_MINI_URL/api/rpc" "" "POST" "application/json")" || _jkm_rc=$?
  _jkm_http_code="$(grep '^HTTP/' "$HTTP_HEADER" | _tail_n 1 | cut -d ' ' -f 2 | tr -d '\r\n')"
  if [ -n "$_jkm_http_code" ] && [ "$_jkm_http_code" != "200" ]; then
    _err "JetKVM Mini setTLSState failed (HTTP $_jkm_http_code)."
    return 1
  fi
  if _contains "$_jkm_response" '"error"'; then
    _err "JetKVM Mini setTLSState failed."
    return 1
  fi

  case "$_jkm_rc" in
  0)
    # setTLSState returns JSON-RPC result:null. Require the complete object.
    _jkm_response="$(printf '%s' "$_jkm_response" | tr -d '[:space:]')"
    case "$_jkm_response" in
    '{"jsonrpc":"2.0","id":1,"result":null}' | '{"jsonrpc":"2.0","result":null,"id":1}' | \
      '{"id":1,"jsonrpc":"2.0","result":null}' | '{"id":1,"result":null,"jsonrpc":"2.0"}' | \
      '{"result":null,"jsonrpc":"2.0","id":1}' | '{"result":null,"id":1,"jsonrpc":"2.0"}') ;;
    *)
      _err "JetKVM Mini setTLSState returned an unexpected response."
      return 1
      ;;
    esac
    ;;
  28 | 52 | 56)
    _info "JetKVM Mini upload response interrupted; checking the served certificate."
    ;;
  4)
    if [ "${ACME_USE_WGET:-0}" != "1" ]; then
      _err "JetKVM Mini upload failed."
      return 1
    fi
    _info "JetKVM Mini upload response interrupted; checking the served certificate."
    ;;
  *)
    _err "JetKVM Mini upload failed."
    return 1
    ;;
  esac

  # Follow the Zyxel deploy hook's delayed check, using a verified TLS
  # connection and SHA-256 fingerprint instead of an unverified serial.
  _sleep 4
  set -- s_client -connect "$_jkm_endpoint" -servername "$_jkm_domain" -verify_hostname "$_jkm_domain" -verify_return_error
  if [ -n "$CA_PATH" ]; then
    set -- "$@" -CApath "$CA_PATH"
  elif [ -n "$CA_BUNDLE" ]; then
    set -- "$@" -CAfile "$CA_BUNDLE"
  fi
  _jkm_peer="$("${ACME_OPENSSL_BIN:-openssl}" "$@" </dev/null 2>/dev/null)" &&
    _jkm_actual="$(printf '%s\n' "$_jkm_peer" | "${ACME_OPENSSL_BIN:-openssl}" x509 -noout -fingerprint -sha256 2>/dev/null)" &&
    [ "$_jkm_actual" = "$_jkm_expected" ] || {
    _err "JetKVM Mini did not serve the expected certificate over verified TLS. Check the device before retrying."
    return 1
  }

  _savedeployconf DEPLOY_JETKVM_MINI_URL "$DEPLOY_JETKVM_MINI_URL" "base64" || return 1
  _savedeployconf DEPLOY_JETKVM_MINI_TOKEN "$DEPLOY_JETKVM_MINI_TOKEN" "base64" || return 1
  _info "JetKVM Mini certificate applied and confirmed via verified TLS."
)
