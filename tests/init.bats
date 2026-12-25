# run/init.sh: what it makes of the environment variables, up to starting supervisor
load helper

# boot [NAME=VALUE...]: runs init.sh with a working PIA setup and these on top
boot() {
	run env VPN_PROV=pia VPN_USER=p1234567 VPN_PASS=hunter2 LAN_NETWORK=192.168.1.0/24 "$@" bash /usr/bin/init.sh
}

# config [ENDPOINT]: a WireGuard config as a provider hands it out
config() {
	mkdir -p /config/wireguard
	printf '[Interface]\nPrivateKey = topsecret\n[Peer]\n%s\n' "${1-Endpoint = nl.example.com:51820}" > "/config/wireguard/${2:-wg0.conf}"
}

# started: supervisor was started, which is init.sh's last step
started() {
	exits 0 && called 'supervisord -c /etc/supervisord.conf -n'
}

# stopped MESSAGE: it stopped with this message, before supervisor
stopped() {
	exits 1 && has "$1" && not_called supervisord
}

# exported NAME VALUE: what supervisor, and so every script it runs, gets
exported() {
	grep -qxF -e "$1=$2" "$STATE/env" || { echo "expected $1=$2, got: $(grep "^$1=" "$STATE/env")"; return 1; }
}

@test "defaults: PIA with nothing optional set" {
	boot
	started
	exported PUID 99
	exported PGID 100
	exported VPN_ENABLED yes
	exported VPN_CLIENT wireguard
	exported VPN_CONFIG /config/wireguard/wg0.conf
	exported VPN_REMOTE_SERVER netherlands.pvt.site
	exported VPN_ENDPOINTS netherlands.pvt.site
	exported VPN_REMOTE_PORT 1337
	exported VPN_REMOTE_PROTOCOL udp
	exported VPN_DEVICE_TYPE wg0
	exported USERSPACE_WIREGUARD no
	exported NAME_SERVERS 1.1.1.1,1.0.0.1
	exported LAN_NETWORK 192.168.1.0/24
	exported STRICT_PORT_FORWARD yes
	exported KILLSWITCH_SETTING strict
	exported VPN_INPUT ''
	exported VPN_OUTPUT ''
	exported ENABLE_STARTUP_SCRIPTS no
	exported ENABLE_QBITTORRENT yes
	exported WEBUI_PORT 8080
	exported APPLICATION qbittorrent
	called 'usermod -o -u 99 nobody'
	not_called groupmod
	grep -q 'umask = 000' /etc/supervisor/conf.d/qbittorrent.conf
	[[ "$(cat /root/puid) $(cat /root/pgid)" == '99 100' ]]
	[[ "$(stat -c %u:%g /config /data /home/nobody | sort -u)" == 99:100 ]]
	# the log reaches the host too
	grep -q 'Starting Supervisor' /config/supervisord.log
}

@test "the kill switch is on before anything else" {
	# usermod is the first thing init.sh does. /config's ownership, which can take long, is next
	stub usermod 'cat "$STATE"/iptables/ip*tables-filter > "$STATE/rules-at-first"'
	boot
	started
	[[ "$(sort "$STATE/rules-at-first" | uniq -c | xargs)" == '2 -P FORWARD DROP 2 -P INPUT DROP 2 -P OUTPUT DROP' ]]
	rule '-P INPUT DROP'
	rule '-P FORWARD DROP'
	rule '-P OUTPUT DROP'
}

@test "the VPN password is never printed" {
	boot
	started
	has "VPN_USER defined as 'p1234567'"
	has "VPN_PASS defined as '***MASKED***'"
	lacks hunter2
}

@test "values are used as given, without the spaces around them" {
	boot HOST_OS=unRAID PUID=' 65534 ' PGID=' 1000 ' UMASK=022 VPN_ENABLED=' TRUE' VPN_CLIENT=WireGuard \
		USERSPACE_WIREGUARD=' yes' NAME_SERVERS=' 9.9.9.9 ' STRICT_PORT_FORWARD='no ' KILLSWITCH_SETTING=' LAX ' \
		ENABLE_QBITTORRENT=' YES ' WEBUI_PORT=' 9090 '
	started
	has 'Host is running unRAID'
	exported VPN_ENABLED yes
	exported USERSPACE_WIREGUARD yes
	exported NAME_SERVERS 9.9.9.9
	exported STRICT_PORT_FORWARD no
	exported KILLSWITCH_SETTING lax
	has "KILLSWITCH_SETTING is 'lax': every container"
	exported WEBUI_PORT 9090
	not_called usermod
	called 'groupmod -o -g 1000 users'
	grep -q 'umask = 022' /etc/supervisor/conf.d/qbittorrent.conf
}

@test "VPN_ENABLED=no skips the VPN and its firewall" {
	boot VPN_ENABLED=No
	started
	exported VPN_ENABLED no
	has 'YOU WILL NOT BE SECURE'
	not_called iptables
	not_called ip6tables
}

@test "ENABLE_QBITTORRENT=no runs the VPN only" {
	boot ENABLE_QBITTORRENT=no
	started
	exported ENABLE_QBITTORRENT no
	has 'running as a VPN container only'
	not grep -q '^WEBUI_PORT=' "$STATE/env"
}

@test "without credentials it assumes another way to authenticate" {
	config
	boot VPN_PROV=custom VPN_USER= VPN_PASS=
	started
	has 'VPN_USER not defined'
	has 'VPN_PASS not defined'
}

@test "a wrong value stops it" {
	boot VPN_CLIENT=openvpn
	stopped 'OpenVPN was removed'
	boot VPN_PROV=
	stopped 'VPN_PROV not defined'
	boot LAN_NETWORK=
	stopped 'LAN_NETWORK not defined'
	boot KILLSWITCH_SETTING=open
	stopped "has to be 'strict' or 'lax'"
	boot ENABLE_QBITTORRENT=maybe
	stopped "must be 'yes' or 'no'"
	boot DOCKER_NETWORK=172.20.0.0/33
	stopped "DOCKER_NETWORK entry '172.20.0.0/33' is not a network"
	boot VPN_ENDPOINTS='swiss.pvt.site,not a host'
	stopped "VPN_ENDPOINTS entry 'not a host' is not a host name"
	boot VPN_INPUT=192.168.1.10
	stopped "VPN_INPUT entry '192.168.1.10' is not"
	boot VPN_OUTPUT_PORTS=http
	stopped "VPN_OUTPUT_PORTS entry 'http' is not a port"
	boot VPN_OUTPUT=10.0.0.1:443
	stopped "VPN_OUTPUT entry '10.0.0.1:443' is outside LAN_NETWORK"
}

@test "host networking stops it" {
	stub ifconfig 'echo "docker0: flags=4099<UP>  mtu 1500"'
	boot
	stopped "Network type detected as 'Host'"
	# the policies would cut off the host itself
	not_called iptables
}

@test "a missing /config stops it" {
	rm -rf /config
	boot
	stopped "'/config' directory does not exist"
}

@test "ownership is set once, and mounts that refuse it are let be" {
	rm -rf /data
	boot
	started
	has "'/data' directory does not exist"
	boot
	started
	has "Permissions file '/config/perms.txt' exists"

	setup
	# as an SMB mount does for /config and /data
	stub chown 'case "$*" in *nobody*) exit 0 ;; esac; exit 1'
	boot
	started
	has "Unable to chown/chmod '/config', assuming SMB"
	has "Unable to chown/chmod '/data', assuming SMB"
	has 'Unable to chown/chmod /config/wireguard/, assuming SMB'
}

@test "/tmp is emptied, unless it holds enough to be a media mount" {
	touch /tmp/getvpnport
	boot
	started
	[[ ! -e /tmp/getvpnport ]]

	touch /tmp/film
	stub du 'echo "1073741825 /tmp"'
	boot
	started
	has 'skipping clear down'
	[[ -e /tmp/film ]]
}

@test "EXTRA_HOSTS adds its entries to /etc/hosts once" {
	boot EXTRA_HOSTS=$'10.2.7.10 a.example.com  b.example.com,, 10.2.7.11 c.example.com\nfd00::1 d.example.com'
	started
	exported EXTRA_HOSTS '10.2.7.10 a.example.com b.example.com,10.2.7.11 c.example.com,fd00::1 d.example.com'
	boot EXTRA_HOSTS='10.2.7.10 a.example.com b.example.com'
	started
	(( $(grep -cxF $'10.2.7.10\ta.example.com b.example.com' /etc/hosts) == 1 ))
	grep -qxF $'fd00::1\td.example.com' /etc/hosts
}

@test "a malformed EXTRA_HOSTS entry stops it" {
	boot EXTRA_HOSTS='example.com 10.2.7.10'
	stopped 'has to start with an IP address'
	boot EXTRA_HOSTS='10.2.7.0/24 example.com'
	stopped 'has to start with an IP address'
	boot EXTRA_HOSTS=10.2.7.10
	stopped 'has no names after the address'
	boot EXTRA_HOSTS='10.2.7.10 a.example.com 10.2.7.11 b.example.com'
	stopped "has '10.2.7.11' as a name"
}

@test "the config's endpoint is used, whatever the file is called" {
	config $'Endpoint = nl.example.com:51820\r' 'my vpn.conf'
	touch /config/wireguard/._wg0.conf
	boot VPN_PROV=protonvpn
	started
	exported VPN_REMOTE_SERVER nl.example.com
	exported VPN_ENDPOINTS nl.example.com
	exported VPN_REMOTE_PORT 51820
	[[ "$(ls -A /config/wireguard)" == wg0.conf ]]
	not grep -q $'\r' /config/wireguard/wg0.conf
}

@test "a config without an endpoint or its port stops it, with the keys masked" {
	config ''
	boot VPN_PROV=custom
	stopped "does not contain 'Endpoint' line"
	has 'PrivateKey = ***MASKED***'
	lacks topsecret
	config 'Endpoint = nl.example.com'
	boot VPN_PROV=custom
	stopped "does not contain port on 'Endpoint' line"
	lacks topsecret
	# PIA's port is known
	boot
	started
	exported VPN_REMOTE_PORT 1337
}

@test "a provider other than PIA needs a config" {
	boot VPN_PROV=airvpn
	stopped 'No WireGuard config file located in /config/wireguard/'
}

@test "VPN_ENDPOINTS lists PIA regions, the first used first" {
	boot VPN_ENDPOINTS=' swiss.pvt.site:1337, ,ca-toronto.pvt.site,swiss.pvt.site'
	started
	exported VPN_ENDPOINTS swiss.pvt.site,ca-toronto.pvt.site
	exported VPN_REMOTE_SERVER swiss.pvt.site
}

@test "VPN_ENDPOINTS is ignored for other providers" {
	config
	boot VPN_PROV=custom VPN_ENDPOINTS=swiss.pvt.site
	started
	has 'VPN_ENDPOINTS is only used with PIA'
	exported VPN_ENDPOINTS nl.example.com
}

@test "LAN_NETWORK is corrected to the network's own address" {
	boot LAN_NETWORK='10.1.2.3/8,172.16.5.4/16, 192.168.1.7/24 ,192.168.2.7/24,192.168.3.0/25,10.0.0.0/8,172.16.0.0/16,192.168.4.0/24'
	started
	has "Network '10.1.2.3/8' incorrectly defined"
	exported LAN_NETWORK 10.0.0.0/8,172.16.0.0/16,192.168.1.7/24,192.168.2.0/24,192.168.3.0/25,10.0.0.0/8,172.16.0.0/16,192.168.4.0/24
}

@test "VPN_INPUT and VPN_OUTPUT take in the _PORTS variables" {
	boot VPN_INPUT=172.20.0.5:8096/tcp VPN_INPUT_PORTS=7878,9696 VPN_OUTPUT=192.168.1.10:443 VPN_OUTPUT_PORTS=5432 \
		DOCKER_NETWORK=' 172.20.0.0/16, ,172.21.0.0/16 '
	started
	exported DOCKER_NETWORK 172.20.0.0/16,172.21.0.0/16
	exported VPN_INPUT 172.20.0.5:8096/tcp,0.0.0.0:7878,0.0.0.0:9696
	exported VPN_OUTPUT 192.168.1.10:443,0.0.0.0:5432
}

@test "ADDITIONAL_PORTS still works, with a warning" {
	boot ADDITIONAL_PORTS=7878 VPN_INPUT_PORTS=9696
	started
	has 'ADDITIONAL_PORTS DEPRECATED'
	exported VPN_INPUT 0.0.0.0:7878
}

@test "startup scripts run, next to the example" {
	mkdir -p /config/qbittorrentvpn/scripts
	echo 'echo "my script ran with [$1]"' > /config/qbittorrentvpn/scripts/mine.sh
	boot ENABLE_STARTUP_SCRIPTS=yes
	started
	has 'my script ran with []'
	[[ -x /config/qbittorrentvpn/scripts/example-startup-script.sh ]]
	boot ENABLE_STARTUP_SCRIPTS=yes STARTUP_SCRIPTS_MODE=parallel
	started
	has 'my script ran with [&]'
}
