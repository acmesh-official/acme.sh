#!/usr/bin/env sh

# WxPusher Simple Push. Set WXPUSHER_SPT_FILE to the absolute path of
# a private file containing one personal token. Requires jq and mktemp.
# Only the status is sent. The subject and body may contain private names.
wxpusher_send() (
  set +x
  _wx_saved="$(_readaccountconf_mutable WXPUSHER_SPT_FILE)"
  _wx_file="${WXPUSHER_SPT_FILE:-$_wx_saved}"
  case "$_wx_file" in
  /*) ;;
  *)
    _err "Set WXPUSHER_SPT_FILE to an absolute path."
    return 1
    ;;
  esac
  if [ ! -f "$_wx_file" ] || [ ! -r "$_wx_file" ]; then
    _err "Cannot read WXPUSHER_SPT_FILE."
    return 1
  fi
  if ! _exists jq; then
    _err "The WxPusher notification hook requires jq."
    return 1
  fi

  case "$3" in
  0)
    if [ -n "${_test_content:-}" ] && [ "$2" = "$_test_content" ]; then
      _wx_text="acme.sh notification test."
    else
      _wx_text="acme.sh certificate renewal succeeded."
    fi
    ;;
  1) _wx_text="acme.sh certificate renewal failed. Check the local log." ;;
  2) _wx_text="acme.sh certificate renewal skipped." ;;
  *)
    _err "Unknown acme.sh notification status."
    return 1
    ;;
  esac

  # Keep the token out of command arguments, account.conf and HTTP traces.
  _resethttp
  export ACME_HTTP_NO_REDIRECTS=1
  unset HTTPS_INSECURE SSLKEYLOGFILE
  export DEBUG=0
  umask 077
  if ! _wx_body="$(_mktemp_secure "")"; then
    _err "Cannot create a private WxPusher request file."
    return 1
  fi
  trap 'rm -f "$_wx_body"' EXIT
  trap 'exit 1' HUP INT TERM

  if ! jq -cne --rawfile spt "$_wx_file" --arg text "$_wx_text" '
    ($spt | sub("\\r?\\n\\z"; "")) as $token |
    select($token | test("\\ASPT_[A-Za-z0-9_-]{8,240}\\z")) |
    {spt: $token, content: $text, contentType: 1}
  ' >"$_wx_body" 2>/dev/null; then
    _err "Check the token in WXPUSHER_SPT_FILE."
    return 1
  fi
  # _post_file sets response and HTTP_HEADER in this subshell.
  response=""
  if ! _post_file "$_wx_body" "https://wxpusher.zjiecode.com/api/send/message/simple-push" "" POST application/json >/dev/null; then
    _err "WxPusher request failed."
    return 1
  fi
  _wx_status="$(grep '^HTTP/' "$HTTP_HEADER" | _tail_n 1 | cut -d ' ' -f 2 | tr -d '\r\n')"
  if [ "$_wx_status" != 200 ] || ! printf '%s\n' "$response" | jq -se '
    def accepted: type == "object" and .code == 1000 and (has("success") == false or .success == true);
    length == 1 and (.[0] | accepted and (.data | type == "array" and length == 1 and (.[0] | accepted)))
  ' >/dev/null 2>&1; then
    _err "WxPusher did not confirm acceptance."
    return 1
  fi

  if [ "$_wx_file" != "$_wx_saved" ]; then
    _saveaccountconf_mutable WXPUSHER_SPT_FILE "$_wx_file" || return 1
  fi
  _info "WxPusher accepted the notification."
)
