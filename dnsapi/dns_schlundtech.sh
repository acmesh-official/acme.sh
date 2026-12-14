#!/usr/bin/env sh
# shellcheck disable=SC2034
dns_schlundtech_info='SchlundTech.de
Site: SchlundTech.de
Docs: github.com/acmesh-official/acme.sh/wiki/dnsapi2#dns_schlundtech
Options:
 SCHLUNDTECH_API_KEY API key (User management > API). Optional. Use instead of username and password. Needs zone read and update permissions.
 SCHLUNDTECH_USER Username. Not needed with SCHLUNDTECH_API_KEY.
 SCHLUNDTECH_PASSWORD Password. Not needed with SCHLUNDTECH_API_KEY.
 SCHLUNDTECH_TOTP_SECRET Base32 TOTP shared secret. Optional. Required only if the account has 2FA enabled and no API key is used.
Issues: github.com/acmesh-official/acme.sh/issues/2246
Author: @mod242
'

SCHLUNDTECH_API="https://gateway.schlundtech.de"

# Arguments:
#   txtdomain
#   txt
dns_schlundtech_add() {
  fulldomain="$1"
  txtvalue="$2"

  if ! _schlundtech_load_credentials; then
    return 1
  fi

  if [ -n "$SCHLUNDTECH_API_KEY" ]; then
    _saveaccountconf_mutable SCHLUNDTECH_API_KEY "$SCHLUNDTECH_API_KEY"
  else
    _saveaccountconf_mutable SCHLUNDTECH_USER "$SCHLUNDTECH_USER"
    _saveaccountconf_mutable SCHLUNDTECH_PASSWORD "$SCHLUNDTECH_PASSWORD"
    if [ -n "$SCHLUNDTECH_TOTP_SECRET" ]; then
      _saveaccountconf_mutable SCHLUNDTECH_TOTP_SECRET "$SCHLUNDTECH_TOTP_SECRET"
    fi
  fi

  _debug "First detect the root zone"

  if ! _get_autodns_zone "$fulldomain"; then
    _err "invalid domain"
    return 1
  fi

  _debug _sub_domain "$_sub_domain"
  _debug _zone "$_zone"
  _debug _system_ns "$_system_ns"

  _info "Adding TXT record"

  autodns_response="$(_autodns_zone_update "$_zone" "$_sub_domain" "$txtvalue" "$_system_ns")"

  if [ "$?" -eq "0" ]; then
    _info "Added, OK"
    return 0
  fi

  return 1
}

# Arguments:
#   txtdomain
#   txt
dns_schlundtech_rm() {
  fulldomain="$1"
  txtvalue="$2"

  if ! _schlundtech_load_credentials; then
    return 1
  fi

  _debug "First detect the root zone"

  if ! _get_autodns_zone "$fulldomain"; then
    _err "zone not found"
    return 1
  fi

  _debug _sub_domain "$_sub_domain"
  _debug _zone "$_zone"
  _debug _system_ns "$_system_ns"

  _info "Delete TXT record"

  autodns_response="$(_autodns_zone_cleanup "$_zone" "$_sub_domain" "$txtvalue" "$_system_ns")"

  if [ "$?" -eq "0" ]; then
    _info "Deleted, OK"
    return 0
  fi

  return 1
}

####################  Private functions below ##################################

# Reads SCHLUNDTECH_API_KEY or SCHLUNDTECH_USER, SCHLUNDTECH_PASSWORD and the
# optional SCHLUNDTECH_TOTP_SECRET from the environment or the account config
# and validates them. The two ways of authentication are exclusive: either the
# API key or the username with password and optional TOTP secret.
_schlundtech_load_credentials() {
  SCHLUNDTECH_API_KEY="${SCHLUNDTECH_API_KEY:-$(_readaccountconf_mutable SCHLUNDTECH_API_KEY)}"
  SCHLUNDTECH_USER="${SCHLUNDTECH_USER:-$(_readaccountconf_mutable SCHLUNDTECH_USER)}"
  SCHLUNDTECH_PASSWORD="${SCHLUNDTECH_PASSWORD:-$(_readaccountconf_mutable SCHLUNDTECH_PASSWORD)}"
  SCHLUNDTECH_TOTP_SECRET="${SCHLUNDTECH_TOTP_SECRET:-$(_readaccountconf_mutable SCHLUNDTECH_TOTP_SECRET)}"

  if [ -n "$SCHLUNDTECH_API_KEY" ]; then
    if [ -n "$SCHLUNDTECH_USER" ] || [ -n "$SCHLUNDTECH_PASSWORD" ] || [ -n "$SCHLUNDTECH_TOTP_SECRET" ]; then
      _err "Set either SCHLUNDTECH_API_KEY or SCHLUNDTECH_USER with SCHLUNDTECH_PASSWORD, not both. Unset the one you do not want, it may also still sit in the account config."
      return 1
    fi
    _debug "Using the schlundtech API key"
    return 0
  fi

  if [ -z "$SCHLUNDTECH_USER" ] || [ -z "$SCHLUNDTECH_PASSWORD" ]; then
    _err "You didn't specify schlundtech API key or user and password."
    return 1
  fi

  if [ -n "$SCHLUNDTECH_TOTP_SECRET" ]; then
    if ! _schlundtech_gen_token; then
      return 1
    fi
  fi

  return 0
}

# Escapes the XML special characters (& < > ' ") from stdin. The newline in the
# printf calls below matters: /usr/bin/sed on Oracle Solaris drops a last line
# without a trailing newline, which emptied the credentials there.
_schlundtech_xml_encode() {
  sed "s/&/\&amp;/g;s/</\&lt;/g;s/>/\&gt;/g;s/'/\&apos;/g;s/\"/\&quot;/g"
}

# Decodes a base32 secret (RFC 4648 alphabet) into hex, for _hmac.
_schlundtech_b32_decode() {
  _b32_chars="ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
  _b32="$(printf "%s" "$1" | _upper_case | tr -d " =\r\n\t")"
  _b32_acc=0
  _b32_bits=0
  _b32_hex=""
  while [ -n "$_b32" ]; do
    _b32_c="${_b32%"${_b32#?}"}"
    _b32="${_b32#?}"
    _b32_rest="${_b32_chars#*"$_b32_c"}"
    _b32_v=$((${#_b32_chars} - ${#_b32_rest} - 1))
    if [ "$_b32_v" -lt 0 ]; then
      _err "SCHLUNDTECH_TOTP_SECRET is not a base32 secret."
      return 1
    fi
    _b32_acc=$((_b32_acc * 32 + _b32_v))
    _b32_bits=$((_b32_bits + 5))
    while [ "$_b32_bits" -ge 8 ]; do
      _b32_bits=$((_b32_bits - 8))
      _b32_hex="$_b32_hex$(printf "%02x" "$(((_b32_acc >> _b32_bits) & 255))")"
      _b32_acc=$((_b32_acc & ((1 << _b32_bits) - 1)))
    done
  done
  printf "%s" "$_b32_hex"
}

# Prints a TOTP code (RFC 6238, SHA1, 6 digits) for SCHLUNDTECH_TOTP_SECRET,
# computed from _hmac, for systems without oathtool.
_schlundtech_totp_shell() {
  _totp_key="$(_schlundtech_b32_decode "$SCHLUNDTECH_TOTP_SECRET")" || return 1
  if [ -z "$_totp_key" ]; then
    _err "Failed to decode SCHLUNDTECH_TOTP_SECRET."
    return 1
  fi
  _totp_counter="$(printf "%016x" "$(_math "$(_time)" / 30)")"
  _totp_mac="$(printf "%s" "$_totp_counter" | _h2b | _hmac sha1 "$_totp_key" 1)"
  if [ -z "$_totp_mac" ]; then
    _err "Failed to compute a TOTP code from SCHLUNDTECH_TOTP_SECRET."
    return 1
  fi
  # Dynamic truncation: the low nibble of the last byte selects the 4 byte block.
  _totp_off=$((0x$(printf "%s" "$_totp_mac" | cut -c40)))
  _totp_bin="$(printf "%s" "$_totp_mac" | cut -c$((_totp_off * 2 + 1))-$((_totp_off * 2 + 8)))"
  # Clear the top bit, so that the value stays below 2^31 on 32 bit shells.
  _totp_first="${_totp_bin%"${_totp_bin#?}"}"
  _totp_bin="$(printf "%x%s" "$((0x$_totp_first & 7))" "${_totp_bin#?}")"
  printf "%06d" "$((0x$_totp_bin % 1000000))"
}

# Mints a fresh TOTP code for accounts with two-factor authentication into
# _schlundtech_token. Returns 0 with an empty token when no secret is set.
# oathtool is used when present, the code is computed here otherwise.
_schlundtech_gen_token() {
  _schlundtech_token=""
  if [ -z "$SCHLUNDTECH_TOTP_SECRET" ]; then
    return 0
  fi
  if _exists oathtool; then
    _schlundtech_token="$(oathtool --base32 --totp "$SCHLUNDTECH_TOTP_SECRET" 2>/dev/null)"
  else
    _schlundtech_token="$(_schlundtech_totp_shell)" || return 1
  fi
  if [ -z "$_schlundtech_token" ]; then
    _err "Failed to generate a TOTP code from SCHLUNDTECH_TOTP_SECRET."
    return 1
  fi
  return 0
}

# Arguments:
#   fulldomain
# Returns:
#   _sub_domain=_acme-challenge.www
#   _zone=domain.com
#   _system_ns
_get_autodns_zone() {
  domain="$1"

  i=2
  p=1

  while true; do
    h=$(printf "%s" "$domain" | cut -d . -f "$i"-100)
    _debug h "$h"

    if [ -z "$h" ]; then
      # not valid
      return 1
    fi

    autodns_response="$(_autodns_zone_inquire "$h")"

    if [ "$?" -ne "0" ]; then
      _err "invalid domain"
      return 1
    fi

    if _contains "$autodns_response" "<summary>1</summary>" >/dev/null; then
      _zone="$(echo "$autodns_response" | _egrep_o '<name>[^<]*</name>' | cut -d '>' -f 2 | cut -d '<' -f 1)"
      _system_ns="$(echo "$autodns_response" | _egrep_o '<system_ns>[^<]*</system_ns>' | cut -d '>' -f 2 | cut -d '<' -f 1)"
      _sub_domain=$(printf "%s" "$domain" | cut -d . -f 1-"$p")
      return 0
    fi

    p=$i
    i=$(_math "$i" + 1)
  done

  return 1
}

# Prints the auth block, or nothing when the API key is used.
_build_request_auth_xml() {
  if [ -n "$SCHLUNDTECH_API_KEY" ]; then
    # The key travels as HTTP header, the request carries no auth block.
    return 0
  fi

  if ! _schlundtech_gen_token; then
    return 1
  fi

  _schlundtech_token_xml=""
  if [ -n "$_schlundtech_token" ]; then
    _schlundtech_token_xml="
    <token>$_schlundtech_token</token>"
  fi

  printf "<auth>
    <user>%s</user>
    <password>%s</password>
    <context>10</context>%s
  </auth>" "$(printf "%s\n" "$SCHLUNDTECH_USER" | _schlundtech_xml_encode)" "$(printf "%s\n" "$SCHLUNDTECH_PASSWORD" | _schlundtech_xml_encode)" "$_schlundtech_token_xml"
}

# Arguments:
# zone
_build_zone_inquire_xml() {
  _schlundtech_auth_xml="$(_build_request_auth_xml)" || return 1
  printf "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
  <request>
    %s
    <task>
      <code>0205</code>
      <view>
        <children>1</children>
        <limit>1</limit>
      </view>
      <where>
        <key>name</key>
        <operator>eq</operator>
        <value>%s</value>
      </where>
    </task>
  </request>" "$_schlundtech_auth_xml" "$1"
}

# Arguments:
# zone
# subdomain
# txtvalue
# system_ns
_build_zone_update_xml() {
  _schlundtech_auth_xml="$(_build_request_auth_xml)" || return 1
  printf "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
  <request>
    %s
    <task>
      <code>0202001</code>
      <default>
        <rr_add>
          <name>%s</name>
          <ttl>600</ttl>
          <type>TXT</type>
          <value>%s</value>
        </rr_add>
      </default>
      <zone>
        <name>%s</name>
        <system_ns>%s</system_ns>
      </zone>
    </task>
  </request>" "$_schlundtech_auth_xml" "$2" "$3" "$1" "$4"
}

# Arguments:
# zone
_autodns_zone_inquire() {
  request_data="$(_build_zone_inquire_xml "$1")" || return 1
  autodns_response="$(_autodns_api_call "$request_data")"
  ret="$?"

  printf "%s" "$autodns_response"
  return "$ret"
}

# Arguments:
# zone
# subdomain
# txtvalue
# system_ns
_autodns_zone_update() {
  request_data="$(_build_zone_update_xml "$1" "$2" "$3" "$4")" || return 1
  autodns_response="$(_autodns_api_call "$request_data")"
  ret="$?"

  printf "%s" "$autodns_response"
  return "$ret"
}

# Arguments:
# zone
# subdomain
# txtvalue
# system_ns
_autodns_zone_cleanup() {
  request_data="$(_build_zone_update_xml "$1" "$2" "$3" "$4")" || return 1
  # replace 'rr_add>' with 'rr_rem>' in request_data
  request_data="$(printf -- "%s" "$request_data" | sed 's/rr_add>/rr_rem>/g')"
  autodns_response="$(_autodns_api_call "$request_data")"
  ret="$?"

  printf "%s" "$autodns_response"
  return "$ret"
}

# Arguments:
# request_data
_autodns_api_call() {
  request_data="$1"

  _secure_debug request_data "$request_data"

  # Keep a header another hook may have set, and put it back afterwards.
  _schlundtech_saved_h1="${_H1:-}"
  if [ -n "$SCHLUNDTECH_API_KEY" ]; then
    export _H1="X-Domainrobot-Api-Key: $SCHLUNDTECH_API_KEY"
  fi

  autodns_response="$(_post "$request_data" "$SCHLUNDTECH_API" "" "POST" "text/xml")"
  ret="$?"

  _H1="$_schlundtech_saved_h1"

  _debug autodns_response "$autodns_response"

  if [ "$ret" -ne "0" ]; then
    _err "error"
    return 1
  fi

  if _contains "$autodns_response" "<type>success</type>" >/dev/null; then
    _info "success"
    printf "%s" "$autodns_response"
    return 0
  fi

  return 1
}
