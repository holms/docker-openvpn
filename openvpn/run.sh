#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck source=openvpn/common.sh
source /usr/local/libexec/openvpn-common.sh

umask 077

bool_value() {
  case "${1,,}" in
    1|true|yes|on) printf '1' ;;
    0|false|no|off) printf '0' ;;
    *) return 1 ;;
  esac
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

check_dns_name() {
  [[ "$1" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}\.?$ ]]
}

positive_integer() {
  [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -gt 0 ]
}

read_env() {
  VPN_DNS_NAME="$(trim "${VPN_DNS_NAME:-}")"
  VPN_PUBLIC_IP="$(trim "${VPN_PUBLIC_IP:-}")"
  VPN_PROTO="$(trim "${VPN_PROTO:-udp}")"
  VPN_PROTO="${VPN_PROTO,,}"
  VPN_PORT="$(trim "${VPN_PORT:-1194}")"
  VPN_CLIENT_NAME="$(trim "${VPN_CLIENT_NAME:-client}")"
  VPN_DNS_SRV1="$(trim "${VPN_DNS_SRV1:-1.1.1.1}")"
  VPN_DNS_SRV2="$(trim "${VPN_DNS_SRV2:-1.0.0.1}")"
  VPN_SUBNET="$(trim "${VPN_SUBNET:-10.8.0.0/24}")"
  VPN_PUSH_ROUTES="$(trim "${VPN_PUSH_ROUTES:-}")"
  VPN_KEY_SIZE="$(trim "${VPN_KEY_SIZE:-3072}")"
  VPN_CERT_DAYS="$(trim "${VPN_CERT_DAYS:-3650}")"
  VPN_CA_DAYS="$(trim "${VPN_CA_DAYS:-3650}")"
  VPN_CA_NAME="$(trim "${VPN_CA_NAME:-OpenVPN-CA}")"

  case "$VPN_PROTO" in
    udp)
      SERVER_PROTO=udp
      CLIENT_PROTO=udp
      ;;
    tcp)
      SERVER_PROTO=tcp-server
      CLIENT_PROTO=tcp-client
      ;;
    *) die "VPN_PROTO must be 'udp' or 'tcp' (got '$VPN_PROTO')" ;;
  esac

  positive_integer "$VPN_PORT" || die "VPN_PORT must be an integer from 1 through 65535"
  VPN_PORT=$((10#$VPN_PORT))
  ((VPN_PORT <= 65535)) || die "VPN_PORT must be an integer from 1 through 65535"

  if ! VPN_FULL_TUNNEL="$(bool_value "${VPN_FULL_TUNNEL:-true}")"; then
    die "VPN_FULL_TUNNEL must be true or false"
  fi
  if ! VPN_CLIENT_TO_CLIENT="$(bool_value "${VPN_CLIENT_TO_CLIENT:-false}")"; then
    die "VPN_CLIENT_TO_CLIENT must be true or false"
  fi
  if ! VPN_ENABLE_NAT="$(bool_value "${VPN_ENABLE_NAT:-true}")"; then
    die "VPN_ENABLE_NAT must be true or false"
  fi

  VPN_CLIENT_NAME="$(sanitize_client_name "$VPN_CLIENT_NAME")"
  valid_client_name "$VPN_CLIENT_NAME" || \
    die "VPN_CLIENT_NAME may contain only letters, digits, '-' and '_' and must not be 'server'"

  [ -z "$VPN_DNS_SRV1" ] || check_ipv4 "$VPN_DNS_SRV1" || die "VPN_DNS_SRV1 must be an IPv4 address"
  [ -z "$VPN_DNS_SRV2" ] || check_ipv4 "$VPN_DNS_SRV2" || die "VPN_DNS_SRV2 must be an IPv4 address"

  cidr_details "$VPN_SUBNET" || die "VPN_SUBNET must be an IPv4 CIDR between /8 and /30"
  VPN_NETWORK="$CIDR_NETWORK"
  VPN_NETMASK="$CIDR_NETMASK"
  VPN_NETWORK_CIDR="$CIDR_NETWORK_CIDR"

  PUSH_ROUTE_LINES=()
  if [ -n "$VPN_PUSH_ROUTES" ]; then
    local route
    local old_ifs="$IFS"
    IFS=','
    read -r -a routes <<< "$VPN_PUSH_ROUTES"
    IFS="$old_ifs"
    for route in "${routes[@]}"; do
      route="$(trim "$route")"
      cidr_details "$route" || die "invalid CIDR in VPN_PUSH_ROUTES: '$route'"
      PUSH_ROUTE_LINES+=("$CIDR_NETWORK $CIDR_NETMASK")
    done
  fi

  positive_integer "$VPN_KEY_SIZE" || die "VPN_KEY_SIZE must be a positive integer"
  VPN_KEY_SIZE=$((10#$VPN_KEY_SIZE))
  ((VPN_KEY_SIZE >= 2048)) || die "VPN_KEY_SIZE must be at least 2048"
  positive_integer "$VPN_CERT_DAYS" || die "VPN_CERT_DAYS must be a positive integer"
  VPN_CERT_DAYS=$((10#$VPN_CERT_DAYS))
  positive_integer "$VPN_CA_DAYS" || die "VPN_CA_DAYS must be a positive integer"
  VPN_CA_DAYS=$((10#$VPN_CA_DAYS))

  if [ -n "$VPN_DNS_NAME" ]; then
    check_dns_name "$VPN_DNS_NAME" || die "VPN_DNS_NAME is not a valid DNS name: '$VPN_DNS_NAME'"
    SERVER_ADDRESS="${VPN_DNS_NAME%.}"
  elif [ -n "$VPN_PUBLIC_IP" ]; then
    check_ipv4 "$VPN_PUBLIC_IP" || die "VPN_PUBLIC_IP must be an IPv4 address"
    SERVER_ADDRESS="$VPN_PUBLIC_IP"
  else
    log "VPN_DNS_NAME/VPN_PUBLIC_IP is not set; detecting the public IPv4 address"
    if ! SERVER_ADDRESS="$(detect_public_ip)"; then
      die "could not detect the public IPv4 address; set VPN_DNS_NAME or VPN_PUBLIC_IP in .env"
    fi
  fi
}

detect_public_ip() {
  local url ip
  for url in https://ipv4.icanhazip.com https://api.ipify.org; do
    if ip="$(curl -4 -fsS --max-time 8 "$url" 2>/dev/null)"; then
      ip="$(printf '%s' "$ip" | tr -d '\r\n')"
      if check_ipv4 "$ip"; then
        printf '%s' "$ip"
        return 0
      fi
    fi
  done
  return 1
}

check_tun_device() {
  if [ ! -e /dev/net/tun ]; then
    mkdir -p /dev/net 2>/dev/null || true
    mknod /dev/net/tun c 10 200 2>/dev/null || true
    chmod 666 /dev/net/tun 2>/dev/null || true
  fi

  if [ ! -e /dev/net/tun ] || ! ( exec 7<>/dev/net/tun ) 2>/dev/null; then
    cat >&2 <<'EOT'
error: /dev/net/tun is not available inside the container.

The VPN host kernel must support TUN/TAP. On a Linux host, load it with:
  sudo modprobe tun

Keep this in compose.yaml (it is required):
  devices:
    - /dev/net/tun:/dev/net/tun

Some container-only VPS platforms (especially OpenVZ/LXC) do not expose TUN
unless it is enabled in the provider control panel.
EOT
    exit 1
  fi
}

initialize_pki() {
  mkdir -p "$SERVER_DIR" "$EASYRSA_DIR" "$CLIENTS_DIR"
  chmod 700 "$EASYRSA_DIR" "$CLIENTS_DIR"

  export EASYRSA_BATCH=1
  export EASYRSA_KEY_SIZE="$VPN_KEY_SIZE"
  export EASYRSA_CA_EXPIRE="$VPN_CA_DAYS"
  export EASYRSA_CERT_EXPIRE="$VPN_CERT_DAYS"
  export EASYRSA_CRL_DAYS=3650
  export EASYRSA_DIGEST=sha256

  local ca_crt="$EASYRSA_PKI/ca.crt"
  local ca_key="$EASYRSA_PKI/private/ca.key"
  if [ ! -s "$ca_crt" ] || [ ! -s "$ca_key" ]; then
    if [ -d "$EASYRSA_PKI" ] && [ -n "$(find "$EASYRSA_PKI" -mindepth 1 -print -quit 2>/dev/null)" ]; then
      die "the PKI in $EASYRSA_PKI is incomplete; fix it manually or remove the volume intentionally and bootstrap again"
    fi
    log "Initializing EasyRSA PKI ($VPN_KEY_SIZE-bit RSA)"
    easyrsa --batch init-pki >/dev/null
    EASYRSA_REQ_CN="$VPN_CA_NAME" easyrsa --batch build-ca nopass >/dev/null
  fi

  local server_crt="$EASYRSA_PKI/issued/server.crt"
  local server_key="$EASYRSA_PKI/private/server.key"
  if [ ! -s "$server_crt" ] && [ ! -s "$server_key" ]; then
    log "Generating the OpenVPN server certificate"
    easyrsa --batch --no-inline build-server-full server nopass >/dev/null
  elif [ ! -s "$server_crt" ] || [ ! -s "$server_key" ]; then
    die "the server certificate/key pair is incomplete in $EASYRSA_PKI"
  fi

  local client_crt="$EASYRSA_PKI/issued/$VPN_CLIENT_NAME.crt"
  local client_key="$EASYRSA_PKI/private/$VPN_CLIENT_NAME.key"
  if [ ! -s "$client_crt" ] && [ ! -s "$client_key" ]; then
    log "Generating the initial client certificate '$VPN_CLIENT_NAME'"
    easyrsa --batch --no-inline build-client-full "$VPN_CLIENT_NAME" nopass >/dev/null
  elif [ ! -s "$client_crt" ] || [ ! -s "$client_key" ]; then
    die "the certificate/key pair for initial client '$VPN_CLIENT_NAME' is incomplete"
  fi

  if [ ! -s "$TCV2_SERVER_KEY" ]; then
    log "Generating the tls-crypt-v2 server key"
    openvpn --genkey tls-crypt-v2-server "$TCV2_SERVER_KEY" >/dev/null
    chmod 600 "$TCV2_SERVER_KEY"
  fi

  log "Refreshing the certificate revocation list"
  easyrsa --batch gen-crl >/dev/null

  sed -ne '/BEGIN CERTIFICATE/,$p' "$EASYRSA_PKI/ca.crt" > "$SERVER_DIR/ca.crt"
  sed -ne '/BEGIN CERTIFICATE/,$p' "$server_crt" > "$SERVER_DIR/server.crt"
  cp "$server_key" "$SERVER_DIR/server.key"
  chmod 644 "$SERVER_DIR/ca.crt" "$SERVER_DIR/server.crt"
  chmod 600 "$SERVER_DIR/server.key"
  refresh_crl_copy
}

write_server_config() {
  local tmp_conf="$SERVER_CONF.tmp"
  local openvpn_group=nobody
  grep -q '^nobody:' /etc/group || openvpn_group=nogroup

  cat > "$tmp_conf" <<EOC
port $VPN_PORT
proto $SERVER_PROTO
dev tun
topology subnet
server $VPN_NETWORK $VPN_NETMASK
ca ca.crt
cert server.crt
key server.key
dh none
tls-crypt-v2 tls-crypt-v2-server.key
tls-version-min 1.2
data-ciphers AES-256-GCM:AES-128-GCM:CHACHA20-POLY1305
disable-dco
remote-cert-tls client
verify-client-cert require
crl-verify crl.pem
keepalive 10 60
persist-tun
user nobody
group $openvpn_group
status /tmp/openvpn-status.log 10
verb 3
mute 20
EOC

  if [ "$VPN_FULL_TUNNEL" = 1 ]; then
    cat >> "$tmp_conf" <<'EOC'
push "redirect-gateway def1 bypass-dhcp"
push "block-outside-dns"
EOC
  fi

  if [ -n "$VPN_DNS_SRV1" ]; then
    printf 'push "dhcp-option DNS %s"\n' "$VPN_DNS_SRV1" >> "$tmp_conf"
  fi
  if [ -n "$VPN_DNS_SRV2" ]; then
    printf 'push "dhcp-option DNS %s"\n' "$VPN_DNS_SRV2" >> "$tmp_conf"
  fi

  local route_line
  for route_line in "${PUSH_ROUTE_LINES[@]}"; do
    printf 'push "route %s"\n' "$route_line" >> "$tmp_conf"
  done

  if [ "$VPN_CLIENT_TO_CLIENT" = 1 ]; then
    printf 'client-to-client\n' >> "$tmp_conf"
  fi

  chmod 644 "$tmp_conf"
  mv "$tmp_conf" "$SERVER_CONF"
}

write_client_template() {
  local tmp_common="$CLIENT_COMMON.tmp"
  cat > "$tmp_common" <<EOC
client
dev tun
proto $CLIENT_PROTO
remote $SERVER_ADDRESS $VPN_PORT
resolv-retry infinite
nobind
persist-tun
remote-cert-tls server
tls-version-min 1.2
ignore-unknown-option block-outside-dns
verb 3
EOC
  if [ "$VPN_PROTO" = udp ]; then
    printf 'explicit-exit-notify 1\n' >> "$tmp_common"
  fi
  chmod 644 "$tmp_common"
  mv "$tmp_common" "$CLIENT_COMMON"
}

regenerate_client_configs() {
  local client file base
  while IFS= read -r client; do
    [ -n "$client" ] || continue
    write_client_config "$client"
  done < <(list_clients)

  for file in "$CLIENTS_DIR"/*.ovpn; do
    [ -e "$file" ] || continue
    base="$(basename "$file" .ovpn)"
    if ! client_is_valid "$base"; then
      rm -f "$file"
    fi
  done
}

setup_sysctls() {
  sysctl -e -q -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
  sysctl -e -q -w net.ipv4.conf.all.accept_redirects=0 >/dev/null 2>&1 || true
  sysctl -e -q -w net.ipv4.conf.all.send_redirects=0 >/dev/null 2>&1 || true
  sysctl -e -q -w net.ipv4.conf.default.accept_redirects=0 >/dev/null 2>&1 || true
  sysctl -e -q -w net.ipv4.conf.default.send_redirects=0 >/dev/null 2>&1 || true
  sysctl -e -q -w net.ipv4.conf.all.rp_filter=0 >/dev/null 2>&1 || true
  sysctl -e -q -w net.ipv4.conf.default.rp_filter=0 >/dev/null 2>&1 || true

  if [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || printf 0)" != "1" ]; then
    die "IPv4 forwarding is disabled; keep 'net.ipv4.ip_forward=1' in compose.yaml sysctls"
  fi
}

ensure_iptables_rule() {
  local table="$1" chain="$2"
  shift 2
  if "$IPTABLES_BIN" -t "$table" -C "$chain" "$@" 2>/dev/null; then
    return 0
  fi
  "$IPTABLES_BIN" -t "$table" -A "$chain" "$@" >/dev/null 2>&1
}

setup_nat_nft() {
  local net_iface="$1"
  local rules_file="/tmp/openvpn.nft"

  if nft list table ip openvpn >/dev/null 2>&1; then
    nft delete table ip openvpn >/dev/null 2>&1 || return 1
  fi

  cat > "$rules_file" <<NFT
table ip openvpn {
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    ip saddr $VPN_NETWORK_CIDR oifname "$net_iface" masquerade
  }

  chain forward {
    type filter hook forward priority filter; policy accept;
    ct state established,related accept
    ip saddr $VPN_NETWORK_CIDR accept
  }
}
NFT

  nft -f "$rules_file" >/dev/null 2>&1
}

setup_nat_iptables() {
  local net_iface="$1"

  ensure_iptables_rule nat POSTROUTING -s "$VPN_NETWORK_CIDR" -o "$net_iface" -j MASQUERADE || return 1
  ensure_iptables_rule filter FORWARD -s "$VPN_NETWORK_CIDR" -j ACCEPT || return 1
  ensure_iptables_rule filter FORWARD -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT || return 1
}

setup_nat() {
  if [ "$VPN_ENABLE_NAT" != 1 ]; then
    warn "VPN_ENABLE_NAT=false; client traffic will only flow if you configured routing/NAT outside the container"
    return 0
  fi

  local net_iface
  net_iface="$(ip -4 route show default 2>/dev/null | awk '/^default/ { for (i=1; i<=NF; i++) if ($i == "dev") { print $(i+1); exit } }')"
  [ -n "$net_iface" ] || net_iface=eth0

  if command -v nft >/dev/null 2>&1 && nft list ruleset >/dev/null 2>&1; then
    if setup_nat_nft "$net_iface"; then
      log "Configured firewall/NAT with nftables"
      return 0
    fi
    warn "nftables is present but NAT setup failed; trying iptables compatibility backends"
  fi

  if ! IPTABLES_BIN="$(select_iptables)"; then
    die "neither nftables nor iptables is usable; make sure the container has cap_add: NET_ADMIN"
  fi

  if setup_nat_iptables "$net_iface"; then
    log "Configured firewall/NAT with $IPTABLES_BIN"
    return 0
  fi

  die "failed to configure firewall/NAT; check NET_ADMIN and container firewall support"
}

main() {
  read_env
  check_tun_device

  log "OpenVPN container bootstrap"
  log "endpoint: $SERVER_ADDRESS, port: $VPN_PORT/$VPN_PROTO, subnet: $VPN_NETWORK_CIDR"

  initialize_pki
  write_server_config
  write_client_template
  regenerate_client_configs

  setup_sysctls
  setup_nat

  log "Starting OpenVPN ($(openvpn --version | head -n 1))"
  exec openvpn --cd "$SERVER_DIR" --config server.conf
}

main "$@"
