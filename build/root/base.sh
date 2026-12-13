#!/bin/bash

# Sets up the base system on the root filesystem from build/rootfs/fetch.sh: pacman, the
# base packages, the locale, the user nobody and dumb-init. This was binhex/arch-base;
# install.sh then adds the VPN and qBittorrent.
#
# Usage: base.sh TARGETARCH

# exit script if return code != 0
set -e

# target arch from buildx arg
TARGETARCH="${1}"

if [[ "${TARGETARCH}" == "amd64" ]]; then
	keyring="archlinux"
	dumbinit_arch="x86_64"
	dumbinit_sha256="e874b55f3279ca41415d290c512a7ba9d08f98041b28ae7c2acb19a545f1c4df"
elif [[ "${TARGETARCH}" == "arm64" ]]; then
	keyring="archlinuxarm"
	dumbinit_arch="aarch64"
	dumbinit_sha256="b7d648f97154a99c539b63c55979cd29f005f88430fb383007fe3458340b795e"
else
	echo "[warn] Target architecture name '${TARGETARCH}' from build arg is empty or unexpected, exiting script..."
	exit 1
fi

# fetch.sh has already recorded the root filesystem's release
echo "export TARGETARCH=${TARGETARCH}" >> '/etc/image-build-info'

# pacman
####

# the Dockerfile has put build/pacman/mirrorlist.<arch> in place
echo "[info] content of arch mirrorlist file..."
cat '/etc/pacman.d/mirrorlist'

# a new keyring, trusting the distribution's keys. pacman checks every package's signature
# against it, as configured in the root filesystem's pacman.conf
rm -rf '/etc/pacman.d/gnupg/'
pacman-key --init
pacman-key --populate "${keyring}"

echo "[info] set pacman to disable sandbox - required as sandbox prevents packages from installing"
sed -i -E "s~^#DisableSandbox~DisableSandbox~g" '/etc/pacman.conf'

# configure pacman to not extract certain folders from packages being installed
sed -i '\~\[options\]~a # Do not extract the following folders from any packages being installed\n'\
'NoExtract   = usr/share/locale* !usr/share/locale/en* !usr/share/locale/locale.alias\n'\
'NoExtract   = usr/share/doc*\n'\
'NoExtract   = usr/share/man*\n'\
'NoExtract   = usr/lib/firmware*\n'\
'NoExtract   = usr/lib/modules*\n'\
'NoExtract   = usr/share/gtk-doc*\n' \
'/etc/pacman.conf'

echo "[info] Adding required packages to pacman ignore package list to prevent upgrades..."

# add filesystem to pacman ignore list to prevent buildx issues with
# /etc/hosts and /etc/resolv.conf being read only, see issue -
# https://github.com/moby/buildkit/issues/1267#issuecomment-768903038
#
# the kernel and firmware are not in the image (fetch.sh leaves them out), so are not
# upgraded either
sed -i -e "s~#IgnorePkg.*~IgnorePkg = \
filesystem \
linux-aarch64 \
linux-firmware-whence \
linux-firmware-amdgpu \
linux-firmware-atheros \
linux-firmware-broadcom \
linux-firmware-cirrus \
linux-firmware-intel \
linux-firmware-mediatek \
linux-firmware-nvidia \
linux-firmware-other \
linux-firmware-radeon \
linux-firmware-realtek \
linux-firmware\
~g" '/etc/pacman.conf'

echo "[info] Displaying contents of pacman config file, showing ignored packages..."
cat '/etc/pacman.conf'

# the keyring first, so that packages signed by keys added since the root filesystem was
# built still verify
echo "[info] Updating the keyring..."
pacman -Sy --needed --noconfirm "${keyring}-keyring"

echo "[info] Updating packages currently installed..."
pacman -Su --noconfirm

echo "[info] Install base group and additional packages..."
pacman -S --needed --noconfirm base which awk sed grep gzip supervisor nano vi ldns moreutils bind-tools net-tools dos2unix unzip unrar htop jq ca-certificates ca-certificates-mozilla openbsd-netcat rsync

echo "[info] set locale..."
echo en_GB.UTF-8 UTF-8 > '/etc/locale.gen'
locale-gen
echo LANG="en_GB.UTF-8" > '/etc/locale.conf'

# user nobody
####

home_path='/home/nobody'

# create home directory for user "nobody"
mkdir -p "${home_path}"

# add user "nobody" to primary group "users" (will remove any other group membership)
usermod -g users nobody

# add user "nobody" to secondary group "nobody" (will retain primary membership)
usermod -a -G nobody nobody

# set user "nobody" home directory (needs defining for pycharm, and possibly other apps)
usermod -d "${home_path}" nobody

# ensure there is no expiry date for user nobody
usermod --expiredate= nobody

# set shell for user nobody
chsh -s /bin/bash nobody

# ensure ownership/permissions are set for all files generated in home directory
chown -R nobody:users "${home_path}"
chmod -R 775 "${home_path}"

# dumb-init
####

# used to do graceful exit when docker stop issued and correct reaping of zombie processes.
# Arch does not package it. 1.2.5 is the latest release, from 2021; a new one needs its
# checksums from the release's sha256sums file
dumbinit_version="1.2.5"
curl --fail --silent --show-error --location --retry 5 --connect-timeout 30 --output '/usr/bin/dumb-init' \
	"https://github.com/Yelp/dumb-init/releases/download/v${dumbinit_version}/dumb-init_${dumbinit_version}_${dumbinit_arch}"
echo "${dumbinit_sha256}  /usr/bin/dumb-init" | sha256sum --check --strict
chmod +x '/usr/bin/dumb-init'
