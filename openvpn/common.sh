#!/usr/bin/env bash
# Shared paths and helpers for the OpenVPN container scripts.
# Variables are intentionally shared with run.sh and manage.sh.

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
