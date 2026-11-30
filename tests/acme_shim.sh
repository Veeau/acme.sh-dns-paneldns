#!/usr/bin/env sh
# Minimal stand-ins for the acme.sh helpers dns_paneldns.sh calls, so the hook
# can be tested without acme.sh or a real CA. Behaviour follows acme.sh:
#  - _get/_post call curl with --dump-header "$HTTP_HEADER" and return curl's
#    exit code (no --fail, so HTTP 4xx/5xx still return 0 and the body);
#  - _post passes -X <method>, the Content-Type in $5 and _H1.._H5 as headers;
#  - *_conf_mutable / *domainconf store KEY=VALUE lines in plain files.
# Required: ACCOUNT_CONF_PATH, DOMAIN_CONF, HTTP_HEADER, TEST_LOG.

_info() { printf '[info] %s\n' "$*" >>"$TEST_LOG"; }
_err() { printf '[error] %s\n' "$*" >>"$TEST_LOG"; printf '[error] %s\n' "$*" >&2; }
_debug() { [ -n "${DEBUG:-}" ] && printf '[debug] %s\n' "$*" >>"$TEST_LOG"; return 0; }
_debug2() { [ -n "${DEBUG:-}" ] && printf '[debug2] %s\n' "$*" >>"$TEST_LOG"; return 0; }

_contains() {
  _str="$1"
  _sub="$2"
  echo "$_str" | grep -F -- "$_sub" >/dev/null 2>&1
}

_egrep_o() { grep -E -o -- "$1" 2>/dev/null; }
_lower_case() { tr '[:upper:]' '[:lower:]'; }
_head_n() { head -n "$1"; }
_tail_n() { tail -n "$1"; }

_shim_read() {
  [ -f "$1" ] || return 0
  grep "^$2=" "$1" | tail -n 1 | cut -d = -f 2-
}

_shim_write() {
  touch "$1"
  _tmp="$1.tmp"
  grep -v "^$2=" "$1" >"$_tmp" || true
  printf '%s=%s\n' "$2" "$3" >>"$_tmp"
  mv "$_tmp" "$1"
}

_shim_clear() {
  [ -f "$1" ] || return 0
  _tmp="$1.tmp"
  grep -v "^$2=" "$1" >"$_tmp" || true
  mv "$_tmp" "$1"
}

_readaccountconf_mutable() { _shim_read "$ACCOUNT_CONF_PATH" "SAVED_$1"; }
_saveaccountconf_mutable() { _shim_write "$ACCOUNT_CONF_PATH" "SAVED_$1" "$2"; }
_readdomainconf() { _shim_read "$DOMAIN_CONF" "$1"; }
_savedomainconf() { _shim_write "$DOMAIN_CONF" "$1" "$2"; }
_cleardomainconf() { _shim_clear "$DOMAIN_CONF" "$1"; }

_shim_curl() {
  # $@: curl arguments; headers from _H1.._H5 are appended when set.
  for _h in "$_H1" "$_H2" "$_H3" "$_H4" "$_H5"; do
    if [ -n "$_h" ]; then
      set -- "$@" -H "$_h"
    fi
  done
  curl --silent --user-agent "acme.sh-test" --dump-header "$HTTP_HEADER" "$@"
}

# _get url
_get() {
  _shim_curl -L "$1"
}

# _post body url needbase64 method content-type
_post() {
  _body="$1"
  _url="$2"
  _method="${4:-POST}"
  _ct="$5"
  if [ -n "$_ct" ]; then
    _shim_curl -X "$_method" -H "Content-Type: $_ct" --data "$_body" "$_url"
  else
    _shim_curl -X "$_method" --data "$_body" "$_url"
  fi
}
