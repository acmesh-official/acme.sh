#!/usr/bin/env sh
# shellcheck disable=SC2034
dns_site_eu_info='Site.eu (also Site.nl, Site.de, Site.fr, Site.es)
Site: site.eu
Docs: github.com/acmesh-official/acme.sh/wiki/dnsapi2#dns_site_eu
Options:
 SITE_EU_API_KEY API key with the permission domains.dns.acme_challenge
 SITE_EU_API_URL API address. Optional. Default "https://backend.site.eu/v2".
Issues: github.com/acmesh-official/acme.sh/issues/7456
'

SITE_EU_API_URL_DEFAULT="https://backend.site.eu/v2"

########  Public functions #####################

# Usage: dns_site_eu_add   _acme-challenge.www.domain.com   "XKrxpRBosdIKFzxW_CT3KLZNf6q0HG9i01zxXp5CPBs"
# The API finds the domain name from the record name itself.
dns_site_eu_add() {
  fulldomain=$1
  txtvalue=$2

  if ! _site_eu_load_creds; then
    return 1
  fi

  _info "Adding TXT record for ${fulldomain}"
  if _site_eu_post "dns/acme_challenge" "$fulldomain" "$txtvalue"; then
    _info "TXT record added."
    return 0
  fi

  _err "Could not add the TXT record for ${fulldomain}"
  _err "$response"
  return 1
}

# Usage: dns_site_eu_rm   _acme-challenge.www.domain.com   "XKrxpRBosdIKFzxW_CT3KLZNf6q0HG9i01zxXp5CPBs"
# Removes only this value; other values at the same name stay.
dns_site_eu_rm() {
  fulldomain=$1
  txtvalue=$2

  if ! _site_eu_load_creds; then
    return 1
  fi

  _info "Removing TXT record for ${fulldomain}"
  if _site_eu_post "dns/acme_challenge/remove" "$fulldomain" "$txtvalue"; then
    _info "TXT record removed."
    return 0
  fi

  _err "Could not remove the TXT record for ${fulldomain}"
  _err "$response"
  return 1
}

####################  Private functions below ##################################

_site_eu_load_creds() {
  SITE_EU_API_KEY="${SITE_EU_API_KEY:-$(_readaccountconf_mutable SITE_EU_API_KEY)}"
  SITE_EU_API_URL="${SITE_EU_API_URL:-$(_readaccountconf_mutable SITE_EU_API_URL)}"

  if [ -z "$SITE_EU_API_KEY" ]; then
    SITE_EU_API_KEY=""
    _err "You didn't specify SITE_EU_API_KEY."
    _err "Make an API key with the permission domains.dns.acme_challenge (dashboard: Settings, API keys) and export it."
    return 1
  fi
  _saveaccountconf_mutable SITE_EU_API_KEY "$SITE_EU_API_KEY"

  if [ -n "$SITE_EU_API_URL" ]; then
    _saveaccountconf_mutable SITE_EU_API_URL "$SITE_EU_API_URL"
  else
    SITE_EU_API_URL="$SITE_EU_API_URL_DEFAULT"
  fi
  return 0
}

# Usage: _site_eu_post path name value
# The answer is in $response. Returns 0 when the API accepted the change.
_site_eu_post() {
  _site_eu_path=$1
  _site_eu_name=$2
  _site_eu_value=$3

  export _H1="X-API-Key: $SITE_EU_API_KEY"
  export _H2="Accept: application/json"
  _site_eu_data="{\"name\":\"${_site_eu_name}\",\"value\":\"${_site_eu_value}\"}"
  _debug _site_eu_data "$_site_eu_data"

  response="$(_post "$_site_eu_data" "${SITE_EU_API_URL%/}/${_site_eu_path}" "" "POST" "application/json")"
  _site_eu_ret="$?"
  _debug2 response "$response"

  if [ "$_site_eu_ret" != "0" ]; then
    _err "Error calling the Site.eu API (${_site_eu_ret})"
    return 1
  fi
  _contains "$response" '"changed"'
}
