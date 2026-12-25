# run/root/start.sh and wireguard.sh, which bring the tunnel up and keep it up, and the
# port forwarding that starts with it
load helper

# start [NAME=VALUE...]: start.sh, as supervisor runs it, until the watchdog in
# wireguard.sh has gone around LOOPS times (1)
start() {
	run env VPN_ENABLED=yes VPN_PROV=custom VPN_CONFIG=/config/wireguard/wg0.conf VPN_DEVICE_TYPE=wg0 VPN_USER=p1234567 \
		VPN_PASS=hunter2 VPN_REMOTE_SERVER=nl.example.com VPN_REMOTE_PORT=1337 VPN_ENDPOINTS=nl.example.com \
		LAN_NETWORK=192.168.1.0/24 ENABLE_QBITTORRENT=no SLEEP_LIMIT="${LOOPS:-1}" "$@" bash /root/start.sh
}

# port_forward [NAME=VALUE...]: what wireguardup.sh runs in the background
port_forward() {
	run env VPN_DEVICE_TYPE=wg0 VPN_REMOTE_SERVER=nl.example.com STRICT_PORT_FORWARD=yes "$@" \
		bash -c 'source tools.sh; get_vpn_incoming_port'
}

config=/config/wireguard/wg0.conf
write_config() {
	mkdir -p /config/wireguard
	cat > "$config" <<-'CONFIG'
		[Interface]
		PrivateKey = topsecret
		Address = 10.8.0.2/32,fd7d:76ee::2/128
		DNS = 10.8.0.1
		PostUp = echo mine
		[Peer]
		AllowedIPs = 0.0.0.0/0,::/0
		Endpoint = nl.example.com:51820
	CONFIG
}

token='{"token": "secret-token"}'
server='{"status": "OK", "peer_ip": "10.8.0.2", "server_key": "server-key", "server_vip": "10.8.0.1"}'
regions='{"regions": [{"dns": "nl.example.com", "port_forward": true}, {"dns": "us.example.com", "port_forward": false}]}'
signature() {
	printf '{"status": "OK", "payload": "%s", "signature": "sig"}' "$(base64 -w 0 <<< "$1")"
}

@test "with the VPN off nothing runs" {
	start VPN_ENABLED=no
	exits 0
	has 'VPN not enabled'
	not_called wg
}

@test "a provider's config is stripped of DNS and IPv6, and the tunnel brought up" {
	write_config
	start
	called "wg-quick up $config" 1
	[[ "$(cat "$config")" == "[Interface]
PostUp = '/root/wireguardup.sh'
PostDown = '/root/wireguarddown.sh'
PrivateKey = topsecret
Address = 10.8.0.2/32
[Peer]
AllowedIPs = 0.0.0.0/0
Endpoint = nl.example.com:51820" ]]
}

@test "a debug log masks the keys, the password and the token" {
	write_config
	start DEBUG=true VPN_ENDPOINTS=nl.example.com,ch.example.com PIA_GENERATE_TOKEN=secret-token
	has 'PrivateKey = ***MASKED***'
	has 'VPN_PASS=***MASKED***'
	has 'name resolution for VPN endpoint ch.example.com'
	has 'WireGuard kernel implementation'
	lacks topsecret
	lacks hunter2
	lacks secret-token
}

@test "without the mangle table it tries to load the module" {
	write_config
	stub iptables 'exit 3'
	start
	called 'modprobe iptable_mangle'
	not_called insmod
	stub /sbin/modprobe 'exit 1'
	stub insmod 'exit 1'
	start
	called 'insmod /lib/modules/iptable_mangle.ko'
	has 'Unable to load iptable_mangle module, you will not'
}

@test "PIA's config is written from what its API answers" {
	reply api/client/v2/token "$token"
	reply :1337/addKey "$server"
	# none on the first start
	mkdir -p /config/wireguard
	start VPN_PROV=pia DEBUG=true
	has "'$config' does not exist"
	has 'Successfully brought Wireguard interface'
	called 'curl --silent --get --insecure --connect-timeout 10 --max-time 30 --data-urlencode pt=secret-token --data-urlencode pubkey=public-of-private-key https://nl.example.com:1337/addKey'
	# its servers have certificates of PIA's own. The site that takes the login doesn't
	called 'curl --silent --max-time 15 --request POST --form-string username=p1234567 --form-string password=hunter2 https://www.privateinternetaccess.com/api/client/v2/token'
	not grep -E -e '--insecure.*(privateinternetaccess|piaproxy|piaservers)' "$CALLS"
	grep -qx 'Address = 10.8.0.2' "$config"
	grep -qx 'PrivateKey = private-key' "$config"
	grep -qx 'PublicKey = server-key' "$config"
	grep -qx 'Endpoint = nl.example.com:1337' "$config"
}

@test "a PIA server that refuses leaves the config alone and the tunnel down" {
	reply api/client/v2/token "$token"
	reply :1337/addKey '{"status": "ERROR", "message": "Login failed!"}' 1
	mkdir -p /config/wireguard && echo old > "$config"
	start VPN_PROV=pia
	has 'gave no server key (Login failed!)'
	[[ "$(cat "$config")" == old ]]
	not_called wg-quick
	start VPN_PROV=pia
	has 'gave no server key (no answer)'
}

@test "without a PIA token the tunnel stays down" {
	mkdir -p /config/wireguard && touch "$config"
	# the retries sleep in the background, and each counts as one
	start VPN_PROV=pia SLEEP_LIMIT=13
	has 'Failed to generate PIA token'
	called gtoken/generateToken 24
	called '-u p1234567:hunter2 https://piaproxy.net/gtoken/generateToken' 12
	not_called --insecure
	not_called wg-quick
}

@test "USERSPACE_WIREGUARD=yes uses boringtun" {
	write_config
	stub wg-quick 'echo "using $WG_QUICK_USERSPACE_IMPLEMENTATION, sudo $WG_SUDO"; touch "$STATE/wg-up"'
	start USERSPACE_WIREGUARD=yes DEBUG=true
	# it stops on any WG_SUDO but true or false
	has 'using boringtun-cli, sudo true'
	rm "$STATE/wg-up"
	stub wg-quick 'exit 1'
	start USERSPACE_WIREGUARD=yes
	has "Failed to bring 'up' WireGuard userspace"
}

@test "a tunnel that won't come up is tried again on another endpoint" {
	write_config
	stub wg-quick 'exit 1'
	LOOPS=2 start VPN_ENDPOINTS=nl.example.com,ch.example.com
	has "Failed to bring 'up' WireGuard kernel"
	has "Next WireGuard connection goes to 'ch.example.com'"
	called 'wg-quick up' 2
	# there is nothing to take down
	not_called 'wg-quick down'
}

@test "the failures the other scripts flag cycle the tunnel" {
	write_config
	# the watchdog's sleeps: a healthy tunnel, then a failure of each kind
	sleep() {
		echo "sleep $*" >> "$CALLS"
		case "$(grep -c '^sleep 30s' "$CALLS")" in
			2) touch /tmp/portclosed ;;
			3) touch /tmp/dnsfailure ;;
			4) touch /tmp/portfailure ;;
			5) exit 99 ;;
		esac
	}
	export -f sleep
	start
	exits 99
	has "due to port closed"
	has "due to dns failure"
	has "due to incoming port allocation failure"
	called 'wg-quick down' 3
	called 'wg-quick up' 4
	[[ ! -e /tmp/portclosed && ! -e /tmp/dnsfailure && ! -e /tmp/portfailure ]]
}

@test "wireguardup.sh writes what the watchdog waits for" {
	touch /tmp/tunneldown
	reply checkip.amazonaws.com 203.0.113.77
	run env VPN_ENABLED=yes VPN_PROV=pia VPN_DEVICE_TYPE=wg0 VPN_GATEWAY_IP=10.8.0.1 STRICT_PORT_FORWARD=no bash /root/wireguardup.sh
	exits 0
	[[ ! -e /tmp/tunneldown ]]
	[[ "$(cat /tmp/getvpnip) $(cat /tmp/getvpnextip)" == '10.8.0.2 203.0.113.77' ]]
	[[ -f /tmp/getvpnport && ! -s /tmp/getvpnport ]]
}

@test "wireguarddown.sh ends port forwarding" {
	# without bats' own descriptor, which it waits on
	/bin/sleep 5 3>&- &
	local pid=$! ended=0
	echo "$pid" > /tmp/getvpnport.pid
	iptables -A VPN_PORT -p tcp --dport 51413 -j ACCEPT
	run env VPN_PROV=pia bash /root/wireguarddown.sh
	no_rule '-A VPN_PORT'
	wait "$pid" || ended=$?
	(( ended == 143 ))
	[[ -e /tmp/tunneldown && ! -e /tmp/getvpnport.pid ]]
}

@test "other providers get no forwarded port" {
	port_forward VPN_PROV=custom
	exits 0
	has "'custom' not supported for automatic port forwarding"
}

@test "PIA: a port is assigned and kept alive until it can't be" {
	reply serverlist.piaservers.net "$regions"
	reply api/client/v2/token "$token"
	reply getSignature "$(signature '{"port": 51413, "expires_at": "2027-02-01T00:00:00Z"}')"
	reply bindPort '{"status": "OK"}' 2
	reply bindPort '{"status": "ERROR"}'
	port_forward VPN_PROV=pia VPN_GATEWAY_IP=10.8.0.1 DEBUG=true
	exits 0
	[[ "$(cat /tmp/getvpnport)" == 51413 ]]
	rule '-A VPN_PORT -p tcp --dport 51413 -j ACCEPT'
	rule '-A VPN_PORT -p udp --dport 51413 -j ACCEPT'
	called 'signature=sig https://10.8.0.1:19999/bindPort' 14
	called 'sleep 10m' 2
	has 'Unable to bind incoming port'
	[[ -e /tmp/portfailure ]]
	lacks secret-token
}

@test "PIA: an answer that isn't a port is a failure" {
	reply serverlist.piaservers.net "$regions"
	reply api/client/v2/token "$token"
	reply getSignature "$(signature '{"port": "none"}')"
	port_forward VPN_PROV=pia VPN_GATEWAY_IP=10.8.0.1
	has "not a decimal value 'none'"
	[[ -e /tmp/portfailure && ! -e /tmp/getvpnport ]]
	not_called 'iptables -A VPN_PORT'
}

@test "PIA: no signature, or no token, is a failure" {
	reply serverlist.piaservers.net "$regions"
	reply api/client/v2/token "$token" 1
	port_forward VPN_PROV=pia VPN_GATEWAY_IP=10.8.0.1
	called getSignature 12
	has 'Unable to download PIA json payload'
	[[ -e /tmp/portfailure ]]
	rm /tmp/portfailure
	port_forward VPN_PROV=pia VPN_GATEWAY_IP=10.8.0.1
	has 'Unable to generate token for port forwarding'
	[[ -e /tmp/portfailure ]]
}

@test "PIA: no port is asked for where the region has none, or the list can't be read" {
	reply serverlist.piaservers.net "$regions" 2
	port_forward VPN_PROV=pia VPN_REMOTE_SERVER=us.example.com
	has "'us.example.com' is NOT in the list"
	reply serverlist.piaservers.net '{}' 1
	port_forward VPN_PROV=pia
	has 'returns empty result'
	port_forward VPN_PROV=pia
	has 'currently down'
	not_called token
}

@test "ProtonVPN: a port is assigned and kept alive until it can't be" {
	# the same port for udp and tcp twice, then another, then no more
	stub natpmpc '
		case "$*" in *-a*) ;; *) exit 0 ;; esac
		asked=$(grep -c "natpmpc .*-a" "$CALLS")
		port=40123
		[ "$asked" -gt 4 ] && port=40124
		[ "$asked" -le 6 ] && echo "Mapped public port $port protocol UDP to local port 0 lifetime 60"'
	port_forward VPN_PROV=protonvpn VPN_USER=user+pmp DEBUG=true
	exits 0
	called 'natpmpc -g 10.8.0.1 -a 1 0 TCP 60' 3
	called 'sleep 45s' 3
	[[ "$(cat /tmp/getvpnport)" == 40124 ]]
	# opened when it changed, not at every poll, and in place of the old one
	called 'iptables -F VPN_PORT' 2
	rule '-A VPN_PORT -p tcp --dport 40124 -j ACCEPT'
	rule '-A VPN_PORT -p udp --dport 40124 -j ACCEPT'
	no_rule 40123
	has 'Unable to assign an incoming port for protocol UDP'
	[[ -e /tmp/portfailure ]]
}

@test "ProtonVPN: no port is asked for without +pmp, P2P or STRICT_PORT_FORWARD" {
	port_forward VPN_PROV=protonvpn VPN_USER=user
	has "does not contain the suffix '+pmp'"
	stub natpmpc 'exit 1'
	port_forward VPN_PROV=protonvpn VPN_USER=user+pmp
	has 'not enabled for P2P'
	not_called ' -a 1'
	port_forward VPN_PROV=protonvpn STRICT_PORT_FORWARD=no
	has 'Port forwarding is not enabled'
	[[ -f /tmp/getvpnport && ! -s /tmp/getvpnport ]]
}
