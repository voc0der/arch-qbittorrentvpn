FROM ghcr.io/binhex/arch-base:latest
LABEL org.opencontainers.image.authors="voc0der"
LABEL org.opencontainers.image.source="https://github.com/voc0der/arch-qbittorrentvpn"

# app name from buildx arg
ARG APPNAME

# release tag name from buildx arg
ARG RELEASETAG

# arch from buildx --platform, e.g. amd64
ARG TARGETARCH

# additional files
##################

# add supervisor conf file for app
ADD build/*.conf /etc/supervisor/conf.d/

# add bash scripts to install app
ADD build/root/*.sh /root/

# add bash scripts for root user (vpn setup, iptables)
ADD run/root/*.sh /root/

# add bash scripts for nobody user
ADD run/nobody/*.sh /home/nobody/

# add bash scripts for local user (vpn tools)
ADD run/local/*.sh /usr/local/bin/

# add pre-configured config files for nobody
ADD config/nobody/ /home/nobody/

# install app
#############

# make executable and run bash scripts to install app
RUN chmod +x /root/*.sh /home/nobody/*.sh /usr/local/bin/*.sh && \
	/bin/bash /root/install.sh "${APPNAME}" "${RELEASETAG}" "${TARGETARCH}"

# set permissions
#################

# run script to set uid, gid and permissions
CMD ["/bin/bash", "init.sh"]
