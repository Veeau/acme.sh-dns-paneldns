#!/usr/bin/env sh
# dns_paneldns.sh — PanelDNS DNS API hook for acme.sh
# https://github.com/Veeau/acme.sh-dns-paneldns
#
# Required environment variables:
#   PANELDNS_URL    Base URL of your PanelDNS instance (no trailing slash)
#                   e.g. https://app.paneldns.com
#   PANELDNS_TOKEN  Bearer token with scopes: zones:read records:read records:write
#
# Usage:
#   export PANELDNS_URL="https://app.paneldns.com"
#   export PANELDNS_TOKEN="dnsm_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
#   acme.sh --issue --dns dns_paneldns -d "*.example.com" -d "example.com"
#
# Installation:
#   cp dns_paneldns.sh ~/.acme.sh/dnsapi/
#   chmod +x ~/.acme.sh/dnsapi/dns_paneldns.sh

PANELDNS_API_VERSION="v1"

dns_paneldns_add() {
  fulldomain="$1"
  txtvalue="$2"

  _paneldns_load_credentials || return 1
  _info "PanelDNS: adding TXT record for $fulldomain"

  _zone_id=""
  _zone_name=""
  _paneldns_find_zone "$fulldomain" || return 1

  # Record name relative to zone root
  _record_name="${fulldomain%."$_zone_name"}"

  _body="{\"type\":\"TXT\",\"name\":\"$_record_name\",\"content\":\"$txtvalue\",\"ttl\":60}"

  export _H1="Authorization: Bearer $PANELDNS_TOKEN"
  export _H2="Content-Type: application/json"
  export _H3="Accept: application/json"

  response=$(_post "$_body" "$PANELDNS_URL/api/$PANELDNS_API_VERSION/zones/$_zone_id/records" "" "POST")
  _post_code="$?"

  if [ "$_post_code" -ne 0 ] || ! _contains "$response" '"id"'; then
    _err "PanelDNS: failed to create TXT record. Response: $response"
    return 1
  fi

  _record_id=$(echo "$response" | _egrep_o '"id":[0-9]+' | head -1 | tr -d '"' | tr -d 'i' | tr -d 'd' | tr -d ':')
  _savedomainconf "PANELDNS_RECORD_ID_$(echo "$fulldomain" | tr '.:-' '___')" "$_record_id"

  _info "PanelDNS: TXT record created (id=$_record_id)"
  return 0
}

dns_paneldns_rm() {
  fulldomain="$1"
  txtvalue="$2"

  _paneldns_load_credentials || return 1
  _info "PanelDNS: removing TXT record for $fulldomain"

  _zone_id=""
  _zone_name=""
  _paneldns_find_zone "$fulldomain" || return 1

  # Try cached record ID first (avoids an extra API call)
  _safe_key="PANELDNS_RECORD_ID_$(echo "$fulldomain" | tr '.:-' '___')"
  _record_id="$(_readdomainconf "$_safe_key")"

  if [ -z "$_record_id" ]; then
    # Fall back: query all records and match by content
    export _H1="Authorization: Bearer $PANELDNS_TOKEN"
    export _H2="Accept: application/json"
    _resp=$(_get "$PANELDNS_URL/api/$PANELDNS_API_VERSION/zones/$_zone_id/records")
    _record_id=$(echo "$_resp" | \
      _egrep_o '"id":[0-9]+[^}]*"content":"'"$txtvalue"'"' | \
      _egrep_o '"id":[0-9]+' | head -1 | \
      tr -d '"' | tr -d 'i' | tr -d 'd' | tr -d ':')
  fi

  if [ -z "$_record_id" ]; then
    _info "PanelDNS: TXT record not found — already removed or never created"
    return 0
  fi

  export _H1="Authorization: Bearer $PANELDNS_TOKEN"
  export _H2="Accept: application/json"
  _post "" "$PANELDNS_URL/api/$PANELDNS_API_VERSION/zones/$_zone_id/records/$_record_id" "" "DELETE"

  _cleardomainconf "$_safe_key"
  _info "PanelDNS: TXT record removed"
  return 0
}

#################### private helpers ####################

_paneldns_load_credentials() {
  PANELDNS_URL="${PANELDNS_URL:-$(_readaccountconf_mutable PANELDNS_URL)}"
  PANELDNS_TOKEN="${PANELDNS_TOKEN:-$(_readaccountconf_mutable PANELDNS_TOKEN)}"

  if [ -z "$PANELDNS_URL" ]; then
    _err "PANELDNS_URL is not set. Set it with: export PANELDNS_URL=https://app.paneldns.com"
    return 1
  fi
  if [ -z "$PANELDNS_TOKEN" ]; then
    _err "PANELDNS_TOKEN is not set. Create a token at: \$PANELDNS_URL/api-tokens"
    return 1
  fi

  # Strip trailing slash
  PANELDNS_URL="${PANELDNS_URL%/}"

  _saveaccountconf_mutable PANELDNS_URL "$PANELDNS_URL"
  _saveaccountconf_mutable PANELDNS_TOKEN "$PANELDNS_TOKEN"
  return 0
}

_paneldns_find_zone() {
  # Walk up domain labels to find the matching PanelDNS zone.
  # For _acme-challenge.sub.example.com we try sub.example.com, then example.com.
  _candidate="${1#*.}"  # strip leftmost label (_acme-challenge)

  while [ -n "$_candidate" ]; do
    _debug "PanelDNS: looking for zone: $_candidate"

    export _H1="Authorization: Bearer $PANELDNS_TOKEN"
    export _H2="Accept: application/json"
    _resp=$(_get "$PANELDNS_URL/api/$PANELDNS_API_VERSION/zones?name=$(_paneldns_urlencode "$_candidate")")

    _id=$(echo "$_resp" | _egrep_o '"id":[0-9]+' | head -1 | \
          tr -d '"' | tr -d 'i' | tr -d 'd' | tr -d ':')

    if [ -n "$_id" ]; then
      _zone_id="$_id"
      _zone_name="$_candidate"
      _debug "PanelDNS: zone found: $_zone_name (id=$_zone_id)"
      return 0
    fi

    # Stop at single-label (TLD alone is never a zone)
    if ! echo "$_candidate" | grep -q '\.'; then
      break
    fi
    _candidate="${_candidate#*.}"
  done

  _err "PanelDNS: no zone found for $1 — check the zone exists in your PanelDNS account"
  return 1
}

_paneldns_urlencode() {
  # Minimal URL encoding for domain names (replace dots with %2E not needed,
  # but spaces/special chars must go)
  printf '%s' "$1" | sed 's/ /%20/g; s/+/%2B/g; s/&/%26/g'
}
