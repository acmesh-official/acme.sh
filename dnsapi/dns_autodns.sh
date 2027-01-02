#!/usr/bin/env sh
# shellcheck disable=SC2034
dns_autodns_info='InternetX autoDNS
 InternetX autoDNS XML API
Site: InternetX.com/autodns/
Docs: github.com/acmesh-official/acme.sh/wiki/dnsapi#dns_autodns
Options:
 AUTODNS_USER Username
 AUTODNS_PASSWORD Password
 AUTODNS_CONTEXT Context
 AUTODNS_TOTP_SECRET Base32 TOTP shared secret. Optional. Required only if the account has 2FA enabled.
Author: <auerswald@gmail.com>
'

AUTODNS_API="https://gateway.autodns.com"

# Arguments:
#   txtdomain
#   txt
dns_autodns_add() {
  fulldomain="$1"
  txtvalue="$2"

  AUTODNS_USER="${AUTODNS_USER:-$(_readaccountconf_mutable AUTODNS_USER)}"
  AUTODNS_PASSWORD="${AUTODNS_PASSWORD:-$(_readaccountconf_mutable AUTODNS_PASSWORD)}"
  AUTODNS_CONTEXT="${AUTODNS_CONTEXT:-$(_readaccountconf_mutable AUTODNS_CONTEXT)}"
  AUTODNS_TOTP_SECRET="${AUTODNS_TOTP_SECRET:-$(_readaccountconf_mutable AUTODNS_TOTP_SECRET)}"

  if [ -z "$AUTODNS_USER" ] || [ -z "$AUTODNS_CONTEXT" ] || [ -z "$AUTODNS_PASSWORD" ]; then
    _err "You don't specify autodns user, password and context."
    return 1
  fi

  _saveaccountconf_mutable AUTODNS_USER "$AUTODNS_USER"
  _saveaccountconf_mutable AUTODNS_PASSWORD "$AUTODNS_PASSWORD"
  _saveaccountconf_mutable AUTODNS_CONTEXT "$AUTODNS_CONTEXT"
  if [ -n "$AUTODNS_TOTP_SECRET" ]; then
    _saveaccountconf_mutable AUTODNS_TOTP_SECRET "$AUTODNS_TOTP_SECRET"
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
dns_autodns_rm() {
  fulldomain="$1"
  txtvalue="$2"

  AUTODNS_USER="${AUTODNS_USER:-$(_readaccountconf_mutable AUTODNS_USER)}"
  AUTODNS_PASSWORD="${AUTODNS_PASSWORD:-$(_readaccountconf_mutable AUTODNS_PASSWORD)}"
  AUTODNS_CONTEXT="${AUTODNS_CONTEXT:-$(_readaccountconf_mutable AUTODNS_CONTEXT)}"
  AUTODNS_TOTP_SECRET="${AUTODNS_TOTP_SECRET:-$(_readaccountconf_mutable AUTODNS_TOTP_SECRET)}"

  if [ -z "$AUTODNS_USER" ] || [ -z "$AUTODNS_CONTEXT" ] || [ -z "$AUTODNS_PASSWORD" ]; then
    _err "You don't specify autodns user, password and context."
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

# Escape the XML special characters (& < > ' ") so that credentials
# containing them do not break the request document (issue 5317).
# The input must end with a newline: /usr/bin/sed on Oracle Solaris drops a
# last line without one.
_autodns_xml_encode() {
  sed "s/&/\&amp;/g;s/</\&lt;/g;s/>/\&gt;/g;s/'/\&apos;/g;s/\"/\&quot;/g"
}

# Decodes a base32 secret (RFC 4648 alphabet) into hex, for _hmac.
_autodns_b32_decode() {
  _autodns_b32_chars="ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
  _autodns_b32="$(printf "%s" "$1" | _upper_case | tr -d " =\r\n\t")"
  _autodns_b32_acc=0
  _autodns_b32_bits=0
  _autodns_b32_hex=""
  while [ -n "$_autodns_b32" ]; do
    _autodns_b32_c="${_autodns_b32%"${_autodns_b32#?}"}"
    _autodns_b32="${_autodns_b32#?}"
    _autodns_b32_rest="${_autodns_b32_chars#*"$_autodns_b32_c"}"
    _autodns_b32_v=$((${#_autodns_b32_chars} - ${#_autodns_b32_rest} - 1))
    if [ "$_autodns_b32_v" -lt 0 ]; then
      _err "AUTODNS_TOTP_SECRET is not a base32 secret."
      return 1
    fi
    _autodns_b32_acc=$((_autodns_b32_acc * 32 + _autodns_b32_v))
    _autodns_b32_bits=$((_autodns_b32_bits + 5))
    while [ "$_autodns_b32_bits" -ge 8 ]; do
      _autodns_b32_bits=$((_autodns_b32_bits - 8))
      _autodns_b32_hex="$_autodns_b32_hex$(printf "%02x" "$(((_autodns_b32_acc >> _autodns_b32_bits) & 255))")"
      _autodns_b32_acc=$((_autodns_b32_acc & ((1 << _autodns_b32_bits) - 1)))
    done
  done
  printf "%s" "$_autodns_b32_hex"
}

# Prints the current TOTP code (RFC 6238, SHA1, 6 digits) for AUTODNS_TOTP_SECRET.
_autodns_totp() {
  _autodns_totp_key="$(_autodns_b32_decode "$AUTODNS_TOTP_SECRET")" || return 1
  if [ -z "$_autodns_totp_key" ]; then
    return 1
  fi
  _autodns_totp_counter="$(printf "%016x" "$(_math "$(_time)" / 30)")"
  _autodns_totp_mac="$(printf "%s" "$_autodns_totp_counter" | _h2b | _hmac sha1 "$_autodns_totp_key" 1)"
  if [ -z "$_autodns_totp_mac" ]; then
    return 1
  fi
  # Dynamic truncation: the low nibble of the last byte selects the 4 byte block.
  _autodns_totp_off=$((0x$(printf "%s" "$_autodns_totp_mac" | cut -c40)))
  _autodns_totp_bin="$(printf "%s" "$_autodns_totp_mac" | cut -c$((_autodns_totp_off * 2 + 1))-$((_autodns_totp_off * 2 + 8)))"
  # Clear the top bit, so that the value stays below 2^31 on 32 bit shells.
  _autodns_totp_first="${_autodns_totp_bin%"${_autodns_totp_bin#?}"}"
  _autodns_totp_bin="$(printf "%x%s" "$((0x$_autodns_totp_first & 7))" "${_autodns_totp_bin#?}")"
  printf "%06d" "$((0x$_autodns_totp_bin % 1000000))"
}

_build_request_auth_xml() {
  _autodns_token_xml=""
  if [ -n "$AUTODNS_TOTP_SECRET" ]; then
    if ! _autodns_token="$(_autodns_totp)"; then
      _err "Failed to generate a TOTP code from AUTODNS_TOTP_SECRET."
      return 1
    fi
    _autodns_token_xml="
    <token>$_autodns_token</token>"
  fi
  _autodns_user_xml="$(printf "%s\n" "$AUTODNS_USER" | _autodns_xml_encode)"
  _autodns_password_xml="$(printf "%s\n" "$AUTODNS_PASSWORD" | _autodns_xml_encode)"
  _autodns_context_xml="$(printf "%s\n" "$AUTODNS_CONTEXT" | _autodns_xml_encode)"
  printf "<auth>
    <user>%s</user>
    <password>%s</password>
    <context>%s</context>%s
  </auth>" "$_autodns_user_xml" "$_autodns_password_xml" "$_autodns_context_xml" "$_autodns_token_xml"
}

# Arguments:
#   zone
_build_zone_inquire_xml() {
  _autodns_auth_xml="$(_build_request_auth_xml)" || return 1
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
  </request>" "$_autodns_auth_xml" "$1"
}

# Arguments:
#   zone
#   subdomain
#   txtvalue
#   system_ns
_build_zone_update_xml() {
  _autodns_auth_xml="$(_build_request_auth_xml)" || return 1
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
  </request>" "$_autodns_auth_xml" "$2" "$3" "$1" "$4"
}

# Arguments:
#   zone
_autodns_zone_inquire() {
  request_data="$(_build_zone_inquire_xml "$1")" || return 1
  autodns_response="$(_autodns_api_call "$request_data")"
  ret="$?"

  printf "%s" "$autodns_response"
  return "$ret"
}

# Arguments:
#   zone
#   subdomain
#   txtvalue
#   system_ns
_autodns_zone_update() {
  request_data="$(_build_zone_update_xml "$1" "$2" "$3" "$4")" || return 1
  autodns_response="$(_autodns_api_call "$request_data")"
  ret="$?"

  printf "%s" "$autodns_response"
  return "$ret"
}

# Arguments:
#   zone
#   subdomain
#   txtvalue
#   system_ns
_autodns_zone_cleanup() {
  request_data="$(_build_zone_update_xml "$1" "$2" "$3" "$4")" || return 1
  # replace 'rr_add>' with 'rr_rem>' in request_data
  request_data="$(printf "%s\n" "$request_data" | sed 's/rr_add>/rr_rem>/g')"
  autodns_response="$(_autodns_api_call "$request_data")"
  ret="$?"

  printf "%s" "$autodns_response"
  return "$ret"
}

# Arguments:
#   request_data
_autodns_api_call() {
  request_data="$1"

  _secure_debug request_data "$request_data"

  autodns_response="$(_post "$request_data" "$AUTODNS_API")"
  ret="$?"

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
