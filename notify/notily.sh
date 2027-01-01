#!/usr/bin/env sh

# Notily push notifications: https://docs.notily.app/endpoints/api
# NOTILY_API_TOKEN: API endpoint bearer token (required)
# NOTILY_RECIPIENT: receiving endpoint UUID or topic:<UUID> (required)

# Encode JSON string contents and limit by UTF-8 code points, not bytes.
# Escape every JSON control character, double quotes and backslashes.
_notily_json_string() {
  _notily_count=0
  _notily_limit="$2"
  for _notily_byte in $(printf '%s' "$1" | _hex_dump | _lower_case); do
    case "$_notily_byte" in
    [89ab][0-9a-f]) ;;
    *)
      _notily_count=$((_notily_count + 1))
      if [ "$_notily_count" -gt "$_notily_limit" ]; then
        break
      fi
      ;;
    esac
    case "$_notily_byte" in
    22) printf '%s' '5c22' ;;
    5c) printf '%s' '5c5c' ;;
    0[0-9a-f] | 1[0-9a-f]) printf '%s' "\\u00$_notily_byte" | _hex_dump | tr -d ' ' ;;
    *) printf '%s' "$_notily_byte" ;;
    esac
  done | _h2b
}

# subject content statusCode
notily_send() (
  # Do not let debug traces or account config logging reveal credentials.
  # These variables are consumed by the sourced acme.sh helpers.
  export DEBUG=0 LOG_LEVEL=0 SYS_LOG=0
  NOTILY_API_TOKEN="${NOTILY_API_TOKEN:-$(_readaccountconf_mutable NOTILY_API_TOKEN)}"
  NOTILY_RECIPIENT="${NOTILY_RECIPIENT:-$(_readaccountconf_mutable NOTILY_RECIPIENT)}"

  case "$NOTILY_API_TOKEN" in
  '' | *[!A-Za-z0-9._~+=/-]*)
    _err "Set NOTILY_API_TOKEN to a valid Notily API endpoint token."
    return 1
    ;;
  esac

  _notily_uuid="${NOTILY_RECIPIENT#topic:}"
  case "$_notily_uuid" in
  *[!0-9A-Fa-f-]*)
    _err "Set NOTILY_RECIPIENT to an endpoint UUID or topic:<UUID>."
    return 1
    ;;
  esac
  if ! printf '%s\n' "$_notily_uuid" | grep -q '^[0-9A-Fa-f]\{8\}-[0-9A-Fa-f]\{4\}-[0-9A-Fa-f]\{4\}-[0-9A-Fa-f]\{4\}-[0-9A-Fa-f]\{12\}$'; then
    _err "Set NOTILY_RECIPIENT to an endpoint UUID or topic:<UUID>."
    return 1
  fi

  if [ -z "$ACCOUNT_CONF_PATH" ]; then
    _err "Notily notification configuration requires an account configuration file."
    return 1
  fi
  _saveaccountconf_mutable NOTILY_API_TOKEN "$NOTILY_API_TOKEN"
  _saveaccountconf_mutable NOTILY_RECIPIENT "$NOTILY_RECIPIENT"

  _notily_title="$(_notily_json_string "$1" 200)"
  _notily_content="$(_notily_json_string "$2" 1000)"
  _notily_data="{\"to\":[\"$NOTILY_RECIPIENT\"],\"title\":\"$_notily_title\",\"content\":\"$_notily_content\"}"

  # Reinitialize HTTP settings for this request only; require TLS validation,
  # disable redirects and avoid retrying a possibly accepted notification.
  export HTTPS_INSECURE="" ACME_HTTP_NO_REDIRECTS=1
  __HTTP_INITIALIZED=""
  _ACME_CURL=""
  _ACME_WGET=""
  HTTP_HEADER="$(_mktemp)"
  if [ -z "$HTTP_HEADER" ]; then
    _err "Cannot allocate Notily HTTP response headers."
    return 1
  fi
  trap 'rm -f "$HTTP_HEADER"' EXIT
  _inithttp
  if [ "$_ACME_CURL" ]; then
    _ACME_CURL="curl -q ${_ACME_CURL#curl } --retry 0 --connect-timeout 10 --max-time 30"
  fi
  if [ "$_ACME_WGET" ]; then
    _ACME_WGET="$_ACME_WGET --tries=1 --timeout=30"
  fi
  _H1="Authorization: Bearer $NOTILY_API_TOKEN"
  _H2=""
  _H3=""
  _H4=""
  _H5=""
  _notily_response="$(_post "$_notily_data" "https://api.notily.app/api/v1/messages" "" POST "application/json")"
  _notily_ret="$?"
  _notily_http="$(sed -n 's/^HTTP\/[^ ]* \([0-9][0-9][0-9]\).*$/\1/p' "$HTTP_HEADER" | _tail_n 1)"

  if [ "$_notily_ret" != "0" ]; then
    _err "Notily API request failed; delivery is not confirmed."
    return 1
  fi
  if [ "$_notily_http" != "202" ]; then
    _err "Notily API rejected the notification (HTTP ${_notily_http:-unknown})."
    return 1
  fi
  # The API places its overall status before the per-recipient results.
  _notily_status="$(printf '%s' "$_notily_response" | tr -d '\r\n' | sed 's/"to"[[:space:]]*:.*//' | _egrep_o '"status"[[:space:]]*:[[:space:]]*"[^"]*"' | _head_n 1 | sed 's/^.*:[[:space:]]*"\([^"]*\)"$/\1/')"
  case "$_notily_status" in
  accepted)
    _info "Notily accepted the notification for delivery."
    return 0
    ;;
  delivery_errors)
    _err "Notily reported partial delivery errors. Do not resend accepted recipients."
    ;;
  *)
    _err "Notily returned an unexpected notification status."
    ;;
  esac
  return 1
)
