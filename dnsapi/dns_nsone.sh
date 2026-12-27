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
  _nsone_answers "$response"
  _debug "existing answers" "$_nsone_answer_list"
  if _nsone_has_answer "$txtvalue"; then
    _info "Already exists, OK"
    return 0
  fi

  _nsone_answer_body=$(_nsone_answer_payload "$txtvalue" "$_nsone_answer_list")
  if _nsone_rest POST "zones/$_domain/$fulldomain/TXT" "{\"answers\":[$_nsone_answer_body],\"type\":\"TXT\",\"domain\":\"$fulldomain\",\"zone\":\"$_domain\",\"ttl\":0}" \
    && _contains "$response" "$fulldomain"; then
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

  _nsone_answers "$response" "$txtvalue"
  if [ "$_nsone_answer_found" != "1" ]; then
    _info "Don't need to remove."
    return 0
  fi

  if [ -z "$_nsone_answer_list" ]; then
    if ! _nsone_rest DELETE "zones/${_domain}/$fulldomain/TXT"; then
      _err "Delete record error."
      return 1
    fi
    _info "Deleted"
    return 0
  fi

  _nsone_answer_body=$(_nsone_answer_payload "" "$_nsone_answer_list")
  if _nsone_rest POST "zones/$_domain/$fulldomain/TXT" "{\"answers\":[$_nsone_answer_body],\"type\":\"TXT\",\"domain\":\"$fulldomain\",\"zone\":\"$_domain\",\"ttl\":0}" \
    && _contains "$response" "$fulldomain"; then
    _info "Updated!"
    return 0
  fi
  _err "Update error"
  return 1
}


# NS1 returns the record object on success. A missing record is
# {"message":"record not found"}. Any other body is an API error.
_nsone_record_exists() {
  _body="$1"
  if _contains "$_body" '"domain":"'"$fulldomain"'"' && _contains "$_body" '"type":"TXT"'; then
    return 0
  fi
  if _contains "$_body" "record not found"; then
    return 1
  fi
  _err "Error"
  return 2
}

# Collect TXT answer strings, one per line, into _nsone_answer_list.
# With a second argument, that answer is left out and _nsone_answer_found is set.
_nsone_answers() {
  _body="$1"
  _skip="${2:-}"
  _nsone_answer_list=""
  _nsone_answer_found=""
  _answers=$(printf "%s\n" "$_body" | tr '{' '\n' | _egrep_o '"answer":\["[^"]*"\]')
  if [ -z "$_answers" ]; then
    return 0
  fi
  # shellcheck disable=SC2086
  set -- $_answers
  for _ans in "$@"; do
    [ -n "$_ans" ] || continue
    _val=$(printf "%s\n" "$_ans" | sed 's/^"answer":\["//;s/"\]$//')
    if [ -n "$_skip" ] && [ "$_val" = "$_skip" ]; then
      _nsone_answer_found=1
      continue
    fi
    _nsone_answer_list="${_nsone_answer_list}${_val}
"
  done
}

_nsone_has_answer() {
  _want="$1"
  _oldifs="$IFS"
  IFS='
'
  # shellcheck disable=SC2086
  set -- $_nsone_answer_list
  IFS="$_oldifs"
  for _item in "$@"; do
    if [ "$_item" = "$_want" ]; then
      return 0
    fi
  done
  return 1
}

# Usage: _nsone_answer_payload [first] newline-separated-rest
_nsone_answer_payload() {
  _first="$1"
  _rest="$2"
  _sep=""
  if [ -n "$_first" ]; then
    printf "%s" "{\"answer\":[\"$_first\"]}"
    _sep=","
  fi
  _oldifs="$IFS"
  IFS='
'
  # shellcheck disable=SC2086
  set -- $_rest
  IFS="$_oldifs"
  for _item in "$@"; do
    [ -n "$_item" ] || continue
    printf "%s" "$_sep{\"answer\":[\"$_item\"]}"
    _sep=","
  done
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
