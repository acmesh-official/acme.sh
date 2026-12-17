#!/usr/bin/env sh
# shellcheck disable=SC2034
dns_contabo_info='Contabo.com DNS API
Site: contabo.com
Docs: github.com/acmesh-official/acme.sh/wiki/dnsapi2#dns_contabo
Options:
 Contabo_ClientID OAuth2 client id
 Contabo_ClientSecret OAuth2 client secret
 Contabo_APIUser API user (e-mail)
 Contabo_APIPassword API password
 Contabo_Zone Optional. Zone name to pin; skips the automatic zone lookup
'

##### BEGIN Header #####
# acme.sh DNS-API plugin for Contabo (https://api.contabo.com)
#
# Creates and deletes the "_acme-challenge" TXT records required for
# DNS-01 challenges (incl. wildcards) via the Contabo DNS v1 API.
#
# Ported from the working certbot hook scripts in raw_script/
# (contabo_auth.sh / contabo_cleanup.sh), adapted to acme.sh conventions:
#   - POSIX sh (no bash-isms), runs on opnsense/FreeBSD and Linux
#   - no jq dependency
#   - portable x-request-id generation (no /proc dependency)
#
# Required environment variables (exported once, then persisted per domain):
#
#   Contabo_ClientID      OAuth2 client id
#   Contabo_ClientSecret  OAuth2 client secret
#   Contabo_APIUser       Contabo API user (e-mail)
#   Contabo_APIPassword   API password
#
# Optional:
#   Contabo_Zone          zone name (or id) to pin; skips the automatic zone
#                         lookup. NOTE: Contabo API v1 identifies zones by
#                         their name in the URL path, there is no numeric
#                         zoneId in the /dns/zones response.
#
# Usage:
#   acme.sh --issue --dns dns_contabo -d example.com -d '*.example.com'
#
# See acme.md (section "DNS-API Plugin für Contabo") in this repository for
# setup details; when upstreaming to the acme.sh repo, add doc/README-contabo.md.
##### END Header #####

_CONTABO_AUTH_URL="https://auth.contabo.com/auth/realms/contabo/protocol/openid-connect/token"
_CONTABO_API="https://api.contabo.com/v1"
if [ -n "$ACME_CURL" ]; then
  _CONTABO_CURL="$ACME_CURL"
else
  _CONTABO_CURL="curl"
fi

# Fallbacks so the plugin can also be smoke-tested standalone outside acme.sh.
command -v _info >/dev/null 2>&1 || _info() { echo "INFO: $*"; }
command -v _err >/dev/null 2>&1 || _err() { echo "ERROR: $*" >&2; }
command -v _debug >/dev/null 2>&1 || _debug() { :; }
command -v _debug2 >/dev/null 2>&1 || _debug2() { :; }
command -v _readaccountconf_mutable >/dev/null 2>&1 || _readaccountconf_mutable() { :; }
command -v _saveaccountconf_mutable >/dev/null 2>&1 || _saveaccountconf_mutable() { :; }
command -v _savedomainconf >/dev/null 2>&1 || _savedomainconf() { :; }

########  Public functions #####################

# Usage: add  _acme-challenge.www.domain.com   "XKrxpRBosdIKFzxW_CT3KLZNf6q0HG9i01zxXp5CPBs"
# Used to add txt record
dns_contabo_add() {
  # acme.sh passes the FULL txt domain ("_acme-challenge.example.com");
  # strip the prefix so the zone lookup and relative-name logic work on the
  # certificate domain (live-tested 2026-11-12: without this the record name
  # became "_acme-challenge._acme-challenge").
  _ca_domain="${1#_acme-challenge.}"
  _ca_txtvalue="$2"

  if [ -z "$_ca_domain" ] || [ -z "$_ca_txtvalue" ]; then
    _err "Usage: dns_contabo_add <domain> <txtvalue>"
    return 1
  fi

  _contabo_load_credentials || return 1
  _contabo_save_credentials

  _contabo_normalize_domain "$_ca_domain" || return 1
  _contabo_get_token || return 1
  _contabo_find_zone || return 1

  # Contabo expects the record name relative to the zone.
  if [ -z "$_CONTABO_ZONE_NAME" ]; then
    # Pinned zone via Contabo_Zone but zone name unknown: assume apex.
    _ca_name="_acme-challenge"
  elif [ "$_CONTABO_FQDN" = "$_CONTABO_ZONE_NAME" ]; then
    _ca_name="_acme-challenge"
  else
    _ca_sub="${_CONTABO_FQDN%."$_CONTABO_ZONE_NAME"}"
    _ca_name="_acme-challenge.${_ca_sub}"
  fi

  _ca_body="{\"name\":\"${_ca_name}\",\"type\":\"TXT\",\"ttl\":300,\"prio\":0,\"data\":\"${_ca_txtvalue}\"}"
  _debug "contabo add" "POST ${_CONTABO_API}/dns/zones/${_CONTABO_ZONE_REF}/records"
  _debug2 "contabo add body" "$_ca_body"

  _contabo_api "POST" "${_CONTABO_API}/dns/zones/${_CONTABO_ZONE_REF}/records" "$_ca_body" || return 1

  _ca_newid=$(printf '%s' "$_CONTABO_API_BODY" | _contabo_num recordId)
  _info "Contabo: created TXT record '${_ca_name}' in zone '$_CONTABO_ZONE_NAME' (recordId: ${_ca_newid:-unknown})."
  return 0
}

# Usage: fulldomain txtvalue
# Used to remove the txt record after validation
dns_contabo_rm() {
  # See dns_contabo_add: acme.sh hands over the "_acme-challenge." FQDN.
  _cr_domain="${1#_acme-challenge.}"
  _cr_txtvalue="$2"

  if [ -z "$_cr_domain" ]; then
    _err "Usage: dns_contabo_rm <domain> <txtvalue>"
    return 1
  fi

  # rm runs in an isolated subshell (DNS-API-Dev-Guide item 7): load the
  # persisted credentials again, same as add does.
  _contabo_load_credentials || return 1
  _contabo_normalize_domain "$_cr_domain" || return 1
  _contabo_get_token || return 1
  _contabo_find_zone || return 1

  # Records are returned by the API as FQDN (see raw_script/contabo_cleanup.sh).
  _cr_target="_acme-challenge.${_CONTABO_FQDN}"

  _contabo_find_txt_record "$_cr_target" "$_cr_txtvalue"
  _cr_find=$?
  if [ "$_cr_find" -ne 0 ]; then
    if [ "$_CONTABO_API_ERROR" = "1" ]; then
      return 1
    fi
    _info "Contabo: no TXT record '${_cr_target}' found, nothing to delete."
    return 0
  fi

  _debug "contabo rm" "DELETE ${_CONTABO_API}/dns/zones/${_CONTABO_ZONE_REF}/records/${CONTABO_RECORD_ID}"
  _contabo_api "DELETE" "${_CONTABO_API}/dns/zones/${_CONTABO_ZONE_REF}/records/${CONTABO_RECORD_ID}" || return 1

  _info "Contabo: deleted TXT record '${_cr_target}' (recordId: ${CONTABO_RECORD_ID})."
  return 0
}

# Usage: dns_contabo_help
# Show the setup/usage instructions. acme.sh runs this for "acme.sh --help dns_contabo".
dns_contabo_help() {
  _info "Contabo DNS API plugin for acme.sh"
  _info ""
  _info "# Required credentials (Contabo customer panel -> API management):"
  _info "export Contabo_ClientID=\"your-client-id\""
  _info "export Contabo_ClientSecret=\"your-client-secret\""
  _info "export Contabo_APIUser=\"api-user@example.com\""
  _info "export Contabo_APIPassword=\"your-api-password\""
  _info ""
  _info "# Optional: pin the zone (name or id) and skip the automatic zone lookup"
  _info "export Contabo_Zone=\"example.com\""
  _info ""
  _info "# Issue a certificate (wildcards require the DNS challenge):"
  _info "acme.sh --issue --dns dns_contabo -d example.com -d '*.example.com'"
  return 0
}

########  Private functions #####################

_contabo_init_vars() {
  _CONTABO_API_ERROR=0
  return 0
}

# DNS-API-Dev-Guide item 5.2: credentials must be read from the acme.sh
# account conf (first run: from the environment) and persisted so that
# renewals work without re-entering them. add and rm run in isolated
# subshells, so both load the credentials themselves.
_contabo_load_credentials() {
  Contabo_ClientID="${Contabo_ClientID:-$(_readaccountconf_mutable Contabo_ClientID)}"
  Contabo_ClientSecret="${Contabo_ClientSecret:-$(_readaccountconf_mutable Contabo_ClientSecret)}"
  Contabo_APIUser="${Contabo_APIUser:-$(_readaccountconf_mutable Contabo_APIUser)}"
  Contabo_APIPassword="${Contabo_APIPassword:-$(_readaccountconf_mutable Contabo_APIPassword)}"
  Contabo_Zone="${Contabo_Zone:-$(_readaccountconf_mutable Contabo_Zone)}"

  if [ -z "$Contabo_ClientID" ] || [ -z "$Contabo_ClientSecret" ] ||
    [ -z "$Contabo_APIUser" ] || [ -z "$Contabo_APIPassword" ]; then
    _err "Contabo API credentials are missing."
    _err "Export Contabo_ClientID, Contabo_ClientSecret, Contabo_APIUser and Contabo_APIPassword before calling acme.sh."
    _err "See the setup section of acme.md for details."
    return 1
  fi
  return 0
}

_contabo_save_credentials() {
  _saveaccountconf_mutable Contabo_ClientID "$Contabo_ClientID"
  _saveaccountconf_mutable Contabo_ClientSecret "$Contabo_ClientSecret"
  _saveaccountconf_mutable Contabo_APIUser "$Contabo_APIUser"
  _saveaccountconf_mutable Contabo_APIPassword "$Contabo_APIPassword"
  if [ -n "$Contabo_Zone" ]; then
    _saveaccountconf_mutable Contabo_Zone "$Contabo_Zone"
  fi
}

_contabo_normalize_domain() {
  _nd_fqdn=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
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
  _ri=""
  if command -v uuidgen >/dev/null 2>&1; then
    _ri=$(uuidgen)
  fi
  if [ -z "$_ri" ] && [ -r /proc/sys/kernel/random/uuid ]; then
    _ri=$(cat /proc/sys/kernel/random/uuid)
  fi
  [ -n "$_ri" ] || _ri="acme-$$-$(date '+%s')"
  printf '%s\n' "$_ri"
}

# Small helpers: read JSON from stdin and print the first value of a key.
# Enough for the flat Contabo response objects (jq is intentionally not required).
# Usage: printf '%s' "$json" | _contabo_str key
_contabo_str() {
  grep -o "\"$1\":\"[^\"]*\"" | head -n 1 | sed 's/.*:"//; s/"$//'
}

# Usage: printf '%s' "$json" | _contabo_num key
_contabo_num() {
  grep -o "\"$1\":[0-9][0-9]*" | head -n 1 | sed 's/.*://'
}

# Split the JSON "data" array of a list response into one object per line.
_contabo_json_objects() {
  printf '%s' "$1" |
    tr '\n' ' ' |
    sed 's/},[[:space:]]*{/}\
{/g'
}

_contabo_get_token() {
  _gt_response=$($_CONTABO_CURL -s --connect-timeout 10 --max-time 30 \
    -d "grant_type=password" \
    --data-urlencode "client_id=$Contabo_ClientID" \
    --data-urlencode "client_secret=$Contabo_ClientSecret" \
    --data-urlencode "username=$Contabo_APIUser" \
    --data-urlencode "password=$Contabo_APIPassword" \
    "$_CONTABO_AUTH_URL")
  if [ $? -ne 0 ] || [ -z "$_gt_response" ]; then
    _err "Contabo: could not reach the authentication endpoint."
    return 1
  fi

  _gt_token=$(printf '%s' "$_gt_response" | _contabo_str access_token)
  if [ -z "$_gt_token" ]; then
    _err "Contabo: authentication failed, no access_token received."
    _debug2 "contabo auth response" "$_gt_response"
    return 1
  fi
  _CONTABO_TOKEN="$_gt_token"
  _debug "contabo" "got access token"
  return 0
}

# Sets _CONTABO_ZONE_REF (path segment used in record URLs) / _CONTABO_ZONE_NAME.
# NOTE: Contabo API v1 has no numeric zoneId in the zone list; zones are
# addressed by their name: /dns/zones/{zoneName}/records.
# Honors the optional Contabo_Zone override, otherwise searches the zone
# whose zoneName is the longest suffix match of the normalized FQDN.
_contabo_find_zone() {
  # Reset state: acme.sh may call add/rm for several domains in one process.
  _CONTABO_ZONE_REF=""
  _CONTABO_ZONE_NAME=""

  if [ -n "$Contabo_Zone" ]; then
    _CONTABO_ZONE_REF="$Contabo_Zone"
    _CONTABO_ZONE_NAME=""
    _debug "contabo zone" "using override Contabo_Zone=$Contabo_Zone"
    # Best effort: resolve the zone name so relative record names can be computed.
    if _contabo_api GET "${_CONTABO_API}/dns/zones/${Contabo_Zone}"; then
      _CONTABO_ZONE_NAME=$(printf '%s' "$_CONTABO_API_BODY" | _contabo_str zoneName | tr '[:upper:]' '[:lower:]' | sed 's/\.$//')
    fi
    _CONTABO_API_ERROR=0
    return 0
  fi

  _cz_page=1
  while [ "$_cz_page" -le 20 ]; do
    _contabo_api GET "${_CONTABO_API}/dns/zones?pageNumber=${_cz_page}&pageSize=100" || return 1

    _cz_items=0
    while IFS='' read -r _cz_obj || [ -n "$_cz_obj" ]; do
      [ -z "$_cz_obj" ] && continue
      _cz_items=$((_cz_items + 1))
      _cz_name=$(printf '%s' "$_cz_obj" | _contabo_str zoneName | tr '[:upper:]' '[:lower:]' | sed 's/\.$//')
      [ -z "$_cz_name" ] && continue
      case "$_CONTABO_FQDN" in
      "$_cz_name" | *."$_cz_name")
        _cz_len=$(printf '%s' "$_cz_name" | wc -c | tr -d '[:space:]')
        _cz_bestlen=$(printf '%s' "${_CONTABO_ZONE_NAME}" | wc -c | tr -d '[:space:]')
        if [ -z "$_CONTABO_ZONE_REF" ] || [ "$_cz_len" -gt "$_cz_bestlen" ]; then
          _CONTABO_ZONE_REF="$_cz_name"
          _CONTABO_ZONE_NAME="$_cz_name"
        fi
        ;;
      esac
    done <<EOF
$(_contabo_json_objects "$_CONTABO_API_BODY")
EOF

    if [ "$_CONTABO_ZONE_NAME" = "$_CONTABO_FQDN" ]; then
      break # exact match, longest possible
    fi
    if [ "$_cz_items" -lt 100 ]; then
      break
    fi
    _cz_page=$((_cz_page + 1))
  done

  if [ -z "$_CONTABO_ZONE_REF" ]; then
    _err "Contabo: no DNS zone found for '$_CONTABO_FQDN'."
    _err "Check that the zone exists in your Contabo account, or set Contabo_Zone manually."
    return 1
  fi
  _debug "contabo zone" "ref=${_CONTABO_ZONE_REF} name=${_CONTABO_ZONE_NAME}"
  return 0
}

# Sets CONTABO_RECORD_ID for the TXT record named "$1" (FQDN, lower case).
# Prefers the record whose data equals "$2"; falls back to the first
# name-only match. Returns 1 (with _CONTABO_API_ERROR=1) on API errors,
# plain 1 when the record simply does not exist.
_contabo_find_txt_record() {
  _ft_target="$1"
  _ft_wanted="$2"
  CONTABO_RECORD_ID=""
  _ft_exact=""
  _ft_page=1

  while [ "$_ft_page" -le 20 ]; do
    _contabo_api GET "${_CONTABO_API}/dns/zones/${_CONTABO_ZONE_REF}/records?pageNumber=${_ft_page}&pageSize=100" || return 1

    _ft_items=0
    while IFS='' read -r _ft_obj || [ -n "$_ft_obj" ]; do
      [ -z "$_ft_obj" ] && continue
      _ft_items=$((_ft_items + 1))
      _ft_type=$(printf '%s' "$_ft_obj" | _contabo_str type | tr '[:upper:]' '[:lower:]')
      [ "$_ft_type" = "txt" ] || continue
      _ft_name=$(printf '%s' "$_ft_obj" | _contabo_str name | tr '[:upper:]' '[:lower:]' | sed 's/\.$//')
      [ "$_ft_name" = "$_ft_target" ] || continue
      _ft_data=$(printf '%s' "$_ft_obj" | _contabo_str data)
      _ft_id=$(printf '%s' "$_ft_obj" | _contabo_num recordId)
      if [ -n "$_ft_wanted" ] && [ "$_ft_data" = "$_ft_wanted" ]; then
        CONTABO_RECORD_ID="$_ft_id"
        _ft_exact=1
        break
      fi
      if [ -z "$CONTABO_RECORD_ID" ]; then
        CONTABO_RECORD_ID="$_ft_id"
      fi
    done <<EOF
$(_contabo_json_objects "$_CONTABO_API_BODY")
EOF

    if [ -n "$_ft_exact" ]; then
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

# Executes an authenticated Contabo API request.
# $1 = method, $2 = url, $3 = optional JSON body.
# Sets _CONTABO_API_BODY (empty on 204) and CONTABO_RECORD_ID when present.
_contabo_api() {
  _aa_method="$1"
  _aa_url="$2"
  _aa_body="$3"
  _aa_rid=$(_contabo_request_id)

  if [ -n "$_aa_body" ]; then
    _aa_raw=$($_CONTABO_CURL -s -w '\n%{http_code}' -X "$_aa_method" \
      -H "Authorization: Bearer ${_CONTABO_TOKEN}" \
      -H "Content-Type: application/json" \
      -H "x-request-id: $_aa_rid" \
      -d "$_aa_body" \
      "$_aa_url")
  else
    _aa_raw=$($_CONTABO_CURL -s -w '\n%{http_code}' -X "$_aa_method" \
      -H "Authorization: Bearer ${_CONTABO_TOKEN}" \
      -H "x-request-id: $_aa_rid" \
      "$_aa_url")
  fi
  if [ $? -ne 0 ]; then
    _err "Contabo: request failed, could not reach $_CONTABO_API (network problem?)"
    _CONTABO_API_ERROR=1
    return 1
  fi

  _aa_code=$(printf '%s\n' "$_aa_raw" | tail -n 1)
  _aa_resp=$(printf '%s\n' "$_aa_raw" | sed '$d')
  _CONTABO_API_BODY="$_aa_resp"

  _debug "contabo api" "$_aa_method $_aa_url -> $_aa_code"
  _debug2 "contabo api response" "$_aa_resp"

  case "$_aa_code" in
  2?*)
    return 0
    ;;
  esac

  _CONTABO_API_ERROR=1
  _aa_msg=$(printf '%s' "$_aa_resp" | _contabo_str errorMessage)
  if [ -n "$_aa_msg" ]; then
    _err "Contabo API error (HTTP $_aa_code): $_aa_msg"
  else
    _err "Contabo API request failed (HTTP $_aa_code)."
  fi
  return 1
}
