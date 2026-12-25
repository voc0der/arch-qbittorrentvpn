# run/local: the functions in tools.sh, apart from port forwarding, and the two filters
load helper

tools() {
	source tools.sh
	export VPN_ENABLED=yes VPN_DEVICE_TYPE=wg0 DEBUG=true
}

@test "redact.sh masks keys and secrets, and nothing else" {
	run redact.sh <<-'TEXT'
		PrivateKey = abc
		presharedkey=abc
		PublicKey = shown
		VPN_PASS=abc
		PIA_GENERATE_TOKEN=abc
		VPN_USER=shown
	TEXT
	[[ "$output" == 'PrivateKey = ***MASKED***
presharedkey=***MASKED***
PublicKey = shown
VPN_PASS=***MASKED***
PIA_GENERATE_TOKEN=***MASKED***
VPN_USER=shown' ]]
}

@test "dos2unix.sh converts a file that needs it" {
	printf 'a\r\nb\r\n' > "$STATE/file"
	run dos2unix.sh "$STATE/file"
	exits 0
	has 'conversion required'
	[[ "$(cat "$STATE/file")" == $'a\nb' ]]
	run dos2unix.sh "$STATE/file"
	exits 0
	lacks 'conversion required'
	[[ -z "$(ls /tmp)" ]]
	run dos2unix.sh
	exits 1
	run dos2unix.sh /nowhere
	exits 1
	has "File '/nowhere' does not exist"
}

@test "check_valid_ip" {
	tools
	check_valid_ip 10.8.0.2
	run check_valid_ip ''
	exits 1
	run check_valid_ip 10.8.0
	exits 1
	run check_valid_ip 10.8.0.256
	exits 1
}

@test "parse_port_rule reads an entry's address, ports and protocol" {
	tools
	# parsed ENTRY ADDRESS PORT PROTOCOL
	parsed() {
		parse_port_rule "$1"
		[[ "$port_rule_address|$port_rule_port|$port_rule_protocol" == "$2|$3|$4" ]]
	}
	parsed 7878 '' 7878 ''
	parsed 0.0.0.0:7878/udp '' 7878 udp
	parsed 10.0.0.0/0:7878 '' 7878 ''
	parsed 192.168.001.010:0080-0090/tcp 192.168.1.10 80-90 tcp
	parsed 192.168.1.0/24:65535 192.168.1.0/24 65535 ''
	local entry
	for entry in '' http 0 65536 90-80 80-65536 192.168.1:80 192.168.1.256:80 192.168.1.0/33:80 80/icmp; do
		run parse_port_rule "$entry"
		exits 1 || { echo "entry: $entry"; return 1; }
	done
}

@test "merge_port_rules joins both variables without duplicates" {
	tools
	run merge_port_rules VPN_INPUT ' 192.168.1.10:80 ,,80/tcp,192.168.1.10:80' '7878, ,6881:6889,7878'
	exits 0
	[[ "$output" == 192.168.1.10:80,0.0.0.0:80/tcp,0.0.0.0:7878,0.0.0.0:6881-6889 ]]
	run merge_port_rules VPN_INPUT nonsense ''
	exits 1
	has "VPN_INPUT entry 'nonsense' is not"
	run merge_port_rules VPN_INPUT '' 80/tcp
	exits 1
	has "VPN_INPUT_PORTS entry '80/tcp' is not a port"
}

@test "ipv4_network_contains" {
	tools
	ipv4_network_contains 192.168.1.0/24 192.168.1.10
	ipv4_network_contains 192.168.1.0/24 192.168.1.128/25
	ipv4_network_contains 0.0.0.0/0 8.8.8.8
	ipv4_network_contains 10.0.0.1 10.0.0.1
	run ipv4_network_contains 192.168.1.0/24 192.168.2.10
	exits 1
	# a wider network isn't inside a narrower one, whatever its address
	run ipv4_network_contains 192.168.0.0/24 192.168.0.0/16
	exits 1
}

@test "check_port_rules_in_lan" {
	tools
	check_port_rules_in_lan VPN_INPUT 0.0.0.0:80,192.168.1.10:80,172.20.0.5:80 '10.0.0.0/8, 192.168.1.0/24' ',172.20.0.0/16'
	run check_port_rules_in_lan VPN_INPUT 172.20.0.5:80 192.168.1.0/24
	exits 1
	has "is outside LAN_NETWORK '192.168.1.0/24';"
	run check_port_rules_in_lan VPN_INPUT 172.30.0.5:80 192.168.1.0/24 172.20.0.0/16
	exits 1
	has "and DOCKER_NETWORK '172.20.0.0/16';"
	run check_port_rules_in_lan VPN_INPUT nonsense 192.168.1.0/24
	exits 1
}

@test "is_ipv4_network" {
	tools
	is_ipv4_network 172.20.0.0/16
	is_ipv4_network 172.20.0.1
	local network
	for network in '' example.com 172.20.0.0/33 172.20.0.256 172.20.0; do
		run is_ipv4_network "$network"
		exits 1 || { echo "network: $network"; return 1; }
	done
}

@test "get_docker_networking describes each docker interface" {
	tools
	get_docker_networking
	[[ "$DOCKER_NETWORKING" == eth0,eth0,172.17.0.1,172.17.0.2,255.255.0.0,172.17.0.0/16 ]]
	# ipcalc can't do a network of one
	stub ifconfig 'echo "inet 172.17.0.2  netmask 255.255.255.255"'
	get_docker_networking
	[[ "$DOCKER_NETWORKING" == *,172.17.0.2/32 ]]
	stub ip
	run get_docker_networking
	exits 1
	has 'Unable to identify Docker network interfaces'
}

@test "resolve_vpn_endpoints writes every PIA name to /etc/hosts" {
	tools
	dns swiss.pvt.site 203.0.113.5 203.0.113.6
	dns piaproxy.net 203.0.113.20
	export VPN_PROV=pia VPN_ENDPOINTS=swiss.pvt.site,203.0.113.9 VPN_REMOTE_SERVER=swiss.pvt.site
	resolve_vpn_endpoints
	[[ "$VPN_REMOTE_IP_LIST" == '203.0.113.5 203.0.113.6 203.0.113.9' ]]
	# the login sites. The server list is only read through the tunnel
	[[ "$PIA_LOGIN_IP_LIST" == '198.51.100.1 203.0.113.20' ]]
	[[ "$(endpoint_ip swiss.pvt.site)" == 203.0.113.5 ]]
	[[ "$(endpoint_ip www.privateinternetaccess.com)" == 198.51.100.1 ]]
	[[ "$(endpoint_ip serverlist.piaservers.net)" == 198.51.100.1 ]]
	# the ones a later connection may move
	local -A vpn_remote_array
	source /tmp/endpoints
	[[ "$(printf '%s\n' "${!vpn_remote_array[@]}" | sort | xargs)" == 'piaproxy.net swiss.pvt.site' ]]
	# a second start in the same container adds nothing
	local before
	before=$(cat /etc/hosts)
	resolve_vpn_endpoints
	[[ "$(cat /etc/hosts)" == "$before" ]]
}

@test "resolve_vpn_endpoints waits for DNS" {
	tools
	stub drill 'grep -q "^sleep" "$CALLS" && echo "nl.example.com. 300 IN A 203.0.113.5"'
	export VPN_PROV=custom VPN_REMOTE_SERVER=nl.example.com
	run resolve_vpn_endpoints
	has "Unable to resolve name 'nl.example.com', retrying"
	[[ "$(endpoint_ip nl.example.com)" == 203.0.113.5 ]]
}

@test "resolve_vpn_endpoints opens DNS for each lookup, not for the wait between them" {
	tools
	stub drill 'grep -c "port 53" "$STATE/iptables/iptables-filter" >> "$STATE/during"
		[ "$(wc -l < "$STATE/during")" -gt 2 ] && echo "nl.example.com. 300 IN A 203.0.113.5"'
	sleep() {
		grep -c -e '^-A' "$STATE/iptables/iptables-filter" >> "$STATE/between"
	}
	export VPN_PROV=custom VPN_REMOTE_SERVER=nl.example.com
	run resolve_vpn_endpoints
	exits 0
	[[ "$(xargs < "$STATE/during")" == '4 4 4' ]]
	[[ "$(xargs < "$STATE/between")" == '0 0' ]]
	no_rule 53
}

@test "pick_vpn_endpoint moves to another region and another address" {
	tools
	dns swiss.pvt.site 203.0.113.5
	dns toronto.pvt.site 203.0.113.10 203.0.113.11
	dns piaproxy.net 203.0.113.20 203.0.113.21
	export VPN_PROV=pia VPN_ENDPOINTS=swiss.pvt.site,toronto.pvt.site VPN_REMOTE_SERVER=swiss.pvt.site
	resolve_vpn_endpoints
	pick_vpn_endpoint
	[[ "$VPN_REMOTE_SERVER" == toronto.pvt.site ]]
	[[ "$(endpoint_ip toronto.pvt.site)" == 203.0.113.11 ]]
	[[ "$(endpoint_ip piaproxy.net)" == 203.0.113.21 ]]
	# and back. It has one address only, and the region left behind keeps its own
	run pick_vpn_endpoint
	has "goes to 'swiss.pvt.site' at '203.0.113.5'"
	[[ "$(endpoint_ip toronto.pvt.site)" == 203.0.113.11 ]]
	[[ "$(head -n 1 /etc/hosts)" == $'127.0.0.1\tlocalhost' ]]
	# the pick is random, but never the address it had
	local before
	for _ in {1..10}; do
		before=$(endpoint_ip piaproxy.net)
		random_endpoint_ip piaproxy.net '203.0.113.20 203.0.113.21'
		[[ "$(endpoint_ip piaproxy.net)" != "$before" ]]
	done
}

@test "pick_vpn_endpoint with a single address stays on it" {
	tools
	export VPN_ENDPOINTS=203.0.113.5 VPN_REMOTE_SERVER=203.0.113.5
	run pick_vpn_endpoint
	exits 0
	[[ "$output" == "[info] Next WireGuard connection goes to '203.0.113.5'" ]]
}

@test "check_dns returns once names resolve, and flags a failure after its retries" {
	tools
	run check_dns example.com
	exits 0
	has "resolve name 'example.com' to address '198.51.100.1'"
	stub drill 'echo ";; SERVER: 127.0.0.11"'
	run check_dns example.com
	exits 0
	called 'sleep 5s' 11
	[[ -f /tmp/dnsfailure ]]

	rm /tmp/dnsfailure
	touch /tmp/tunneldown
	run check_dns example.com
	has 'Tunnel marked as down'
	[[ ! -e /tmp/dnsfailure ]]
	run check_dns
	exits 1
	has 'No name argument passed'
}

@test "the tunnel's address and gateway" {
	tools
	# the address shows up on the second look
	stub ifconfig 'grep -q "^sleep" "$CALLS" && echo "inet 10.8.0.2  netmask 255.255.255.255"'
	VPN_PROV=protonvpn
	# "|| return 1" because bats' set -e, which the scripts don't have, would end the wait
	get_vpn_gateway_ip || return 1
	[[ "$vpn_ip" == 10.8.0.2 && "$(cat /tmp/getvpnip)" == 10.8.0.2 ]]
	[[ "$VPN_GATEWAY_IP" == 10.8.0.1 ]]
	# PIA's API gives it, or else the route does
	VPN_PROV=pia VPN_GATEWAY_IP=10.8.0.9
	get_vpn_gateway_ip || return 1
	[[ "$VPN_GATEWAY_IP" == 10.8.0.9 ]]
	VPN_GATEWAY_IP=''
	get_vpn_gateway_ip || return 1
	[[ "$VPN_GATEWAY_IP" == 10.8.0.1 ]]
}

@test "the external address comes from the first site that answers" {
	tools
	run get_vpn_external_ip
	exits 1
	has 'VPN IP address is not defined'
	vpn_ip=10.8.0.2
	reply whatismyip.akamai.com 203.0.113.77
	run get_vpn_external_ip
	exits 0
	has "address 203.0.113.77 from URL 'http://whatismyip.akamai.com'"
	called 'curl --connect-timeout 10 --max-time 30 --interface 10.8.0.2 http://checkip.amazonaws.com' 1
	check_vpn_external_ip
	[[ "$external_ip" == 203.0.113.77 ]]
}

@test "without an external address it is set to 127.0.0.1" {
	tools
	vpn_ip=10.8.0.2
	run get_vpn_external_ip
	exits 1
	[[ "$(cat /tmp/getvpnextip)" == 127.0.0.1 ]]
}

@test "the check_ functions wait for the files the root scripts write" {
	tools
	# each sleep writes the next file, so every wait goes around at least once
	sleep() {
		echo "sleep $*" >> "$CALLS"
		if [[ ! -f /tmp/getvpnip ]]; then echo 10.8.0.2 > /tmp/getvpnip
		elif [[ ! -f /tmp/getvpnport ]]; then echo 51413 > /tmp/getvpnport
		elif [[ ! -f /tmp/getvpnextip ]]; then echo 203.0.113.77 > /tmp/getvpnextip
		else printf -- '-P %s DROP\n' INPUT FORWARD OUTPUT > /tmp/getiptables
		fi
	}
	VPN_PROV=pia
	source /home/nobody/preruncheck.sh
	[[ "$vpn_ip $VPN_INCOMING_PORT $external_ip" == '10.8.0.2 51413 203.0.113.77' ]]
	called sleep 4
}

@test "check_iptables_drop wants all three policies" {
	tools
	run check_iptables_drop
	exits 1
	printf -- '-P %s DROP\n' INPUT FORWARD > /tmp/getiptables
	echo '-P OUTPUT ACCEPT' >> /tmp/getiptables
	run check_iptables_drop
	exits 1
}

@test "check_incoming_port needs the port and the external address" {
	tools
	APPLICATION=qbittorrent
	run check_incoming_port
	exits 1
	qbittorrent_port=51413
	run check_incoming_port
	exits 2
}

@test "check_incoming_port marks a closed port" {
	tools
	APPLICATION=qbittorrent qbittorrent_port=51413 external_ip=203.0.113.77
	# the first site's word is enough
	reply canyouseeme.org 'Success: I can see your service on 203.0.113.77 on port (51413)' 1
	run check_incoming_port
	exits 0
	[[ ! -e /tmp/portclosed ]]
	not_called ifconfig.co
	reply canyouseeme.org 'Error: I could not see your service on 203.0.113.77 on port (51413)' 2
	run check_incoming_port
	has 'incoming port closed'
	[[ -e /tmp/portclosed ]]
	not_called ifconfig.co

	# with it down, the second site is asked
	rm /tmp/portclosed
	reply ifconfig.co/port/51413 '{"reachable": true}' 1
	run check_incoming_port
	has 'failed to web scrape'
	[[ ! -e /tmp/portclosed ]]
	reply ifconfig.co/port/51413 '{"reachable": false}' 1
	run check_incoming_port
	has "incoming port '51413' is closed"
	[[ -e /tmp/portclosed ]]
	run check_incoming_port
	has 'failed json download'
}
