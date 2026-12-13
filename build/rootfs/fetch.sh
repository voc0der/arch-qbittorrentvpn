#!/bin/sh
# Downloads the root filesystem the image is built from, the Arch Linux bootstrap tarball
# for amd64 or the Arch Linux ARM tarball for arm64, and unpacks it into DEST. Nothing is
# unpacked until the tarball's detached signature checks out against the key in keys/,
# whose fingerprint is also pinned here, so the key file can't be swapped on its own.
#
# Usage: fetch.sh TARGETARCH DEST
# Runs in the Dockerfile's Alpine stage, which installs curl, gnupg, tar and zstd.

set -eu

arch="${1:?usage: fetch.sh TARGETARCH DEST}"
dest="${2:?usage: fetch.sh TARGETARCH DEST}"
keys="$(dirname "$0")/keys"

case "${arch}" in
	amd64)
		name='Arch Linux bootstrap'
		file='archlinux-bootstrap-x86_64.tar.zst'
		decompress='--zstd'
		# everything is under root.x86_64/
		strip=1
		# Pierre Schmitz <pierre@archlinux.org>, who signs the Arch Linux releases
		key="${keys}/archlinux.asc"
		fingerprint='3E80CA1A8B89F69CBA57D98A76A5EF9054449A5C'
		mirrors='https://geo.mirror.pkgbuild.com/iso/latest
https://fastly.mirror.pkgbuild.com/iso/latest
https://mirrors.kernel.org/archlinux/iso/latest'
		;;
	arm64)
		name='Arch Linux ARM'
		file='ArchLinuxARM-aarch64-latest.tar.gz'
		decompress='--gzip'
		strip=0
		# Arch Linux ARM Build System <builder@archlinuxarm.org>
		key="${keys}/archlinuxarm.asc"
		fingerprint='68B3537F39A313B3E574D06777193F152BDBE6A6'
		mirrors='https://de3.mirror.archlinuxarm.org/os
https://ca.us.mirror.archlinuxarm.org/os
https://fl.us.mirror.archlinuxarm.org/os'
		;;
	*)
		echo "[crit] No root filesystem for target architecture '${arch}'" >&2
		exit 1
		;;
esac

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT
export GNUPGHOME="${work}/gnupg"
mkdir -m 700 "${GNUPGHOME}"

# gpgv trusts every key in the keyring it is given, and this one holds only the key above
gpg --batch --quiet --dearmor --output "${work}/keyring.gpg" "${key}"

# "latest" moves when a new release lands, and a mirror can serve the new tarball with the
# old signature for a while, so a mirror whose pair doesn't verify is skipped
verified=''
for mirror in ${mirrors}; do
	echo "[info] Downloading '${mirror}/${file}'..."
	rm -f "${work}/${file}" "${work}/${file}.sig" "${work}/status"
	if ! curl --fail --silent --show-error --location --retry 3 --connect-timeout 30 \
		--output "${work}/${file}" "${mirror}/${file}" \
		|| ! curl --fail --silent --show-error --location --retry 3 --connect-timeout 30 \
		--output "${work}/${file}.sig" "${mirror}/${file}.sig"; then
		echo "[warn] Download from '${mirror}' failed, trying the next mirror"
		continue
	fi
	if gpgv --keyring "${work}/keyring.gpg" --status-fd 3 "${work}/${file}.sig" "${work}/${file}" 3> "${work}/status" \
		&& [ "$(awk '$2 == "VALIDSIG" { print $12 }' "${work}/status")" = "${fingerprint}" ]; then
		verified="${mirror}"
		break
	fi
	echo "[warn] '${file}' from '${mirror}' is not signed by ${fingerprint}, trying the next mirror"
done

if [ -z "${verified}" ]; then
	echo "[crit] No mirror served a '${file}' signed by ${fingerprint}" >&2
	exit 1
fi

signed=$(awk '$2 == "VALIDSIG" { print $4 }' "${work}/status")
echo "[info] '${file}' from '${verified}' is signed by ${fingerprint} on ${signed}"

# numeric ids keep Arch's users and groups, which Alpine names differently
mkdir -p "${dest}"
tar --extract --file "${work}/${file}" "${decompress}" --directory "${dest}" \
	--strip-components="${strip}" --numeric-owner --preserve-permissions --xattrs --xattrs-include='*'

# hosts and resolv.conf are mounted over by every RUN in the build and by docker at run
# time; the kernel, its modules and firmware are of no use in a container
rm -rf "${dest:?}/etc/hosts" "${dest:?}/etc/resolv.conf" "${dest:?}/boot/"* "${dest:?}/usr/lib/modules" "${dest:?}/usr/lib/firmware"

echo "export ROOTFS_RELEASE='${name}, signed ${signed}'" >> "${dest}/etc/image-build-info"
