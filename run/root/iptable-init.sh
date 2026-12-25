#!/bin/bash

# lets connections out to one port on an address, outside the tunnel, and the replies back in
function accept_out() {

	local docker_interface="${1}"
	local address="${2}"
	local protocol="${3}"
	local port="${4}"

	# two names can have the same address
	if ! iptables -C OUTPUT -o "${docker_interface}" -d "${address}" -p "${protocol}" --dport "${port}" -j ACCEPT 2> /dev/null; then
		iptables -A OUTPUT -o "${docker_interface}" -d "${address}" -p "${protocol}" --dport "${port}" -j ACCEPT
		iptables -A INPUT -i "${docker_interface}" -s "${address}" -p "${protocol}" --sport "${port}" -m conntrack --ctstate ESTABLISHED -j ACCEPT
	fi

}

# What bringing the tunnel up takes: WireGuard on every vpn endpoint and, for pia, the api
# there that swaps keys and the sites it logs in to. Only those ports: the sites share their
# addresses with others, and anything in here could connect to them past the tunnel
function accept_vpn_endpoints() {

	local docker_network
	local docker_interface
	local address

	for docker_network in ${DOCKER_NETWORKING}; do

		# read in DOCKER_NETWORKING from tools.sh
		docker_interface="$(echo "${docker_network}" | cut -d ',' -f 1 )"

		for address in ${VPN_REMOTE_IP_LIST}; do
			accept_out "${docker_interface}" "${address}" udp "${VPN_REMOTE_PORT}"
			if [[ "${VPN_PROV}" == "pia" ]]; then
				accept_out "${docker_interface}" "${address}" tcp 1337
			fi
		done

		for address in ${PIA_LOGIN_IP_LIST}; do
			accept_out "${docker_interface}" "${address}" tcp 443
		done

	done

}

function add_name_servers() {

	# split comma separated string into list from NAME_SERVERS env variable
	IFS=',' read -ra name_server_list <<< "${NAME_SERVERS}"

	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] Showing name servers in '/etc/resolv.conf' before overwrite from NAME_SERVERS..." | ts '%Y-%m-%d %H:%M:%.S'
		cat '/etc/resolv.conf' | ts '%Y-%m-%d %H:%M:%.S [debug]'
	fi

	# remove all existing name servers inherited from host
	: > /etc/resolv.conf

	# process name servers in the list
	for name_server_item in "${name_server_list[@]}"; do

		# strip whitespace from start and end of name_server_item
		name_server_item=$(echo "${name_server_item}" | sed -e 's~^[ \t]*~~;s~[ \t]*$~~')

		# append name server to /etc/resolv.conf
		echo "nameserver ${name_server_item}" >> /etc/resolv.conf

	done

	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] Showing name servers in '/etc/resolv.conf' after overwrite from NAME_SERVERS..." | ts '%Y-%m-%d %H:%M:%.S'
		cat '/etc/resolv.conf' | ts '%Y-%m-%d %H:%M:%.S [debug]'
	fi

}

function main() {

	# source in tools script
	# shellcheck source=../local/tools.sh
	source tools.sh

	# call function from tools.sh to resolve all vpn endpoints
	resolve_vpn_endpoints

	# overwrite name servers using value from env var 'NAME_SERVERS'
	# Note we do this AFTER resolving vpn endpoints to permit name resolution
	# of the vpn endpoints using whatever the host has defined, including
	# local name servers - useful for pihole
	add_name_servers

	# run function from tools.sh to create global var 'docker_networking' used below
	get_docker_networking

	# let the vpn endpoints past the kill switch
	accept_vpn_endpoints

}

main