#!/bin/bash

# exit script if return code != 0
set -e

# app name from buildx arg, used in healthcheck to identify app and monitor correct process
APPNAME="${1}"
shift

# release tag name from buildx arg, stripped of build ver using string manipulation
RELEASETAG="${1}"
shift

# target arch from buildx arg
TARGETARCH="${1}"
shift

if [[ -z "${APPNAME}" ]]; then
	echo "[warn] App name from build arg is empty, exiting script..."
	exit 1
fi

if [[ -z "${RELEASETAG}" ]]; then
	echo "[warn] Release tag name from build arg is empty, exiting script..."
	exit 1
fi

if [[ -z "${TARGETARCH}" ]]; then
	echo "[warn] Target architecture name from build arg is empty, exiting script..."
	exit 1
fi

# write APPNAME and RELEASETAG to file to record the app name and release tag used to build the image
echo -e "export APPNAME=${APPNAME}\nexport IMAGE_RELEASE_TAG=${RELEASETAG}\n" >> '/etc/image-build-info'

# pacman packages
####

# define pacman packages, vpn first then app
pacman_packages="base-devel rust kmod ipcalc wireguard-tools libnatpmp ldns iptables qbittorrent-nox python geoip"

# install packages using pacman (base.sh has already synced and upgraded the system)
# shellcheck disable=SC2086 # a list of package names
pacman -S --needed $pacman_packages --noconfirm

# cargo (rust) install - boringtun-cli
####

# userspace wireguard, for USERSPACE_WIREGUARD=yes. Arch does not package it, so it is
# built from crates.io at a fixed version, with the dependency versions it was released with
# renovate: datasource=crate depName=boringtun-cli
boringtun_version="0.7.1"
CARGO_HOME='/tmp/cargo' cargo install --locked --version "${boringtun_version}" --root '/usr/local' boringtun-cli
rm -f '/usr/local/.crates.toml' '/usr/local/.crates2.json'

# container perms
####

# define comma separated list of paths, init.sh chowns the same paths to PUID/PGID at startup
install_paths="/home/nobody"

# split comma separated string into list for install paths
IFS=',' read -ra install_paths_list <<< "${install_paths}"

# process install paths in the list
for i in "${install_paths_list[@]}"; do

	# confirm path(s) exist, if not then exit
	if [[ ! -d "${i}" ]]; then
		echo "[crit] Path '${i}' does not exist, exiting build process..." ; exit 1
	fi

done

# convert comma separated string of install paths to space separated, required for chmod/chown processing
install_paths=$(echo "${install_paths}" | tr ',' ' ')

# set permissions for container during build - Do NOT double quote variable for install_paths otherwise this will wrap space separated paths as a single string
# shellcheck disable=SC2086 # split on purpose, see above
chmod -R 775 ${install_paths}

# cleanup
####

# base-devel and rust were only needed to build boringtun-cli. Removing them takes along
# everything that only they needed
pacman -Rns --noconfirm base-devel rust

# qt6-base, which qbittorrent-nox needs, depends on mesa for Qt's GUI modules, and mesa on
# llvm-libs: some 220 MiB of GPU drivers in a headless image. qbittorrent-nox links only
# Qt's core, network, sql and xml libraries and never loads them, so they are removed
# despite the dependency (-dd). Installing something later that needs them, or upgrading
# qt6-base, brings them back.
gpu_packages=$(pacman -Qq mesa llvm-libs libglvnd 2> /dev/null || true)
if [[ -n "${gpu_packages}" ]]; then
	# shellcheck disable=SC2086 # a list of package names
	pacman -Rdd --noconfirm ${gpu_packages}
fi

# and fail here, not at startup, if qbittorrent-nox ever does need them
if ldd /usr/bin/qbittorrent-nox | grep 'not found'; then
	echo "[crit] qbittorrent-nox is missing the libraries above, exiting build process..."
	exit 1
fi

# and anything else nothing needs any more
orphans=$(pacman -Qtdq || true)
if [[ -n "${orphans}" ]]; then
	# shellcheck disable=SC2086 # a list of package names
	pacman -Rns --noconfirm ${orphans}
fi

# empty the package cache (the prompt defaults to no, hence yes)
yes | pacman -Scc

rm -rf \
	/var/cache/* \
	/var/empty/.cache/* \
	/usr/share/locale/* \
	/usr/share/man/* \
	/usr/share/gtk-doc/* \
	/usr/share/info/* \
	/root/.cache \
	/home/nobody/.cache \
	/tmp/*
