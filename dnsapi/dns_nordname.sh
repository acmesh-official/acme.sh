#!/usr/bin/env sh
# shellcheck disable=SC2034
dns_nordname_info='NordName.com
Site: NordName.com
Docs: github.com/acmesh-official/acme.sh/wiki/dnsapi2#dns_nordname
Issues: github.com/acmesh-official/acme.sh/issues/7532
Author: @Neilpang
Options:
 NORDNAME_API_KEY API Key
'

# API docs: https://app.nordname.eu/en/api-docs
NORDNAME_API="https://api.nordname.fi/api/v3"

# The lowest TTL that the free DNS plan allows
NORDNAME_TTL=3600

########  Public functions #####################

#Usage: dns_nordname_add   _acme-challenge.www.domain.com   "XKrxpRBosdIKFzxW_CT3KLZNf6q0HG9i01zxXp5CPBs"
dns_nordname_add() {
  fulldomain="$(printf "%s" "$1" | _lower_case)"
  txtvalue="$2"

  _nordname_init "$fulldomain" || return 1

  _info "Adding the TXT record"
  if ! _nordname_rest POST "$_nordname_zone/add_dns_record?name=$_nordname_sub&type=TXT&ttl=$NORDNAME_TTL&content=$txtvalue"; then
    _err "Could not add the TXT record, HTTP $_nordname_code: $response"
    return 1
  fi
  _info "Added, OK"
  return 0
}

#Usage: dns_nordname_rm   _acme-challenge.www.domain.com   "XKrxpRBosdIKFzxW_CT3KLZNf6q0HG9i01zxXp5CPBs"
dns_nordname_rm() {
  fulldomain="$(printf "%s" "$1" | _lower_case)"
  txtvalue="$2"

  _nordname_init "$fulldomain" || return 1

  # $response holds all the records of the zone now, make it one record per line.
  # The TXT content may be in escaped quotes, drop them.
  _nordname_name="$(printf "%s\n" "$_nordname_sub" | sed 's/\./[.]/g')"
  _nordname_id="$(printf "%s\n" "$response" | _normalizeJson | tr '}' '\n' |
    sed 's/"content":"\\"\([^"\\]*\)\\""/"content":"\1"/' |
    grep "\"name\":\"$_nordname_name\"" | grep "\"type\":\"TXT\"" | grep "\"content\":\"$txtvalue\"" |
    _head_n 1 | _egrep_o "\"id\":\"[^\"]*\"" | cut -d '"' -f 4)"
  _debug _nordname_id "$_nordname_id"
  if [ -z "$_nordname_id" ]; then
    _info "The TXT record does not exist, no need to remove it"
    return 0
  fi

  _info "Removing the TXT record"
  if ! _nordname_rest DELETE "$_nordname_zone/delete_dns_record?id=$_nordname_id"; then
    _err "Could not remove the TXT record, HTTP $_nordname_code: $response"
    return 1
  fi
  _info "Removed, OK"
  return 0
}

####################  Private functions below ##################################

#Loads the API key and finds the zone of the domain
_nordname_init() {
  NORDNAME_API_KEY="${NORDNAME_API_KEY:-$(_readaccountconf_mutable NORDNAME_API_KEY)}"
  if [ -z "$NORDNAME_API_KEY" ]; then
    _err "You didn't specify the NordName API key NORDNAME_API_KEY yet."
    _err "Please create your key and try again."
    return 1
  fi

  _debug "First detect the root zone"
  _nordname_get_root "$1" || return 1
  #the key works, save it
  _saveaccountconf_mutable NORDNAME_API_KEY "$NORDNAME_API_KEY"
  _debug _nordname_sub "$_nordname_sub"
  _debug _nordname_zone "$_nordname_zone"
}

#_acme-challenge.www.domain.com
#returns
# _nordname_sub=_acme-challenge.www
# _nordname_zone=domain.com
# response=the records of the zone
_nordname_get_root() {
  _nordname_i=1
  _nordname_p=""
  while true; do
    _nordname_zone="$(printf "%s" "$1" | cut -d . -f "$_nordname_i-100")"
    _debug2 _nordname_zone "$_nordname_zone"
    if ! _contains "$_nordname_zone" "\\."; then
      #only the TLD is left
      _err "No NordName DNS zone found for $1, the last answer was HTTP $_nordname_code: $response"
      return 1
    fi

    if _nordname_rest GET "$_nordname_zone/get_dns_zone" && _startswith "$response" "\\["; then
      if [ "$_nordname_p" ]; then
        _nordname_sub="$(printf "%s" "$1" | cut -d . -f "1-$_nordname_p")"
      else
        _nordname_sub="@"
      fi
      return 0
    fi

    case "$_nordname_code" in
    400 | 403 | 404) ;; #not a zone of this account, try the parent
    *)
      _err "Could not read the zone $_nordname_zone, HTTP $_nordname_code: $response"
      return 1
      ;;
    esac

    _nordname_p="$_nordname_i"
    _nordname_i=$(_math "$_nordname_i" + 1)
  done
}

#Usage: _nordname_rest method path
#Sets response and _nordname_code, returns 0 if the HTTP status is 2xx
_nordname_rest() {
  export _H1="Authorization: token $NORDNAME_API_KEY"
  export _H2="Accept: application/json"

  if [ "$1" = "GET" ]; then
    response="$(_get "$NORDNAME_API/domain/$2")"
  else
    response="$(_post "" "$NORDNAME_API/domain/$2" "" "$1")"
  fi
  _nordname_ret="$?"
  _nordname_code="$(grep "^HTTP" "$HTTP_HEADER" | _tail_n 1 | cut -d " " -f 2 | tr -d "\r\n")"
  _debug2 _nordname_code "$_nordname_code"
  if [ "$_nordname_ret" != "0" ] || [ -z "$_nordname_code" ]; then
    _err "Could not reach the NordName API"
    _nordname_code=""
    return 1
  fi
  _debug2 response "$response"
  case "$_nordname_code" in
  2*) return 0 ;;
  esac
  return 1
}
