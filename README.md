# acme.sh DNS API hook for PanelDNS

[![Tests](https://github.com/hostingsimple/acme.sh-dns-paneldns/actions/workflows/test.yml/badge.svg)](https://github.com/hostingsimple/acme.sh-dns-paneldns/actions/workflows/test.yml) [![License](https://img.shields.io/github/license/hostingsimple/acme.sh-dns-paneldns)](LICENSE) ![acme.sh](https://img.shields.io/badge/acme.sh-DNS--01-orange)

Lets [acme.sh](https://github.com/acmesh-official/acme.sh) complete the ACME DNS-01 challenge using [PanelDNS](https://paneldns.com) as the DNS provider. Works for wildcard certificates (`*.example.com`) and servers that cannot receive inbound HTTP traffic.

## Prerequisites

- A [PanelDNS](https://paneldns.com) account with your zone(s) added
- An API token. Create it with the **ACME DNS-01** preset (PanelDNS 3.159.0 or later):
  1. In PanelDNS, go to **Settings → API tokens → New token**
  2. Under **Access**, choose **ACME DNS-01** and select the zones your certificates are for
  3. Create it and copy the token; it is shown only once
  - The preset sets the scopes for you (`zones:read`, `records:read`, `records:write`) and limits the token to the zones you chose. In those zones it can only create and delete TXT records named `_acme-challenge` or `_acme-challenge.<anything>`; it cannot change any other record, and other zones are invisible to it
  - On PanelDNS before 3.159.0 there are no presets: use a full-scope token with `zones:read`, `records:read` and `records:write`. It still works, but it can change any record in your account
  - With a CNAME-delegated challenge (`_acme-challenge.example.com CNAME _acme-challenge.other-zone.net`, or `--challenge-alias`), the TXT record is written in the target zone, so the token must reach that zone too: add it to the preset's zones, or use **Chosen zones and records** with a rule for the target zone and the name `_acme-challenge` (TXT, create and delete)
  - Tokens look like `12|pdns_…`; keep the single quotes when you export one, because `|` is the shell's pipe character
  - If your organisation requires approval for record changes, use a token whose user can write records without approval: a queued change (HTTP 202) cannot pass the challenge, so the hook reports it as an error
- [acme.sh](https://github.com/acmesh-official/acme.sh) installed

## Installation

```sh
# Copy the hook into acme.sh's dnsapi directory
curl -fsSL -o ~/.acme.sh/dnsapi/dns_paneldns.sh \
  https://raw.githubusercontent.com/hostingsimple/acme.sh-dns-paneldns/main/dns_paneldns.sh
chmod +x ~/.acme.sh/dnsapi/dns_paneldns.sh
```

## Usage

```sh
export PANELDNS_URL="https://app.paneldns.com"
export PANELDNS_TOKEN='12|pdns_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'

# Issue a certificate for the apex and the wildcard
acme.sh --issue --dns dns_paneldns -d "example.com" -d "*.example.com"

# Install to nginx and auto-reload on renewal
acme.sh --install-cert -d "*.example.com" \
  --key-file       /etc/nginx/ssl/example.com.key \
  --fullchain-file /etc/nginx/ssl/example.com.crt \
  --reloadcmd      "systemctl reload nginx"
```

`PANELDNS_URL`, `PANELDNS_TOKEN` and `PANELDNS_TTL` (if set) are saved to acme.sh's account config after the first run, so renewals don't need them exported again.

`example.com` and `*.example.com` both validate at `_acme-challenge.example.com`, so acme.sh adds two TXT records there. The hook remembers each record's ID by name and value, and each cleanup deletes only its own record. If the ID is not remembered, cleanup finds the record by its value, reading every page of the zone's records.

If an add is retried after its response was lost (the record was created, but the request timed out), PanelDNS refuses the second add as a duplicate (`422`, `"reason": "duplicate_record"` with the existing `record_id`). The hook adopts that record, so the retry succeeds and cleanup deletes it. Against a PanelDNS that sends no `reason`, it finds the record by its value instead: a challenge value is a fresh random digest, so a TXT record holding it is the hook's own. Any other `422` is still an error.

## Environment variables

| Variable | Required | Description |
|---|---|---|
| `PANELDNS_URL` | Yes | Base URL of your PanelDNS instance, e.g. `https://app.paneldns.com` |
| `PANELDNS_TOKEN` | Yes | Bearer token, ideally made with the ACME DNS-01 preset (see Prerequisites) |
| `PANELDNS_TTL` | No | TTL of the challenge TXT record in seconds (default `60`). Values outside PanelDNS's 60–86400 range are clamped |

## When the token lacks access

PanelDNS answers any zone or record outside the token's limits with `404`, as if it did not exist, so "no zone found" can also mean the token was not given that zone. A write that the token's rules refuse on a zone it can see (for example anything other than an `_acme-challenge` TXT record) answers `403` with `{"reason":"token_restricted"}`; the hook then prints the PanelDNS message followed by a `token_restricted` hint. Restrictions are fixed when a token is created, so make a new token that covers the zone and update `PANELDNS_TOKEN`.

## Self-hosted PanelDNS

If you run your own PanelDNS instance, set `PANELDNS_URL` to your instance URL:

```sh
export PANELDNS_URL="https://dns.yourdomain.com"
```

## Using with cPanel / HestiaCP / ISPConfig

These panels use acme.sh internally. To route their built-in cert automation through PanelDNS:

1. Place `dns_paneldns.sh` in the panel's acme.sh dnsapi directory
2. Configure the panel to use `dns_paneldns` as the DNS hook
3. Set `PANELDNS_URL` and `PANELDNS_TOKEN` in the panel's acme.sh environment

## How the zone is found

The hook asks PanelDNS for each parent of the challenge name in turn (`GET /api/v1/zones?name=…`, exact match), longest first. A sub-zone you hold in PanelDNS (`sub.example.com`) wins over its parent. With `--challenge-alias` the record goes in the alias domain's zone, which must also be in PanelDNS.

## Development

```sh
sh tests/run.sh      # needs curl and python3; set PYTHON=python if python3 is not on PATH
shellcheck dns_paneldns.sh tests/*.sh
```

`tests/run.sh` loads the hook with small stand-ins for the acme.sh helpers it calls (`tests/acme_shim.sh`) and runs it against an in-memory stub of the PanelDNS API (`tests/stub_server.py`). It never contacts a real PanelDNS.

## Changes

- **0.1.2**: an error from a token limited to other records (PanelDNS `token_restricted`) now says so and points to the ACME DNS-01 preset; the README recommends that preset (PanelDNS 3.159.0+).
- **0.1.1**: a retried add adopts the TXT record an earlier, lost request created, instead of failing on PanelDNS's duplicate `422`; cleanup deletes it.
- **0.1.0**: cleanup removes the right record for apex + wildcard, `PANELDNS_TTL`, paging.

## License

MIT
