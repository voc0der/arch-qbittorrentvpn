#!/bin/bash

# source in tools script
# shellcheck source=../local/tools.sh
source tools.sh

# run function from tools.sh, this creates global var 'docker_networking' used below
get_docker_networking

# What may pass outside the tunnel, as VPN_INPUT and VPN_OUTPUT entries, which init.sh has
# merged with the _PORTS variables and checked (parse_port_rule in tools.sh). An entry's
# address is the far end, inside LAN_NETWORK or DOCKER_NETWORK; one without an address is
# for any client (input) or every LAN_NETWORK (output). Without a protocol, input entries
# allow tcp and udp, and output entries tcp, as the _PORTS variables always have.
#
# Nothing else gets past the kill switch, other containers on this container's own docker
# network included: with KILLSWITCH_SETTING=strict, the default, a neighbour needs an entry
# like any other address. KILLSWITCH_SETTING=lax lets that whole network through, both ways
# and on every port, as binhex's image did.
input_rules=()

# set by parse_port_rule, for each entry in turn
port_rule_address=''
port_rule_port=''
port_rule_protocol=''

# allow the qbittorrent web ui in from outside the vpn, only when qbittorrent runs
if [[ "${ENABLE_QBITTORRENT}" == "yes" ]]; then
	input_rules+=("0.0.0.0:${WEBUI_PORT}")
fi

# VPN_INPUT, less any entry the web ui's already is
IFS=',' read -ra vpn_input_rules <<< "${VPN_INPUT}"
for rule in "${vpn_input_rules[@]}"; do
	if [[ " ${input_rules[*]} " != *" ${rule} "* ]]; then
		input_rules+=("${rule}")
	fi
done
IFS=',' read -ra output_rules <<< "${VPN_OUTPUT}"

# convert list of ip's back into an array (cannot export arrays in bash)
IFS=' ' read -ra vpn_remote_ip_array <<< "${VPN_REMOTE_IP_LIST}"

# split comma separated string into array from LAN_NETWORK env variable
IFS=',' read -ra lan_network_array <<< "${LAN_NETWORK}"

# ip route
###

# process lan networks in the array
for lan_network_item in "${lan_network_array[@]}"; do

	# strip whitespace from start and end of lan_network_item
	lan_network_item=$(echo "${lan_network_item}" | sed -e 's~^[ \t]*~~;s~[ \t]*$~~')

	# read in DOCKER_NETWORKING from tools.sh, get 2nd and third values in first list item
	default_gateway_adapter="$(echo "${DOCKER_NETWORKING}" | cut -d ',' -f 2 )"
	default_gateway_ip="$(echo "${DOCKER_NETWORKING}" | cut -d ',' -f 3 )"

	echo "[info] Adding ${lan_network_item} as route via adapter ${default_gateway_adapter}"
	ip route add "${lan_network_item}" via "${default_gateway_ip}" dev "${default_gateway_adapter}"

done

echo "[info] ip route defined as follows..."
echo "--------------------"
ip route s t all
echo "--------------------"

# iptables marks
###

if [[ "${DEBUG}" == "true" ]]; then
	echo "[debug] Modules currently loaded for kernel" ; lsmod
fi

# Probe whether the mangle table is usable. Works regardless of which
# backend was selected by iptable-init.sh: under the legacy backend it
# requires the iptable_mangle kernel module; under the nftables backend
# mangle is provided natively by nf_tables and the probe still succeeds.
if iptables -t mangle -L &>/dev/null; then
	iptable_mangle_exit_code=0
else
	iptable_mangle_exit_code=1
fi

# routing table for replies from the input ports
input_reply_table=100

if [[ "${iptable_mangle_exit_code}" == 0 ]]; then

	echo "[info] iptable_mangle support detected, adding fwmark for tables"

	# replies from the input ports (marked below) go back out the docker network, by a
	# table whose default route is the docker gateway, rather than into the tunnel
	if (( ${#input_rules[@]} > 0 )); then
		ip rule add fwmark 1 table "${input_reply_table}"
		ip route add default via "${default_gateway_ip}" table "${input_reply_table}"
	fi

fi

# KILLSWITCH_SETTING=lax: this container's own docker networks, both ways and on every port,
# as binhex's image had them. Only the exact value opens them; init.sh has checked it
###

if [[ "${KILLSWITCH_SETTING}" == "lax" ]]; then

	for docker_network in ${DOCKER_NETWORKING}; do

		# read in DOCKER_NETWORKING from tools.sh
		docker_network_cidr="$(echo "${docker_network}" | cut -d ',' -f 6 )"

		iptables -A INPUT -s "${docker_network_cidr}" -d "${docker_network_cidr}" -j ACCEPT
		iptables -A OUTPUT -s "${docker_network_cidr}" -d "${docker_network_cidr}" -j ACCEPT

	done

fi

# input iptable rules
###

# a rule for replies takes only those: without this, anyone it names could connect to any
# port from the port it lists, and anything in here could connect out from an input port
replies=(-m conntrack --ctstate ESTABLISHED)

# loop over docker adapters
for docker_network in ${DOCKER_NETWORKING}; do

	# read in DOCKER_NETWORKING from tools.sh
	docker_interface="$(echo "${docker_network}" | cut -d ',' -f 1 )"

	for vpn_remote_ip_item in "${vpn_remote_ip_array[@]}"; do

		# note grep -e is required to indicate no flags follow to prevent -A from being incorrectly picked up
		rule_exists=$(iptables -S | grep -e "-A INPUT -i ${docker_interface} -s ${vpn_remote_ip_item} -j ACCEPT")

		if [[ -z "${rule_exists}" ]]; then

			# return rule
			iptables -A INPUT -i "${docker_interface}" -s "${vpn_remote_ip_item}" -j ACCEPT

		fi

	done

done

# loop over docker adapters
for docker_network in ${DOCKER_NETWORKING}; do

	# read in DOCKER_NETWORKING from tools.sh
	docker_interface="$(echo "${docker_network}" | cut -d ',' -f 1 )"
	docker_network_cidr="$(echo "${docker_network}" | cut -d ',' -f 6 )"

	# VPN_INPUT: connections in to containers in the vpn network, from the entry's address
	# or from any, and the replies back out
	for rule in "${input_rules[@]}"; do

		parse_port_rule "${rule}" || continue
		IFS=' ' read -ra protocols <<< "${port_rule_protocol:-tcp udp}"
		from=() to=()
		if [[ -n "${port_rule_address}" ]]; then
			from=(-s "${port_rule_address}")
			to=(-d "${port_rule_address}")
		fi

		for protocol in "${protocols[@]}"; do
			iptables -A INPUT -i "${docker_interface}" "${from[@]}" -p "${protocol}" --dport "${port_rule_port/-/:}" -j ACCEPT
			# return rule
			iptables -A OUTPUT -o "${docker_interface}" "${to[@]}" -p "${protocol}" --sport "${port_rule_port/-/:}" "${replies[@]}" -j ACCEPT
		done

	done

	# VPN_OUTPUT: connections out from containers in the vpn network to the entry's address
	# on the lan, or to every lan network, and the replies back in
	for rule in "${output_rules[@]}"; do

		parse_port_rule "${rule}" || continue
		IFS=' ' read -ra protocols <<< "${port_rule_protocol:-tcp}"
		if [[ -n "${port_rule_address}" ]]; then
			targets=("${port_rule_address}")
		else
			targets=()
			for lan_network_item in "${lan_network_array[@]}"; do
				targets+=("$(echo "${lan_network_item}" | sed -e 's~^[ \t]*~~;s~[ \t]*$~~')")
			done
		fi

		for target in "${targets[@]}"; do
			for protocol in "${protocols[@]}"; do
				iptables -A OUTPUT -o "${docker_interface}" -s "${docker_network_cidr}" -d "${target}" -p "${protocol}" --dport "${port_rule_port/-/:}" -j ACCEPT
				# return rule
				iptables -A INPUT -i "${docker_interface}" -s "${target}" -d "${docker_network_cidr}" -p "${protocol}" --sport "${port_rule_port/-/:}" "${replies[@]}" -j ACCEPT
			done
		done

	done

done

# accept input to local loopback
iptables -A INPUT -i lo -j ACCEPT

# accept input to tunnel adapter: replies to what went out by it, and connections to the
# forwarded port. PIA and ProtonVPN say which port that is once the tunnel is up, and
# open_vpn_port in tools.sh opens it in this chain. Other providers don't, so with them all
# ports are open but the input ones, which are for clients outside the tunnel and whose
# replies go there (below)
iptables -N VPN_PORT
iptables -A INPUT -i "${VPN_DEVICE_TYPE}" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
if [[ "${VPN_PROV}" != "pia" && "${VPN_PROV}" != "protonvpn" ]]; then

	for rule in "${input_rules[@]}"; do

		parse_port_rule "${rule}" || continue
		IFS=' ' read -ra protocols <<< "${port_rule_protocol:-tcp udp}"
		for protocol in "${protocols[@]}"; do
			iptables -A VPN_PORT -p "${protocol}" --dport "${port_rule_port/-/:}" -j DROP
		done

	done
	iptables -A VPN_PORT -j ACCEPT

fi
iptables -A INPUT -i "${VPN_DEVICE_TYPE}" -j VPN_PORT

# output iptable rules
###

# loop over docker adapters
for docker_network in ${DOCKER_NETWORKING}; do

	# read in DOCKER_NETWORKING from tools.sh
	docker_interface="$(echo "${docker_network}" | cut -d ',' -f 1 )"

	# iterate over remote ip address array (from start.sh) and create accept rules
	for vpn_remote_ip_item in "${vpn_remote_ip_array[@]}"; do

		# note grep -e is required to indicate no flags follow to prevent -A from being incorrectly picked up
		rule_exists=$(iptables -S | grep -e "-A OUTPUT -o ${docker_interface} -d ${vpn_remote_ip_item} -j ACCEPT")

		if [[ -z "${rule_exists}" ]]; then

			# accept output to remote vpn endpoint
			iptables -A OUTPUT -o "${docker_interface}" -d "${vpn_remote_ip_item}" -j ACCEPT

		fi

	done

done

# if iptable mangle is available (kernel module) then mark the replies from the input
# ports, once per port, for the routing table set up above. tcp only, as it always was
if [[ "${iptable_mangle_exit_code}" == 0 ]]; then

	marked_ports=' '
	for rule in "${input_rules[@]}"; do

		parse_port_rule "${rule}" || continue
		[[ "${port_rule_protocol}" == "udp" || "${marked_ports}" == *" ${port_rule_port} "* ]] && continue
		marked_ports+="${port_rule_port} "
		iptables -t mangle -A OUTPUT -p tcp --sport "${port_rule_port/-/:}" -j MARK --set-mark 1

	done

fi

# docker's own resolver is on the loopback adapter, and asks the docker host's name servers,
# outside the tunnel. iptable-init.sh was the last to need it
iptables -A OUTPUT -d 127.0.0.11/32 -j DROP

# accept output from local loopback adapter
iptables -A OUTPUT -o lo -j ACCEPT

# accept output from tunnel adapter
iptables -A OUTPUT -o "${VPN_DEVICE_TYPE}" -j ACCEPT

echo "[info] iptables defined as follows..."
echo "--------------------"
iptables -S 2>&1 | tee /tmp/getiptables
chmod +r /tmp/getiptables
echo "--------------------"
