#!/bin/bash

# if vpn set to "no" then don't run wireguard
if [[ "${VPN_ENABLED}" == "no" ]]; then

	echo "[info] VPN not enabled, skipping configuration of VPN"

else

	echo "[info] VPN is enabled, beginning configuration of VPN"

	# remove DNS line from wireguard config if it exists
	# this fixes issue https://github.com/NetworkConfiguration/openresolv/issues/38
	sed -i '/^DNS.*/d' "${VPN_CONFIG}"

	if [[ "${DEBUG}" == "true" ]]; then

		echo "[debug] Environment variables defined as follows (secrets masked)" ; set | redact.sh

		echo "[debug] Directory listing of files in /config/wireguard/ as follows" ; ls -al '/config/wireguard'

		if [ -f "${VPN_CONFIG}" ]; then
			echo "[debug] Contents of WireGuard config file '${VPN_CONFIG}' as follows (keys masked)..." ; redact.sh < "${VPN_CONFIG}"
		else
			echo "[debug] File path '${VPN_CONFIG}' does not exist, skipping displaying file content"
		fi

	fi

	# Functional probe: works on legacy (with iptable_mangle loaded) and on
	# nft (mangle provided natively by nf_tables). Avoids misleading modprobe
	# warnings on nft hosts where the legacy module is absent by design.
	if iptables -t mangle -L &>/dev/null; then
		check_mangle_available="yes"
	else
		check_mangle_available=""
	fi

	# if mangle module not available then try installing it
	if [[ -z "${check_mangle_available}" ]]; then
		echo "[info] Attempting to load iptable_mangle module..."
		/sbin/modprobe iptable_mangle
		mangle_module_exit_code=$?
		if [[ $mangle_module_exit_code != 0 ]]; then
			echo "[warn] Unable to load iptable_mangle module using modprobe, trying insmod..."
			insmod /lib/modules/iptable_mangle.ko
			mangle_module_exit_code=$?
			if [[ $mangle_module_exit_code != 0 ]]; then
				echo "[warn] Unable to load iptable_mangle module, you will not be able to connect to the applications Web UI outside of your LAN"
				echo "[info] unRAID/Ubuntu users: Please attempt to load the module by executing the following on your host: '/sbin/modprobe iptable_mangle'"
				echo "[info] Synology users: Please attempt to load the module by executing the following on your host: 'insmod /lib/modules/iptable_mangle.ko'"
			fi
		fi
	fi

	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] Show name servers defined for container" ; cat /etc/resolv.conf

		# iterate over array of remote servers
		IFS=',' read -ra vpn_remote_server_list <<< "${VPN_ENDPOINTS:-${VPN_REMOTE_SERVER}}"
		for vpn_remote_server_item in "${vpn_remote_server_list[@]}"; do
			echo "[debug] Show name resolution for VPN endpoint ${vpn_remote_server_item}" ; drill -a "${vpn_remote_server_item}"
		done

		echo "[debug] Show contents of hosts file" ; cat /etc/hosts
	fi

	# start wireguard client
	# shellcheck source=./wireguard.sh
	source /root/wireguard.sh

fi
