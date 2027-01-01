#!/usr/bin/env sh
# shellcheck disable=SC2034
dns_contabo_info='Contabo.com DNS API
Site: contabo.com
Docs: github.com/acmesh-official/acme.sh/wiki/dnsapi2#dns_contabo
Issues: github.com/acmesh-official/acme.sh/issues/7507
Author: Roland Schliwinski
Options:
 Contabo_ClientID OAuth2 client id
 Contabo_ClientSecret OAuth2 client secret
 Contabo_APIUser API user (e-mail)
 Contabo_APIPassword API password
'

_CONTABO_AUTH_URL="https://auth.contabo.com/auth/realms/contabo/protocol/openid-connect/token"
_CONTABO_API="https://api.contabo.com/v1"

########  Public functions #####################

# Usage: add  _acme-challenge.www.domain.com   "XKrxpRBosdIKFzxW_CT3KLZNf6q0HG9i01zxXp5CPBs"
# Used to add txt record
dns_contabo_add() {
  _ca_fulldomain="$1"
  _ca_txtvalue="$2"

  if [ -z "$_ca_fulldomain" ] || [ -z "$_ca_txtvalue" ]; then
    _err "Usage: dns_contabo_add <fulldomain> <txtvalue>"
    return 1
  fi

  # Reset API error flag at entry to avoid leakage from previous calls.
  _CONTABO_API_ERROR=0

  _contabo_load_credentials || return 1
  _contabo_save_credentials

  _contabo_normalize_domain "$_ca_fulldomain" || return 1
  _contabo_get_token || return 1
  _contabo_find_zone || return 1

  # Record name = fulldomain minus ".<zone>". Contabo expects the record
  # name relative to the zone (e.g. "_acme-challenge" for apex,
  # "acme" for fulldomain "acme.example.net" in zone "example.net").
  if [ "$_CONTABO_FQDN" = "$_CONTABO_ZONE_NAME" ]; then
    _ca_name=""
  else
    _ca_name="${_CONTABO_FQDN%."$_CONTABO_ZONE_NAME"}"
  fi

  _ca_body="{\"name\":\"${_ca_name}\",\"type\":\"TXT\",\"ttl\":300,\"prio\":0,\"data\":\"${_ca_txtvalue}\"}"
  _debug "contabo add" "POST ${_CONTABO_API}/dns/zones/${_CONTABO_ZONE_NAME}/records"
  _debug2 "contabo add body" "$_ca_body"

  _contabo_api "POST" "${_CONTABO_API}/dns/zones/${_CONTABO_ZONE_NAME}/records" "$_ca_body" || return 1

  _ca_newid=$(printf '%s\n' "$_CONTABO_API_BODY" | _contabo_num recordId)
  _info "Contabo: created TXT record '${_ca_name}' in zone '$_CONTABO_ZONE_NAME' (recordId: ${_ca_newid:-unknown})."
  return 0
}

# Usage: fulldomain txtvalue
# Used to remove the txt record after validation
dns_contabo_rm() {
  _cr_fulldomain="$1"
  _cr_txtvalue="$2"

  if [ -z "$_cr_fulldomain" ]; then
    _err "Usage: dns_contabo_rm <fulldomain> <txtvalue>"
    return 1
  fi

  # Reset API error flag at entry to avoid leakage from previous calls.
  _CONTABO_API_ERROR=0

  # rm runs in an isolated subshell: load the persisted credentials again,
  # same as add does.
  _contabo_load_credentials || return 1
  _contabo_normalize_domain "$_cr_fulldomain" || return 1
  _contabo_get_token || return 1
  _contabo_find_zone || return 1

  # The Contabo API returns record names as FQDN (e.g.
  # "_acme-challenge.acmetest.namoro.de"), not relative to the zone.
  # Match against the fulldomain as given by acme.sh (which already
  # includes the "_acme-challenge." prefix or the domain-alias FQDN).
  _contabo_find_txt_record "$_CONTABO_FQDN" "$_cr_txtvalue"
  _cr_find=$?
  if [ "$_cr_find" -ne 0 ]; then
    if [ "$_CONTABO_API_ERROR" = "1" ]; then
      return 1
    fi
    _info "Contabo: no TXT record '${_CONTABO_FQDN}' with value '${_cr_txtvalue}' found, nothing to delete."
    return 0
  fi

  _debug "contabo rm" "DELETE ${_CONTABO_API}/dns/zones/${_CONTABO_ZONE_NAME}/records/${CONTABO_RECORD_ID}"
  _contabo_api "DELETE" "${_CONTABO_API}/dns/zones/${_CONTABO_ZONE_NAME}/records/${CONTABO_RECORD_ID}" || return 1

  _info "Contabo: deleted TXT record '${_CONTABO_FQDN}' (recordId: ${CONTABO_RECORD_ID})."
  return 0
}

########  Private functions #####################

# Credentials must be read from the acme.sh account conf (first run: from the
# environment) and persisted so that renewals work without re-entering them.
# add and rm run in isolated subshells, so both load the credentials themselves.
_contabo_load_credentials() {
  Contabo_ClientID="${Contabo_ClientID:-$(_readaccountconf_mutable Contabo_ClientID)}"
  Contabo_ClientSecret="${Contabo_ClientSecret:-$(_readaccountconf_mutable Contabo_ClientSecret)}"
  Contabo_APIUser="${Contabo_APIUser:-$(_readaccountconf_mutable Contabo_APIUser)}"
  Contabo_APIPassword="${Contabo_APIPassword:-$(_readaccountconf_mutable Contabo_APIPassword)}"

  if [ -z "$Contabo_ClientID" ] || [ -z "$Contabo_ClientSecret" ] ||
    [ -z "$Contabo_APIUser" ] || [ -z "$Contabo_APIPassword" ]; then
    _err "Contabo API credentials are missing."
    _err "Export Contabo_ClientID, Contabo_ClientSecret, Contabo_APIUser and Contabo_APIPassword before calling acme.sh."
    return 1
  fi
  return 0
}

_contabo_save_credentials() {
  _saveaccountconf_mutable Contabo_ClientID "$Contabo_ClientID"
  _saveaccountconf_mutable Contabo_ClientSecret "$Contabo_ClientSecret"
  _saveaccountconf_mutable Contabo_APIUser "$Contabo_APIUser"
  _saveaccountconf_mutable Contabo_APIPassword "$Contabo_APIPassword"
}

_contabo_normalize_domain() {
  _nd_fqdn=$(printf '%s' "$1" | _lower_case)
  case "$_nd_fqdn" in
  \*.*) _nd_fqdn="${_nd_fqdn#*.}" ;;
  esac
  _nd_fqdn=$(printf '%s' "$_nd_fqdn" | sed 's/\.$//')
  if [ -z "$_nd_fqdn" ]; then
    _err "Invalid domain: '$1'"
    return 1
  fi
  _CONTABO_FQDN="$_nd_fqdn"
  return 0
}

_contabo_request_id() {
  # Build a UUID v4 from openssl rand, portable across POSIX systems.
  # Format: 8-4-4-4-12 hex with version nibble '4' and variant nibble 8|9|a|b.
  _rid=$(${ACME_OPENSSL_BIN:-openssl} rand -hex 16) || return 1
  _v=$(printf '%s' "$_rid" | cut -c 17-17)
  case "$_v" in
  0 | 1 | 2 | 3) _v=8 ;;
  4 | 5 | 6 | 7) _v=9 ;;
  a | b | c) _v=a ;;
  *) _v=b ;;
  esac
  printf '%s-%s-4%s-%s%s-%s\n' \
    "$(printf '%s' "$_rid" | cut -c 1-8)" \
    "$(printf '%s' "$_rid" | cut -c 9-12)" \
    "$(printf '%s' "$_rid" | cut -c 14-16)" \
    "$_v" \
    "$(printf '%s' "$_rid" | cut -c 18-20)" \
    "$(printf '%s' "$_rid" | cut -c 21-32)"
}

# Small helpers: read JSON from stdin and print the first value of a key.
# Enough for the flat Contabo response objects (jq is intentionally not required).
# Usage: printf '%s' "$json" | _contabo_str key
_contabo_str() {
  _egrep_o "\"$1\":\"[^\"]*\"" | _head_n 1 | sed 's/.*:"//; s/"$//'
}

# Usage: printf '%s' "$json" | _contabo_num key
_contabo_num() {
  _egrep_o "\"$1\":[0-9][0-9]*" | _head_n 1 | sed 's/.*://'
}

# Split the JSON "data" array of a list response into one object per line.
# Input via stdin, one object per line on stdout.
_contabo_json_objects() {
  tr '\n' ' ' |
    sed 's/}, *{/}\
{/g'
}

_contabo_get_token() {
  # Build the form body with _url_encode.
  _gt_body="grant_type=password"
  _gt_body="${_gt_body}&client_id=$(printf '%s' "$Contabo_ClientID" | _url_encode)"
  _gt_body="${_gt_body}&client_secret=$(printf '%s' "$Contabo_ClientSecret" | _url_encode)"
  _gt_body="${_gt_body}&username=$(printf '%s' "$Contabo_APIUser" | _url_encode)"
  _gt_body="${_gt_body}&password=$(printf '%s' "$Contabo_APIPassword" | _url_encode)"

  export _H1="Content-Type: application/x-www-form-urlencoded"
  : >"$HTTP_HEADER"
  _gt_response=$(_post "$_gt_body" "$_CONTABO_AUTH_URL" "" "POST")
  _gt_rc=$?
  unset _H1

  if [ "$_gt_rc" -ne 0 ] || [ -z "$_gt_response" ]; then
    _err "Contabo: could not reach the authentication endpoint."
    return 1
  fi

  _gt_token=$(printf '%s' "$_gt_response" | _contabo_str access_token)
  if [ -z "$_gt_token" ]; then
    _err "Contabo: authentication failed, no access_token received."
    _secure_debug2 "contabo auth response" "$_gt_response"
    return 1
  fi
  _CONTABO_TOKEN="$_gt_token"
  _debug "contabo" "got access token"
  return 0
}

# Sets _CONTABO_ZONE_NAME by probing the suffixes of the fulldomain with
# GET /dns/zones/<name> until one answers (2xx). Contabo API v1 addresses
# zones by name in the URL path. No Contabo_Zone override: stored in
# account.conf it would apply to every other domain.
_contabo_find_zone() {
  # Reset API error flag from previous calls before probing. The suffix
  # probing generates expected 404s that should not leak into rm's check.
  _CONTABO_API_ERROR=0

  _CONTABO_ZONE_NAME=""

  _fz_candidate="$_CONTABO_FQDN"
  while [ -n "$_fz_candidate" ]; do
    # Reset error flag before each probe to detect new errors.
    _CONTABO_API_ERROR=0
    _contabo_api GET "${_CONTABO_API}/dns/zones/${_fz_candidate}"
    _fz_code=$?

    # Only 404 (zone not found) should continue to parent.
    # Other errors (500, 403, etc.) should fail immediately.
    if [ "$_fz_code" -eq 0 ]; then
      # Clear API error flag on success.
      _CONTABO_API_ERROR=0
      _CONTABO_ZONE_NAME="$_fz_candidate"
      _debug "contabo zone" "found zone '$_CONTABO_ZONE_NAME' by suffix probing"
      return 0
    fi

    # Check if this was a 404 (expected during probing).
    _fz_status=$(grep "^HTTP" "$HTTP_HEADER" | _tail_n 1 | cut -d ' ' -f 2 | tr -d '\r\n')
    if [ "$_fz_status" != "404" ]; then
      # Non-404 error: fail immediately to avoid landing in wrong zone.
      _err "Contabo: zone probe for '$_fz_candidate' failed with HTTP $_fz_status."
      return 1
    fi

    # 404 is expected during probing, log with _debug not _err.
    _debug "contabo zone probe" "'$_fz_candidate' returned 404, trying parent"

    # Drop the leftmost label and try again (suffix probing).
    case "$_fz_candidate" in
    *.*) _fz_candidate="${_fz_candidate#*.}" ;;
    *) _fz_candidate="" ;;
    esac
  done

  _err "Contabo: no DNS zone found for '$_CONTABO_FQDN'."
  _err "Check that the zone exists in your Contabo account."
  return 1
}

# Sets CONTABO_RECORD_ID for the TXT record whose FQDN name equals "$1"
# (the Contabo API returns record names as FQDN, not relative to zone)
# and whose data equals "$2". Only exact name+value matches are deleted
# (rm must not touch other TXT records at the same name). Returns 1 (with
# _CONTABO_API_ERROR=1) on API errors, plain 1 when the record does not
# exist (rm treats that as idempotent success).
_contabo_find_txt_record() {
  _ft_target="$1"
  _ft_wanted="$2"
  CONTABO_RECORD_ID=""
  _ft_page=1

  while [ "$_ft_page" -le 20 ]; do
    _contabo_api GET "${_CONTABO_API}/dns/zones/${_CONTABO_ZONE_NAME}/records?page=${_ft_page}&size=100" || return 1

    _ft_items=0
    while IFS='' read -r _ft_obj || [ -n "$_ft_obj" ]; do
      [ -z "$_ft_obj" ] && continue
      _ft_items=$((_ft_items + 1))
      _ft_type=$(printf '%s' "$_ft_obj" | _contabo_str type | _lower_case)
      [ "$_ft_type" = "txt" ] || continue
      _ft_name=$(printf '%s' "$_ft_obj" | _contabo_str name | _lower_case | sed 's/\.$//')
      [ "$_ft_name" = "$_ft_target" ] || continue
      _ft_data=$(printf '%s' "$_ft_obj" | _contabo_str data)
      # Only delete when BOTH name and value match exactly.
      if [ "$_ft_data" = "$_ft_wanted" ]; then
        CONTABO_RECORD_ID=$(printf '%s' "$_ft_obj" | _contabo_num recordId)
        break
      fi
    done <<EOF
$(printf '%s' "$_CONTABO_API_BODY" | _contabo_json_objects)
EOF

    if [ -n "$CONTABO_RECORD_ID" ]; then
      break
    fi
    if [ "$_ft_items" -lt 100 ]; then
      break
    fi
    _ft_page=$((_ft_page + 1))
  done

  if [ -z "$CONTABO_RECORD_ID" ]; then
    return 1
  fi
  return 0
}

# Executes an authenticated Contabo API request via acme.sh's _get/_post.
# $1 = method, $2 = url, $3 = optional JSON body.
# Sets _CONTABO_API_BODY (empty on 204).
_contabo_api() {
  _aa_method="$1"
  _aa_url="$2"
  _aa_body="$3"
  _aa_rid=$(_contabo_request_id)

  export _H1="Authorization: Bearer ${_CONTABO_TOKEN}"
  export _H2="x-request-id: ${_aa_rid}"
  : >"$HTTP_HEADER"

  if [ "$_aa_method" = "GET" ]; then
    _CONTABO_API_BODY=$(_get "$_aa_url")
  elif [ -n "$_aa_body" ]; then
    export _H3="Content-Type: application/json"
    _CONTABO_API_BODY=$(_post "$_aa_body" "$_aa_url" "" "$_aa_method")
    unset _H3
  else
    _CONTABO_API_BODY=$(_post "" "$_aa_url" "" "$_aa_method")
  fi
  _aa_rc=$?

  _aa_code=$(grep "^HTTP" "$HTTP_HEADER" | _tail_n 1 | cut -d ' ' -f 2 | tr -d '\r\n')
  unset _H1 _H2

  if [ "$_aa_rc" -ne 0 ]; then
    _err "Contabo: request failed, could not reach $_CONTABO_API (network problem?)"
    _CONTABO_API_ERROR=1
    return 1
  fi

  _debug "contabo api" "$_aa_method $_aa_url -> $_aa_code"
  _debug2 "contabo api response" "$_CONTABO_API_BODY"

  case "$_aa_code" in
  2?*)
    return 0
    ;;
  esac

  # Early return for GET404 - expected during zone probing
  if [ "$_aa_method$_aa_code" = "GET404" ]; then
    return 1
  fi

  _CONTABO_API_ERROR=1
  _aa_msg=$(printf '%s' "$_CONTABO_API_BODY" | _contabo_str message)
  if [ -n "$_aa_msg" ]; then
    _err "Contabo API error (HTTP $_aa_code): $_aa_msg"
  else
    _err "Contabo API request failed (HTTP $_aa_code)."
  fi
  return 1
}
