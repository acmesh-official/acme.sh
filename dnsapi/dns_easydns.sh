#!/usr/bin/env sh
# shellcheck disable=SC2034
dns_easydns_info='easyDNS.net
Site: easyDNS.net
Docs: github.com/acmesh-official/acme.sh/wiki/dnsapi2#dns_easydns
Options:
 EASYDNS_Token API Token (username)
 EASYDNS_Key API Key (password)
 EASYDNS_Api API Endpoint (optional, default: https://rest.easydns.net)
Issues: github.com/acmesh-official/acme.sh/issues/2647
Author: @Neilpang, wurzelpanzer <wurzelpanzer@maximolider.net>
'

# API Documentation: https://sandbox.rest.easydns.net:3001/

####################  Public functions #################

#EASYDNS_Token="uxxxxxxxxxxxxxx.xxxxxxxx"
#EASYDNS_Key="apixxxxxxxxxxxxxx.xxxxxxxx"
EASYDNS_DEFAULT_API="https://rest.easydns.net"

#Usage: add  _acme-challenge.www.domain.com  "XKrxpRBosdIKFzxW_CT3KLZNf6q0HG9i01zxXp5CPBs"
dns_easydns_add() {
  fulldomain=$1
  txtvalue=$2

  if ! _easydns_init; then
    return 1
  fi

  _debug "First detect the root zone"
  if ! _get_root "$fulldomain"; then
    _err "invalid domain or unable to determine root zone."
    return 1
  fi
  _debug _sub_domain "$_sub_domain"
  _debug _domain "$_domain"

  _info "Adding record"
  if _EASYDNS_rest PUT "zones/records/add/$_domain/TXT" "{\"host\":\"$_sub_domain\",\"rdata\":\"$txtvalue\",\"ttl\":\"60\"}"; then
    if _contains "$response" "\"status\":201"; then
      _info "Added, OK"
      return 0
    elif _contains "$response" "Record already exists"; then
      _info "Already exists, OK"
      return 0
    fi
  fi
  _err "Add txt record error: $response"
  return 1

}

dns_easydns_rm() {
  fulldomain=$1
  txtvalue=$2

  if ! _easydns_init; then
    return 1
  fi

  _debug "First detect the root zone"
  if ! _get_root "$fulldomain"; then
    _err "invalid domain or unable to determine root zone."
    return 1
  fi
  _debug _sub_domain "$_sub_domain"
  _debug _domain "$_domain"

  _debug "Getting txt records"
  if ! _EASYDNS_rest GET "zones/records/all/${_domain}/search/${_sub_domain}"; then
    _err "Error searching txt records."
    return 1
  fi

  if _contains "$response" "\"code\":404"; then
    _info "No matching records found, don't need to remove."
    return 0
  fi

  if ! _contains "$response" "\"status\":200"; then
    _err "Error fetching txt records: $response"
    return 1
  fi

  record_ids=$(printf "%s\n" "$response" | tr '{' '\n' | grep "\"rdata\":\"$txtvalue\"" | _egrep_o "\"id\":\"[^\"]*\"" | cut -d : -f 2 | tr -d '"')
  _debug "record_ids" "$record_ids"

  if [ -z "$record_ids" ]; then
    _info "Don't need to remove."
    return 0
  fi

  for record_id in $record_ids; do
    if ! _EASYDNS_rest DELETE "zones/records/$_domain/$record_id"; then
      _err "Delete record error for id $record_id."
      return 1
    fi
    if ! _contains "$response" "\"status\":200"; then
      _err "Delete record failed: $response"
      return 1
    fi
  done

  return 0
}

####################  Private functions below ##################################
_easydns_init() {
  EASYDNS_Token="${EASYDNS_Token:-$(_readaccountconf_mutable EASYDNS_Token)}"
  EASYDNS_Key="${EASYDNS_Key:-$(_readaccountconf_mutable EASYDNS_Key)}"
  EASYDNS_Api="${EASYDNS_Api:-$(_readaccountconf_mutable EASYDNS_Api)}"
  EASYDNS_Api="${EASYDNS_Api:-$EASYDNS_DEFAULT_API}"

  if [ -z "$EASYDNS_Token" ] || [ -z "$EASYDNS_Key" ]; then
    _err "You didn't specify an easydns.net token or api key. Signup at https://cp.easydns.com/manage/security/api/signup.php"
    return 1
  fi

  _saveaccountconf_mutable EASYDNS_Token "$EASYDNS_Token"
  _saveaccountconf_mutable EASYDNS_Key "$EASYDNS_Key"
  if [ "$EASYDNS_Api" != "$EASYDNS_DEFAULT_API" ]; then
    _saveaccountconf_mutable EASYDNS_Api "$EASYDNS_Api"
  fi
  return 0
}

#_acme-challenge.www.domain.com
#returns
# _sub_domain=_acme-challenge.www
# _domain=domain.com
_get_root() {
  domain=$1
  i=1
  p=1
  while true; do
    h=$(printf "%s" "$domain" | cut -d . -f "$i"-100)
    _debug h "$h"
    if [ -z "$h" ]; then
      #not valid
      return 1
    fi

    if ! _EASYDNS_rest GET "domain/$h"; then
      return 1
    fi

    if _contains "$response" "\"status\":200"; then
      _sub_domain=$(printf "%s" "$domain" | cut -d . -f 1-"$p")
      _domain=$h
      return 0
    fi

    if _contains "$response" "\"code\":401"; then
      _err "Authentication failed (401). Are your EASYDNS_Token and EASYDNS_Key correct?"
      return 1
    fi

    if ! _contains "$response" "{"; then
      _err "Unexpected non-JSON API response while checking zone $h: $response"
      return 1
    fi

    p=$i
    i=$(_math "$i" + 1)
  done
  return 1
}

_EASYDNS_rest() {
  m=$1
  ep="$2"
  data="$3"
  _debug "$ep"

  basicauth=$(printf "%s" "$EASYDNS_Token":"$EASYDNS_Key" | _base64 | tr -d '\r\n')

  export _H1="accept: application/json"
  if [ -n "$basicauth" ]; then
    export _H2="Authorization: Basic $basicauth"
  fi

  if [ "$m" != "GET" ]; then
    export _H3="Content-Type: application/json"
    _debug data "$data"
    if ! response="$(_post "$data" "$EASYDNS_Api/$ep" "" "$m")"; then
      _err "error $ep"
      return 1
    fi
  else
    if ! response="$(_get "$EASYDNS_Api/$ep")"; then
      _err "error $ep"
      return 1
    fi
  fi

  _debug2 response "$response"
  return 0
}
