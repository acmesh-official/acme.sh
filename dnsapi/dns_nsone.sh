#!/usr/bin/env sh
# shellcheck disable=SC2034
dns_nsone_info='ns1.com
Domains: ns1.net
Site: ns1.com
Docs: github.com/acmesh-official/acme.sh/wiki/dnsapi#dns_nsone
Options:
 NS1_Key API Key
Author: <dev@1e.ca>
'

NS1_Api="https://api.nsone.net/v1"

########  Public functions #####################

#Usage: add  _acme-challenge.www.domain.com   "XKrxpRBosdIKFzxW_CT3KLZNf6q0HG9i01zxXp5CPBs"
dns_nsone_add() {
  fulldomain=$1
  txtvalue=$2

  if [ -z "$NS1_Key" ]; then
    NS1_Key=""
    _err "You didn't specify nsone dns api key yet."
    _err "Please create you key and try again."
    return 1
  fi

  #save the api key and email to the account conf file.
  _saveaccountconf NS1_Key "$NS1_Key"

  _debug "First detect the root zone"
  if ! _get_root "$fulldomain"; then
    _err "invalid domain"
    return 1
  fi
  _debug _sub_domain "$_sub_domain"
  _debug _domain "$_domain"

  _debug "Getting txt records"
  if ! _nsone_rest GET "zones/${_domain}/$fulldomain/TXT"; then
    _err "Error"
    return 1
  fi

  _nsone_record_exists "$response"
  _nsone_exists_rc=$?
  if [ "$_nsone_exists_rc" = "2" ]; then
    return 1
  fi
  if [ "$_nsone_exists_rc" != "0" ]; then
    _info "Adding record"
    if _nsone_rest PUT "zones/$_domain/$fulldomain/TXT" "{\"answers\":[{\"answer\":[\"$txtvalue\"]}],\"type\":\"TXT\",\"domain\":\"$fulldomain\",\"zone\":\"$_domain\",\"ttl\":0}"; then
      if _contains "$response" "$fulldomain"; then
        _info "Added"
        #todo: check if the record takes effect
        return 0
      fi
    fi
    _err "Add txt record error."
    return 1
  fi

  _info "Updating record"
  if ! _nsone_read_answers; then
    return 1
  fi
  _debug "other answers" "$_nsone_others"
  if [ "$_nsone_found" = "1" ]; then
    _info "Already exists, OK"
    return 0
  fi

  if _nsone_rest POST "zones/$_domain/$fulldomain/TXT" "{\"answers\":[{\"answer\":[\"$txtvalue\"]}$_nsone_others],\"type\":\"TXT\",\"domain\":\"$fulldomain\",\"zone\":\"$_domain\"}" &&
    _contains "$response" "$fulldomain"; then
    _info "Updated!"
    #todo: check if the record takes effect
    return 0
  fi
  _err "Update error"
  return 1

}

#fulldomain
dns_nsone_rm() {
  fulldomain=$1
  txtvalue=$2
  _debug "First detect the root zone"
  if ! _get_root "$fulldomain"; then
    _err "invalid domain"
    return 1
  fi
  _debug _sub_domain "$_sub_domain"
  _debug _domain "$_domain"

  _debug "Getting txt records"
  if ! _nsone_rest GET "zones/${_domain}/$fulldomain/TXT"; then
    _err "Error"
    return 1
  fi

  _nsone_record_exists "$response"
  _nsone_exists_rc=$?
  if [ "$_nsone_exists_rc" = "2" ]; then
    return 1
  fi
  if [ "$_nsone_exists_rc" != "0" ]; then
    _info "Don't need to remove."
    return 0
  fi

  if ! _nsone_read_answers; then
    return 1
  fi
  if [ "$_nsone_found" != "1" ]; then
    _info "Don't need to remove."
    return 0
  fi

  if [ -z "$_nsone_others" ]; then
    if ! _nsone_rest DELETE "zones/${_domain}/$fulldomain/TXT"; then
      _err "Delete record error."
      return 1
    fi
    if _contains "$response" '"message":'; then
      _err "Delete record error."
      return 1
    fi
    _info "Deleted"
    return 0
  fi

  if _nsone_rest POST "zones/$_domain/$fulldomain/TXT" "{\"answers\":[${_nsone_others#,}],\"type\":\"TXT\",\"domain\":\"$fulldomain\",\"zone\":\"$_domain\"}" &&
    _contains "$response" "$fulldomain"; then
    _info "Updated!"
    return 0
  fi
  _err "Update error"
  return 1
}

# NS1 returns the record object on success. A missing record is
# {"message":"record not found"}. Any other body is an API error.
_nsone_record_exists() {
  _nsone_body="$1"
  if _contains "$_nsone_body" '"domain":"'"$fulldomain"'"' && _contains "$_nsone_body" '"type":"TXT"'; then
    return 0
  fi
  if _contains "$_nsone_body" "record not found"; then
    return 1
  fi
  _err "Error"
  return 2
}

# Reads the answers in $response. _nsone_found is 1 when $txtvalue is one of them,
# _nsone_others holds all the other ones, unchanged, as ,{...},{...}
_nsone_read_answers() {
  _nsone_found=""
  _nsone_others=""
  while IFS= read -r _nsone_line; do
    [ -n "$_nsone_line" ] || continue
    _nsone_item="$(printf "%s\n" "$_nsone_line" | _egrep_o '"answer":\["[^]]*"]')"
    if [ -z "$_nsone_item" ]; then
      _err "Cannot parse the answer: $_nsone_line"
      return 1
    fi
    if [ "$_nsone_item" = "\"answer\":[\"$txtvalue\"]" ]; then
      _nsone_found=1
    else
      _nsone_others="$_nsone_others,{$_nsone_item}"
    fi
  done <<EOF
$(printf "%s\n" "$response" | tr '{' '\n' | grep '"answer":\[')
EOF
}

####################  Private functions below ##################################
#_acme-challenge.www.domain.com
#returns
# _sub_domain=_acme-challenge.www
# _domain=domain.com
# _domain_id=sdjkglgdfewsdfg
_get_root() {
  domain=$1
  i=2
  p=1
  if ! _nsone_rest GET "zones"; then
    return 1
  fi
  while true; do
    h=$(printf "%s" "$domain" | cut -d . -f "$i"-100)
    _debug h "$h"
    if [ -z "$h" ]; then
      #not valid
      return 1
    fi

    if _contains "$response" "\"zone\":\"$h\""; then
      _sub_domain=$(printf "%s" "$domain" | cut -d . -f 1-"$p")
      _domain="$h"
      return 0
    fi
    p=$i
    i=$(_math "$i" + 1)
  done
  return 1
}

_nsone_rest() {
  m=$1
  ep="$2"
  data="${3:-}"
  _debug "$ep"

  export _H1="Accept: application/json"
  export _H2="X-NSONE-Key: $NS1_Key"
  if [ "$m" != "GET" ]; then
    _debug data "$data"
    response="$(_post "$data" "$NS1_Api/$ep" "" "$m")"
  else
    response="$(_get "$NS1_Api/$ep")"
  fi

  if [ "$?" != "0" ]; then
    _err "error $ep"
    return 1
  fi
  _debug2 response "$response"
  return 0
}
