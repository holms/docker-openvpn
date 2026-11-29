ARG ALPINE_VERSION=3.24
ARG DEBIAN_VERSION=13-slim
FROM alpine:${ALPINE_VERSION}

RUN apk add --no-cache \
      bash \
      ca-certificates \
      curl \
      easy-rsa \
      iproute2 \
      iptables \
      iptables-legacy \
      nftables \
      openvpn \
      openssl \
  && ln -s /usr/share/easy-rsa/easyrsa /usr/local/bin/easyrsa

COPY openvpn/common.sh /usr/local/libexec/openvpn-common.sh
COPY openvpn/run.sh /usr/local/bin/openvpn-server-run
COPY openvpn/manage.sh /usr/local/bin/ovpn-manage
RUN chmod 0755 \
      /usr/local/libexec/openvpn-common.sh \
      /usr/local/bin/openvpn-server-run \
      /usr/local/bin/ovpn-manage

ARG BUILD_DATE=""
ARG VCS_REF=""
ARG IMAGE_VERSION=dev
LABEL org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.version="${IMAGE_VERSION}" \
      org.opencontainers.image.title="docker-compose-openvpn" \
      org.opencontainers.image.description="OpenVPN server with automatic PKI bootstrap and client management" \
      org.opencontainers.image.source="https://github.com/holms/docker-compose-openvpn"

EXPOSE 1194/udp 1194/tcp
ENTRYPOINT ["/usr/local/bin/openvpn-server-run"]
