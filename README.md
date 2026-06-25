# acme.sh DNS API hook for PanelDNS

[![Latest Release](https://img.shields.io/github/v/release/hostingsimple/acme.sh-dns-paneldns)](https://github.com/hostingsimple/acme.sh-dns-paneldns/releases/latest) [![Release](https://github.com/hostingsimple/acme.sh-dns-paneldns/actions/workflows/test.yml/badge.svg)](https://github.com/hostingsimple/acme.sh-dns-paneldns/actions/workflows/test.yml) [![License](https://img.shields.io/github/license/hostingsimple/acme.sh-dns-paneldns)](LICENSE) ![acme.sh](https://img.shields.io/badge/acme.sh-DNS--01-orange)

Lets [acme.sh](https://github.com/acmesh-official/acme.sh) complete the ACME DNS-01 challenge using [PanelDNS](https://paneldns.com) as the DNS provider. Works for wildcard certificates (`*.example.com`) and servers that cannot receive inbound HTTP traffic.

## Prerequisites

- A [PanelDNS](https://paneldns.com) account with your zone(s) added
- An API token with scopes: `zones:read`, `records:read`, `records:write`
  - Create one at **Dashboard → API Tokens** (or `https://app.paneldns.com/api-tokens`)
- [acme.sh](https://github.com/acmesh-official/acme.sh) installed

## Installation

```sh
# Clone this repo and copy the hook into acme.sh's dnsapi directory
curl -o ~/.acme.sh/dnsapi/dns_paneldns.sh \
  https://raw.githubusercontent.com/Veeau/acme.sh-dns-paneldns/main/dns_paneldns.sh
chmod +x ~/.acme.sh/dnsapi/dns_paneldns.sh
```

## Usage

```sh
export PANELDNS_URL="https://app.paneldns.com"
export PANELDNS_TOKEN="dnsm_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"

# Issue a wildcard certificate
acme.sh --issue --dns dns_paneldns -d "*.example.com" -d "example.com"

# Install to nginx and auto-reload on renewal
acme.sh --install-cert -d "*.example.com" \
  --key-file       /etc/nginx/ssl/example.com.key \
  --fullchain-file /etc/nginx/ssl/example.com.crt \
  --reloadcmd      "systemctl reload nginx"
```

Credentials are saved to acme.sh's account config after the first run — you don't need to re-export them on subsequent renewals.

## Environment variables

| Variable | Required | Description |
|---|---|---|
| `PANELDNS_URL` | Yes | Base URL of your PanelDNS instance, e.g. `https://app.paneldns.com` |
| `PANELDNS_TOKEN` | Yes | Bearer token with `zones:read records:read records:write` scopes |
| `PANELDNS_TTL` | No | TTL for the challenge TXT record (default: `60`) |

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

## License

MIT
