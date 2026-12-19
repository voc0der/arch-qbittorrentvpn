# The image builds from the Arch Linux root filesystem itself, as binhex/arch-base did:
# the Arch Linux bootstrap tarball for amd64, the Arch Linux ARM tarball for arm64.

# Downloads the tarball for the target architecture, checks its signature, and unpacks it
# (build/rootfs/fetch.sh). Only the unpacked tree leaves this stage.
FROM --platform=$BUILDPLATFORM docker.io/library/alpine:3.25@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS rootfs
ARG TARGETARCH
RUN apk add --no-cache curl gnupg tar zstd
COPY build/rootfs/ /build/rootfs/
RUN sh /build/rootfs/fetch.sh "${TARGETARCH}" /rootfs

# Sets up the base system (base.sh), then installs the VPN and qBittorrent (install.sh).
FROM scratch AS build

# app name from buildx arg
ARG APPNAME

# release tag name from buildx arg
ARG RELEASETAG

# arch from buildx --platform, e.g. amd64
ARG TARGETARCH

COPY --from=rootfs /rootfs/ /

# pacman mirrors for the target arch
COPY build/pacman/mirrorlist.${TARGETARCH} /etc/pacman.d/mirrorlist

# supervisor conf files, the main one and the one for the app. pacman installs the
# package's own supervisord.conf alongside as supervisord.conf.pacnew
COPY build/supervisord.conf /etc/supervisord.conf
COPY build/qbittorrent.conf /etc/supervisor/conf.d/

# bash scripts to install the image
COPY build/root/*.sh /root/

# the container's entry point
COPY run/init.sh /usr/bin/

# bash scripts for root user (vpn setup, iptables)
COPY run/root/*.sh /root/

# bash scripts for nobody user
COPY run/nobody/*.sh /home/nobody/

# bash scripts for local user (vpn tools)
COPY run/local/*.sh /usr/local/bin/

# pre-configured config files for nobody
COPY config/nobody/ /home/nobody/

RUN chmod +x /usr/bin/init.sh /root/*.sh /home/nobody/*.sh /usr/local/bin/*.sh && \
	/bin/bash /root/base.sh "${TARGETARCH}" && \
	/bin/bash /root/install.sh "${APPNAME}" "${RELEASETAG}" "${TARGETARCH}"

# The install upgrades most of the root filesystem it starts from. Copying the result into
# an empty image keeps one copy of each file, where a layer per step would keep both.
FROM scratch
LABEL org.opencontainers.image.authors="voc0der"
LABEL org.opencontainers.image.source="https://github.com/voc0der/arch-qbittorrentvpn"

COPY --from=build / /

ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
	HOME=/home/nobody \
	TERM=xterm \
	LANG=en_GB.UTF-8

# run dumb-init to manage graceful exit and zombie reaping
ENTRYPOINT ["/usr/bin/dumb-init", "--"]

# run script to set uid, gid and permissions
CMD ["/bin/bash", "init.sh"]
