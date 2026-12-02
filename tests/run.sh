#!/usr/bin/env sh
# Tests dns_paneldns.sh against a local stub of the PanelDNS API.
#
#   sh tests/run.sh            # uses python3 (set PYTHON=... to override)
#
# Needs: sh, curl, python3. Never contacts a real PanelDNS.

# No set -u: acme.sh does not run hooks with it, so neither do the tests.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PYTHON="${PYTHON:-python3}"
WORK="$(mktemp -d 2>/dev/null || mktemp -d -t paneldns)"
PORT_FILE="$WORK/port"

# The stub must not hold this script's stdout open, or a pipe reading it never ends.
"$PYTHON" "$ROOT/tests/stub_server.py" "$PORT_FILE" >"$WORK/stub.log" 2>&1 &
STUB_PID=$!
cleanup() {
  [ -s "$PORT_FILE" ] && curl -s -m 5 -X POST "http://127.0.0.1:$(cat "$PORT_FILE")/_shutdown" >/dev/null 2>&1
  kill "$STUB_PID" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

i=0
while [ ! -s "$PORT_FILE" ] && [ "$i" -lt 100 ]; do
  sleep 0.1
  i=$((i + 1))
done
[ -s "$PORT_FILE" ] || {
  echo "stub server did not start" >&2
  exit 1
}
STUB="http://127.0.0.1:$(cat "$PORT_FILE")"

export ACCOUNT_CONF_PATH="$WORK/account.conf"
export DOMAIN_CONF="$WORK/domain.conf"
export HTTP_HEADER="$WORK/http.header"
export TEST_LOG="$WORK/test.log"

# shellcheck source=tests/acme_shim.sh
. "$ROOT/tests/acme_shim.sh"
# shellcheck source=dns_paneldns.sh
. "$ROOT/dns_paneldns.sh"

PASS=0
FAIL=0

ok() {
  PASS=$((PASS + 1))
  printf 'ok   %s\n' "$1"
}

not_ok() {
  FAIL=$((FAIL + 1))
  printf 'FAIL %s\n' "$1"
  [ -f "$TEST_LOG" ] && sed 's/^/     | /' "$TEST_LOG"
}

check() {
  # check <description> <command...>
  _d="$1"
  shift
  if "$@"; then ok "$_d"; else not_ok "$_d"; fi
}

control() {
  # control <name> [json]
  if [ $# -gt 1 ]; then
    printf '%s' "$2" >"$WORK/control.json"
    curl -s -X POST -H "Content-Type: application/json" --data-binary "@$WORK/control.json" "$STUB/_$1"
  else
    curl -s "$STUB/_$1"
  fi
}

# Prints the TXT contents stored at <name>, one per line, sorted.
txt_at() {
  control state | "$PYTHON" -c '
import json, sys
name = sys.argv[1]
for r in json.load(sys.stdin)["records"]:
    if r["type"] == "TXT" and r["name"] == name:
        print(r["content"])
' "$1" | tr -d '\r' | sort
}

ttl_of() {
  control state | "$PYTHON" -c '
import json, sys
for r in json.load(sys.stdin)["records"]:
    if r["content"] == sys.argv[1]:
        print(r["ttl"])
' "$1" | tr -d '\r'
}

fresh() {
  # fresh <zones-json>: new stub state, empty acme.sh config, default env
  control reset "{\"zones\": $1}" >/dev/null
  rm -f "$ACCOUNT_CONF_PATH" "$DOMAIN_CONF" "$TEST_LOG"
  # shellcheck disable=SC2034 # read by the sourced dns_paneldns.sh hook
  PANELDNS_URL="$STUB/"
  PANELDNS_TOKEN="1|pdns_test"
  unset PANELDNS_TTL
}

eq() { [ "$1" = "$2" ] || {
  printf '     expected: %s\n     got:      %s\n' "$2" "$1"
  return 1
}; }

V1="apexValue_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
V2="wildValue-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
NL='
'

# ── 1. -d example.com -d '*.example.com': two values at one name ─────────────
fresh '["example.com"]'
dns_paneldns_add "_acme-challenge.example.com" "$V1"
check "wildcard+apex: first add succeeds" eq "$?" 0
dns_paneldns_add "_acme-challenge.example.com" "$V2"
check "wildcard+apex: second add succeeds" eq "$?" 0
check "wildcard+apex: both TXT records exist" eq "$(txt_at _acme-challenge)" "$V1$NL$V2"
check "wildcard+apex: TTL defaults to 60" eq "$(ttl_of "$V1")" 60
dns_paneldns_rm "_acme-challenge.example.com" "$V1"
check "wildcard+apex: first rm succeeds" eq "$?" 0
check "wildcard+apex: first rm removed only its own value" eq "$(txt_at _acme-challenge)" "$V2"
dns_paneldns_rm "_acme-challenge.example.com" "$V2"
check "wildcard+apex: second rm succeeds" eq "$?" 0
check "wildcard+apex: no TXT record left behind" eq "$(txt_at _acme-challenge)" ""
check "wildcard+apex: record-ID cache cleared" eq "$(grep -c PANELDNS_RECORD "$DOMAIN_CONF")" 0
check "wildcard+apex: removal used cached IDs, no record listing" eq "$(control log | grep -c 'records?')" 0

# ── 2. same, but cleanup runs without the cache (fallback by value) ─────────
fresh '["example.com"]'
dns_paneldns_add "_acme-challenge.example.com" "$V1"
dns_paneldns_add "_acme-challenge.example.com" "$V2"
rm -f "$DOMAIN_CONF"
dns_paneldns_rm "_acme-challenge.example.com" "$V2"
check "no cache: rm by value succeeds" eq "$?" 0
check "no cache: rm removed only its own value" eq "$(txt_at _acme-challenge)" "$V1"
dns_paneldns_rm "_acme-challenge.example.com" "$V1"
check "no cache: no TXT record left behind" eq "$(txt_at _acme-challenge)" ""

# ── 3. fallback pages through every records page ────────────────────────────
fresh '["example.com"]'
SEED="$("$PYTHON" -c '
import json
recs = [{"name": "_a%04d" % i, "type": "TXT", "content": "other-%d" % i} for i in range(1200)]
recs.append({"name": "_acme-challenge", "type": "TXT", "content": "'"$V1"'"})
print(json.dumps({"zone": "example.com", "records": recs}))
' | tr -d '\r')"
control seed "$SEED" >/dev/null
dns_paneldns_rm "_acme-challenge.example.com" "$V1"
check "paging: rm succeeds" eq "$?" 0
check "paging: record on page 3 was deleted" eq "$(txt_at _acme-challenge)" ""
check "paging: read pages 1-3 at per_page=500" eq "$(control log | grep -o 'per_page=500&page=[0-9]*' | tr '\n' ' ')" "per_page=500&page=1 per_page=500&page=2 per_page=500&page=3 "
check "paging: other records untouched" eq "$(control state | grep -o '"other-' | wc -l | tr -d ' ')" 1200

# ── 4. PANELDNS_TTL ──────────────────────────────────────────────────────────
for case in "300:300" "30:60" "100000:86400" "0060:60"; do
  fresh '["example.com"]'
  PANELDNS_TTL="${case%%:*}"
  dns_paneldns_add "_acme-challenge.example.com" "$V1"
  check "TTL ${case%%:*} is sent as ${case#*:}" eq "$(ttl_of "$V1")" "${case#*:}"
  check "TTL ${case%%:*} saved to account conf as ${case#*:}" eq "$(_readaccountconf_mutable PANELDNS_TTL)" "${case#*:}"
done

fresh '["example.com"]'
PANELDNS_TTL=300
dns_paneldns_add "_acme-challenge.example.com" "$V1"
unset PANELDNS_TTL
dns_paneldns_add "_acme-challenge.example.com" "$V2"
check "TTL: saved value is reused on renewal" eq "$(ttl_of "$V2")" 300

fresh '["example.com"]'
# shellcheck disable=SC2034 # read by the sourced dns_paneldns.sh hook
PANELDNS_TTL=abc
dns_paneldns_add "_acme-challenge.example.com" "$V1" 2>/dev/null
check "TTL: non-numeric value is rejected" eq "$?" 1
check "TTL: nothing created for a bad TTL" eq "$(txt_at _acme-challenge)" ""

# ── 5. zone discovery ────────────────────────────────────────────────────────
fresh '["example.com", "sub.example.com"]'
dns_paneldns_add "_acme-challenge.WWW.Sub.Example.com." "$V1"
check "zones: trailing dot + mixed case add succeeds" eq "$?" 0
check "zones: longest zone wins, name relative to it" eq "$(control state | grep -o '"zone_id":2,"remote_id":null,"name":"_acme-challenge.www"' | wc -l | tr -d ' ')" 1
check "zones: no lookup sent a trailing dot" eq "$(control log | grep -c 'name=[^&]*\.$')" 0
dns_paneldns_rm "_acme-challenge.www.sub.example.com" "$V1"
check "zones: rm succeeds" eq "$(txt_at _acme-challenge.www)" ""

fresh '["example.com"]'
dns_paneldns_add "_acme-challenge.example.org" "$V1" 2>/dev/null
check "zones: unknown zone fails" eq "$?" 1

# --challenge-alias / --domain-alias may point straight at a zone apex.
fresh '["acme-alias.net"]'
dns_paneldns_add "acme-alias.net" "$V1"
check "zones: TXT at a zone apex is written as @" eq "$(txt_at @)" "$V1"

# ── 6. stale cached ID and quoted content ───────────────────────────────────
fresh '["example.com"]'
dns_paneldns_add "_acme-challenge.example.com" "$V1"
_savedomainconf "$(_paneldns_cache_key "_acme-challenge.example.com" "$V1")" "1:999999"
dns_paneldns_rm "_acme-challenge.example.com" "$V1"
check "stale cache: rm succeeds" eq "$?" 0
check "stale cache: record found by value and deleted" eq "$(txt_at _acme-challenge)" ""

fresh '["example.com"]'
control seed "{\"zone\": \"example.com\", \"records\": [{\"name\": \"_acme-challenge\", \"type\": \"TXT\", \"content\": \"\\\"$V1\\\"\"}]}" >/dev/null
dns_paneldns_rm "_acme-challenge.example.com" "$V1"
check "quoted content: record found and deleted" eq "$(txt_at _acme-challenge)" ""

# ── 7. a retried add after a lost response adopts the record ────────────────
fresh '["example.com"]'
control config '{"lose_next_create": true}' >/dev/null
dns_paneldns_add "_acme-challenge.example.com" "$V1" 2>/dev/null
check "lost response: first add fails" eq "$?" 1
check "lost response: the record was stored all the same" eq "$(txt_at _acme-challenge)" "$V1"
dns_paneldns_add "_acme-challenge.example.com" "$V1"
check "lost response: retried add succeeds" eq "$?" 0
check "lost response: retry added no second record" eq "$(txt_at _acme-challenge)" "$V1"
check "lost response: adopted by record_id, no record listing" eq "$(control log | grep -c 'records?')" 0
check "lost response: adopted ID cached" eq "$(_readdomainconf "$(_paneldns_cache_key "_acme-challenge.example.com" "$V1")")" "1:1001"
dns_paneldns_rm "_acme-challenge.example.com" "$V1"
check "lost response: rm succeeds" eq "$?" 0
check "lost response: no TXT record left behind" eq "$(txt_at _acme-challenge)" ""
check "lost response: exactly one DELETE" eq "$(control log | grep -o '"DELETE ' | wc -l | tr -d ' ')" 1

# Same against a PanelDNS that answers a duplicate without reason/record_id.
fresh '["example.com"]'
control config '{"lose_next_create": true, "legacy_duplicate": true}' >/dev/null
dns_paneldns_add "_acme-challenge.example.com" "$V1" 2>/dev/null
dns_paneldns_add "_acme-challenge.example.com" "$V2"
dns_paneldns_add "_acme-challenge.example.com" "$V1"
check "legacy duplicate: retried add succeeds" eq "$?" 0
check "legacy duplicate: found by value with one record listing" eq "$(control log | grep -c 'records?')" 1
dns_paneldns_rm "_acme-challenge.example.com" "$V1"
check "legacy duplicate: rm removed only the adopted record" eq "$(txt_at _acme-challenge)" "$V2"
check "legacy duplicate: exactly one DELETE" eq "$(control log | grep -o '"DELETE ' | wc -l | tr -d ' ')" 1

# Any other 422 is still an error.
fresh '["example.com"]'
control config '{"refuse_create": {"error": "Record type TXT is not allowed on this package.", "reason": "type_not_allowed"}}' >/dev/null
dns_paneldns_add "_acme-challenge.example.com" "$V1" 2>/dev/null
check "other 422 with a reason: add fails" eq "$?" 1
check "other 422 with a reason: PanelDNS error is shown" eq "$(grep -c 'HTTP 422): Record type TXT is not allowed' "$TEST_LOG")" 1
check "other 422 with a reason: no record listing" eq "$(control log | grep -c 'records?')" 0

fresh '["example.com"]'
control config '{"refuse_create": {"error": "Record limit reached."}}' >/dev/null
dns_paneldns_add "_acme-challenge.example.com" "$V1" 2>/dev/null
check "other 422 without a reason: add fails" eq "$?" 1
check "other 422 without a reason: PanelDNS error is shown" eq "$(grep -c 'HTTP 422): Record limit reached.' "$TEST_LOG")" 1
check "other 422 without a reason: nothing cached" eq "$(cat "$DOMAIN_CONF" 2>/dev/null | grep -c PANELDNS_RECORD)" 0

# ── 8. errors ────────────────────────────────────────────────────────────────
fresh '["example.com"]'
control config '{"queue_writes": true}' >/dev/null
dns_paneldns_add "_acme-challenge.example.com" "$V1" 2>/dev/null
check "approval queue (202): add fails" eq "$?" 1
check "approval queue (202): error explains why" eq "$(grep -c 'queued for approval' "$TEST_LOG")" 1

fresh '["example.com"]'
PANELDNS_TOKEN="1|pdns_wrong"
dns_paneldns_add "_acme-challenge.example.com" "$V1" 2>/dev/null
check "bad token: add fails" eq "$?" 1
check "bad token: PanelDNS error is shown" eq "$(grep -c 'HTTP 401' "$TEST_LOG")" 1

fresh '["example.com"]'
# shellcheck disable=SC2034 # read by the sourced dns_paneldns.sh hook
PANELDNS_TOKEN=""
dns_paneldns_add "_acme-challenge.example.com" "$V1" 2>/dev/null
check "missing token: add fails" eq "$?" 1

fresh '["example.com"]'
dns_paneldns_add "_acme-challenge.example.com" "$V1"
check "credentials saved: URL without trailing slash" eq "$(_readaccountconf_mutable PANELDNS_URL)" "$STUB"
check "credentials saved: token" eq "$(_readaccountconf_mutable PANELDNS_TOKEN)" "1|pdns_test"

_paneldns_response='{"ok":false,"error":"This token may not create a A record named www in this zone.","code":403,"reason":"token_restricted"}'
_tr_msg="$(_paneldns_error_message)"
check "token_restricted: message keeps PanelDNS error" eq "$(printf '%s' "$_tr_msg" | grep -c 'may not create')" 1
check "token_restricted: message names the ACME DNS-01 preset" eq "$(printf '%s' "$_tr_msg" | grep -c 'ACME DNS-01')" 1
_paneldns_response='{"ok":false,"error":"Zone not found.","code":404}'
check "plain error: message unchanged" eq "$(_paneldns_error_message)" "Zone not found."

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
