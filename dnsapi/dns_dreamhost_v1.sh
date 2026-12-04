#!/usr/bin/env sh
# shellcheck disable=SC2034
dns_dreamhost_v1_info='DreamHost.com REST API v1
Site: DreamHost.com
Docs: github.com/acmesh-official/acme.sh/wiki/dnsapi2#dns_dreamhost_v1
Options:
 DH_API_V1_TOKEN API Bearer token. Scopes required: dns:read, dns:write
Issues: github.com/acmesh-official/acme.sh/issues/7460
Author: Michal Kowalczuk
'

# DreamHost REST API v1 — endpoint reference:
#   GET    https://api.dreamhost.com/v1/dns/{domain}?name=...&type=TXT
#          Returns {"data":[{"name","domain","type","value","fields":{...},...}]}
#          404 {"code":"domain_not_found"} when zone not found.
#   POST   https://api.dreamhost.com/v1/dns/{domain}
#          Body: {"records":[{"name":"<relname>","type":"TXT","fields":{"content":"<val>"}}]}
#          Returns 202 {"taskId":"<id>",...}
#   DELETE https://api.dreamhost.com/v1/dns/{domain}
#          Body: {"record":{"name":"<relname>","type":"TXT","value":"<canonical>"}}
#          Returns 202 {"taskId":"<id>",...}  — value must be the exact canonical
#          string returned by GET, not reconstructed from fields.
#   GET    https://api.dreamhost.com/v1/tasks/{taskId}
#          Returns {"status":"scheduled|success|failure|died|killed|canceled",...}

DH_API_V1_BASE="${DH_API_V1_BASE:-https://api.dreamhost.com}"
DH_API_V1_MAX_POLL=60   # maximum poll attempts (~300 s at 5 s each)
DH_API_V1_POLL_SLEEP=5  # seconds between task status polls

########################################
# Public entry points
########################################

# dns_dreamhost_v1_add fulldomain txtvalue
dns_dreamhost_v1_add() {
  fulldomain="$1"
  txtvalue="$2"

  _dh_v1_load_token || return 1

  _info "DreamHost v1: Adding TXT record for ${fulldomain}"

  _dh_v1_find_zone "${fulldomain}" || return 1
  _dh_v1_create_txt "${_dh_zone}" "${_dh_relname}" "${txtvalue}" || return 1
}

# dns_dreamhost_v1_rm fulldomain txtvalue
dns_dreamhost_v1_rm() {
  fulldomain="$1"
  txtvalue="$2"

  _dh_v1_load_token || return 1

  _info "DreamHost v1: Removing TXT record for ${fulldomain}"

  _dh_v1_find_zone "${fulldomain}" || return 1
  _dh_v1_delete_txt "${_dh_zone}" "${_dh_relname}" "${txtvalue}" || return 1
}

########################################
# Internal helpers
########################################

_dh_v1_load_token() {
  DH_API_V1_TOKEN="${DH_API_V1_TOKEN:-}"
  _readaccountconf_mutable DH_API_V1_TOKEN
  if [ -z "${DH_API_V1_TOKEN}" ]; then
    _err "DreamHost v1: DH_API_V1_TOKEN is not set."
    _err "Create a token at https://panel.dreamhost.com/?tree=api.dashboard"
    _err "with scopes dns:read and dns:write, then export DH_API_V1_TOKEN=<token>."
    return 1
  fi
  _saveaccountconf_mutable DH_API_V1_TOKEN "${DH_API_V1_TOKEN}"
}

# _dh_v1_find_zone fulldomain
#   Strips leading labels until GET /v1/dns/{candidate} returns a valid zone.
#   Sets _dh_zone (apex) and _dh_relname (relative record name, "@" at apex).
_dh_v1_find_zone() {
  _fqdn="${1%.}"  # strip trailing dot if present

  _candidate="${_fqdn}"
  while true; do
    _dh_v1_set_headers
    _resp="$(_get "${DH_API_V1_BASE}/v1/dns/${_candidate}")"
    _debug2 "_dh_v1_find_zone GET ${_candidate}: ${_resp}"

    if ! _contains "${_resp}" '"domain_not_found"' && _contains "${_resp}" '"data"'; then
      _dh_zone="${_candidate}"
      if [ "${_fqdn}" = "${_candidate}" ]; then
        _dh_relname="@"
      else
        _dh_relname="${_fqdn%."${_candidate}"}"
      fi
      _debug "DreamHost v1: zone=${_dh_zone} relname=${_dh_relname}"
      return 0
    fi

    _parent="${_candidate#*.}"
    if [ "${_parent}" = "${_candidate}" ] || [ -z "${_parent}" ]; then
      _err "DreamHost v1: Could not find a hosted zone for '${_fqdn}'."
      _err "Ensure the domain is managed by this DreamHost account and the token has dns:read scope."
      return 1
    fi
    _candidate="${_parent}"
  done
}

# _dh_v1_create_txt zone relname txtvalue
_dh_v1_create_txt() {
  _zone="$1"
  _relname="$2"
  _content="$3"

  _url="${DH_API_V1_BASE}/v1/dns/${_zone}"
  _body="{\"records\":[{\"name\":\"${_relname}\",\"type\":\"TXT\",\"fields\":{\"content\":\"${_content}\"}}]}"

  _dh_v1_set_headers
  _resp="$(_post "${_body}" "${_url}" "" "POST")"
  _debug2 "_dh_v1_create_txt response: ${_resp}"

  _dh_v1_wait_for_task "${_resp}" "create TXT"
}

# _dh_v1_delete_txt zone relname txtvalue
#   Fetches existing records to get the exact canonical value required by DELETE.
_dh_v1_delete_txt() {
  _zone="$1"
  _relname="$2"
  _content="$3"

  _dh_v1_set_headers
  _list="$(_get "${DH_API_V1_BASE}/v1/dns/${_zone}?name=${_relname}&type=TXT")"
  _debug2 "_dh_v1_delete_txt list: ${_list}"

  if ! _contains "${_list}" '"data"'; then
    _err "DreamHost v1: Failed to list TXT records for '${_relname}.${_zone}'."
    return 1
  fi

  _canonical="$(_dh_v1_extract_canonical_value "${_list}" "${_content}")"
  if [ -z "${_canonical}" ]; then
    _err "DreamHost v1: TXT record '${_relname}' with value '${_content}' not found in zone '${_zone}'."
    return 1
  fi

  _url="${DH_API_V1_BASE}/v1/dns/${_zone}"
  _safe_val="$(printf '%s' "${_canonical}" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  _safe_rel="$(printf '%s' "${_relname}"   | sed 's/\\/\\\\/g; s/"/\\"/g')"
  _body="{\"record\":{\"name\":\"${_safe_rel}\",\"type\":\"TXT\",\"value\":\"${_safe_val}\"}}"

  _dh_v1_set_headers
  _resp="$(_post "${_body}" "${_url}" "" "DELETE")"
  _debug2 "_dh_v1_delete_txt response: ${_resp}"

  _dh_v1_wait_for_task "${_resp}" "delete TXT"
}

# _dh_v1_extract_canonical_value json_body txtcontent
#   Returns the "value" field of the first TXT record whose value equals txtcontent.
#   Uses only sed and grep — no awk.
_dh_v1_extract_canonical_value() {
  _json="$1"
  _want="$2"

  # Flatten to one line, normalise spacing around : to remove spaces, split
  # records on },{, find the one containing our value, then extract "value".
  printf '%s' "${_json}" \
    | tr -d '\n\r' \
    | sed 's/": "/":"/g; s/": {/":{/g' \
    | sed 's/},{/}\n{/g' \
    | grep '"type":"TXT"' \
    | grep "\"${_want}\"" \
    | _egrep_o '"value":"[^"]*"' \
    | head -1 \
    | sed 's/^"value":"//; s/"$//'
}

# _dh_v1_wait_for_task json_response action_label
#   Parses taskId from a 202 response and polls until a terminal state.
_dh_v1_wait_for_task() {
  _resp="$1"
  _action="$2"

  _task_id="$(printf '%s' "${_resp}" | _egrep_o '"taskId":"[0-9]+"' | _egrep_o '[0-9]+')"
  if [ -z "${_task_id}" ]; then
    if _contains "${_resp}" '"code"'; then
      _err "DreamHost v1: ${_action} failed: ${_resp}"
      return 1
    fi
    _debug "DreamHost v1: ${_action}: no taskId, assuming synchronous success."
    return 0
  fi

  _debug "DreamHost v1: polling task ${_task_id} for ${_action}"

  _poll=0
  while [ "${_poll}" -lt "${DH_API_V1_MAX_POLL}" ]; do
    _sleep "${DH_API_V1_POLL_SLEEP}"
    _dh_v1_set_headers
    _task_resp="$(_get "${DH_API_V1_BASE}/v1/tasks/${_task_id}")"
    _debug2 "task ${_task_id}: ${_task_resp}"

    _status="$(printf '%s' "${_task_resp}" | _egrep_o '"status":"[^"]*"' | sed 's/"status":"//; s/"//')"
    _debug "task ${_task_id} status: ${_status}"

    case "${_status}" in
      success)
        _info "DreamHost v1: ${_action} completed successfully."
        return 0
        ;;
      failure|died|killed|canceled)
        _err "DreamHost v1: ${_action} task ${_task_id} ended with status '${_status}'."
        return 1
        ;;
    esac

    _poll=$((_poll + 1))
  done

  _err "DreamHost v1: ${_action} task ${_task_id} timed out after $((_poll * DH_API_V1_POLL_SLEEP)) seconds."
  return 1
}

_dh_v1_set_headers() {
  export _H1="Authorization: Bearer ${DH_API_V1_TOKEN}"
  export _H2="Content-Type: application/json"
  export _H3="Accept: application/json"
}
