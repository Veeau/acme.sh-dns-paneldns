#!/usr/bin/env sh
# shellcheck disable=SC2034
dns_paneldns_info='PanelDNS
Site: paneldns.com
Docs: github.com/hostingsimple/acme.sh-dns-paneldns
Options:
 PANELDNS_URL Base URL of your PanelDNS instance, e.g. https://app.paneldns.com
 PANELDNS_TOKEN API token. Create it with the "ACME DNS-01" preset in PanelDNS 3.159.0+ (Settings > API tokens), limited to your zones; older PanelDNS: scopes zones:read records:read records:write
 PANELDNS_TTL TTL of the challenge TXT record in seconds. Optional, default 60, range 60-86400
Issues: github.com/hostingsimple/acme.sh-dns-paneldns/issues
'
# dns_paneldns.sh — PanelDNS DNS API hook for acme.sh
# https://github.com/hostingsimple/acme.sh-dns-paneldns
#
# Usage:
#   export PANELDNS_URL="https://app.paneldns.com"
#   export PANELDNS_TOKEN='12|pdns_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'
#   acme.sh --issue --dns dns_paneldns -d "example.com" -d "*.example.com"
#
# Installation:
#   cp dns_paneldns.sh ~/.acme.sh/dnsapi/
#   chmod +x ~/.acme.sh/dnsapi/dns_paneldns.sh

PANELDNS_API_VERSION="v1"
PANELDNS_DEFAULT_TTL=60
PANELDNS_MIN_TTL=60
PANELDNS_MAX_TTL=86400
# GET /zones/{id}/records accepts per_page up to 500.
PANELDNS_PER_PAGE=500
# Upper bound on pages read while looking for a record (500 x 200 = 100 000 records).
PANELDNS_MAX_PAGES=200

########  Public functions #####################

# Usage: dns_paneldns_add _acme-challenge.www.domain.com "XKrxpRBosdIKFzxW_CT3KLZNf6q0HG9i01zxXp5CPBs"
dns_paneldns_add() {
  fulldomain="$1"
  txtvalue="$2"

  _paneldns_load_config || return 1
  _info "PanelDNS: adding TXT record for $fulldomain"

  _paneldns_find_zone "$fulldomain" || return 1
  _record_name="$(_paneldns_record_name "$fulldomain" "$_zone_name")"
  _debug "PanelDNS: record name" "$_record_name"

  _body="{\"type\":\"TXT\",\"name\":\"$_record_name\",\"content\":\"$txtvalue\",\"ttl\":$PANELDNS_TTL}"

  if ! _paneldns_api POST "zones/$_zone_id/records" "$_body"; then
    _err "PanelDNS: failed to create TXT record for $fulldomain"
    return 1
  fi
  if [ "$_paneldns_code" = "202" ]; then
    # The org's approval workflow queued the change: nothing is published yet.
    _err "PanelDNS: the record was queued for approval (HTTP 202), so the challenge cannot pass. Use a token whose user can write records without approval."
    return 1
  fi
  if [ "$_paneldns_code" = "422" ]; then
    # The zone may already hold this record: an earlier add whose response was lost
    # (a timeout, a dropped connection) created it, and acme.sh is trying again.
    _add_error="$(_paneldns_error_message)"
    if _paneldns_adopt_duplicate "$_zone_id" "$txtvalue"; then
      _savedomainconf "$(_paneldns_cache_key "$fulldomain" "$txtvalue")" "$_zone_id:$_record_id"
      _info "PanelDNS: TXT record already present (id=$_record_id); using it"
      return 0
    fi
    _err "PanelDNS: failed to create TXT record for $fulldomain (HTTP 422): $_add_error"
    return 1
  fi
  if [ "$_paneldns_code" != "201" ] && [ "$_paneldns_code" != "200" ]; then
    _err "PanelDNS: failed to create TXT record for $fulldomain (HTTP $_paneldns_code): $(_paneldns_error_message)"
    return 1
  fi

  _record_id="$(_paneldns_first_id "$_paneldns_response")"
  if [ -z "$_record_id" ]; then
    _err "PanelDNS: unexpected response creating TXT record: $_paneldns_response"
    return 1
  fi

  # Remember the ID under FQDN + value: -d example.com -d '*.example.com' adds two
  # values at the same name, and each cleanup must delete its own record.
  _savedomainconf "$(_paneldns_cache_key "$fulldomain" "$txtvalue")" "$_zone_id:$_record_id"

  _info "PanelDNS: TXT record created (id=$_record_id)"
  return 0
}

# Usage: dns_paneldns_rm _acme-challenge.www.domain.com "XKrxpRBosdIKFzxW_CT3KLZNf6q0HG9i01zxXp5CPBs"
dns_paneldns_rm() {
  fulldomain="$1"
  txtvalue="$2"

  _paneldns_load_config || return 1
  _info "PanelDNS: removing TXT record for $fulldomain"

  _cache_key="$(_paneldns_cache_key "$fulldomain" "$txtvalue")"
  _cached="$(_readdomainconf "$_cache_key")"

  if [ -n "$_cached" ]; then
    _zone_id="${_cached%%:*}"
    _record_id="${_cached#*:}"
    _debug "PanelDNS: cached record" "zone=$_zone_id id=$_record_id"
    if _paneldns_delete "$_zone_id" "$_record_id" && [ "$_paneldns_code" != "404" ]; then
      _cleardomainconf "$_cache_key"
      _info "PanelDNS: TXT record removed"
      return 0
    fi
    if [ "$_paneldns_code" = "202" ]; then
      return 1
    fi
    # 404: the ID is gone, but a zone sync may have stored the record under a new ID.
    _debug "PanelDNS: cached record $_record_id not deleted (HTTP $_paneldns_code); searching by value"
  fi

  # No usable cached ID: find the record by its value across every page.
  _paneldns_find_zone "$fulldomain" || return 1
  _paneldns_find_txt_ids "$_zone_id" "$txtvalue" || return 1

  if [ -z "$_found_ids" ]; then
    _info "PanelDNS: TXT record not found; already removed or never created"
    _cleardomainconf "$_cache_key"
    return 0
  fi

  for _record_id in $_found_ids; do
    _paneldns_delete "$_zone_id" "$_record_id" || return 1
  done

  _cleardomainconf "$_cache_key"
  _info "PanelDNS: TXT record removed"
  return 0
}

####################  Private functions below ##################################

_paneldns_load_config() {
  PANELDNS_URL="${PANELDNS_URL:-$(_readaccountconf_mutable PANELDNS_URL)}"
  PANELDNS_TOKEN="${PANELDNS_TOKEN:-$(_readaccountconf_mutable PANELDNS_TOKEN)}"
  PANELDNS_TTL="${PANELDNS_TTL:-$(_readaccountconf_mutable PANELDNS_TTL)}"

  if [ -z "$PANELDNS_URL" ]; then
    _err "PANELDNS_URL is not set. Set it with: export PANELDNS_URL=https://app.paneldns.com"
    return 1
  fi
  if [ -z "$PANELDNS_TOKEN" ]; then
    _err "PANELDNS_TOKEN is not set. Create an API token in PanelDNS with the \"ACME DNS-01\" preset (PanelDNS 3.159.0 or later), or with scopes zones:read, records:read and records:write on older versions."
    return 1
  fi

  # Strip trailing slashes
  while [ "${PANELDNS_URL%/}" != "$PANELDNS_URL" ]; do
    PANELDNS_URL="${PANELDNS_URL%/}"
  done

  _saveaccountconf_mutable PANELDNS_URL "$PANELDNS_URL"
  _saveaccountconf_mutable PANELDNS_TOKEN "$PANELDNS_TOKEN"

  if [ -n "$PANELDNS_TTL" ]; then
    _ttl="$PANELDNS_TTL"
    if ! _paneldns_is_uint "$_ttl"; then
      _err "PANELDNS_TTL must be a whole number of seconds ($PANELDNS_MIN_TTL-$PANELDNS_MAX_TTL), got: $_ttl"
      return 1
    fi
    # Strip leading zeros so the comparison is decimal.
    _ttl="$(printf '%s' "$_ttl" | sed 's/^0*//')"
    _ttl="${_ttl:-0}"
    if [ "${#_ttl}" -gt 6 ] || [ "$_ttl" -gt "$PANELDNS_MAX_TTL" ]; then
      _info "PanelDNS: PANELDNS_TTL $PANELDNS_TTL is above $PANELDNS_MAX_TTL; using $PANELDNS_MAX_TTL"
      _ttl="$PANELDNS_MAX_TTL"
    elif [ "$_ttl" -lt "$PANELDNS_MIN_TTL" ]; then
      _info "PanelDNS: PANELDNS_TTL $PANELDNS_TTL is below $PANELDNS_MIN_TTL; using $PANELDNS_MIN_TTL"
      _ttl="$PANELDNS_MIN_TTL"
    fi
    PANELDNS_TTL="$_ttl"
    _saveaccountconf_mutable PANELDNS_TTL "$PANELDNS_TTL"
  else
    PANELDNS_TTL="$PANELDNS_DEFAULT_TTL"
  fi
  _debug "PanelDNS: TTL" "$PANELDNS_TTL"
  return 0
}

_paneldns_is_uint() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
  esac
  return 0
}

# Sets _zone_id and _zone_name to the longest PanelDNS zone containing $1.
# For _acme-challenge.sub.example.com it asks for _acme-challenge.sub.example.com,
# sub.example.com, then example.com (?name= is an exact, case-insensitive match).
_paneldns_find_zone() {
  _zone_id=""
  _zone_name=""
  _candidate="$(printf '%s' "$1" | _lower_case | sed 's/\.*$//')"

  while [ -n "$_candidate" ]; do
    # A single label (a TLD) is never a PanelDNS zone.
    case "$_candidate" in
      *.*) ;;
      *) break ;;
    esac

    _debug "PanelDNS: looking for zone" "$_candidate"
    if ! _paneldns_api GET "zones?name=$(_paneldns_urlencode "$_candidate")"; then
      _err "PanelDNS: zone lookup failed for $_candidate"
      return 1
    fi
    if [ "$_paneldns_code" != "200" ]; then
      _err "PanelDNS: zone lookup failed (HTTP $_paneldns_code): $(_paneldns_error_message)"
      return 1
    fi

    if _contains "$_paneldns_response" "\"name\":\"$_candidate\""; then
      _id="$(_paneldns_first_id "$_paneldns_response")"
      if [ -n "$_id" ]; then
        _zone_id="$_id"
        _zone_name="$_candidate"
        _debug "PanelDNS: zone found" "$_zone_name (id=$_zone_id)"
        return 0
      fi
    fi

    _candidate="${_candidate#*.}"
  done

  _err "PanelDNS: no zone found for $1; check the zone exists in PanelDNS, the token's organisation owns it, and the token is allowed to see it (a token made with the ACME DNS-01 preset only sees the zones it was given, and a CNAME-delegated challenge also needs the target zone)"
  return 1
}

# Prints $1 relative to zone $2, or @ for the zone apex.
_paneldns_record_name() {
  _rn_fqdn="$(printf '%s' "$1" | _lower_case | sed 's/\.*$//')"
  if [ "$_rn_fqdn" = "$2" ]; then
    printf '%s' "@"
  else
    printf '%s' "${_rn_fqdn%."$2"}"
  fi
}

# Sets _found_ids to the IDs of TXT records in zone $1 whose content is $2,
# reading every page of the zone's records.
_paneldns_find_txt_ids() {
  _found_ids=""
  _page=1
  while [ "$_page" -le "$PANELDNS_MAX_PAGES" ]; do
    if ! _paneldns_api GET "zones/$1/records?per_page=$PANELDNS_PER_PAGE&page=$_page"; then
      _err "PanelDNS: failed to list records of zone $1"
      return 1
    fi
    if [ "$_paneldns_code" != "200" ]; then
      _err "PanelDNS: failed to list records (HTTP $_paneldns_code): $(_paneldns_error_message)"
      return 1
    fi

    # One record object per line; a challenge value is base64url, so it needs no escaping.
    _records="$(printf '%s' "$_paneldns_response" | sed 's/": */":/g' | tr '{}' '\n\n')"
    _matches="$(printf '%s\n' "$_records" | grep '"type":"TXT"' | grep -F -e "\"content\":\"$2\"" -e "\"content\":\"\\\"$2\\\"\"")"
    for _id in $(printf '%s\n' "$_matches" | _egrep_o '"id":[0-9]+' | cut -d : -f 2); do
      _found_ids="$_found_ids $_id"
    done

    _count="$(printf '%s\n' "$_records" | grep -c '"type":')"
    _total="$(printf '%s' "$_paneldns_response" | sed 's/": */":/g' | _egrep_o '"total":[0-9]+' | _tail_n 1 | cut -d : -f 2)"
    _debug "PanelDNS: records page" "page=$_page count=$_count total=$_total"
    if [ "$_count" -lt "$PANELDNS_PER_PAGE" ] || [ -z "$_total" ] || [ $((_page * PANELDNS_PER_PAGE)) -ge "$_total" ]; then
      break
    fi
    _page=$((_page + 1))
  done
  _debug "PanelDNS: matching record IDs" "$_found_ids"
  return 0
}

# After a 422 to the add of TXT value $2 in zone $1, sets _record_id to the record the
# zone already holds with that value and returns 0, or returns 1 when the 422 is any
# other refusal. PanelDNS names a duplicate with "reason":"duplicate_record" and its
# "record_id"; without them (older PanelDNS), the zone's records are searched for the
# value: a challenge value is a fresh random digest, so a TXT record holding it is the
# one an earlier add made, never someone else's.
_paneldns_adopt_duplicate() {
  _record_id=""
  _dup_body="$(printf '%s' "$_paneldns_response" | sed 's/": */":/g')"
  _dup_reason="$(printf '%s' "$_dup_body" | _egrep_o '"reason":"[^"]*"' | _head_n 1 | cut -d '"' -f 4)"
  if [ -n "$_dup_reason" ] && [ "$_dup_reason" != "duplicate_record" ]; then
    return 1
  fi
  if [ "$_dup_reason" = "duplicate_record" ]; then
    _record_id="$(printf '%s' "$_dup_body" | _egrep_o '"record_id":[0-9]+' | _head_n 1 | cut -d : -f 2)"
    if [ -n "$_record_id" ]; then
      return 0
    fi
  fi
  _paneldns_find_txt_ids "$1" "$2" || return 1
  for _id in $_found_ids; do
    _record_id="$_id"
    return 0
  done
  return 1
}

# Deletes record $2 in zone $1. A 404 means it is already gone.
_paneldns_delete() {
  if ! _paneldns_api DELETE "zones/$1/records/$2"; then
    _err "PanelDNS: failed to delete record $2"
    return 1
  fi
  case "$_paneldns_code" in
    200 | 204 | 404)
      return 0
      ;;
    202)
      _err "PanelDNS: the delete was queued for approval (HTTP 202); TXT record $2 is still published"
      return 1
      ;;
  esac
  _err "PanelDNS: failed to delete record $2 (HTTP $_paneldns_code): $(_paneldns_error_message)"
  return 1
}

# Usage: _paneldns_api METHOD path [json-body]
# Sets _paneldns_response and _paneldns_code (the HTTP status).
_paneldns_api() {
  _method="$1"
  _url="$PANELDNS_URL/api/$PANELDNS_API_VERSION/$2"
  _paneldns_code=""

  export _H1="Authorization: Bearer $PANELDNS_TOKEN"
  export _H2="Accept: application/json"
  export _H3=""

  if [ "$_method" = "GET" ]; then
    _paneldns_response="$(_get "$_url")"
  else
    _paneldns_response="$(_post "$3" "$_url" "" "$_method" "application/json")"
  fi
  _ret="$?"
  if [ "$_ret" != "0" ]; then
    _debug "PanelDNS: request failed" "$_method $_url ret=$_ret"
    return 1
  fi

  _paneldns_code="$(grep "^HTTP" "$HTTP_HEADER" | _tail_n 1 | cut -d " " -f 2 | tr -d "\\r\\n")"
  _debug2 "PanelDNS: response" "$_method $_url HTTP $_paneldns_code $_paneldns_response"
  return 0
}

# Prints the first "id" in a JSON response (zone or record objects list it first).
_paneldns_first_id() {
  printf '%s' "$1" | sed 's/": */":/g' | _egrep_o '"id":[0-9]+' | _head_n 1 | cut -d : -f 2
}

# Prints PanelDNS's {"error": "..."} (or Laravel's "message") from the last response.
_paneldns_error_message() {
  _msg="$(printf '%s' "$_paneldns_response" | _egrep_o '"(error|message)": *"[^"]*"' | _head_n 1 | cut -d '"' -f 4)"
  printf '%s' "${_msg:-$_paneldns_response}"
  # A 403 with "reason":"token_restricted" means the token's zone/record limits refused the call.
  if _contains "$_paneldns_response" 'token_restricted'; then
    printf '%s' " (token_restricted: this API token is limited to certain zones and records; create it with the \"ACME DNS-01\" preset for the zone being validated, and for the CNAME target zone if the challenge is delegated)"
  fi
}

# Domain-conf key for the record created for FQDN $1 with value $2.
_paneldns_cache_key() {
  printf 'PANELDNS_RECORD_%s' "$(printf '%s_%s' "$1" "$2" | tr -c 'A-Za-z0-9_' '_')"
}

_paneldns_urlencode() {
  # Zone names are letters, digits, hyphens, underscores and dots; encode the rest.
  printf '%s' "$1" | sed 's/%/%25/g; s/ /%20/g; s/+/%2B/g; s/&/%26/g; s/#/%23/g; s/?/%3F/g'
}
