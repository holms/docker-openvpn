# docker-compose-openvpn

A modern Docker Compose setup for a small self-hosted OpenVPN server.

This is no longer a thin wrapper around the old `kylemanna/openvpn` image. A
current multi-architecture image is published in Alpine and Debian variants as
`ghcr.io/holms/docker-openvpn` and mirrored to Docker Hub as
`holms/docker-openvpn`; it can also be built locally from this repository. The image bootstraps itself on first start and
includes client management and diagnostics.

## What is modernized

- Docker Compose v2 syntax (`docker compose`, no `version` key, no `docker-machine`)
- Prebuilt multi-architecture Alpine/Debian images on GHCR and Docker Hub, with reproducible local builds
- Automatic PKI, server certificate, tls-crypt-v2 key, CRL, and first-client generation
- Per-client `tls-crypt-v2` keys instead of one shared `tls-auth` key
- Modern server topology (`topology subnet`) and AEAD cipher negotiation
- No compression, no legacy `cipher` fallback, TLS minimum version 1.2
- Server-side kernel data-channel offload (DCO) disabled for container/limited-host compatibility
- `nftables` as the primary NAT/firewall backend, with iptables compatibility fallback
- Explicit `/dev/net/tun`, `NET_ADMIN`, and IPv4 forwarding configuration
- Client add/export/list/revoke commands plus `./vpnctl doctor`
- Read-only container root filesystem, bounded Docker logs, healthcheck, and restart policy

## Requirements

- A Linux server with a public IPv4 address or DNS name
- Docker Engine with the Compose v2 plugin (`docker compose version`)
- Host kernel support for TUN/TAP (`/dev/net/tun`)
- The VPN port open in the host firewall, cloud security group, or router NAT rule

UDP port 1194 is the default and is recommended. TCP is supported as a fallback
for networks that block UDP, but TCP-over-TCP VPN performance is usually worse.

## Quick start

```bash
cp .env.example .env
# Edit .env. Prefer setting VPN_DNS_NAME to a DNS name pointing at the server.

./vpnctl up
./vpnctl export client
```

By default Compose uses `OPENVPN_IMAGE`
(`ghcr.io/holms/docker-openvpn:latest`). It pulls the published image when
available and can build from this repository when it is not. To force a local
build, use `./vpnctl up --build` instead.

Import `clients/client.ovpn` into OpenVPN Connect, Tunnelblick, or another
OpenVPN client supporting `tls-crypt-v2` (OpenVPN 2.5 or newer).

If `VPN_DNS_NAME` and `VPN_PUBLIC_IP` are both empty, first boot attempts to
auto-detect the server's public IPv4 address. A DNS name is still strongly
recommended because an auto-detected IP can change.

Useful commands:

```bash
./vpnctl logs      # follow server logs
./vpnctl ps        # container status
./vpnctl doctor    # diagnose common startup/connectivity problems
```

The underlying Compose commands are also available:

```bash
docker compose up -d
docker compose logs -f openvpn
docker compose down
```

## Published images

Release tags are published for `linux/amd64` and `linux/arm64` to both:

- `ghcr.io/holms/docker-openvpn` (primary/default)
- `holms/docker-openvpn` (existing Docker Hub repository mirror)

Each `vX.Y.Z` git tag publishes Alpine and Debian variants in both registries.
The unqualified `X.Y.Z` and `latest` tags use the smaller Alpine variant.
Variant-specific tags are `X.Y.Z-alpine`, `alpine`, `X.Y.Z-debian`, and
`debian`. GHCR is the default because it does not have Docker Hub's anonymous
pull rate limits.

For a server, prefer pinning an exact release in `.env` instead of tracking
`latest`:

```bash
OPENVPN_IMAGE=ghcr.io/holms/docker-openvpn:X.Y.Z-alpine
# or
OPENVPN_IMAGE=ghcr.io/holms/docker-openvpn:X.Y.Z-debian
```

To use the Docker Hub mirror instead:

```bash
OPENVPN_IMAGE=holms/docker-openvpn:X.Y.Z-alpine
# or
OPENVPN_IMAGE=holms/docker-openvpn:X.Y.Z-debian
```

Then update deliberately after reviewing a new release:

```bash
./vpnctl pull
./vpnctl up
```

To build the Alpine image yourself rather than pulling it:

```bash
./vpnctl up --build
```

To build the Debian variant locally instead, set `OPENVPN_DOCKERFILE` in `.env`:

```bash
OPENVPN_DOCKERFILE=Dockerfile.debian
./vpnctl up --build
```

### Maintainer release setup

Publishing is intentionally tag-only. GHCR uses the workflow's `GITHUB_TOKEN`;
the Docker Hub mirror requires a separate access token. To enable it for this
repository:

1. Create a Docker Hub access token with write access for the `holms` namespace.
2. Add it to the GitHub repository as the `DOCKERHUB_TOKEN` Actions secret.
3. Tag a commit using strict semver and push the tag:

   ```bash
   git tag v1.0.0
   git push origin v1.0.0
   ```

The CI workflow first runs the same lint and smoke validation used for normal
commits, then publishes the multi-architecture image to both registries. The
publish job fails before logging in to either registry if `DOCKERHUB_TOKEN` is
missing. GHCR package visibility is inherited from this public repository; the
existing Docker Hub repository keeps its current visibility settings.

## Client management

```bash
./vpnctl add alice              # create clients/alice.ovpn
./vpnctl export alice           # refresh/export clients/alice.ovpn
./vpnctl list                   # list valid clients
./vpnctl revoke alice           # revoke after confirmation
./vpnctl revoke alice --yes     # revoke without prompting
```

Client profiles contain private keys. Treat every `.ovpn` file as a secret and
do not commit it. The `clients/` output directory is already covered by
`.gitignore`.

Revocation updates the certificate revocation list inside the server volume;
the running OpenVPN server reads the updated CRL for new connections.

## Configuration

All normal configuration is in `.env`:

| Variable | Default | Meaning |
|---|---:|---|
| `VPN_DNS_NAME` | empty | DNS name clients use to reach the server; preferred over IP auto-detection |
| `VPN_PUBLIC_IP` | empty | Public IPv4 address if DNS is not used |
| `VPN_PROTO` | `udp` | `udp` or `tcp` |
| `VPN_PORT` | `1194` | External and internal VPN port |
| `VPN_CLIENT_NAME` | `client` | First client certificate/profile to create |
| `VPN_DNS_SRV1` / `VPN_DNS_SRV2` | Cloudflare DNS | DNS servers pushed to clients |
| `VPN_SUBNET` | `10.8.0.0/24` | IPv4 tunnel network, `/8` through `/30` |
| `VPN_FULL_TUNNEL` | `true` | Push a default route so all client traffic uses the VPN |
| `VPN_PUSH_ROUTES` | empty | Optional comma-separated CIDRs to push, useful for split tunneling |
| `VPN_CLIENT_TO_CLIENT` | `false` | Allow VPN clients to reach each other |
| `VPN_ENABLE_NAT` | `true` | Masquerade client traffic leaving the container |
| `VPN_KEY_SIZE` | `3072` | RSA key size for newly generated PKI material |
| `VPN_CERT_DAYS` | `3650` | Server/client certificate lifetime |
| `VPN_CA_DAYS` | `3650` | CA certificate lifetime |
| `VPN_CA_NAME` | `OpenVPN-CA` | CA certificate common name |
| `OPENVPN_IMAGE` | `ghcr.io/holms/docker-openvpn:latest` | Image reference; pin an exact release/variant in production |
| `OPENVPN_DOCKERFILE` | `Dockerfile` | `Dockerfile` for Alpine or `Dockerfile.debian` for Debian local builds |
| `ALPINE_VERSION` | `3.24` | Alpine branch used when building the Alpine image locally |
| `DEBIAN_VERSION` | `13-slim` | Debian tag used when building the Debian image locally |

After changing `.env`, recreate the service:

```bash
./vpnctl up
```

Server and client templates are regenerated at container start while the PKI is
preserved in the `openvpn-data` volume. If you change the endpoint, protocol,
port, DNS, routes, or tunnel network, export and redistribute updated client
profiles.

## Firewall and routing model

The container publishes `VPN_PORT` on the host. Inside its own network
namespace it:

1. verifies IPv4 forwarding,
2. creates NAT masquerading for `VPN_SUBNET`, and
3. permits forwarding for VPN client traffic.

`nftables` is preferred. If the host/kernel does not support nftables in the
container, the startup script falls back to `iptables` or `iptables-legacy`.

This container-internal NAT does not open the external port for you. You still
need the appropriate firewall/security-group/router rule, for example inbound
UDP 1194.

## Troubleshooting

### `/dev/net/tun is not available`

On the Docker host, load the kernel module:

```bash
sudo modprobe tun
```

Some OpenVZ/LXC VPS platforms expose TUN/TAP only after enabling it in the
provider control panel. If the provider does not support it, OpenVPN cannot run
in a normal container there.

### Container starts, but clients time out

Check in order:

1. `VPN_DNS_NAME`/`VPN_PUBLIC_IP` is the address clients can actually reach.
2. The host firewall allows the configured port and protocol.
3. The cloud security group or router port-forwarding rule allows the same port.
4. The client profile was exported after the last endpoint/port/protocol change.
5. `./vpnctl logs` does not show a protocol or bind error.

For UDP, both the firewall rule and Docker port mapping must be UDP. A TCP rule
will not permit UDP VPN traffic.

### Clients connect but have no internet access

Run:

```bash
./vpnctl doctor
./vpnctl logs
```

Look for IPv4-forwarding or NAT errors. Also check whether `VPN_SUBNET`
overlaps the client's local LAN. If it does, choose a less common subnet such
as `10.77.77.0/24` in `.env`, recreate the container, and redistribute profiles.

### `neither nftables nor iptables is usable`

The container needs `cap_add: NET_ADMIN` (already present in `compose.yaml`).
Some rootless or heavily restricted container runtimes do not permit firewall
changes even with that capability. Rootless Podman may also refuse to pass
`/dev/net/tun` into an unprivileged container. Run the container with normal
rootful Docker on a Linux host, or configure `VPN_ENABLE_NAT=false` and handle
routing/NAT outside the container yourself.

### View detailed state

```bash
./vpnctl logs
./vpnctl doctor
./vpnctl shell
```

Inside the shell, useful commands include:

```bash
openvpn --version
ip addr
ip route
nft list table ip openvpn 2>/dev/null || true
cat /tmp/openvpn-status.log 2>/dev/null || true
```

## Security notes

- Automation requires the CA and client private keys to be available in the
  Docker volume without interactive passphrases. Protect the host, volume, and
  backups accordingly.
- This is appropriate for a small personal/team VPN. If your threat model
  requires an offline CA or passphrase-protected signing keys, use a manual
  EasyRSA workflow instead of automatic bootstrap.
- Every client receives a distinct `tls-crypt-v2` key. This is stronger than
  the older shared `tls-auth`/`tls-crypt` group-key model.
- Compression is intentionally disabled to avoid compression-oracle attacks.
- OpenVPN 2.5 or newer is required on clients because profiles use
  `tls-crypt-v2`.

## Backup and reset

Back up the named Docker volume `openvpn-data` before upgrades or host
migration. It contains the CA, all certificates, revocation state, and client
profiles.

A reset is destructive: stopping the container and deleting the volume erases
the CA and every client certificate, requiring all clients to be reprovisioned.
Do not delete the volume unless you intentionally want a new VPN identity.

## Maintenance

Update the published image deliberately after reviewing release changes:

```bash
./vpnctl pull
./vpnctl up
```

When building locally, rebuild periodically to pick up Alpine/Debian/OpenVPN
security updates:

```bash
docker compose build --pull --no-cache
docker compose up -d --build
```

Validate local script changes with:

```bash
shellcheck openvpn/*.sh vpnctl
docker compose config --quiet
```
