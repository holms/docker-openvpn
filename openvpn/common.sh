#!/usr/bin/env bash
# Shared paths and helpers for the OpenVPN container scripts.
# Variables are intentionally shared with run.sh and manage.sh.
# shellcheck disable=SC2034

OPENVPN_DIR="${OPENVPN_DIR:-/etc/openvpn}"
SERVER_DIR="$OPENVPN_DIR/server"
CLIENTS_DIR="$OPENVPN_DIR/clients"
EASYRSA_DIR="$SERVER_DIR/easy-rsa"
export EASYRSA_PKI="$EASYRSA_DIR/pki"
export EASYRSA_DISABLE_INLINE=1
export EASYRSA_NO_INLINE=1

export SERVER_CONF="$SERVER_DIR/server.conf"
CLIENT_COMMON="$SERVER_DIR/client-common.txt"
TCV2_SERVER_KEY="$SERVER_DIR/tls-crypt-v2-server.key"
TCV2_CLIENT_DIR="$SERVER_DIR/tls-crypt-v2-clients"
CCD_DIR="$SERVER_DIR/ccd"
STATUS_FILE="/tmp/openvpn-status.log"

log() {
  printf '%s\n' "$*"
}

warn() {
  printf 'warning: %s\n' "$*" >&2
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

trim() {
  printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

sanitize_client_name() {
  printf '%s' "$1" | sed 's/[^0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_-]/_/g'
}

valid_client_name() {
  [ -n "$1" ] && [ "$1" != "server" ] && [ "$1" != "." ] && [ "$1" != ".." ]
}

check_ipv4() {
  local ip="$1" octet
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS='.' read -r -a octets <<< "$ip"
  for octet in "${octets[@]}"; do
    ((10#$octet >= 0 && 10#$octet <= 255)) || return 1
  done
  return 0
}

ipv4_to_int() {
  local a b c d
  IFS='.' read -r a b c d <<< "$1"
  printf '%u' "$(( (10#$a << 24) + (10#$b << 16) + (10#$c << 8) + 10#$d ))"
}

int_to_ipv4() {
  local n="$1"
  printf '%d.%d.%d.%d' \
    "$(( (n >> 24) & 255 ))" \
    "$(( (n >> 16) & 255 ))" \
    "$(( (n >> 8) & 255 ))" \
    "$(( n & 255 ))"
}

cidr_details() {
  local cidr="$1" ip prefix ip_int mask_bits network_int
  [[ "$cidr" == */* ]] || return 1
  ip="${cidr%/*}"
  prefix="${cidr#*/}"
  check_ipv4 "$ip" || return 1
  [[ "$prefix" =~ ^[0-9]+$ ]] || return 1
  ((10#$prefix >= 8 && 10#$prefix <= 30)) || return 1
  prefix=$((10#$prefix))

  ip_int="$(ipv4_to_int "$ip")"
  mask_bits=$(( (0xffffffff << (32 - prefix)) & 0xffffffff ))
  network_int=$((ip_int & mask_bits))

  CIDR_NETWORK="$(int_to_ipv4 "$network_int")"
  CIDR_NETMASK="$(int_to_ipv4 "$mask_bits")"
  CIDR_NETWORK_CIDR="$CIDR_NETWORK/$prefix"
}

# Split the usable subnet into a dynamic pool (first half) and a static range
# (second half) for client-config-dir ifconfig-push assignments.
# Sets POOL_START, POOL_END, STATIC_START, STATIC_END.
# Returns 1 for subnets smaller than /29 (too few addresses to split).
pool_details() {
  local network="$1" netmask="$2"
  local net_int mask_int bcast_int prefix first last mid bits i
  check_ipv4 "$network" || return 1
  check_ipv4 "$netmask" || return 1
  net_int="$(ipv4_to_int "$network")"
  mask_int="$(ipv4_to_int "$netmask")"
  net_int=$((net_int & mask_int))
  bcast_int=$((net_int | (~mask_int & 0xffffffff)))

  prefix=0
  for i in $(seq 31 -1 0); do
    bits=$(( (mask_int >> i) & 1 ))
    [ "$bits" -eq 1 ] || break
    prefix=$((prefix + 1))
  done
  ((prefix >= 8 && prefix <= 29)) || return 1

  first=$((net_int + 1))
  last=$((bcast_int - 1))
  mid=$((first + (last - first) / 2))

  POOL_START="$(int_to_ipv4 $((first + 1)))"
  POOL_END="$(int_to_ipv4 "$mid")"
  STATIC_START="$(int_to_ipv4 $((mid + 1)))"
  STATIC_END="$(int_to_ipv4 "$last")"
  return 0
}

list_clients() {
  [ -f "$EASYRSA_PKI/index.txt" ] || return 0
  awk '$1 == "V" { sub(/^.*\/CN=/, "", $0); print }' "$EASYRSA_PKI/index.txt" \
    | sed '/^$/d; /^server$/d'
}

client_is_valid() {
  list_clients | grep -Fxq -- "$1"
}

ensure_client_tls_key() {
  local client="$1"
  local key_file="$TCV2_CLIENT_DIR/$client.key"

  [ -s "$TCV2_SERVER_KEY" ] || die "missing tls-crypt-v2 server key: $TCV2_SERVER_KEY"
  mkdir -p "$TCV2_CLIENT_DIR"
  chmod 700 "$TCV2_CLIENT_DIR"

  if [ ! -s "$key_file" ]; then
    openvpn --tls-crypt-v2 "$TCV2_SERVER_KEY" \
      --genkey tls-crypt-v2-client "$key_file" >/dev/null
    chmod 600 "$key_file"
  fi
}

write_client_config() {
  local client="$1"
  local cert_file="$EASYRSA_PKI/issued/$client.crt"
  local key_file="$EASYRSA_PKI/private/$client.key"
  local tls_key_file="$TCV2_CLIENT_DIR/$client.key"
  local out_file="$CLIENTS_DIR/$client.ovpn"
  local tmp_file="$CLIENTS_DIR/.$client.ovpn.tmp"

  [ -s "$CLIENT_COMMON" ] || die "missing client template: $CLIENT_COMMON"
  [ -s "$EASYRSA_PKI/ca.crt" ] || die "missing CA certificate"
  [ -s "$cert_file" ] || die "missing certificate for client '$client'"
  [ -s "$key_file" ] || die "missing private key for client '$client'"
  ensure_client_tls_key "$client"
  [ -s "$tls_key_file" ] || die "missing tls-crypt-v2 key for client '$client'"

  mkdir -p "$CLIENTS_DIR"
  chmod 700 "$CLIENTS_DIR"
  {
    cat "$CLIENT_COMMON"
    printf '<ca>\n'
    cat "$EASYRSA_PKI/ca.crt"
    printf '</ca>\n'
    printf '<cert>\n'
    sed -ne '/BEGIN CERTIFICATE/,$p' "$cert_file"
    printf '</cert>\n'
    printf '<key>\n'
    cat "$key_file"
    printf '</key>\n'
    printf '<tls-crypt-v2>\n'
    cat "$tls_key_file"
    printf '</tls-crypt-v2>\n'
  } > "$tmp_file"
  chmod 600 "$tmp_file"
  mv "$tmp_file" "$out_file"
}

select_iptables() {
  if command -v iptables >/dev/null 2>&1 && iptables -t nat -L >/dev/null 2>&1; then
    printf 'iptables'
    return 0
  fi
  if command -v iptables-legacy >/dev/null 2>&1 && iptables-legacy -t nat -L >/dev/null 2>&1; then
    printf 'iptables-legacy'
    return 0
  fi
  return 1
}

refresh_crl_copy() {
  [ -s "$EASYRSA_PKI/crl.pem" ] || die "missing CRL: $EASYRSA_PKI/crl.pem"
  cp "$EASYRSA_PKI/crl.pem" "$SERVER_DIR/crl.pem"
  chmod 644 "$SERVER_DIR/crl.pem"
  chmod 755 "$SERVER_DIR"
}
