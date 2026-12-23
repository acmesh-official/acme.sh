#!/usr/bin/env sh

#Support WhatsApp Business messages through ArabyBot
#https://arabybot.com/guides/whatsapp-send-api-reference?lang=en

#ARABYBOT_API_KEY="abk_xxxx"
#ARABYBOT_TO="201012345678"
#ARABYBOT_TEMPLATE="server_alert"
#ARABYBOT_LANGUAGE="en"

# WhatsApp delivers a business message at any hour only with an approved template.
# The template's body has two variables: {{1}} is the subject and {{2}} is the text.

arabybot_send() {
  _subject="$1"
  _content="$2"
  _statusCode="$3" #0: success, 1: error 2($RENEW_SKIP): skipped
  _debug "_statusCode" "$_statusCode"

  ARABYBOT_API_KEY="${ARABYBOT_API_KEY:-$(_readaccountconf_mutable ARABYBOT_API_KEY)}"
  if [ -z "$ARABYBOT_API_KEY" ]; then
    ARABYBOT_API_KEY=""
    _err "You didn't specify an ArabyBot send key ARABYBOT_API_KEY yet."
    _err "You can create one under Developer tools in your ArabyBot account."
    return 1
  fi
  _saveaccountconf_mutable ARABYBOT_API_KEY "$ARABYBOT_API_KEY"

  ARABYBOT_TO="${ARABYBOT_TO:-$(_readaccountconf_mutable ARABYBOT_TO)}"
  if [ -z "$ARABYBOT_TO" ]; then
    ARABYBOT_TO=""
    _err "You didn't specify the phone number to notify ARABYBOT_TO yet."
    return 1
  fi
  _saveaccountconf_mutable ARABYBOT_TO "$ARABYBOT_TO"

  ARABYBOT_TEMPLATE="${ARABYBOT_TEMPLATE:-$(_readaccountconf_mutable ARABYBOT_TEMPLATE)}"
  if [ -z "$ARABYBOT_TEMPLATE" ]; then
    ARABYBOT_TEMPLATE=""
    _err "You didn't specify the name of your approved template ARABYBOT_TEMPLATE yet."
    return 1
  fi
  _saveaccountconf_mutable ARABYBOT_TEMPLATE "$ARABYBOT_TEMPLATE"

  ARABYBOT_LANGUAGE="${ARABYBOT_LANGUAGE:-$(_readaccountconf_mutable ARABYBOT_LANGUAGE)}"
  if [ "$ARABYBOT_LANGUAGE" ]; then
    _saveaccountconf_mutable ARABYBOT_LANGUAGE "$ARABYBOT_LANGUAGE"
  fi

  _data="{\"to\": \"$ARABYBOT_TO\", \"template\": \"$ARABYBOT_TEMPLATE\", "
  if [ "$ARABYBOT_LANGUAGE" ]; then
    _data="$_data\"language\": \"$ARABYBOT_LANGUAGE\", "
  fi
  _data="$_data\"variables\": [\"$(_arabybot_value "$_subject" 200)\", \"$(_arabybot_value "$_content" 700)\"]}"

  export _H1="Authorization: Bearer $ARABYBOT_API_KEY"
  export _H2="Content-Type: application/json"
  export _H3="Accept: application/json"

  response="$(_post "$_data" "https://app.arabybot.com/api/v1/messages/template")"
  if _contains "$(printf "%s" "$response" | tr -d ' ')" "\"success\":true"; then
    _info "arabybot send success."
    return 0
  fi
  _err "arabybot send error."
  _err "$response"
  return 1
}

# A template variable is a single line without tabs, and it cannot be empty.
#text max_length
_arabybot_value() {
  _value="$(printf "%s" "$1" | tr '\r\n\t\134' '   /')"
  _value="$(printf "%s\n" "$_value" | sed 's/  */ /g;s/^ //;s/ $//')"
  if [ "${#_value}" -gt "$2" ]; then
    # cut may count bytes and stop inside a character, so go back to the last space
    _value="$(printf "%s\n" "$_value" | cut -c "1-$2")"
    _value="${_value% *}"
  fi
  _value="$(printf "%s\n" "$_value" | _json_encode)"
  _value="${_value%\\n}"
  printf "%s" "${_value:--}"
}
