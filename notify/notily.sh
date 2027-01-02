#!/usr/bin/env sh

# Notily push notifications: https://docs.notily.app/endpoints/api
# NOTILY_API_TOKEN: API endpoint bearer token (required)
# NOTILY_RECIPIENT: receiving endpoint UUID or topic:<UUID> (required)

# Encode JSON string contents and limit by UTF-8 code points, not bytes.
# Escape every JSON control character, double quotes and backslashes.
_notily_json_string() {
  _notily_count=0
  _notily_limit="$2"
  _notily_hex=""
  _notily_last_line=""
  _notily_truncated=""
  for _notily_byte in $(printf '%s' "$1" | _hex_dump | _lower_case); do
    case "$_notily_byte" in
    [89ab][0-9a-f]) ;;
    *)
      _notily_count=$((_notily_count + 1))
      if [ "$_notily_count" -gt "$_notily_limit" ]; then
        _notily_truncated=1
        break
      fi
      ;;
    esac
    case "$_notily_byte" in
    22) _notily_hex="$_notily_hex"5c22 ;;
    5c) _notily_hex="$_notily_hex"5c5c ;;
    0a)
      _notily_last_line="$_notily_hex"
      _notily_hex="$_notily_hex"5c6e
      ;;
    0[0-9a-f] | 1[0-9a-f]) _notily_hex="$_notily_hex$(printf '%s' "\\u00$_notily_byte" | _hex_dump | tr -d ' ')" ;;
    *) _notily_hex="$_notily_hex$_notily_byte" ;;
    esac
  done
  # Prefer the last complete line; a single long line still uses the limit.
  if [ "$3" ] && [ "$_notily_truncated" ] && [ "$_notily_last_line" ]; then
    _notily_hex="$_notily_last_line"
  fi
  printf '%s' "$_notily_hex" | _h2b
}

# subject content statusCode
notily_send() (
  NOTILY_API_TOKEN="${NOTILY_API_TOKEN:-$(DEBUG=0 LOG_LEVEL=0 SYS_LOG=0 _readaccountconf_mutable NOTILY_API_TOKEN)}"
  NOTILY_RECIPIENT="${NOTILY_RECIPIENT:-$(DEBUG=0 LOG_LEVEL=0 SYS_LOG=0 _readaccountconf_mutable NOTILY_RECIPIENT)}"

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
  # The upstream config helper can log saved credentials at high verbosity.
  DEBUG=0 LOG_LEVEL=0 SYS_LOG=0 _saveaccountconf_mutable NOTILY_API_TOKEN "$NOTILY_API_TOKEN"
  DEBUG=0 LOG_LEVEL=0 SYS_LOG=0 _saveaccountconf_mutable NOTILY_RECIPIENT "$NOTILY_RECIPIENT"

  _notily_title="$(_notily_json_string "$1" 200)"
  _notily_content="$(_notily_json_string "$2" 1000 lines)"
  _notily_data="{\"to\":[\"$NOTILY_RECIPIENT\"],\"title\":\"$_notily_title\",\"content\":\"$_notily_content\"}"

  # Preserve native HTTP configuration, including proxies and user-selected
  # --insecure. The helper's level-2 body log and wire traces can expose the
  # recipient and Bearer token. Limit only this credential-bearing request
  # to safe diagnostics; the hook's final API error still uses normal logs.
  _notily_debug="$DEBUG"
  _notily_log="$LOG_LEVEL"
  _notily_syslog="$SYS_LOG"
  if [ "${DEBUG:-0}" -ge 2 ]; then
    DEBUG=1
  fi
  if [ "${LOG_LEVEL:-0}" -ge 2 ]; then
    LOG_LEVEL=1
  fi
  SYS_LOG=0
  _inithttp
  # acme.sh may have initialized diagnostic flags before calling this hook.
  # Remove only its generated trace flags in this subshell.
  _ACME_CURL="$(printf '%s' "$_ACME_CURL" | sed 's/ --trace-ascii [^ ]* / /g' | sed 's/ --trace-ascii [^ ]*$//')"
  if [ "$_ACME_WGET" ]; then
    _ACME_WGET="$(printf '%s ' "$_ACME_WGET" | sed 's/ -d / /g')"
  fi
  _H1="Authorization: Bearer $NOTILY_API_TOKEN"
  _H2=""
  _H3=""
  _H4=""
  _H5=""
  _notily_response="$(_post "$_notily_data" "https://api.notily.app/api/v1/messages" "" POST "application/json")"
  _notily_ret="$?"
  DEBUG="$_notily_debug"
  LOG_LEVEL="$_notily_log"
  SYS_LOG="$_notily_syslog"
  _notily_http="$(sed -n 's/^HTTP\/[^ ]* \([0-9][0-9][0-9]\).*$/\1/p' "$HTTP_HEADER" | _tail_n 1)"

  if [ "$_notily_ret" != "0" ]; then
    _err "Notily API request failed; delivery is not confirmed."
    return 1
  fi
  if [ "$_notily_http" != "202" ]; then
    # Only report known API codes, not arbitrary bodies or recipient details.
    _notily_code=""
    for _notily_known in invalid_token invalid_message invalid_workspace workspace_access_required invalid_recipient recipient_not_found empty_destination invalid_text title_too_long content_too_long messages_daily_limit messages_monthly_limit sender_paused sending_disabled endpoint_plan_limit internal_error rate_limited delivery_errors; do
      if _contains "$_notily_response" "\"$_notily_known\""; then
        _notily_code="$_notily_known"
        break
      fi
    done
    _err "Notily API rejected the notification (HTTP ${_notily_http:-unknown}${_notily_code:+, $_notily_code})."
    return 1
  fi
  if _contains "$_notily_response" '"delivery_errors"'; then
    _err "Notily reported partial delivery errors. Do not resend accepted recipients."
    return 1
  fi
  _info "Notily accepted the notification for delivery."
  return 0
)
