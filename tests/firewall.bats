# run/root/iptable-drop.sh, iptable-init.sh and iptable.sh: the kill switch, and what it lets
# through
load helper

# before: iptable-drop.sh, with which init.sh starts, and iptable-init.sh, which it runs once
# the VPN's settings are read
before() {
	run env VPN_PROV=custom VPN_REMOTE_SERVER=nl.example.com VPN_REMOTE_PORT=51820 VPN_DEVICE_TYPE=wg0 NAME_SERVERS='1.1.1.1, 9.9.9.9' "$@" \
		bash -c 'source /root/iptable-drop.sh; source /root/iptable-init.sh'
}

# firewall [NAME=VALUE...]: iptable.sh, run by wireguard.sh before the tunnel comes up
firewall() {
	run env VPN_PROV=pia ENABLE_QBITTORRENT=no WEBUI_PORT=8080 LAN_NETWORK=192.168.1.0/24 VPN_DEVICE_TYPE=wg0 KILLSWITCH_SETTING=strict \
		"$@" bash /root/iptable.sh
}

@test "before the tunnel only the VPN endpoint can be reached, on WireGuard's port" {
	dns nl.example.com 203.0.113.5 203.0.113.6
	before DEBUG=true
	exits 0
	has 'iptables backend selected: nft'
	rule '-P INPUT DROP'
	rule '-P FORWARD DROP'
	rule '-P OUTPUT DROP'
	grep -qx -- '-P OUTPUT DROP' "$STATE/iptables/ip6tables-filter"
	# all the rules there are: the ones that let names resolve are gone again
	[[ "$(grep '^-A' "$STATE/iptables/iptables-filter" | sort)" == "$(sort <<-'RULES'
		-A INPUT -i eth0 -s 203.0.113.5 -p udp --sport 51820 -m conntrack --ctstate ESTABLISHED -j ACCEPT
		-A INPUT -i eth0 -s 203.0.113.6 -p udp --sport 51820 -m conntrack --ctstate ESTABLISHED -j ACCEPT
		-A OUTPUT -o eth0 -d 203.0.113.5 -p udp --dport 51820 -j ACCEPT
		-A OUTPUT -o eth0 -d 203.0.113.6 -p udp --dport 51820 -j ACCEPT
	RULES
	)" ]]
	[[ "$(cat /etc/resolv.conf)" == $'nameserver 1.1.1.1\nnameserver 9.9.9.9' ]]
}

@test "PIA's login sites are reached on https only, and its server list not at all" {
	# two names with one address between them, as Cloudflare may give
	dns ch.example.com 203.0.113.5
	dns www.privateinternetaccess.com 203.0.113.20
	dns piaproxy.net 203.0.113.20 203.0.113.21
	dns serverlist.piaservers.net 203.0.113.30
	before VPN_PROV=pia VPN_REMOTE_SERVER=ch.example.com VPN_REMOTE_PORT=1337
	exits 0
	[[ "$(grep '^-A OUTPUT' "$STATE/iptables/iptables-filter" | sort)" == "$(sort <<-'RULES'
		-A OUTPUT -o eth0 -d 203.0.113.5 -p udp --dport 1337 -j ACCEPT
		-A OUTPUT -o eth0 -d 203.0.113.5 -p tcp --dport 1337 -j ACCEPT
		-A OUTPUT -o eth0 -d 203.0.113.20 -p tcp --dport 443 -j ACCEPT
		-A OUTPUT -o eth0 -d 203.0.113.21 -p tcp --dport 443 -j ACCEPT
	RULES
	)" ]]
	# and in come their replies, nothing else
	[[ "$(grep -c '^-A INPUT' "$STATE/iptables/iptables-filter")" == 4 ]]
	[[ "$(grep -c '^-A INPUT .* --sport [0-9]* -m conntrack --ctstate ESTABLISHED -j ACCEPT$' "$STATE/iptables/iptables-filter")" == 4 ]]
}

@test "the legacy backend is used where nft doesn't work, and without either it stops" {
	stub iptables-nft 'exit 1'
	before
	exits 0
	has 'iptables backend selected: legacy'
	[[ "$(readlink /usr/bin/ip6tables)" == xtables-legacy-multi ]]
	stub iptables-legacy 'exit 1'
	before
	exits 1
	has 'Neither iptables backend works on this host'
}

@test "without IPv4 policies it stops, without IPv6 ones it goes on" {
	# ip6tables fails, iptables doesn't
	fake=$(cat /usr/bin/xtables-nft-multi)
	stub /usr/bin/xtables-nft-multi "case \$0 in *ip6*) exit 3 ;; esac
		$fake"
	before
	exits 0
	has 'ip6tables default policies not available'
	stub /usr/bin/xtables-nft-multi 'exit 3'
	before
	exits 1
	has 'iptables default policies not available'
}

@test "with nothing listed only the tunnel is open, next to what iptable-init.sh allowed" {
	firewall DEBUG=true
	exits 0
	[[ "$(grep '^-A' "$STATE/iptables/iptables-filter" | sort)" == "$(sort <<-'RULES'
		-A INPUT -i lo -j ACCEPT
		-A INPUT -i wg0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
		-A INPUT -i wg0 -j VPN_PORT
		-A OUTPUT -d 127.0.0.11/32 -j DROP
		-A OUTPUT -o lo -j ACCEPT
		-A OUTPUT -o wg0 -j ACCEPT
	RULES
	)" ]]
	# docker's resolver is closed before the rest of the loopback is opened
	[[ "$(grep -A 1 -xF -e '-A OUTPUT -d 127.0.0.11/32 -j DROP' "$STATE/iptables/iptables-filter" | tail -n 1)" == '-A OUTPUT -o lo -j ACCEPT' ]]
	called 'ip route add 192.168.1.0/24 via 172.17.0.1 dev eth0'
	not_called 'ip rule add'
	# the watchdog, which isn't root, reads the policies from here
	grep -qx -- '-P INPUT ACCEPT' /tmp/getiptables
}

@test "the WebUI is open only when qBittorrent runs" {
	firewall ENABLE_QBITTORRENT=yes VPN_INPUT=0.0.0.0:8080,0.0.0.0:9696/udp
	exits 0
	called 'iptables -A INPUT -i eth0 -p tcp --dport 8080 -j ACCEPT' 1
	rule '-A OUTPUT -o eth0 -p tcp --sport 8080 -m conntrack --ctstate ESTABLISHED -j ACCEPT'
	# replies go back out eth0, not into the tunnel. udp ones aren't marked
	called 'ip rule add fwmark 1 table 100'
	called 'ip route add default via 172.17.0.1 table 100'
	rule '-A OUTPUT -p tcp --sport 8080 -j MARK --set-mark 1' mangle
	not grep -q 9696 "$STATE/iptables/iptables-mangle"
}

@test "VPN_INPUT opens its ports to the address given, or to any" {
	firewall VPN_INPUT=192.168.1.10:7878/tcp,0.0.0.0:6881-6889
	exits 0
	rule '-A INPUT -i eth0 -s 192.168.1.10 -p tcp --dport 7878 -j ACCEPT'
	rule '-A OUTPUT -o eth0 -d 192.168.1.10 -p tcp --sport 7878 -m conntrack --ctstate ESTABLISHED -j ACCEPT'
	no_rule '-p udp --dport 7878'
	rule '-A INPUT -i eth0 -p tcp --dport 6881:6889 -j ACCEPT'
	rule '-A INPUT -i eth0 -p udp --dport 6881:6889 -j ACCEPT'
	rule '-A OUTPUT -p tcp --sport 6881:6889 -j MARK --set-mark 1' mangle
}

@test "VPN_OUTPUT opens its ports on the address given, or on every LAN network" {
	firewall LAN_NETWORK='192.168.1.0/24, 10.0.0.0/8' VPN_OUTPUT=192.168.1.10:443,0.0.0.0:53/udp
	exits 0
	rule '-A OUTPUT -o eth0 -s 172.17.0.0/16 -d 192.168.1.10 -p tcp --dport 443 -j ACCEPT'
	rule '-A INPUT -i eth0 -s 192.168.1.10 -d 172.17.0.0/16 -p tcp --sport 443 -m conntrack --ctstate ESTABLISHED -j ACCEPT'
	rule '-A OUTPUT -o eth0 -s 172.17.0.0/16 -d 192.168.1.0/24 -p udp --dport 53 -j ACCEPT'
	rule '-A OUTPUT -o eth0 -s 172.17.0.0/16 -d 10.0.0.0/8 -p udp --dport 53 -j ACCEPT'
	no_rule '-p tcp --dport 53'
}

@test "a rule that goes by the source port takes replies only" {
	firewall ENABLE_QBITTORRENT=yes VPN_INPUT=192.168.1.10:7878,0.0.0.0:9696 VPN_OUTPUT=192.168.1.10:443,0.0.0.0:53/udp
	exits 0
	[[ "$(grep -c -e --sport "$STATE/iptables/iptables-filter")" == 8 ]]
	[[ "$(grep -c -e '--sport .* -m conntrack --ctstate ESTABLISHED -j ACCEPT$' "$STATE/iptables/iptables-filter")" == 8 ]]
}

@test "with a provider that forwards a port unasked, only the input ports are closed to peers" {
	firewall VPN_PROV=custom ENABLE_QBITTORRENT=yes VPN_INPUT=192.168.1.10:7878/tcp
	exits 0
	[[ "$(grep -e '-A VPN_PORT' "$STATE/iptables/iptables-filter")" == '-A VPN_PORT -p tcp --dport 8080 -j DROP
-A VPN_PORT -p udp --dport 8080 -j DROP
-A VPN_PORT -p tcp --dport 7878 -j DROP
-A VPN_PORT -j ACCEPT' ]]
	# PIA's and ProtonVPN's is opened once it's known
	local provider
	for provider in pia protonvpn; do
		rm "$STATE"/iptables/*
		firewall VPN_PROV="$provider" ENABLE_QBITTORRENT=yes
		rule '-A INPUT -i wg0 -j VPN_PORT'
		no_rule '-A VPN_PORT'
	done
}

@test "only KILLSWITCH_SETTING=lax opens the docker network" {
	firewall KILLSWITCH_SETTING=LAX
	no_rule '-s 172.17.0.0/16 -d 172.17.0.0/16'
	firewall KILLSWITCH_SETTING=lax
	exits 0
	rule '-A INPUT -s 172.17.0.0/16 -d 172.17.0.0/16 -j ACCEPT'
	rule '-A OUTPUT -s 172.17.0.0/16 -d 172.17.0.0/16 -j ACCEPT'
}

@test "without the mangle table the ports still open, unmarked" {
	fake=$(cat /usr/bin/xtables-nft-multi)
	stub /usr/bin/xtables-nft-multi "case \"\$*\" in '-t mangle'*) exit 3 ;; esac
		$fake"
	firewall VPN_INPUT=0.0.0.0:7878
	exits 0
	rule '-A INPUT -i eth0 -p tcp --dport 7878 -j ACCEPT'
	not_called 'ip rule add'
	no_rule MARK
}
