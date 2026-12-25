#!/bin/bash

# The kill switch itself: nothing in, out or through from here on, but for what
# iptable-init.sh and iptable.sh let past. init.sh runs this before anything else

function select_iptables_backend() {

	local backend=""

	# Probe nftables first (the modern default, required on hosts where
	# the legacy ip_tables module is no longer loaded by default - e.g.
	# current Arch, which ships iptables-nft as the iptables provider).
	if iptables-nft -n -L &>/dev/null; then
		backend="nft"
	elif iptables-legacy -n -L &>/dev/null; then
		backend="legacy"
	fi

	if [[ -z "${backend}" ]]; then
		echo "[crit] Neither iptables backend works on this host." | ts '%Y-%m-%d %H:%M:%.S'
		echo "[crit] Required kernel modules unavailable: nf_tables (preferred) or ip_tables." | ts '%Y-%m-%d %H:%M:%.S'
		echo "[crit] On a modern host: try 'sudo modprobe nf_tables' on the docker host." | ts '%Y-%m-%d %H:%M:%.S'
		echo "[crit] On an older host: try 'sudo modprobe ip_tables' on the docker host." | ts '%Y-%m-%d %H:%M:%.S'
		exit 1
	fi

	echo "[info] iptables backend selected: ${backend}" | ts '%Y-%m-%d %H:%M:%.S'

	# Point the default iptables/ip6tables commands at the chosen backend.
	# A single symlink swap covers every downstream script without touching
	# any of the existing call sites.
	for cmd in iptables iptables-save iptables-restore \
	           ip6tables ip6tables-save ip6tables-restore; do
		ln -sf "xtables-${backend}-multi" "/usr/bin/${cmd}"
	done
}

function drop_all_ipv4() {

	# check and set iptables drop
	if ! iptables -S | grep '^-P' > /dev/null 2>&1; then

			echo "[crit] iptables default policies not available, exiting script..." | ts '%Y-%m-%d %H:%M:%.S'
			exit 1

	else

		if [[ "${DEBUG}" == "true" ]]; then
			echo "[debug] iptables default policies available, setting policy to drop..." | ts '%Y-%m-%d %H:%M:%.S'
		fi

		# set policy to drop ipv4 for input
		iptables -P INPUT DROP > /dev/null

		# set policy to drop ipv4 for forward
		iptables -P FORWARD DROP > /dev/null

		# set policy to drop ipv4 for output
		iptables -P OUTPUT DROP > /dev/null

	fi
}

function drop_all_ipv6() {

	# check and set ip6tables drop
	if ! ip6tables -S | grep '^-P' > /dev/null 2>&1; then

			echo "[warn] ip6tables default policies not available, skipping ip6tables drops" | ts '%Y-%m-%d %H:%M:%.S'

	else

		if [[ "${DEBUG}" == "true" ]]; then
			echo "[debug] ip6tables default policies available, setting policy to drop..." | ts '%Y-%m-%d %H:%M:%.S'
		fi

		# set policy to drop ipv6 for input
		ip6tables -P INPUT DROP > /dev/null

		# set policy to drop ipv6 for forward
		ip6tables -P FORWARD DROP > /dev/null

		# set policy to drop ipv6 for output
		ip6tables -P OUTPUT DROP > /dev/null

	fi
}

# choose iptables backend before any rule operations
select_iptables_backend

# drop all for ipv4
drop_all_ipv4

# drop all for ipv6
drop_all_ipv6
