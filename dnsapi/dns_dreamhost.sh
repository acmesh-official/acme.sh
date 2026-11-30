#!/usr/bin/env sh
# shellcheck disable=SC2034
dns_dreamhost_info='DreamHost.com
Site: DreamHost.com
Docs: github.com/acmesh-official/acme.sh/wiki/dnsapi#dns_dreamhost
Options:
 DH_API_KEY API Key
Issues: github.com/acmesh-official/acme.sh
Author: RhinoLance, Trevor MacPhail <trevor@macphail.net>
'

DH_API_ENDPOINT="https://api.dreamhost.com"

########  Public functions #####################

#Usage: dns_dreamhost_add   _acme-challenge.www.domain.com   "XKrxpRBosdIKFzxW_CT3KLZNf6q0HG9i01zxXp5CPBs"
dns_dreamhost_add() {
  fulldomain="$(_idn "$1" | _lower_case)"
  txtvalue=$2

  if ! validate "$fulldomain" "$txtvalue"; then
    return 1
  fi

  _debug "First detect the root zone"
  if ! _get_root "$fulldomain"; then
    _err "Cannot find the DNS zone for $fulldomain in this DreamHost account."
    return 1
  fi
  _debug _domain "$_domain"
  _debug _sub_domain "$_sub_domain"

  _info "Adding TXT record"
  _record_name="$(_json_encode_str "$_sub_domain")"
  _record_value="$(_json_encode_str "$txtvalue")"
  _data="{\"records\":[{\"name\":\"$_record_name\",\"type\":\"TXT\",\"fields\":{\"content\":\"$_record_value\"}}]}"

  if ! _dreamhost_rest POST "/v1/dns/$_domain" "$_data"; then
    # Adding the same record twice is harmless for ACME: the goal is that the
    # record exists. The API rejects duplicate records with a "duplicate" detail.
    if [ "$_dreamhost_code" = "400" ] && _contains "$response" "\"code\":\"duplicate\""; then
      _info "TXT record already exists, OK."
      return 0
    fi
    _err "Add TXT record error: $response"
    return 1
  fi

  _info "Added, OK"
  return 0
}

#Usage: fulldomain txtvalue
#Remove the txt record after validation.
dns_dreamhost_rm() {
  fulldomain="$(_idn "$1" | _lower_case)"
  txtvalue=$2

  if ! validate "$fulldomain" "$txtvalue"; then
    return 1
  fi

  _debug "First detect the root zone"
  if ! _get_root "$fulldomain"; then
    _err "Cannot find the DNS zone for $fulldomain in this DreamHost account."
    return 1
  fi
  _debug _domain "$_domain"
  _debug _sub_domain "$_sub_domain"

  _debug "Getting TXT records"
  if ! _dreamhost_rest GET "/v1/dns/$_domain?name=$_sub_domain&type=TXT"; then
    _err "List TXT records error: $response"
    return 1
  fi

  # The record value is the canonical value returned by the API, so an exact
  # match also works for wildcard certificates, where two TXT records with the
  # same name but different values exist. Only remove our own value.
  if ! _contains "$response" "\"value\":\"$txtvalue\""; then
    _info "TXT record not found, nothing to remove."
    return 0
  fi

  _record_name="$(_json_encode_str "$_sub_domain")"
  _record_value="$(_json_encode_str "$txtvalue")"
  _data="{\"record\":{\"name\":\"$_record_name\",\"type\":\"TXT\",\"value\":\"$_record_value\"}}"

  if ! _dreamhost_rest DELETE "/v1/dns/$_domain" "$_data"; then
    # The record was already removed, for example by a previous run.
    if [ "$_dreamhost_code" = "404" ]; then
      _info "TXT record already removed."
      return 0
    fi
    _err "Remove TXT record error: $response"
    return 1
  fi

  _info "TXT record removed."
  return 0
}

####################  Private functions below ##################################

#check that we have a valid API Key
validate() {
  fulldomain=$1
  txtvalue=$2

  _info "Using DreamHost"
  _debug fulldomain "$fulldomain"
  _debug txtvalue "$txtvalue"

  #retrieve the API key from the environment variable if it exists, otherwise look for a saved key.
  DH_API_KEY="${DH_API_KEY:-$(_readaccountconf_mutable DH_API_KEY)}"

  if [ -z "$DH_API_KEY" ]; then
    DH_API_KEY=""
    _err "You didn't specify the DreamHost API key yet (export DH_API_KEY=\"<api key>\")."
    _err "Create an API key in the DreamHost panel with DNS read and write access and try again."
    return 1
  fi

  #save the api key to the account conf file.
  _saveaccountconf_mutable DH_API_KEY "$DH_API_KEY"
  return 0
}

#_acme-challenge.www.domain.com
#returns
# _sub_domain=_acme-challenge.www
# _domain=domain.com
_get_root() {
  domain=$(printf "%s" "$1" | _lower_case)
  i=1

  while true; do
    h=$(printf "%s" "$domain" | cut -d . -f "$i"-100)
    _debug h "$h"
    if [ -z "$h" ]; then
      #not valid
      return 1
    fi

    # Every DreamHost DNS zone has NS records at its apex. Asking for them
    # tells a real zone apart from the parent zone that may also answer for a
    # subdomain. NS records at the apex have their fully qualified domain set
    # to the zone name.
    if _dreamhost_rest GET "/v1/dns/$h?name=@&type=NS"; then
      h_re=$(printf "%s" "$h" | sed 's/\./\\./g')
      if _contains "$response" "\"domain\":\"$h_re\""; then
        _domain=$h
        if [ "$domain" = "$_domain" ]; then
          _sub_domain="@"
        else
          cutlength=$((${#domain} - ${#_domain} - 1))
          _sub_domain=$(printf "%s" "$domain" | cut -c "1-$cutlength")
        fi
        return 0
      fi
    else
      case "$_dreamhost_code" in
      401 | 403 | 429)
        # Authentication, permission and rate-limit errors are not fixed by
        # trying a shorter domain.
        return 1
        ;;
      esac
    fi

    i=$(_math "$i" + 1)
  done
  return 1
}

# Escape a string for use inside a JSON string literal.
# _json_encode appends an encoded newline, which is not part of the value.
_json_encode_str() {
  printf "%s" "$1" | _json_encode | sed 's/\\n$//'
}

#Usage: method path [data]
#returns
# response       body, normalized
# _dreamhost_code HTTP status code
_dreamhost_rest() {
  _dh_method=$1
  _dh_path=$2
  _dh_data="${3:-}"

  export _H1="Authorization: Bearer $DH_API_KEY"
  export _H2="Accept: application/json"

  _dh_url="$DH_API_ENDPOINT$_dh_path"
  _debug "$_dh_method" "$_dh_url"

  if [ "$_dh_method" = "GET" ]; then
    response="$(_get "$_dh_url")"
    _ret=$?
  else
    _debug2 "data" "$_dh_data"
    response="$(_post "$_dh_data" "$_dh_url" "" "$_dh_method" "application/json")"
    _ret=$?
  fi

  _dreamhost_code=""
  if [ -n "${HTTP_HEADER:-}" ] && [ -f "$HTTP_HEADER" ]; then
    _dreamhost_code="$(grep "^HTTP" "$HTTP_HEADER" | _tail_n 1 | cut -d " " -f 2 | tr -d "\r\n")"
  fi
  _debug2 _dreamhost_code "$_dreamhost_code"

  if [ "$_ret" != "0" ]; then
    _err "Error calling DreamHost API ($_dh_method $_dh_path)"
    return 1
  fi

  response="$(printf "%s" "$response" | _normalizeJson)"
  _debug2 response "$response"

  case "$_dreamhost_code" in
  2*)
    return 0
    ;;
  401)
    _err "DreamHost API: the API key was not accepted. Create a new API key in the DreamHost panel."
    ;;
  403)
    _err "DreamHost API: the API key lacks the required DNS permission. Grant it DNS read and write access."
    ;;
  429)
    _err "DreamHost API: rate limit exceeded. Try again later."
    ;;
  *)
    if [ -z "$_dreamhost_code" ]; then
      # No status line available (for example in a test harness). Error
      # responses always carry a machine-readable "code" field.
      if _contains "$response" "\"code\":\""; then
        return 1
      fi
      return 0
    fi
    _debug "DreamHost API answered HTTP $_dreamhost_code: $response"
    ;;
  esac
  return 1
}
