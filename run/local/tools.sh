#!/bin/bash

# prints the address /etc/hosts gives for a name (written by resolve_vpn_endpoints), or
# nothing if it has none
function endpoint_ip() {

	awk -v name="${1}" '$2 == name { print $1; exit }' '/etc/hosts'

}

# moves a name in /etc/hosts to a random one of its addresses (space separated) other than
# the one it has, if it has another
# this function must be run as root as it overwrites /etc/hosts
function random_endpoint_ip() {

	local endpoint_name="${1}"

	local endpoint_ip_array
	local other_ip_array=()
	local current_ip
	local ip

	# convert space separated ip's to array
	IFS=" " read -r -a endpoint_ip_array <<< "${2}"

	current_ip=$(endpoint_ip "${endpoint_name}")

	for ip in "${endpoint_ip_array[@]}"; do
		if [[ "${ip}" != "${current_ip}" ]]; then
			other_ip_array+=("${ip}")
		fi
	done

	if (( ${#other_ip_array[@]} == 0 )); then
		return 0
	fi

	# write ip address to /etc/hosts
	# note due to /etc/hosts being mounted we need to copy, edit, then overwrite
	awk -v name="${endpoint_name}" -v ip="${other_ip_array[RANDOM % ${#other_ip_array[@]}]}" '$2 == name { print ip "\t" name; next } { print }' '/etc/hosts' > '/etc/hosts2'
	cp -f '/etc/hosts2' '/etc/hosts'
	rm -f '/etc/hosts2'

}

# picks where the next connection goes after one failed, as VPN_REMOTE_SERVER: a random
# region of VPN_ENDPOINTS other than the one that failed, if there is another, at a random
# address other than the one it had. The other names resolve_vpn_endpoints wrote out, such
# as piaproxy.net, move to another address too, while the regions not picked keep theirs.
# this function must be run as root as it overwrites /etc/hosts
function pick_vpn_endpoint() {

	local vpn_endpoint_list
	local other_endpoint_list=()
	local endpoint_name
	local endpoint_address

	IFS=',' read -ra vpn_endpoint_list <<< "${VPN_ENDPOINTS:-${VPN_REMOTE_SERVER}}"

	for endpoint_name in "${vpn_endpoint_list[@]}"; do
		if [[ "${endpoint_name}" != "${VPN_REMOTE_SERVER}" ]]; then
			other_endpoint_list+=("${endpoint_name}")
		fi
	done

	if (( ${#other_endpoint_list[@]} > 0 )); then
		VPN_REMOTE_SERVER="${other_endpoint_list[RANDOM % ${#other_endpoint_list[@]}]}"
		export VPN_REMOTE_SERVER
	fi

	if [[ -f '/tmp/endpoints' ]]; then

		# read in associative array of endpoint names and ip addresses from file created from function resolve_vpn_endpoints
		source '/tmp/endpoints'

		# vpn_remote_array comes from /tmp/endpoints
		# shellcheck disable=SC2154
		for endpoint_name in "${!vpn_remote_array[@]}"; do

			if [[ "${endpoint_name}" != "${VPN_REMOTE_SERVER}" && ",${VPN_ENDPOINTS}," == *",${endpoint_name},"* ]]; then
				continue
			fi

			random_endpoint_ip "${endpoint_name}" "${vpn_remote_array[${endpoint_name}]}"

		done

	fi

	# an endpoint given as an address has no /etc/hosts entry
	endpoint_address=$(endpoint_ip "${VPN_REMOTE_SERVER}")
	echo "[info] Next WireGuard connection goes to '${VPN_REMOTE_SERVER}'${endpoint_address:+ at '${endpoint_address}'}"

}

# this function works out what docker network interfaces we have available and returns a
# dictionary including gateway ip, gateway adapter, ip of adapter, subnet mask and cidr
# format of net mask
function get_docker_networking() {

	local docker_mask
	local docker_interfaces
	local docker_interface
	local docker_ip
	local docker_network_cidr
	local default_gateway_adapter
	local default_gateway_ip

	# get space seperated list of docker adapters, excluding loopback and vpn adapter
	docker_interfaces=$(ip link show | grep -v 'state DOWN' | cut -d ' ' -f 2 | grep -P -o '^[^@:]+' | grep -P -v "^(lo|${VPN_DEVICE_TYPE})$" | xargs)

	if [[ -z "${docker_interfaces}" ]]; then
		echo "[warn] Unable to identify Docker network interfaces, exiting script..."
		exit 1
	fi

	DOCKER_NETWORKING=""

	for docker_interface in ${docker_interfaces}; do

		# identify adapter for local gateway
		default_gateway_adapter=$(ip route show default | awk '/default/ {print $5}')

		# identify ip for local gateway
		default_gateway_ip=$(ip route show default | awk '/default/ {print $3}')

		# identify ip for docker interface
		docker_ip=$(ifconfig "${docker_interface}" | grep -P -o -m 1 '(?<=inet\s)[^\s]+')

		# identify netmask for docker interface
		docker_mask=$(ifconfig "${docker_interface}" | grep -P -o -m 1 '(?<=netmask\s)[^\s]+')

		# convert netmask into cidr format, strip leading spaces
		if [[ "${docker_mask}" == "255.255.255.255" ]]; then
			# edge case where ipcalc does not work for networks with a single host, so we specify the cidr mask manually
			docker_network_cidr="${docker_ip}/32"
		else
			docker_network_cidr=$(ipcalc "${docker_ip}" "${docker_mask}" | grep -P -o -m 1 "(?<=Network:)\s+[^\s]+" | sed -e 's/^[[:space:]]*//')
		fi

		# append docker interface, gateway adapter, gateway ip, ip, mask and cidr to string
		DOCKER_NETWORKING+="${docker_interface},${default_gateway_adapter},${default_gateway_ip},${docker_ip},${docker_mask},${docker_network_cidr} "

	done

	# remove trailing space
	DOCKER_NETWORKING="${DOCKER_NETWORKING%"${DOCKER_NETWORKING##*[![:space:]]}"}"

	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] Docker interface name, Gateway interface name, Gateway IP, Docker interface IP, Subnet mask and CIDR are defined as '${DOCKER_NETWORKING}'" | ts '%Y-%m-%d %H:%M:%.S'
	fi

}

# opens (-I) or closes (-D) dns outside the tunnel, for resolve_vpn_endpoints
function name_resolution() {

	local rule_flag="${1}"

	# permit queries to docker internal name server via any port
	#
	# note no port specified as docker randomises the port, run command 'iptables -L -v -t nat' to view docker internal
	# chain showing randomised port
	#
	# decent article discussing docker dns https://alex-v.blog/2019/12/13/quirks-of-dns-traffic-with-docker-compose/
	#
	iptables "${rule_flag}" INPUT -s 127.0.0.11/32 -j ACCEPT
	iptables "${rule_flag}" INPUT -d 127.0.0.11/32 -j ACCEPT

	iptables "${rule_flag}" OUTPUT -s 127.0.0.11/32 -j ACCEPT
	iptables "${rule_flag}" OUTPUT -d 127.0.0.11/32 -j ACCEPT

	# permit name resolution on port 53 for any ip
	#
	# note no ip specified due to the fact that a user can specify the name servers via docker and the query will then be
	# sent to 127.0.0.11 and forwarded onto the defined name servers
	#
	iptables "${rule_flag}" INPUT -p tcp -m tcp --sport 53 -j ACCEPT
	iptables "${rule_flag}" INPUT -p udp -m udp --sport 53 -j ACCEPT

	iptables "${rule_flag}" OUTPUT -p tcp -m tcp --dport 53 -j ACCEPT
	iptables "${rule_flag}" OUTPUT -p udp -m udp --dport 53 -j ACCEPT

}

# this function resolves name to ip address and writes out to /etc/hosts, we do this as we block
# all name lookups on the lan to prevent ip leakage and thus must be able to resolve all vpn
# endpoints that we may connect to.
# this function must be run as root as it overwrites /etc/hosts
function resolve_vpn_endpoints() {

	local vpn_remote_server_list
	local vpn_remote_server
	local vpn_remote_item
	local vpn_remote_item_dns_answer
	local vpn_remote_ip_array
	local vpn_remote_array
	local pia_login_ip_array=()

	# split comma separated string into list from VPN_ENDPOINTS variable (init.sh), every
	# region the connection may move to (pick_vpn_endpoint)
	# shellcheck disable=SC2153
	IFS=',' read -ra vpn_remote_server_list <<< "${VPN_ENDPOINTS:-${VPN_REMOTE_SERVER}}"

	# initialise indexed array used to store remote ip addresses for all remote endpoints
	# note arrays are local to function unless -g flag is added
	declare -a vpn_remote_ip_array

	# initalise associative array used to store names and ip for remote endpoints
	# note arrays are local to function unless -g flag is added
	declare -A vpn_remote_array

	if [[ "${VPN_PROV}" == "pia" ]]; then

		# used to identify wireguard port for pia
		vpn_remote_server_list+=(www.privateinternetaccess.com)

		# used to identify wireguard port for pia (proxy alternative)
		vpn_remote_server_list+=(piaproxy.net)

		# used to retrieve list of port forward enabled endpoints for pia
		vpn_remote_server_list+=(serverlist.piaservers.net)

	fi

	# process remote servers in the array
	for vpn_remote_item in "${vpn_remote_server_list[@]}"; do

		vpn_remote_server=$(echo "${vpn_remote_item}" | tr -d ',')

		# if the vpn_remote_server is NOT an ip address (-v option) then resolve it
		# note -q prevents output to stdout
		if echo "${vpn_remote_server}" | grep -v -q -P -o '[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}'; then

			while true; do

				# resolve hostname to ip address(es)
				# note grep -m 8 is used to limit number of returned ip's per host to
				# 8 to reduce the change of hitting 64 remote options for openvpn
				# anything in here can use dns while it's open, so it's open for the lookup alone, not
				# for the wait before the next try
				name_resolution '-I'
				vpn_remote_item_dns_answer=$(drill -a -4 "${vpn_remote_server}" | grep -v 'SERVER' | grep -m 8 -oE '[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}' | xargs)
				name_resolution '-D'

				# check answer is not blank, if it is blank assume bad ns
				if [[ -n "${vpn_remote_item_dns_answer}" ]]; then

					if [[ "${DEBUG}" == "true" ]]; then
						echo "[debug] DNS operational, we can resolve name '${vpn_remote_server}' to address '${vpn_remote_item_dns_answer}'" | ts '%Y-%m-%d %H:%M:%.S'
					fi

					# the addresses to let past the kill switch, by what is used on them. the server
					# list isn't among them, as it's only read through the tunnel
					# split on purpose: the answer is ipv4 addresses separated by spaces, with no glob characters
					# shellcheck disable=SC2206
					if [[ "${vpn_remote_server}" == "www.privateinternetaccess.com" || "${vpn_remote_server}" == "piaproxy.net" ]]; then
						pia_login_ip_array+=(${vpn_remote_item_dns_answer})
					elif [[ "${vpn_remote_server}" != "serverlist.piaservers.net" ]]; then
						vpn_remote_ip_array+=(${vpn_remote_item_dns_answer})
					fi

					# filter out pia website (used for wireguard token) and serverlist (used to generate list of endpoints
					# with port forwarding enabled) as we do not need to rotate the ip for these and in fact rotating pia
					# website breaks the ability to get the token
					if [[ "${vpn_remote_item}" != "www.privateinternetaccess.com" && "${vpn_remote_item}" != "serverlist.piaservers.net" ]]; then

						# append endpoint name and its own ip addresses to associative array
						vpn_remote_array+=( ["${vpn_remote_server}"]="${vpn_remote_item_dns_answer}" )

						# dump associative array to file to be read back by tools.sh
						declare -p vpn_remote_array > '/tmp/endpoints'
					fi

					break

				else

					# not debug only: a mistyped region in VPN_ENDPOINTS stops startup here
					echo "[warn] Unable to resolve name '${vpn_remote_server}', retrying in 5 secs..." | ts '%Y-%m-%d %H:%M:%.S'
					sleep 5s

				fi

			done

			# get first ip from ${vpn_remote_item_dns_answer} and write to the hosts file
			# this is required as openvpn will use the remote entry in the ovpn file
			# even if you specify the --remote options on the command line, and thus we
			# must also be able to resolve the host name (assuming it is a name and not ip).
			remote_dns_answer_first=$(echo "${vpn_remote_item_dns_answer}" | cut -d ' ' -f 1)

			# if name not already in /etc/hosts file then write
			if ! grep -P -o -m 1 "${vpn_remote_server}" < '/etc/hosts'; then

				# if name resolution to ip is not blank then write to hosts file
				if [[ -n "${remote_dns_answer_first}" ]]; then
					echo "${remote_dns_answer_first}	${vpn_remote_server}" >> /etc/hosts
				fi

			fi

		else

			# append remote server ip addresses to the string using comma separators
			# unquoted on purpose: word splitting drops any spaces left around the address
			# shellcheck disable=SC2206
			vpn_remote_ip_array+=(${vpn_remote_server})

		fi

	done

	# assign array to string (cannot export array in bash) and export for use with other scripts
	export VPN_REMOTE_IP_LIST="${vpn_remote_ip_array[*]}"
	export PIA_LOGIN_IP_LIST="${pia_login_ip_array[*]}"
}

# wait for valid ip for vpn adapter - blocking
function get_vpn_adapter_ip() {

	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] Waiting for valid VPN adapter IP addresses from tunnel..."
	fi

	# loop and wait until tunnel adapter local ip is valid
	# TODO should be caps as its used by multiple scripts and change name to VPN_ADAPTER_IP, but this touches a lot of scripts.
	vpn_ip=""
	while ! check_valid_ip "${vpn_ip}"; do

		vpn_ip=$(ifconfig "${VPN_DEVICE_TYPE}" 2>/dev/null | grep 'inet' | grep -P -o -m 1 '(?<=inet\s)[^\s]+')
		sleep 1s

	done

	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] Valid VPN adapter IP from tunnel acquired '${vpn_ip}'"
	fi

	# write ip address of vpn adapter to file, used in subsequent scripts
	echo "${vpn_ip}" > /tmp/getvpnip

}

# get vpn adapter gateway ip address - blocking
function get_vpn_gateway_ip() {

	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] Waiting for valid VPN gateway IP addresses from tunnel..."
	fi

	# wait for valid ip address for vpn adapter
	get_vpn_adapter_ip

	if [[ "${VPN_PROV}" == "protonvpn" ]]; then

		# get gateway ip, used for openvpn and wireguard to get port forwarding working via getvpnport.sh
		VPN_GATEWAY_IP=""
		while ! check_valid_ip "${VPN_GATEWAY_IP}"; do

			# use parameter expansion to convert last octet to 1 (gateway ip) from assigned vpn adapter ip
			VPN_GATEWAY_IP=${vpn_ip%.*}.1

			sleep 1s

		done

	fi

	if [[ "${VPN_PROV}" == "pia" ]]; then

		# if empty get gateway ip (openvpn clients), otherwise skip (defined in wireguard.sh)
		if [[ -z "${VPN_GATEWAY_IP}" ]]; then

			# get gateway ip, used for openvpn and wireguard to get port forwarding working via getvpnport.sh
			VPN_GATEWAY_IP=""
			while ! check_valid_ip "${VPN_GATEWAY_IP}"; do

				VPN_GATEWAY_IP=$(ip route s t all | grep -m 1 "0.0.0.0/1 via .* dev ${VPN_DEVICE_TYPE}" | cut -d ' ' -f3)
				sleep 1s

			done

		fi

	fi

	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] Valid VPN gateway IP address from tunnel acquired '${VPN_GATEWAY_IP}'"
	fi

}

# this function checks dns is operational, a file is created if
# dns is not operational and this is monitored and picked up
# by the script /root/openvpn.sh and triggers a restart of the
# openvpn process.
function check_dns() {

	local hostname="${1}"

	local remote_dns_answer
	local retry_count=12
	local retry_wait=5

	if [[ "${VPN_ENABLED}" == "yes" ]]; then

		if [[ -z "${hostname}" ]]; then

			echo "[warn] No name argument passed, exiting script '${0}'..."
			exit 1

		fi

		if [[ "${DEBUG}" == "true" ]]; then
			echo "[debug] Checking we can resolve name '${hostname}' to address..."
		fi

		while true; do

			# if file exists to denote tunnel is down (from openvpndown.sh or wireguarddown.sh) then break out of function
			if [[ -f '/tmp/tunneldown' ]]; then
				if [[ "${DEBUG}" == "true" ]]; then
					echo "[debug] Tunnel marked as down via file '/tmp/tunneldown', exiting function '${FUNCNAME[0]}'..."
				fi
				break
			fi

			retry_count=$((retry_count-1))

			if [ "${retry_count}" -eq "0" ]; then
				echo "[info] DNS failure, creating file '/tmp/dnsfailure' to indicate failure..."
				touch "/tmp/dnsfailure"
				chmod +r "/tmp/dnsfailure"
				break
			fi

			# check we can resolve names before continuing (required for tools.sh/get_vpn_external_ip)
			# note -v 'SERVER' is to prevent name server ip being matched from stdout
			remote_dns_answer=$(drill -a -4 "${hostname}" 2> /dev/null | grep -v 'SERVER' | grep -oE '[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}' | xargs)

			# check answer is not blank, if it is blank assume bad ns
			if [[ -n "${remote_dns_answer}" ]]; then

				if [[ "${DEBUG}" == "true" ]]; then
					echo "[debug] DNS operational, we can resolve name '${hostname}' to address '${remote_dns_answer}'"
				fi
				break

			else

				if [[ "${DEBUG}" == "true" ]]; then
					echo "[debug] Having issues resolving name '${hostname}'"
					echo "[debug] Retrying in ${retry_wait} secs..."
					echo "[debug] ${retry_count} retries left"
				fi
				sleep "${retry_wait}s"

			fi

		done

	fi

}

# function to check incoming port is open (webscrape)
function check_incoming_port_webscrape() {

	local incoming_port_check_url="${1}"
	shift
	local post_data="${1}"
	shift
	local regex_open="${1}"
	shift
	local regex_closed="${1}"

	EXTERNAL_SITE_UP="false"
	INCOMING_PORT_OPEN="false"

	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] Checking ${APPLICATION} incoming port '${!application_incoming_port}' is open, using external url '${incoming_port_check_url}'..."
	fi

	# use curl to check incoming port is open (web scrape)
	if curl --connect-timeout 30 --max-time 120 --silent --data "${post_data}" -X POST "${incoming_port_check_url}" | grep -i -P "${regex_open}" 1> /dev/null; then

		if [[ "${DEBUG}" == "true" ]]; then
			echo "[debug] ${APPLICATION} incoming port '${!application_incoming_port}' is open"
		fi
		EXTERNAL_SITE_UP="true"
		INCOMING_PORT_OPEN="true"
		return

	else

		# if port is not open then check we have a match for closed, if no match then suspect web scrape issue
		if curl --connect-timeout 30 --max-time 120 --silent --data "${post_data}" -X POST "${incoming_port_check_url}" | grep -i -P "${regex_closed}" 1> /dev/null; then

			echo "[info] ${APPLICATION} incoming port closed, marking for reconfigure"
			EXTERNAL_SITE_UP="true"
			return

		else

			echo "[warn] Incoming port site '${incoming_port_check_url}' failed to web scrape, marking as failed"
			return

		fi

	fi

}

# function to check incoming port is open (json)
function check_incoming_port_json() {

	incoming_port_check_url="${1}"
	json_query="${2}"

	EXTERNAL_SITE_UP="false"
	INCOMING_PORT_OPEN="false"

	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] Checking ${APPLICATION} incoming port '${!application_incoming_port}' is open, using external url '${incoming_port_check_url}'..."
	fi

	response=$(curl --connect-timeout 30 --max-time 120 --silent "${incoming_port_check_url}" | jq "${json_query}")

	if [[ "${response}" == "true" ]]; then

		if [[ "${DEBUG}" == "true" ]]; then
			echo "[debug] ${APPLICATION} incoming port '${!application_incoming_port}' is open"
		fi
		EXTERNAL_SITE_UP="true"
		INCOMING_PORT_OPEN="true"
		return

	elif [[ "${response}" == "false" ]]; then

		echo "[info] ${APPLICATION} incoming port '${!application_incoming_port}' is closed, marking for reconfigure"
		EXTERNAL_SITE_UP="true"
		return

	else

		echo "[warn] Incoming port site '${incoming_port_check_url}' failed json download, marking as failed"
		return

	fi

}

# function to call check_incoming_port_webscrape or check_incoming_port_json
function check_incoming_port() {

	# variable used below with bash indirect expansion
	application_incoming_port="${APPLICATION}_port"

	if [[ -z "${!application_incoming_port}" ]]; then
		echo "[warn] ${APPLICATION} incoming port is not defined" ; return 1
	fi

	if [[ -z "${external_ip}" ]]; then
		echo "[warn] External IP address is not defined" ; return 2
	fi

	# run function for first site (web scrape)
	check_incoming_port_webscrape "https://canyouseeme.org/" "port=${!application_incoming_port}&submit=Check" "success.*?on port.*?${!application_incoming_port}" "error.*?on port.*?${!application_incoming_port}"

	# if web scrape error/site down then try second site (json)
	if [[ "${EXTERNAL_SITE_UP}" == "false" ]]; then
		check_incoming_port_json "https://ifconfig.co/port/${!application_incoming_port}" ".reachable"
	fi

	# if port down then mark as closed
	if [[ "${INCOMING_PORT_OPEN}" == "false" ]]; then
		touch "/tmp/portclosed"
		return
	fi
}

# this function reads in the contents of a temporary file which contains the current
# iptables chain policies to check that they are in place before proceeding onto
# check tunnel connectivity. this file is generated by a line in the iptables.sh
# for the application container, and is removed at startup via the init.sh
# script. we use the temporary file to read in iptables chain policies, as we
# cannot perform any iptables instructions for non root users.
function check_iptables_drop() {

	# check /tmp/getiptables file exists
	if [ ! -f /tmp/getiptables ]; then
		return 1
	fi

	# check all chain policies are set to drop
	grep -q '\-P INPUT DROP' < /tmp/getiptables || return 1
	grep -q '\-P FORWARD DROP' < /tmp/getiptables || return 1
	grep -q '\-P OUTPUT DROP' < /tmp/getiptables || return 1

	return 0
}

# function to call check_iptables_drop
function check_iptables() {
	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] Waiting for iptables chain policies to be in place..."
	fi

	# loop and wait until iptables chain policies are in place
	while ! check_iptables_drop
	do
		sleep 0.1
	done

	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] iptables chain policies are in place"
	fi
}

# function to read the assigned vpn incoming port from the file
# "/tmp/getvpnextip", created by function get_vpn_external_ip
function check_vpn_external_ip() {

	while [ ! -f "/tmp/getvpnextip" ]
	do
		sleep 0.1s
	done

	# get vpn external ip address (file contents generated by tools.sh/get_vpn_external_ip)
	external_ip=$(</tmp/getvpnextip)

}

# function to read the assigned vpn incoming port from the file
# "/tmp/getvpnip", created by function get_vpn_adapter_ip
function check_vpn_tunnel_ip() {

	while [ ! -f "/tmp/getvpnip" ]
	do
		sleep 0.1s
	done

	# get vpn tunnel ip address (file contents generated by tools.sh)
	vpn_ip=$(</tmp/getvpnip)
}

# function to read the assigned vpn incoming port from the file
# "/tmp/getvpnport", created by function get_vpn_incoming_port
function check_vpn_incoming_port() {

	# check that app requires port forwarding and vpn provider is pia
	if [[ "${VPN_PROV}" == "pia" || "${VPN_PROV}" == "protonvpn" ]]; then

		while [ ! -f "/tmp/getvpnport" ]
		do
			sleep 1s
		done

		# get vpn tunnel ip address (file contents generated by tools.sh)
		# watchdog.sh sources this file and reads VPN_INCOMING_PORT
		# shellcheck disable=SC2034
		VPN_INCOMING_PORT=$(</tmp/getvpnport)

	fi

}

# function to check ip address is in correct format
function check_valid_ip() {

	local check_ip="${1}"

	if [[ -z "${check_ip}" ]]; then
		return 1
	fi

	# check if the format looks right
	echo "${check_ip}" | grep -qE '[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}' || return 1

	# check that each octect is less than or equal to 255
	echo "${check_ip}" | awk -F'.' '$1 <=255 && $2 <= 255 && $3 <=255 && $4 <= 255 {print "Y" } ' | grep -q Y || return 1

	return 0
}

# function to get external ip using website lookup
function get_external_ip_web() {

	local external_site_url="${1}"
	local curl_connnect_timeout_secs=10
	local curl_max_time_timeout_secs=30

	EXTERNAL_IP="$(curl --connect-timeout "${curl_connnect_timeout_secs}" --max-time "${curl_max_time_timeout_secs}" --interface "${vpn_ip}" "${external_site_url}" 2> /dev/null | grep -P -o -m 1 '[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}')"

	if ! check_valid_ip "${EXTERNAL_IP}"; then
		return 1
	fi

	# write external ip address to text file, this is then read by the downloader script
	echo "${EXTERNAL_IP}" > /tmp/getvpnextip

	# chmod file to prevent restrictive umask causing read issues for user nobody (owner is user root)
	chmod +r /tmp/getvpnextip

}

function get_vpn_external_ip() {

	local external_ip_urls_array=( "http://checkip.amazonaws.com" "http://whatismyip.akamai.com" "https://ifconfig.co/ip" "https://showextip.azurewebsites.net" )

	if [[ -z "${vpn_ip}" ]]; then
		echo "[warn] VPN IP address is not defined or is an empty string"
		return 1
	fi

	# get token json response, this is required for wireguard connection
	for external_ip_url in "${external_ip_urls_array[@]}"; do

		if ! get_external_ip_web "${external_ip_url}"; then

			echo "[warn] Cannot determine external IP address, trying next URL..."
			continue
		else
			echo "[info] Successfully retrieved external IP address ${EXTERNAL_IP} from URL '${external_ip_url}'"
			return 0

		fi

	done

	echo "[warn] Cannot determine external IP address, performing tests before setting to '127.0.0.1'..."
	echo "[info] Show name servers defined for container" ; cat /etc/resolv.conf
	echo "[info] Show contents of hosts file" ; cat /etc/hosts

	# write external ip address to text file, this is then read by the downloader script
	echo "127.0.0.1" > /tmp/getvpnextip

	# chmod file to prevent restrictive umask causing read issues for user nobody (owner is user root)
	chmod +r /tmp/getvpnextip

	return 1

}

function pia_port_forward_check() {

	local jq_query_details
	local jq_query_result

	echo "[info] Port forwarding is enabled"
	echo "[info] Checking endpoint '${VPN_REMOTE_SERVER}' is port forward enabled..."

	# run curl to grab api result
	jq_query_result=$(curl --silent "${PIA_VPNINFO_API}")

	if [[ -z "${jq_query_result}" ]]; then
		echo "[warn] PIA endpoint API '${PIA_VPNINFO_API}' currently down, skipping endpoint port forward check"
		return 1
	fi

	# run jq query to get endpoint name (dns) only, use xargs to turn into single line string
	jq_query_details=$(echo "${jq_query_result}" | jq -r "${JQ_QUERY_PORT_FORWARD_ENABLED}" 2> /dev/null | xargs)

	if [[ -z "${jq_query_details}" ]]; then
		echo "[warn] Json query '${JQ_QUERY_PORT_FORWARD_ENABLED}' returns empty result for port forward enabled servers, skipping endpoint port forward check"
		return 1
	fi

	# run grep to check that defined vpn remote is in the list of port forward enabled endpoints
	# grep -w = exact match (whole word), grep -q = quiet mode (no output)
	if echo "${jq_query_details}" | grep -qw "${VPN_REMOTE_SERVER}"; then

		echo "[info] PIA endpoint '${VPN_REMOTE_SERVER}' is in the list of endpoints that support port forwarding shown below:-"
		pia_port_forward_list
		return 0

	else

		echo "[info] PIA endpoint '${VPN_REMOTE_SERVER}' is NOT in the list of endpoints that support port forwarding shown below:-"
		pia_port_forward_list
		return 1

	fi

}

function pia_port_forward_list() {

	local jq_query_details
	local jq_query_result

	# run curl to grab api result
	jq_query_result=$(curl --silent "${PIA_VPNINFO_API}")

	# run jq query to get endpoint name (dns) only, use xargs to turn into single line string
	jq_query_details=$(echo "${jq_query_result}" | jq -r "${JQ_QUERY_PORT_FORWARD_ENABLED}" 2> /dev/null | xargs)

	# convert to list with separator being space
	IFS=' ' read -ra jq_query_details_list <<< "${jq_query_details}"

	echo "[info] List of PIA endpoints that support port forwarding:-"

	# loop over list of port forward enabled endpooints and echo out to console
	for i in "${jq_query_details_list[@]}"; do
			echo "[info] ${i}"
	done

}

function pia_generate_token() {

	local pia_generate_token_url_array=( "https://www.privateinternetaccess.com/api/client/v2/token" "https://piaproxy.net/api/client/v2/token" "https://www.privateinternetaccess.com/gtoken/generateToken" "https://piaproxy.net/gtoken/generateToken" )

	local retry_count=12
	local retry_wait_secs=10
	local token_json_response
	local result='false'

	while true; do

		if [[ "${retry_count}" -eq "0" ]]; then
			return 1
		fi

		# get token json response, this is required for wireguard connection
		# note no --insecure here: these take the login, outside the tunnel
		for pia_generate_token_url in "${pia_generate_token_url_array[@]}"; do

			if [[ "${pia_generate_token_url}" == *"/api/client/v2/token" ]]; then
				token_json_response=$(curl --silent --max-time 15 --request POST --form-string "username=${VPN_USER}" --form-string "password=${VPN_PASS}" "${pia_generate_token_url}")
			else
				token_json_response=$(curl --silent --max-time 15 -u "${VPN_USER}:${VPN_PASS}" "${pia_generate_token_url}")
			fi

			PIA_GENERATE_TOKEN=$(echo "${token_json_response}" | jq -r '.token // empty' 2>/dev/null)

			if [[ -n "${PIA_GENERATE_TOKEN}" ]]; then
				echo "[info] Successfully downloaded PIA json to generate token for wireguard from URL '${pia_generate_token_url}'"
				echo "[info] Successfully generated PIA token for wireguard"
				result='true'
				break
			fi

			echo "[warn] Failed to download PIA json to generate token for wireguard from URL '${pia_generate_token_url}'"

		done

		if [[ "${result}" == "true" ]]; then
			break
		fi

		echo "[info] ${retry_count} retries left"
		echo "[info] Retrying in ${retry_wait_secs} secs..."
		retry_count=$((retry_count-1))
		sleep "${retry_wait_secs}"s & wait $!

	done

	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] PIA generated 'token' for wireguard (${#PIA_GENERATE_TOKEN} characters, value masked)"
	fi

}

function pia_payload_and_signature() {

	local retry_count=12
	local retry_wait_secs=10
	local payload_and_sig

	while true; do

		if [ "${retry_count}" -eq "0" ]; then

			echo "[warn] Unable to download PIA json payload, creating file '/tmp/portfailure' to indicate failure..."
			touch "/tmp/portfailure" && chmod +r "/tmp/portfailure" ; return 1

		fi

		# get payload and signature
		# note use of urlencode, this is required, otherwise login failure can occur
		payload_and_sig=$(curl --interface "${VPN_DEVICE_TYPE}" --insecure --silent --max-time 5 --get --data-urlencode "token=${PIA_GENERATE_TOKEN}" "https://${VPN_GATEWAY_IP}:19999/getSignature")

		if [ "$(echo "${payload_and_sig}" | jq -r '.status')" != "OK" ]; then

			echo "[warn] Unable to successfully download PIA json payload from URL 'https://${VPN_GATEWAY_IP}:19999/getSignature'"
			echo "[info] ${retry_count} retries left"
			echo "[info] Retrying in ${retry_wait_secs} secs..."
			retry_count=$((retry_count-1))
			sleep "${retry_wait_secs}"s & wait $!

		else

			# reset retry count on successful step
			retry_count=12
			break

		fi

	done

	PAYLOAD=$(echo "${payload_and_sig}" | jq -r '.payload')
	SIGNATURE=$(echo "${payload_and_sig}" | jq -r '.signature')


}

# lets peers connect to the forwarded port through the tunnel, instead of to the last one
# (iptable.sh has the rest of the tunnel's rules)
function open_vpn_port() {

	iptables -F VPN_PORT
	iptables -A VPN_PORT -p tcp --dport "${1}" -j ACCEPT
	iptables -A VPN_PORT -p udp --dport "${1}" -j ACCEPT

}

function pia_assign_incoming_port() {

	local retry_count=12
	local retry_wait_secs=10
	local payload_decoded
	local expires_at
	local pia_incoming_port

	# generate token, used to get payload and signature
	if ! pia_generate_token; then
		echo "[warn] Unable to generate token for port forwarding, creating file '/tmp/portfailure' to indicate failure..."
		touch "/tmp/portfailure" && chmod +r "/tmp/portfailure" ; return 1
	fi

	# get payload and signature
	pia_payload_and_signature

	# decode payload to get port, and expires date (2 months)
	payload_decoded=$(echo "${PAYLOAD}" | base64 -d | jq)

	if [[ -n "${payload_decoded}" ]]; then

		pia_incoming_port=$(echo "${payload_decoded}" | jq -r '.port')
		# note expires_at time in this format'2020-11-24T22:12:07.627551124Z'
		expires_at=$(echo "${payload_decoded}" | jq -r '.expires_at')

		if [[ "${DEBUG}" == "true" ]]; then

			echo "[debug] PIA generated 'token' for port forwarding (${#PIA_GENERATE_TOKEN} characters, value masked)"
			echo "[debug] PIA assigned incoming port is '${pia_incoming_port}'"
			echo "[debug] PIA port forward assigned expires on '${expires_at}'"

		fi

	else

		echo "[warn] Unable to decode payload, creating file '/tmp/portfailure' to indicate failure..."
		touch "/tmp/portfailure" && chmod +r "/tmp/portfailure" ; return 1

	fi

	if [[ "${pia_incoming_port}" =~ ^-?[0-9]+$ ]]; then

		open_vpn_port "${pia_incoming_port}"

		# write port number to text file (read by downloader script)
		echo "${pia_incoming_port}" > /tmp/getvpnport

	else

		echo "[warn] Incoming port assigned is not a decimal value '${pia_incoming_port}', creating file '/tmp/portfailure' to indicate failure..."
		touch "/tmp/portfailure" && chmod +r "/tmp/portfailure" ; return 1

	fi

	# run function to bind port every 15 minutes
	pia_keep_incoming_port_alive

}

function pia_keep_incoming_port_alive() {

	local retry_count=12
	local retry_wait_secs=10
	local bind_port

	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] Running infinite while loop to keep assigned incoming port for PIA live..."
	fi

	while true; do

		if [ "${retry_count}" -eq "0" ]; then

			echo "[warn] Unable to bind incoming port, creating file '/tmp/portfailure' to indicate failure..."
			touch "/tmp/portfailure" && chmod +r "/tmp/portfailure" ; return 1

		fi

		# note use of urlencode, this is required, otherwise login failure can occur
		bind_port=$(curl --interface "${VPN_DEVICE_TYPE}" --insecure --silent --max-time 5 --get --data-urlencode "payload=${PAYLOAD}" --data-urlencode "signature=${SIGNATURE}" "https://${VPN_GATEWAY_IP}:19999/bindPort")

		if [ "$(echo "${bind_port}" | jq -r '.status')" != "OK" ]; then

			echo "[warn] Unable to bind port using URL 'https://${VPN_GATEWAY_IP}:19999/bindPort'"
			retry_count=$((retry_count-1))
			echo "[info] ${retry_count} retries left"
			echo "[info] Retrying in ${retry_wait_secs} secs..."
			sleep "${retry_wait_secs}"s & wait $!
			continue

		else

			# reset retry count on successful step
			retry_count=12

		fi

		echo "[info] Successfully assigned and bound incoming port"

		# we need to poll AT LEAST every 15 minutes to keep the port open
		sleep 10m & wait $!

	done

}

function protonvpn_port_forward_check() {

	# run function from tools.sh
	get_vpn_gateway_ip

	# check if username has the required suffix of '+pmp'
	if [[ "${VPN_USER}" != *"+pmp"* ]]; then
		echo "[info] ProtonVPN username '${VPN_USER}' does not contain the suffix '+pmp' and therefore is not enabled for port forwarding, skipping port forward assignment..."
		return 1
	fi

	# check if endpoint is enabled for p2p
	if ! natpmpc -g "${VPN_GATEWAY_IP}"; then
		echo "[warn] ProtonVPN endpoint '${VPN_REMOTE_SERVER}' is not enabled for P2P port forwarding, skipping port forward assignment..."
		return 1
	fi
	return 0

}

function protonvpn_assign_incoming_port() {

	local protonvpn_incoming_port
	local protonvpn_open_port
	local protocol_list

	if [[ "${DEBUG}" == "true" ]]; then
		echo "[debug] Running infinite while loop to keep assigned incoming port for ProtonVPN live..."
	fi

	while true; do

		protocol_list="UDP TCP"

		for protocol in ${protocol_list}; do

			# assign incoming port for udp/tcp
			protonvpn_incoming_port=$(natpmpc -g "${VPN_GATEWAY_IP}" -a 1 0 "${protocol}" 60 | grep -P -o -m 1 '(?<=Mapped public port\s)\d+')
			if [ -z "${protonvpn_incoming_port}" ]; then
				echo "[warn] Unable to assign an incoming port for protocol ${protocol}, creating file '/tmp/portfailure' to indicate failure..."
				touch "/tmp/portfailure" && chmod +r "/tmp/portfailure" ; return 1
			fi

		done

		if [[ "${DEBUG}" == "true" ]]; then
			echo "[debug] ProtonVPN assigned incoming port is '${protonvpn_incoming_port}'"
		fi

		# only when it changes, not at every poll
		if [[ "${protonvpn_incoming_port}" != "${protonvpn_open_port}" ]]; then
			open_vpn_port "${protonvpn_incoming_port}"
			protonvpn_open_port="${protonvpn_incoming_port}"
		fi

		# write port number to text file (read by downloader script)
		echo "${protonvpn_incoming_port}" > /tmp/getvpnport

		# we need to poll AT LEAST every 60 seconds to keep the port open
		sleep 45s & wait $!

	done
}

function get_vpn_incoming_port() {

	if [[ "${VPN_PROV}" == "protonvpn" ]]; then

		if [[ "${STRICT_PORT_FORWARD}" == "no" ]]; then

			echo "[info] Port forwarding is not enabled"

			# create empty incoming port file (read by downloader script)
			touch /tmp/getvpnport

		else

			echo "[info] Script started to assign incoming port for '${VPN_PROV}'"

			# write pid of this script to file, this file is then used to kill this script if openvpn/wireguard restarted/killed
			echo "${BASHPID}" > '/tmp/getvpnport.pid'

			# check whether endpoint is enabled for port forwarding and username has correct suffix
			if protonvpn_port_forward_check; then

				# assign incoming port - blocking as in infinite while loop
				protonvpn_assign_incoming_port

			fi

			echo "[info] Script finished to assign incoming port"

		fi

	elif [[ "${VPN_PROV}" == "pia" ]]; then

		if [[ "${STRICT_PORT_FORWARD}" == "no" ]]; then

			echo "[info] Port forwarding is not enabled"

			# create empty incoming port file (read by downloader script)
			touch /tmp/getvpnport

		else

			echo "[info] Script started to assign incoming port for '${VPN_PROV}'"

			# write pid of this script to file, this file is then used to kill this script if openvpn/wireguard restarted/killed
			echo "${BASHPID}" > '/tmp/getvpnport.pid'

			# pia api url for endpoint status (port forwarding enabled true|false)
			PIA_VPNINFO_API="https://serverlist.piaservers.net/vpninfo/servers/v4"

			# jq (json query tool) query to list port forward enabled servers by hostname (dns)
			JQ_QUERY_PORT_FORWARD_ENABLED='.regions | .[] | select(.port_forward==true) | .dns'

			# check whether endpoint is enabled for port forwarding
			if pia_port_forward_check; then

				# assign incoming port - blocking as in infinite while loop
				pia_assign_incoming_port

			fi

			echo "[info] Script finished to assign incoming port"

		fi

	else

		echo "[info] VPN provider '${VPN_PROV}' not supported for automatic port forwarding, skipping incoming port assignment"

	fi

}

# VPN_INPUT and VPN_OUTPUT
####

# An entry of VPN_INPUT or VPN_OUTPUT is [address[/prefix]:]port[-port][/protocol]. The
# address is the far end: who may connect in (VPN_INPUT), or what containers may connect
# to (VPN_OUTPUT). 0.0.0.0, or no address, means any. A range of ports is first-last, and
# the protocol is tcp or udp; without one the caller's default applies.
#
# Sets port_rule_address (empty for any, otherwise the address with any leading zeros
# dropped), port_rule_port (with a range as first-last) and port_rule_protocol (empty when
# not given). Returns 1 if the entry is not one.
function parse_port_rule() {

	local entry="${1}"
	local address prefix first last octet
	local -a octets

	port_rule_address=''
	port_rule_port=''
	port_rule_protocol=''

	if [[ ! "${entry}" =~ ^(([0-9]{1,3}(\.[0-9]{1,3}){3})(/([0-9]{1,2}))?:)?([0-9]{1,5})(-([0-9]{1,5}))?(/(tcp|udp))?$ ]]; then
		return 1
	fi
	address="${BASH_REMATCH[2]}"
	prefix="${BASH_REMATCH[5]}"
	first="${BASH_REMATCH[6]}"
	last="${BASH_REMATCH[8]}"
	port_rule_protocol="${BASH_REMATCH[10]}"

	first=$((10#${first}))
	if (( first < 1 || first > 65535 )); then
		return 1
	fi
	port_rule_port="${first}"
	if [[ -n "${last}" ]]; then
		last=$((10#${last}))
		if (( last < first || last > 65535 )); then
			return 1
		fi
		port_rule_port="${first}-${last}"
	fi

	if [[ -n "${address}" ]]; then
		IFS='.' read -ra octets <<< "${address}"
		address=''
		for octet in "${octets[@]}"; do
			octet=$((10#${octet}))
			if (( octet > 255 )); then
				return 1
			fi
			address+="${address:+.}${octet}"
		done
		if [[ -n "${prefix}" ]]; then
			prefix=$((10#${prefix}))
			if (( prefix > 32 )); then
				return 1
			fi
		fi
		# 0.0.0.0 on its own, and any /0, are the same as no address
		if [[ "${prefix}" != "0" && ! ( "${address}" == "0.0.0.0" && -z "${prefix}" ) ]]; then
			port_rule_address="${address}${prefix:+/${prefix}}"
		fi
	fi

}

# Prints one comma separated list of the entries in ENTRIES followed by 0.0.0.0:<port> for
# each port in PORTS, written the same way and without duplicates. NAME is the variable
# the entries come from, for the message. Logs and returns 1 at the first entry that is not
# one; a port in PORTS can be a range, first-last or the older first:last.
#
# Usage: merge_port_rules NAME ENTRIES PORTS
function merge_port_rules() {

	local name="${1}"
	local entries="${2}"
	local ports="${3}"
	local item rule existing found
	local -a items merged=()

	IFS=',' read -ra items <<< "${entries}"
	for item in "${items[@]}"; do
		item=$(echo "${item}" | sed -e 's~^[ \t]*~~;s~[ \t]*$~~')
		[[ -z "${item}" ]] && continue
		if ! parse_port_rule "${item}"; then
			echo "[crit] ${name} entry '${item}' is not [address[/prefix]:]port[-port][/tcp|/udp], e.g. 192.168.1.10:7878 or 0.0.0.0:6881-6889/udp" >&2
			return 1
		fi
		rule="${port_rule_address:-0.0.0.0}:${port_rule_port}${port_rule_protocol:+/${port_rule_protocol}}"
		found=false
		for existing in "${merged[@]}"; do
			[[ "${existing}" == "${rule}" ]] && found=true
		done
		[[ "${found}" == false ]] && merged+=("${rule}")
	done

	IFS=',' read -ra items <<< "${ports}"
	for item in "${items[@]}"; do
		item=$(echo "${item}" | sed -e 's~^[ \t]*~~;s~[ \t]*$~~')
		[[ -z "${item}" ]] && continue
		# a range written as iptables takes it
		if [[ "${item}" =~ ^[0-9]+:[0-9]+$ ]]; then
			item="${item/:/-}"
		fi
		if [[ ! "${item}" =~ ^[0-9]+(-[0-9]+)?$ ]] || ! parse_port_rule "${item}"; then
			echo "[crit] ${name}_PORTS entry '${item}' is not a port or a range of ports, e.g. 7878 or 6881-6889" >&2
			return 1
		fi
		rule="0.0.0.0:${port_rule_port}"
		found=false
		for existing in "${merged[@]}"; do
			[[ "${existing}" == "${rule}" ]] && found=true
		done
		[[ "${found}" == false ]] && merged+=("${rule}")
	done

	local IFS=','
	echo "${merged[*]}"

}

# Returns 0 if the network or address INNER (a.b.c.d[/n]) lies inside the network OUTER.
#
# Usage: ipv4_network_contains OUTER INNER
function ipv4_network_contains() {

	local outer_address="${1%/*}" inner_address="${2%/*}"
	local outer_prefix=32 inner_prefix=32
	local outer_int inner_int mask a b c d

	[[ "${1}" == */* ]] && outer_prefix="${1#*/}"
	[[ "${2}" == */* ]] && inner_prefix="${2#*/}"
	if (( inner_prefix < outer_prefix )); then
		return 1
	fi

	IFS='.' read -r a b c d <<< "${outer_address}"
	outer_int=$(( (10#${a} << 24) | (10#${b} << 16) | (10#${c} << 8) | 10#${d} ))
	IFS='.' read -r a b c d <<< "${inner_address}"
	inner_int=$(( (10#${a} << 24) | (10#${b} << 16) | (10#${c} << 8) | 10#${d} ))
	mask=$(( outer_prefix == 0 ? 0 : (0xFFFFFFFF << (32 - outer_prefix)) & 0xFFFFFFFF ))

	(( (outer_int & mask) == (inner_int & mask) ))

}

# Returns 0 if every address in RULES, a comma separated list of VPN_INPUT or VPN_OUTPUT
# entries, lies inside one of the networks in LAN_NETWORK or DOCKER_NETWORK. Entries for
# any address (0.0.0.0) pass. NAME is the variable the entries come from, for the message
# logged at the first one that does not.
#
# Usage: check_port_rules_in_lan NAME RULES LAN_NETWORK [DOCKER_NETWORK]
function check_port_rules_in_lan() {

	local name="${1}"
	local rules="${2}"
	local lan_networks="${3}"
	local docker_networks="${4:-}"
	local rule network inside allowed
	local -a rules_list network_list

	IFS=',' read -ra rules_list <<< "${rules}"
	IFS=',' read -ra network_list <<< "${lan_networks}${docker_networks:+,${docker_networks}}"
	for rule in "${rules_list[@]}"; do
		parse_port_rule "${rule}" || return 1
		[[ -z "${port_rule_address}" ]] && continue
		inside=false
		for network in "${network_list[@]}"; do
			network=$(echo "${network}" | sed -e 's~^[ \t]*~~;s~[ \t]*$~~')
			[[ -z "${network}" ]] && continue
			if ipv4_network_contains "${network}" "${port_rule_address}"; then
				inside=true
				break
			fi
		done
		if [[ "${inside}" == false ]]; then
			allowed="LAN_NETWORK '${lan_networks}'"
			if [[ -n "${docker_networks}" ]]; then
				allowed+=" and DOCKER_NETWORK '${docker_networks}'"
			fi
			echo "[crit] ${name} entry '${rule}' is outside ${allowed}; an address in ${name} must be in LAN_NETWORK, or for a docker network in DOCKER_NETWORK, or be 0.0.0.0 for any" >&2
			return 1
		fi
	done

}

# Returns 0 if NETWORK is an IPv4 address or network in CIDR form, a.b.c.d[/n].
#
# Usage: is_ipv4_network NETWORK
function is_ipv4_network() {

	local octet
	local -a octets

	[[ "${1}" =~ ^([0-9]{1,3}(\.[0-9]{1,3}){3})(/([0-9]{1,2}))?$ ]] || return 1
	if [[ -n "${BASH_REMATCH[4]}" ]] && (( 10#${BASH_REMATCH[4]} > 32 )); then
		return 1
	fi
	IFS='.' read -ra octets <<< "${BASH_REMATCH[1]}"
	for octet in "${octets[@]}"; do
		(( 10#${octet} <= 255 )) || return 1
	done

}
