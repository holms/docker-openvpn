#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck source=openvpn/common.sh
source /usr/local/libexec/openvpn-common.sh

export EASYRSA_BATCH=1
export EASYRSA_KEY_SIZE="${VPN_KEY_SIZE:-3072}"
export EASYRSA_CERT_EXPIRE="${VPN_CERT_DAYS:-3650}"
export EASYRSA_CRL_DAYS=3650
export EASYRSA_DIGEST=sha256

usage() {
  if [ "$#" -gt 0 ]; then
    printf 'error: %s\n\n' "$1" >&2
  fi
  cat >&2 <<'EOT'
Usage: ovpn-manage <action> [arguments]

Actions:
  --addclient NAME        create a client certificate and .ovpn profile
  --exportclient NAME     print an existing client's .ovpn profile to stdout
  --listclients           list valid (unrevoked) clients and their static IPs
  --revokeclient NAME     revoke a client certificate
  --setip NAME IP         assign a static VPN IP to a client
  --unsetip NAME          remove a client's static VPN IP assignment
  --status                show connected clients (refreshed every 10 seconds)
  --doctor                check common container/VPN failure points

Options:
  -y, --yes               do not prompt for confirmation when revoking
  -h, --help              show this help
EOT
  exit 1
}

check_setup() {
  [ -s "$SERVER_CONF" ] || die "OpenVPN is not initialized yet; start the container first"
  [ -s "$EASYRSA_PKI/ca.crt" ] || die "the EasyRSA PKI is missing or incomplete"
}

set_client_name() {
  client="$(sanitize_client_name "$unsanitized_client")"
  valid_client_name "$client" || \
    die "client names may contain only letters, digits, '-' and '_' and must not be 'server'"
}

# Read the static IP range out of the running server configuration.
# Sets SERVER_NETMASK, STATIC_START, STATIC_END; fails when the config has no
# client-config-dir split pool (e.g. a subnet smaller than /29).
load_static_range() {
  local server_line
  server_line="$(awk '$1 == "server" { print; exit }' "$SERVER_CONF")"
  [ -n "$server_line" ] || die "no 'server' line found in $SERVER_CONF"
  # shellcheck disable=SC2086
  set -- $server_line
  grep -q '^client-config-dir' "$SERVER_CONF" || \
    die "the server configuration does not support static IPs (subnet smaller than /29); restart or enlarge VPN_SUBNET"
  pool_details "$2" "$3" || die "could not compute the static IP range from '$server_line'"
  SERVER_NETMASK="$3"
}

ccd_ip_of() {
  local file="$CCD_DIR/$1"
  [ -f "$file" ] || return 0
  awk '$1 == "ifconfig-push" { print $2; exit }' "$file"
}

human_bytes() {
  awk -v b="$1" 'BEGIN {
    split("B KiB MiB GiB TiB", u, " "); i = 1;
    while (b >= 1024 && i < 5) { b /= 1024; i++ }
    printf "%.1f %s", b, u[i]
  }'
}

add_client=0
export_client=0
list_clients_flag=0
revoke_client=0
set_ip=0
unset_ip=0
status_flag=0
doctor=0
assume_yes=0
unsanitized_client=""
client=""
requested_ip=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --addclient)
      [ "$#" -ge 2 ] || usage "--addclient requires a client name"
      add_client=1
      unsanitized_client="$2"
      shift 2
      ;;
    --exportclient)
      [ "$#" -ge 2 ] || usage "--exportclient requires a client name"
      export_client=1
      unsanitized_client="$2"
      shift 2
      ;;
    --listclients)
      list_clients_flag=1
      shift
      ;;
    --revokeclient)
      [ "$#" -ge 2 ] || usage "--revokeclient requires a client name"
      revoke_client=1
      unsanitized_client="$2"
      shift 2
      ;;
    --setip)
      [ "$#" -ge 3 ] || usage "--setip requires a client name and an IPv4 address"
      set_ip=1
      unsanitized_client="$2"
      requested_ip="$3"
      shift 3
      ;;
    --unsetip)
      [ "$#" -ge 2 ] || usage "--unsetip requires a client name"
      unset_ip=1
      unsanitized_client="$2"
      shift 2
      ;;
    --status)
      status_flag=1
      shift
      ;;
    --doctor)
      doctor=1
      shift
      ;;
    -y|--yes)
      assume_yes=1
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      usage "unknown parameter: $1"
      ;;
  esac
done

action_count=$((add_client + export_client + list_clients_flag + revoke_client + set_ip + unset_ip + status_flag + doctor))
[ "$action_count" -eq 1 ] || usage "specify exactly one action"
if [ "$((add_client + export_client + revoke_client + set_ip + unset_ip))" -eq 1 ]; then
  set_client_name
fi

check_setup

if [ "$add_client" = 1 ]; then
  if client_is_valid "$client" || [ -s "$EASYRSA_PKI/issued/$client.crt" ]; then
    die "client '$client' already exists"
  fi
  log "Adding client '$client'"
  easyrsa --batch build-client-full "$client" nopass
  write_client_config "$client"
  log "Client configuration written to $CLIENTS_DIR/$client.ovpn"
  exit 0
fi

if [ "$export_client" = 1 ]; then
  client_is_valid "$client" || die "client '$client' does not exist or is revoked"
  write_client_config "$client"
  cat "$CLIENTS_DIR/$client.ovpn"
  exit 0
fi

if [ "$list_clients_flag" = 1 ]; then
  mapfile -t clients < <(list_clients)
  if [ "${#clients[@]}" -eq 0 ]; then
    log "No valid clients found."
  else
    i=0
    for name in "${clients[@]}"; do
      i=$((i + 1))
      ip="$(ccd_ip_of "$name")"
      if [ -n "$ip" ]; then
        printf '%d) %s  %s\n' "$i" "$name" "$ip"
      else
        printf '%d) %s\n' "$i" "$name"
      fi
    done
  fi
  exit 0
fi

if [ "$set_ip" = 1 ]; then
  client_is_valid "$client" || die "client '$client' does not exist or is revoked"
  check_ipv4 "$requested_ip" || die "'$requested_ip' is not a valid IPv4 address"
  load_static_range
  ip_int="$(ipv4_to_int "$requested_ip")"
  if ((ip_int < $(ipv4_to_int "$STATIC_START") || ip_int > $(ipv4_to_int "$STATIC_END"))); then
    die "static IP must be inside $STATIC_START - $STATIC_END"
  fi
  mkdir -p "$CCD_DIR"
  chmod 755 "$CCD_DIR"
  for file in "$CCD_DIR"/*; do
    [ -e "$file" ] || continue
    other="$(basename "$file")"
    [ "$other" = "$client" ] && continue
    if [ "$(ccd_ip_of "$other")" = "$requested_ip" ]; then
      die "IP $requested_ip is already assigned to client '$other'"
    fi
  done
  printf 'ifconfig-push %s %s\n' "$requested_ip" "$SERVER_NETMASK" > "$CCD_DIR/$client"
  chmod 644 "$CCD_DIR/$client"
  log "Client '$client' will receive $requested_ip on its next connection"
  exit 0
fi

if [ "$unset_ip" = 1 ]; then
  client_is_valid "$client" || die "client '$client' does not exist or is revoked"
  if [ ! -f "$CCD_DIR/$client" ]; then
    die "client '$client' has no static IP assignment"
  fi
  rm -f "$CCD_DIR/$client"
  log "Removed static IP for '$client'; it will get a dynamic address on its next connection"
  exit 0
fi

if [ "$status_flag" = 1 ]; then
  [ -f "$STATUS_FILE" ] || \
    die "status file $STATUS_FILE does not exist yet; OpenVPN writes it shortly after startup"
  mapfile -t rows < <(awk -F',' '$1 == "CLIENT_LIST" { print $2 "\t" $3 "\t" $4 "\t" $8 "\t" $6 "\t" $7 }' "$STATUS_FILE")
  if [ "${#rows[@]}" -eq 0 ]; then
    log "No clients connected. (status refreshes every 10 seconds)"
  else
    names=() reals=() vips=() sinces=() rxs=() txs=()
    w_name=4 w_real=12 w_vip=6 w_since=15 w_rx=2 w_tx=2
    for row in "${rows[@]}"; do
      IFS=$'\t' read -r f_name f_real f_vip f_since f_rx f_tx <<< "$row"
      f_rx="$(human_bytes "$f_rx")"
      f_tx="$(human_bytes "$f_tx")"
      names+=("$f_name") reals+=("$f_real") vips+=("$f_vip") sinces+=("$f_since") rxs+=("$f_rx") txs+=("$f_tx")
      ((${#f_name} > w_name)) && w_name=${#f_name}
      ((${#f_real} > w_real)) && w_real=${#f_real}
      ((${#f_vip} > w_vip)) && w_vip=${#f_vip}
      ((${#f_since} > w_since)) && w_since=${#f_since}
      ((${#f_rx} > w_rx)) && w_rx=${#f_rx}
      ((${#f_tx} > w_tx)) && w_tx=${#f_tx}
    done
    fmt="%-${w_name}s  %-${w_real}s  %-${w_vip}s  %-${w_since}s  %${w_rx}s  %${w_tx}s\n"
    # shellcheck disable=SC2059
    printf "$fmt" "NAME" "REAL ADDRESS" "VPN IP" "CONNECTED SINCE" "RX" "TX"
    for idx in "${!names[@]}"; do
      # shellcheck disable=SC2059
      printf "$fmt" "${names[$idx]}" "${reals[$idx]}" "${vips[$idx]}" "${sinces[$idx]}" "${rxs[$idx]}" "${txs[$idx]}"
    done
    log "(refreshes every 10 seconds)"
  fi
  exit 0
fi

if [ "$revoke_client" = 1 ]; then
  client_is_valid "$client" || die "client '$client' does not exist or is already revoked"
  if [ "$assume_yes" != 1 ]; then
    printf "Revoke client '%s'? This cannot be undone. [y/N]: " "$client"
    read -r answer
    case "$answer" in
      y|Y|yes|YES) ;;
      *) die "revocation aborted" ;;
    esac
  fi

  log "Revoking client '$client'"
  easyrsa --batch revoke-issued "$client"
  easyrsa --batch gen-crl
  refresh_crl_copy
  rm -f "$CLIENTS_DIR/$client.ovpn" "$TCV2_CLIENT_DIR/$client.key" "$CCD_DIR/$client"
  log "Client '$client' revoked; the running server will use the updated CRL for new connections"
  exit 0
fi

if [ "$doctor" = 1 ]; then
  failures=0

  check_result() {
    if [ "$1" -eq 0 ]; then
      printf 'ok      %s\n' "$2"
    else
      printf 'failed  %s\n' "$2"
      failures=$((failures + 1))
    fi
  }

  openvpn --version >/dev/null 2>&1
  check_result "$?" "OpenVPN binary is present"

  if [ -s "$SERVER_CONF" ]; then
    config_ok=0
  else
    config_ok=1
  fi
  check_result "$config_ok" "server configuration exists"

  if [ -s "$EASYRSA_PKI/ca.crt" ] && [ -s "$SERVER_DIR/server.key" ] && [ -s "$TCV2_SERVER_KEY" ]; then
    pki_ok=0
  else
    pki_ok=1
  fi
  check_result "$pki_ok" "PKI, server key, and tls-crypt-v2 key exist"

  if [ -e /dev/net/tun ] && ( exec 7<>/dev/net/tun ) 2>/dev/null; then
    tun_ok=0
  else
    tun_ok=1
  fi
  check_result "$tun_ok" "/dev/net/tun is available"

  [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || printf 0)" = "1" ]
  check_result "$?" "IPv4 forwarding is enabled"

  if nft list ruleset >/dev/null 2>&1; then
    firewall_ok=0
  else
    select_iptables >/dev/null 2>&1
    firewall_ok=$?
  fi
  check_result "$firewall_ok" "nftables or an iptables NAT backend is usable"

  ip link show dev tun0 >/dev/null 2>&1
  tun_link=$?
  check_result "$tun_link" "OpenVPN tun0 interface exists"

  pidof openvpn >/dev/null 2>&1
  check_result "$?" "OpenVPN process is running"

  if [ "$failures" -gt 0 ]; then
    printf '\n%d check(s) failed. Review container logs and the troubleshooting section in README.md.\n' "$failures" >&2
    exit 1
  fi
  printf '\nAll in-container checks passed. If clients still cannot connect, check the host/cloud firewall and public port forwarding.\n'
  exit 0
fi
