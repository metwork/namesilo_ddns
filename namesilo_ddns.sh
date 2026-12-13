#!/usr/bin/env bash
# ==============================================================================
# metwork.org – NameSilo Multi-Subdomain DDNS Update
# Based on: https://github.com/packingbox/namesilo_ddns_synology
#
# Setup:
#   1. Store the API key in /opt/namesilo_ddns/namesilo.env:   api_key="YOUR_KEY"
#      chmod 600 /opt/namesilo_ddns/namesilo.env
#   2. Cron (root):
#      */15 * * * * /opt/namesilo_ddns/namesilo_ddns.sh 2>> /opt/namesilo_ddns/namesilo_ip_update.log
# ==============================================================================

set -uo pipefail
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

# ------------------------------------------------------------------------------
# Configuration
# ------------------------------------------------------------------------------
base_dir="/opt/namesilo_ddns"
env_file="$base_dir/namesilo.env"
cache_file="$base_dir/namesilo_last_ip.txt"
log_path="$base_dir/namesilo_ip_update.log"
lock_file="$base_dir/.namesilo_ddns.lock"

domain_name="metwork.org"
sub_domains=(moflix maudible homelab hc health immich parley budget)   # "" = root domain
ttl=3600                     # NameSilo minimum
force_check_minutes=1440     # verify DNS against the actual IP at least every 24 h

ip_services=(
    "https://api4.ipify.org"
    "https://checkip.amazonaws.com"
    "https://ifconfig.me/ip"
    "https://icanhazip.com"
    "https://ipecho.net/plain"
)

api="https://www.namesilo.com/api"

# ------------------------------------------------------------------------------
# Helper functions
# ------------------------------------------------------------------------------
log() { echo "$(date '+%F %T') $*" >> "$log_path"; }

# Extract the content of an XML tag from a string (pure Bash, no grep -P needed)
xml_tag() {
    local re="<$1>([^<]*)</$1>"
    [[ $2 =~ $re ]] && printf '%s' "${BASH_REMATCH[1]}"
}

# Call the NameSilo API: $1 = endpoint, $2 = query string (without key)
api_get() {
    curl -fsS --max-time 30 --retry 2 --retry-delay 5 \
         "$api/$1?version=1&type=xml&key=$api_key&$2"
}

# Proper IPv4 validation (each octet 0–255)
valid_ipv4() {
    local ip=$1 IFS=. o
    [[ $ip =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    for o in $ip; do (( 10#$o <= 255 )) || return 1; done
}

# ------------------------------------------------------------------------------
# Preparation
# ------------------------------------------------------------------------------
mkdir -p "$base_dir"

# Prevent concurrent runs (e.g. if a curl call hangs)
exec 9>"$lock_file"
flock -n 9 || exit 0

[[ -r $env_file ]] || { log "ERROR: $env_file is missing or not readable."; exit 1; }
# shellcheck source=/dev/null
source "$env_file"
[[ -n ${api_key:-} ]] || { log "ERROR: api_key not set in $env_file."; exit 1; }

# ------------------------------------------------------------------------------
# 1. Determine public IP
# ------------------------------------------------------------------------------
current_ip=""
for service in "${ip_services[@]}"; do
    ip=$(curl -4 -fsS --max-time 5 "$service" 2>/dev/null | tr -d '[:space:]')
    if valid_ipv4 "$ip"; then current_ip=$ip; break; fi
done
[[ -n $current_ip ]] || { log "ERROR: Could not get public IP from any service."; exit 1; }

# ------------------------------------------------------------------------------
# 2. Compare with cache (still check after force_check_minutes)
# ------------------------------------------------------------------------------
if [[ -f $cache_file && $(<"$cache_file") == "$current_ip" ]] \
   && [[ -n $(find "$cache_file" -mmin -"$force_check_minutes" 2>/dev/null) ]]; then
    exit 0
fi

# ------------------------------------------------------------------------------
# 3. Fetch DNS records and read A records
# ------------------------------------------------------------------------------
xml=$(api_get dnsListRecords "domain=$domain_name") \
    || { log "ERROR: NameSilo API (dnsListRecords) not reachable."; exit 1; }

if [[ $xml != *"<code>300</code>"* ]]; then
    log "API ERROR: Code $(xml_tag code "$xml") – $(xml_tag detail "$xml")"
    exit 1
fi

declare -A rr_id=() rr_val=()
# "|| [[ -n $rec ]]" also processes the last record, which has no trailing newline
while IFS= read -r rec || [[ -n $rec ]]; do
    [[ $rec == *"<type>A</type>"* ]] || continue
    id=$(xml_tag record_id "$rec")
    host=$(xml_tag host "$rec")
    [[ -n $id && -n $host ]] || continue
    rr_id[$host]=$id
    rr_val[$host]=$(xml_tag value "$rec")
done < <(tr -d '\r\n' <<<"$xml" | sed 's#<resource_record>#\n#g')

# ------------------------------------------------------------------------------
# 4. Update subdomains (only if the record actually differs)
# ------------------------------------------------------------------------------
updated=0 unchanged=0 failed=0

for sub in "${sub_domains[@]}"; do
    fqdn=${sub:+$sub.}$domain_name

    # NameSilo returns <host> as the full name; short form as fallback
    key=""
    for k in "$fqdn" "${sub:-@}"; do
        if [[ -n ${rr_id[$k]+x} ]]; then key=$k; break; fi
    done

    if [[ -z $key ]]; then
        log "  ✗ $fqdn: no A record found"
        (( failed += 1 )); continue
    fi

    if [[ ${rr_val[$key]} == "$current_ip" ]]; then
        (( unchanged += 1 )); continue
    fi

    resp=$(api_get dnsUpdateRecord \
        "domain=$domain_name&rrid=${rr_id[$key]}&rrhost=$sub&rrvalue=$current_ip&rrttl=$ttl")

    if [[ $resp == *"<code>300</code>"* ]]; then
        log "  ✓ $fqdn: ${rr_val[$key]} → $current_ip"
        (( updated += 1 ))
    else
        log "  ✗ $fqdn: update failed (Code $(xml_tag code "$resp") – $(xml_tag detail "$resp"))"
        (( failed += 1 ))
    fi
done

# ------------------------------------------------------------------------------
# 5. Finalize
# ------------------------------------------------------------------------------
# Only write the cache if ALL records are correct – otherwise retry on next run
if (( failed == 0 )); then
    echo "$current_ip" > "$cache_file"
fi

if (( updated + failed > 0 )); then
    log "Done: $updated updated, $unchanged unchanged, $failed failed (IP $current_ip)."
fi

exit $(( failed > 0 ))
