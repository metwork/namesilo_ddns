# NameSilo Multi-Subdomain DDNS

A small Bash script that keeps several NameSilo **A records** pointed at your current public IPv4 address. It's meant for homelabs behind a dynamic IP: run it every 15 minutes, and when your IP changes it updates every configured subdomain.

Based on [packingbox/namesilo_ddns_synology](https://github.com/packingbox/namesilo_ddns_synology).

## Features

- **Multiple subdomains** with a single API call to list records
- **Redundant IP detection**: tries several IP services in order, each with a timeout
- **Minimal API usage**: does nothing while the IP is unchanged (local cache)
- **Self-healing**: re-checks DNS against the actual IP at least every 24 h, which fixes manually changed or drifted records
- **Only updates what differs**: records that already hold the correct IP are skipped
- **Failed updates are retried**: the cache is only written once *all* records are correct
- **Safe to run often**: `flock` prevents overlapping runs, and API calls have timeouts and retries
- **No extra dependencies**: pure Bash plus `curl`, `sed`, `flock` (no `jq`, `xmllint` or `grep -P`)
- **Quiet log**: writes only when something changed or failed
- **Meaningful exit code**: `0` = all good, `1` = at least one error

## Requirements

- Linux with Bash 4+ (associative arrays)
- `curl`, `sed`, `flock` (util-linux), `find`
- A NameSilo account with an API key: <https://www.namesilo.com/account/api-manager>
- The A records must **already exist** in NameSilo. The script updates records; it doesn't create them.

## Installation

```bash
sudo mkdir -p /opt/namesilo_ddns
sudo cp namesilo_ddns.sh /opt/namesilo_ddns/
sudo chmod 700 /opt/namesilo_ddns/namesilo_ddns.sh
```

### API key

The key lives in a separate file so it never ends up in the script or in Git:

```bash
echo 'api_key="YOUR_NAMESILO_API_KEY"' | sudo tee /opt/namesilo_ddns/namesilo.env
sudo chmod 600 /opt/namesilo_ddns/namesilo.env
```

> ⚠️ Never commit `namesilo.env`. Add it to `.gitignore`.

## Configuration

Edit the configuration block at the top of `namesilo_ddns.sh`:

| Variable              | Description                                              | Default              |
|-----------------------|----------------------------------------------------------|----------------------|
| `domain_name`         | Your domain                                              | `metwork.org`        |
| `sub_domains`         | Subdomains to update; `""` means the root domain         | `(moflix homelab …)` |
| `ttl`                 | TTL for updated records (NameSilo minimum is 3600)       | `3600`               |
| `force_check_minutes` | Maximum time between real DNS checks while IP is unchanged | `1440` (24 h)      |
| `base_dir`            | Directory for cache, log, lock and env file              | `/opt/namesilo_ddns` |
| `ip_services`         | Services used to detect the public IPv4, tried in order  | ipify, AWS, …        |

## Running it

### Option A: systemd timer (recommended)

`/etc/systemd/system/namesilo-ddns.service`

```ini
[Unit]
Description=NameSilo DDNS update
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/opt/namesilo_ddns/namesilo_ddns.sh
```

`/etc/systemd/system/namesilo-ddns.timer`

```ini
[Unit]
Description=Run NameSilo DDNS update every 15 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=15min
Persistent=true

[Install]
WantedBy=timers.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now namesilo-ddns.timer
systemctl list-timers namesilo-ddns.timer
```

### Option B: cron

```cron
*/15 * * * * /opt/namesilo_ddns/namesilo_ddns.sh 2>> /opt/namesilo_ddns/namesilo_ip_update.log
```

Use **either** the timer **or** cron, not both.

### Manual test

```bash
cd /opt/namesilo_ddns
rm -f namesilo_last_ip.txt          # force a full check
./namesilo_ddns.sh; echo "exit: $?"
tail namesilo_ip_update.log
cat namesilo_last_ip.txt
```

## How it works

1. Detect the public IPv4 address (first valid answer wins).
2. Stop if it matches the cached IP **and** the cache is younger than `force_check_minutes`.
3. Fetch all DNS records via `dnsListRecords` and read the A records.
4. For each subdomain: skip it if the record already has the current IP, otherwise call `dnsUpdateRecord`.
5. Write the cache only if no errors occurred, so failed records are retried on the next run.

## Files

| File                        | Purpose                                     |
|-----------------------------|---------------------------------------------|
| `namesilo_ddns.sh`          | The script                                  |
| `namesilo.env`              | API key (`chmod 600`, **not in Git**)       |
| `namesilo_last_ip.txt`      | Cached IP from the last successful check    |
| `namesilo_ip_update.log`    | Log of changes and errors                   |
| `.namesilo_ddns.lock`       | Lock file that prevents parallel runs       |

## Example log

```
2026-12-14 03:15:02   ✓ immich.example.org: 91.40.20.127 → 91.40.33.18
2026-12-14 03:15:03   ✓ homelab.example.org: 91.40.20.127 → 91.40.33.18
2026-12-14 03:15:03 Done: 2 updated, 0 unchanged, 0 failed (IP 91.40.33.18).
```

## Troubleshooting

| Log message                              | Cause / fix                                                                 |
|------------------------------------------|-----------------------------------------------------------------------------|
| `namesilo.env is missing or not readable` | Create the env file (see *API key*) and check its permissions             |
| `API ERROR: Code 110 …`                  | Invalid API key                                                             |
| `API ERROR: Code 113 …`                  | The calling IP isn't on the API key's allowed IP list in the NameSilo API manager |
| `no A record found`                      | Create the A record in NameSilo first; check the spelling in `sub_domains` |
| `Could not get public IP`                | No internet access, or all IP services are unreachable                     |

## Tip: fewer records to update

Instead of one A record per subdomain, create **one** A record (e.g. `homelab`) and make the other subdomains **CNAMEs** that point to it. Then the script only has to update a single record, and adding a subdomain needs no change to the script. Reverse proxies such as Caddy or Traefik get certificates for CNAMEs as usual.

## License

MIT. See the original project for upstream licensing.
