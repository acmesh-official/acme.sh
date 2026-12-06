#!/usr/bin/env sh
# shellcheck disable=SC2034
dns_noderings_info='NodeRings.com
Site: NodeRings.com
Docs: github.com/acmesh-official/acme.sh/wiki/dnsapi2#dns_noderings
Options:
 NODERINGS_Token API token (user API token or service account token)
 NODERINGS_Organization_Id Organization ID, for a token that belongs to several organizations. Optional.
 NODERINGS_TTL TTL of new TXT records. Default "120".
 NODERINGS_Api API base URL. Default "https://api.noderings.com".
Author: Shaygun
Issues: github.com/acmesh-official/acme.sh/issues/7451
'

NODERINGS_Api_Default="https://api.noderings.com"
NODERINGS_TTL_Default=120
_nr_nl='
'

########  Public functions #####################

# Usage: dns_noderings_add _acme-challenge.www.example.com "XKrxpRBosdIKFzxW_CT3KLZNf6q0HG9i01zxXp5CPBs"
dns_noderings_add() {
  fulldomain="$(_idn "$1")"
  txtvalue="$2"

  if ! _noderings_init; then
    return 1
  fi
  if ! _noderings_get_root "$fulldomain"; then
    _err "No NodeRings DNS zone found for $fulldomain"
    return 1
  fi
  if ! _noderings_get_txt; then
    return 1
  fi

  token=$(_noderings_txt_token "$txtvalue")
  case "$_nr_nl$_nr_values$_nr_nl" in
  *"$_nr_nl$token$_nr_nl"*)
    _info "TXT record already present"
    return 0
    ;;
  esac
  if [ -n "$_nr_values" ]; then
    values=$(printf "%s\n%s\n" "$_nr_values" "$token")
  else
    values="$token"
  fi
  ttl="${_nr_ttl:-$NODERINGS_TTL}"
  if ! _noderings_put_txt "$ttl" "$values"; then
    return 1
  fi
  _info "TXT record added"
  return 0
}

# Usage: dns_noderings_rm _acme-challenge.www.example.com "XKrxpRBosdIKFzxW_CT3KLZNf6q0HG9i01zxXp5CPBs"
dns_noderings_rm() {
  fulldomain="$(_idn "$1")"
  txtvalue="$2"

  if ! _noderings_init; then
    return 1
  fi
  if ! _noderings_get_root "$fulldomain"; then
    _err "No NodeRings DNS zone found for $fulldomain"
    return 1
  fi
  if ! _noderings_get_txt; then
    return 1
  fi

  token=$(_noderings_txt_token "$txtvalue")
  case "$_nr_nl$_nr_values$_nr_nl" in
  *"$_nr_nl$token$_nr_nl"*) ;;
  *)
    _info "TXT record not present, nothing to remove"
    return 0
    ;;
  esac
  values=$(printf "%s\n" "$_nr_values" | while IFS= read -r _nr_line; do
    if [ "$_nr_line" != "$token" ]; then
      printf "%s\n" "$_nr_line"
    fi
  done)

  if [ -z "$values" ]; then
    rr=$(printf "%s" "$_nr_rr" | _url_encode)
    if ! _noderings_api DELETE "/v1/dns/zones/$_nr_zone_id/records?name=$rr&type=TXT"; then
      return 1
    fi
    case "$_nr_code" in
    200 | 204 | 404) ;;
    *)
      _noderings_http_error "Deleting the TXT record failed"
      return 1
      ;;
    esac
  else
    if ! _noderings_put_txt "$_nr_ttl" "$values"; then
      return 1
    fi
  fi
  _info "TXT record removed"
  return 0
}

####################  Private functions ##################################

_noderings_init() {
  NODERINGS_Token="${NODERINGS_Token:-$(_readaccountconf_mutable NODERINGS_Token)}"
  if [ -z "$NODERINGS_Token" ]; then
    NODERINGS_Token=""
    _err "NODERINGS_Token is not set. Create an API token in the NodeRings dashboard and export NODERINGS_Token."
    return 1
  fi
  _saveaccountconf_mutable NODERINGS_Token "$NODERINGS_Token"

  NODERINGS_Organization_Id="${NODERINGS_Organization_Id:-$(_readaccountconf_mutable NODERINGS_Organization_Id)}"
  if [ -n "$NODERINGS_Organization_Id" ]; then
    _saveaccountconf_mutable NODERINGS_Organization_Id "$NODERINGS_Organization_Id"
  fi

  NODERINGS_Api="${NODERINGS_Api:-$(_readaccountconf_mutable NODERINGS_Api)}"
  if [ -n "$NODERINGS_Api" ] && [ "$NODERINGS_Api" != "$NODERINGS_Api_Default" ]; then
    _saveaccountconf_mutable NODERINGS_Api "$NODERINGS_Api"
  else
    NODERINGS_Api="$NODERINGS_Api_Default"
  fi
  NODERINGS_Api=$(printf "%s" "$NODERINGS_Api" | sed 's#/*$##')

  NODERINGS_TTL="${NODERINGS_TTL:-$(_readaccountconf_mutable NODERINGS_TTL)}"
  case "$NODERINGS_TTL" in
  "")
    NODERINGS_TTL="$NODERINGS_TTL_Default"
    ;;
  *[!0-9]*)
    _err "NODERINGS_TTL must be a number of seconds"
    return 1
    ;;
  *)
    _saveaccountconf_mutable NODERINGS_TTL "$NODERINGS_TTL"
    ;;
  esac
  return 0
}

# Finds the most specific zone that contains $1.
# Sets _nr_zone_id, _nr_zone and _nr_rr (the name relative to the zone, "@" for the apex).
_noderings_get_root() {
  domain=$(printf "%s" "$1" | sed 's/\.$//' | _lower_case)
  if ! _noderings_api GET "/v1/dns/zones?page=0&pageSize=-1"; then
    return 1
  fi
  if [ "$_nr_code" != "200" ]; then
    _noderings_http_error "Listing DNS zones failed"
    return 1
  fi
  zones=$(printf "%s" "$response" | _noderings_json)

  i=1
  while true; do
    candidate=$(printf "%s" "$domain" | cut -d . -f "$i"-100)
    _debug candidate "$candidate"
    if [ -z "$candidate" ]; then
      return 1
    fi
    escaped=$(_noderings_regex_escape "$candidate")
    zone_id=$(printf "%s" "$zones" | _egrep_o "\"id\":\"[^\"]*\",\"name\":\"$escaped\"" | _head_n 1 | cut -d '"' -f 4)
    if [ -n "$zone_id" ]; then
      _nr_zone_id="$zone_id"
      _nr_zone="$candidate"
      if [ "$domain" = "$candidate" ]; then
        _nr_rr="@"
      else
        _nr_rr="${domain%".$candidate"}"
      fi
      _debug _nr_zone_id "$_nr_zone_id"
      _debug _nr_rr "$_nr_rr"
      return 0
    fi
    i=$(_math "$i" + 1)
  done
}

# Reads the TXT set at _nr_rr. Sets _nr_values (one JSON string per line, as
# the API returns them) and _nr_ttl; both are empty when there is no such set.
_noderings_get_txt() {
  _nr_values=""
  _nr_ttl=""
  rr=$(printf "%s" "$_nr_rr" | _url_encode)
  if ! _noderings_api GET "/v1/dns/zones/$_nr_zone_id/records?name=$rr&type=TXT&page=0&pageSize=100"; then
    return 1
  fi
  if [ "$_nr_code" != "200" ]; then
    _noderings_http_error "Reading TXT records failed"
    return 1
  fi
  # The name filter matches substrings, so pick the set whose name is exactly ours.
  escaped=$(_noderings_regex_escape "$_nr_rr")
  set_json=$(printf "%s" "$response" | _noderings_json | _egrep_o "\"name\":\"$escaped\",\"type\":\"TXT\",\"ttl\":[^,]*,\"rdata\":\[[^]]*\]" | _head_n 1)
  _debug2 set_json "$set_json"
  if [ -z "$set_json" ]; then
    return 0
  fi
  _nr_ttl=$(printf "%s" "$set_json" | _egrep_o "\"ttl\":[^,]*" | cut -d : -f 2 | tr -d '" ')
  rdata=$(printf "%s" "$set_json" | sed 's/.*"rdata":\[//' | sed 's/\]$//')
  # One value per line. Splitting at "," and joining with "," again is lossless.
  _nr_values=$(printf "%s" "$rdata" | sed 's/","/"\
"/g')
  return 0
}

# Writes the TXT set at _nr_rr. $2 is one JSON string per line.
_noderings_put_txt() {
  ttl="$1"
  # Join the lines with ",". JSON strings never hold a raw newline. (Not paste:
  # some BusyBox builds lack it.)
  rdata=$(printf "%s\n" "$2" | sed '/^$/d' | tr '\n' ',' | sed 's/,$//')
  rr_json=$(printf "%s" "$_nr_rr" | sed 's/\\/\\\\/g' | sed 's/"/\\"/g')
  body="{\"record\":{\"name\":\"$rr_json\",\"type\":\"TXT\",\"ttl\":$ttl,\"rdata\":[$rdata]}}"
  if ! _noderings_api PUT "/v1/dns/zones/$_nr_zone_id/records" "$body"; then
    return 1
  fi
  if [ "$_nr_code" != "200" ]; then
    _noderings_http_error "Writing the TXT record failed"
    return 1
  fi
  return 0
}

# The API stores TXT rdata in zone-file form, quoted: "value". As a JSON string
# that is "\"value\"". ACME values are base64url, so nothing needs escaping.
_noderings_txt_token() {
  printf '"\\"%s\\""' "$1"
}

# _normalizeJson only drops spaces around ":". protojson (the API's JSON
# encoder) may also put a space after "," and "[", so drop those too. A quote
# inside a JSON string is always escaped, so this never touches values.
_noderings_json() {
  _normalizeJson | sed 's/, *"/,"/g; s/\[ *"/["/g'
}

_noderings_regex_escape() {
  printf "%s" "$1" | sed 's/[].[*^$\\]/\\&/g'
}

_noderings_http_error() {
  message=$(printf "%s" "$response" | _noderings_json | _egrep_o "\"message\":\"[^\"]*\"" | _head_n 1 | cut -d '"' -f 4)
  if [ -n "$message" ]; then
    _err "$1 (HTTP $_nr_code): $message"
  else
    _err "$1 (HTTP $_nr_code)"
  fi
}

# Usage: _noderings_api METHOD PATH [BODY]. Sets response and _nr_code.
_noderings_api() {
  method="$1"
  url="$NODERINGS_Api$2"
  data="$3"

  export _H1="Authorization: Bearer $NODERINGS_Token"
  export _H2="Accept: application/json"
  if [ -n "$NODERINGS_Organization_Id" ]; then
    export _H3="X-Organization-ID: $NODERINGS_Organization_Id"
  else
    export _H3=""
  fi

  attempt=1
  while true; do
    : >"$HTTP_HEADER"
    if [ "$method" = "GET" ]; then
      response="$(_get "$url")"
    else
      response="$(_post "$data" "$url" "" "$method" "application/json")"
    fi
    ret="$?"
    _nr_code=$(grep "^HTTP" "$HTTP_HEADER" | _tail_n 1 | cut -d " " -f 2 | tr -d '\r\n')
    _debug2 response "$response"
    if [ "$ret" != "0" ]; then
      _err "Request to $url failed"
      return 1
    fi
    case "$_nr_code" in
    429 | 500 | 502 | 503 | 504 | 520 | 521 | 522 | 523 | 524)
      if [ "$attempt" -ge 3 ]; then
        return 0
      fi
      _info "NodeRings API answered HTTP $_nr_code, retrying"
      _sleep "$(_math "$attempt" \* 2)"
      attempt=$(_math "$attempt" + 1)
      ;;
    *)
      return 0
      ;;
    esac
  done
}
