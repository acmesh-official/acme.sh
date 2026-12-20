#!/usr/bin/env sh
# Deploy an ACME certificate to a JetKVM Mini using its authenticated HTTPS API.
#
# API: https://github.com/jetkvm/mini/blob/main/docs/api.md
#
# Required: curl >= 7.88.0 with %{certs} support, jq, openssl.
# DEPLOY_JETKVM_MINI_AUTH_FILE containing just
# "Authorization: Bearer <Admin token>" (permissions 0600).
# Optional: DEPLOY_JETKVM_MINI_URL (default https://<certificate domain>),
# DEPLOY_JETKVM_MINI_CA_FILE for a dedicated trust bundle.
# First deployment only: DEPLOY_JETKVM_MINI_BOOTSTRAP_URL and
# DEPLOY_JETKVM_MINI_BOOTSTRAP_CA_FILE for the existing verified certificate.
# Bootstrap settings are never saved. Subsequent renewals use the normal URL.
#
# Example (ECC certificate, already trusted HTTPS endpoint):
#   export DEPLOY_JETKVM_MINI_AUTH_FILE=/secure/path/jetkvm-auth.header
#   acme.sh --deploy --ecc -d kvm.example.com --deploy-hook jetkvm_mini
# Only the authorization file path, not its contents, is saved for renewals.

_jkm_rpc() {
  _jkm_rpc_url="$1"
  _jkm_rpc_ca="$2"
  # The JSON body arrives on stdin; the token is read directly from its file.
  # Disable curlrc and redirects; never send credentials over HTTP.
  set -- -q -fsS --globoff --proto '=https' --noproxy '*' --connect-timeout 5 --max-time 15 \
    --header "@$DEPLOY_JETKVM_MINI_AUTH_FILE" --header 'Content-Type: application/json' --data-binary @-
  if [ -n "$_jkm_rpc_ca" ]; then
    set -- "$@" --cacert "$_jkm_rpc_ca"
  fi
  curl "$@" "$_jkm_rpc_url/api/rpc"
}

# Read the actual peer certificate from a fresh, verified HTTPS connection.
# This works on firmware versions that omit getTLSState's applied field.
_jkm_peer_fingerprint() {
  _jkm_peer_url="$1"
  _jkm_peer_ca="$2"
  set -- -q -fsS --globoff --proto '=https' --noproxy '*' --connect-timeout 5 --max-time 15 \
    --output /dev/null --write-out '%{certs}'
  if [ -n "$_jkm_peer_ca" ]; then
    set -- "$@" --cacert "$_jkm_peer_ca"
  fi
  _jkm_peer_certs="$(curl "$@" "$_jkm_peer_url/device/status")" || return 1
  # curl prefixes the first PEM line with "Cert:". openssl x509 reads
  # the first (leaf) certificate from the presented chain.
  printf '%s\n' "$_jkm_peer_certs" |
    sed -n '/BEGIN CERTIFICATE/,/END CERTIFICATE/p' |
    sed 's/^Cert://' |
    openssl x509 -noout -fingerprint -sha256
}

jetkvm_mini_deploy() {
  _jkm_domain="$1"
  _jkm_key="$2"
  _jkm_cert="$3"
  _jkm_chain="$5"

  for _jkm_cmd in curl jq openssl; do
    if ! command -v "$_jkm_cmd" >/dev/null 2>&1; then
      _err "JetKVM Mini deploy requires $_jkm_cmd."
      return 1
    fi
  done

  _getdeployconf DEPLOY_JETKVM_MINI_URL
  _getdeployconf DEPLOY_JETKVM_MINI_AUTH_FILE
  _getdeployconf DEPLOY_JETKVM_MINI_CA_FILE
  DEPLOY_JETKVM_MINI_URL="${DEPLOY_JETKVM_MINI_URL:-https://$_jkm_domain}"
  DEPLOY_JETKVM_MINI_URL="${DEPLOY_JETKVM_MINI_URL%/}"

  case "$DEPLOY_JETKVM_MINI_URL" in
    https://*) ;;
    *)
      _err "JetKVM Mini requires an HTTPS URL."
      return 1
      ;;
  esac

  if [ ! -f "$DEPLOY_JETKVM_MINI_AUTH_FILE" ] || [ ! -r "$DEPLOY_JETKVM_MINI_AUTH_FILE" ] ||
    ! awk 'NR != 1 || $0 !~ /^Authorization: Bearer [A-Za-z0-9._~-]+$/ { bad = 1 } END { exit (bad || NR != 1) }' "$DEPLOY_JETKVM_MINI_AUTH_FILE"; then
    _err "Set DEPLOY_JETKVM_MINI_AUTH_FILE to a protected file containing one Bearer authorization header."
    return 1
  fi
  if [ -n "$DEPLOY_JETKVM_MINI_CA_FILE" ] && [ ! -r "$DEPLOY_JETKVM_MINI_CA_FILE" ]; then
    _err "JetKVM Mini CA bundle is not readable."
    return 1
  fi

  _jkm_upload_url="$DEPLOY_JETKVM_MINI_URL"
  _jkm_upload_ca="$DEPLOY_JETKVM_MINI_CA_FILE"
  if [ -n "$DEPLOY_JETKVM_MINI_BOOTSTRAP_URL" ] || [ -n "$DEPLOY_JETKVM_MINI_BOOTSTRAP_CA_FILE" ]; then
    case "$DEPLOY_JETKVM_MINI_BOOTSTRAP_URL" in
      https://*) ;;
      *)
        _err "JetKVM Mini bootstrap requires an HTTPS URL."
        return 1
        ;;
    esac
    if [ ! -r "$DEPLOY_JETKVM_MINI_BOOTSTRAP_CA_FILE" ]; then
      _err "JetKVM Mini bootstrap requires the existing trusted certificate or CA."
      return 1
    fi
    _jkm_upload_url="${DEPLOY_JETKVM_MINI_BOOTSTRAP_URL%/}"
    _jkm_upload_ca="$DEPLOY_JETKVM_MINI_BOOTSTRAP_CA_FILE"
  fi

  if [ ! -s "$_jkm_chain" ] || [ ! -s "$_jkm_key" ] || [ ! -s "$_jkm_cert" ]; then
    _err "JetKVM Mini certificate or key file is missing."
    return 1
  fi
  # The firmware's maximum PEM sizes are 8192 and 4096 bytes respectively.
  if [ "$(wc -c < "$_jkm_chain")" -gt 8192 ] || [ "$(wc -c < "$_jkm_key")" -gt 4096 ]; then
    _err "JetKVM Mini certificate chain or key exceeds the firmware's PEM size limit."
    return 1
  fi
  _jkm_expected="$(openssl x509 -in "$_jkm_cert" -noout -fingerprint -sha256)" || return 1

  # Check that this curl build can extract the verified peer certificate
  # before changing the device. Never fall back to unverified TLS.
  if ! _jkm_peer_fingerprint "$_jkm_upload_url" "$_jkm_upload_ca" >/dev/null; then
    _err "JetKVM Mini HTTPS preflight failed. Check trust and curl %{certs} support (curl >= 7.88.0)."
    return 1
  fi

  _info "Deploying JetKVM Mini certificate for $_jkm_domain..."
  # Do not use the core HTTP/debug helpers here: they can log the private key.
  _jkm_payload="$(jq -cn --rawfile certificate "$_jkm_chain" --rawfile privateKey "$_jkm_key" \
    '{jsonrpc:"2.0",id:1,method:"setTLSState",params:{state:{mode:"custom",certificate:$certificate,privateKey:$privateKey}}}')" || return 1
  _jkm_rc=0
  _jkm_response="$(printf '%s' "$_jkm_payload" | _jkm_rpc "$_jkm_upload_url" "$_jkm_upload_ca")" || _jkm_rc=$?
  unset _jkm_payload
  case "$_jkm_rc" in
    0)
      if ! printf '%s' "$_jkm_response" |
        jq -e '.jsonrpc == "2.0" and .id == 1 and .result == null and has("result") and (has("error") | not)' >/dev/null 2>&1; then
        _err "JetKVM Mini setTLSState rejected the request or returned an invalid response."
        return 1
      fi
      ;;
    28 | 52 | 56)
      # The listener may restart before curl receives the response. Do not
      # upload again; confirm the served certificate over verified HTTPS instead.
      _info "JetKVM Mini upload response interrupted; checking served certificate."
      ;;
    *)
      _err "JetKVM Mini setTLSState failed (curl exit $_jkm_rc)."
      return 1
      ;;
  esac

  # setTLSState applies asynchronously and may restart the HTTPS listener.
  # Poll through the final URL and normal trust bundle, not bootstrap trust.
  _jkm_attempt=0
  while [ "$_jkm_attempt" -lt 15 ]; do
    if _jkm_actual="$(_jkm_peer_fingerprint "$DEPLOY_JETKVM_MINI_URL" "$DEPLOY_JETKVM_MINI_CA_FILE" 2>/dev/null)" &&
      [ "$_jkm_actual" = "$_jkm_expected" ]; then
      _savedeployconf DEPLOY_JETKVM_MINI_URL "$DEPLOY_JETKVM_MINI_URL" "base64"
      _savedeployconf DEPLOY_JETKVM_MINI_AUTH_FILE "$DEPLOY_JETKVM_MINI_AUTH_FILE" "base64"
      _savedeployconf DEPLOY_JETKVM_MINI_CA_FILE "$DEPLOY_JETKVM_MINI_CA_FILE" "base64"
      _info "JetKVM Mini certificate applied and confirmed via verified HTTPS."
      return 0
    fi
    _jkm_attempt=$((_jkm_attempt + 1))
    sleep 2
  done
  _err "JetKVM Mini did not serve the expected certificate over verified HTTPS. Check the device UI before retrying."
  return 1
}
