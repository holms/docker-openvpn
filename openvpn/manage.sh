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
  --listclients           list valid (unrevoked) clients
  --revokeclient NAME     revoke a client certificate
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

add_client=0
export_client=0
list_clients_flag=0
revoke_client=0
doctor=0
assume_yes=0
unsanitized_client=""
client=""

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

action_count=$((add_client + export_client + list_clients_flag + revoke_client + doctor))
[ "$action_count" -eq 1 ] || usage "specify exactly one action"
if [ "$((add_client + export_client + revoke_client))" -eq 1 ]; then
  set_client_name
fi

check_setup

if [ "$add_client" = 1 ]; then
  if client_is_valid "$client" || [ -s "$EASYRSA_PKI/issued/$client.crt" ]; then
    die "client '$client' already exists"
  fi
  log "Adding client '$client'"
  easyrsa --batch --no-inline build-client-full "$client" nopass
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
    printf '%s\n' "${clients[@]}" | nl -s ') '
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
  rm -f "$CLIENTS_DIR/$client.ovpn" "$TCV2_CLIENT_DIR/$client.key"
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
