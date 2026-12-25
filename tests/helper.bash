# Shared by the *.bats files. The scripts run whole, as the container runs them, but every
# command that reaches the network, the kernel or a service is a stub in /stubs, first in
# PATH. Stubs log how they were called to $CALLS. They are sh, so kcov leaves them alone.
#
# init.sh empties /tmp, so nothing here is kept in it.

export STATE=/var/tmp/state
export CALLS="$STATE/calls"

# stub NAME [BODY]: replaces a command with a sh script. A NAME with a / is a full path,
# for what the scripts call by one.
stub() {
	local path="/stubs/$1"
	[[ "$1" == /* ]] && path="$1"
	rm -f "$path"
	printf '#!/bin/sh\necho "${0##*/} $*" >> "$CALLS"\n%s\n' "${2:-}" > "$path"
	chmod +x "$path"
}

# reply PATTERN BODY [TIMES]: what curl prints when its arguments contain PATTERN, for the
# first TIMES calls or for all. The first reply that matches is used; without one, curl
# fails as if the site were down.
reply() {
	local dir
	dir="$STATE/curl/$(printf '%03d' "$(find "$STATE/curl" -mindepth 1 -maxdepth 1 | wc -l)")"
	mkdir -p "$dir"
	printf '%s' "$1" > "$dir/pattern"
	printf '%s\n' "$2" > "$dir/body"
	echo "${3:--1}" > "$dir/times"
}

# dns NAME ADDRESS...: what drill answers for a name. Other names resolve to 198.51.100.1.
dns() {
	printf '%s\n' "${@:2}" > "$STATE/dns/$1"
}

# sleep returns at once. A script that loops forever ends at sleep number SLEEP_LIMIT, with
# status 99, and a test can define its own to change something while a script waits.
sleep() {
	echo "sleep $*" >> "$CALLS"
	if [[ -n "${SLEEP_LIMIT:-}" ]] && (( $(grep -c '^sleep ' "$CALLS") >= SLEEP_LIMIT )); then
		exit 99
	fi
}
export -f sleep

# A container as docker starts it: eth0 at 172.17.0.2/16, a tunnel at 10.8.0.2 once
# wg-quick brings it up, and working DNS.
setup() {
	rm -rf "$STATE" /stubs /tmp/* /config /data /root/puid /root/pgid
	mkdir -p "$STATE/curl" "$STATE/dns" "$STATE/iptables" /stubs /config /data
	: > "$CALLS"
	export PATH="/stubs:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
	printf '127.0.0.1\tlocalhost\n' > /etc/hosts
	echo 'nameserver 127.0.0.11' > /etc/resolv.conf
	printf 'export %s\n' APPNAME=qbittorrentvpn IMAGE_RELEASE_TAG=1.2.3 TARGETARCH=amd64 ROOTFS_RELEASE=test > /etc/image-build-info

	stub curl '
		for dir in "$STATE"/curl/*/; do
			[ -d "$dir" ] || break
			times=$(cat "$dir/times")
			case "$*" in
				*"$(cat "$dir/pattern")"*)
					[ "$times" = 0 ] && continue
					echo $((times - 1)) > "$dir/times"
					cat "$dir/body"
					exit 0 ;;
			esac
		done
		exit 7'
	stub drill '
		for name; do :; done
		echo ";; ANSWER SECTION:"
		if [ -f "$STATE/dns/$name" ]; then
			sed "s/^/$name. 300 IN A /" "$STATE/dns/$name"
		else
			echo "$name. 300 IN A 198.51.100.1"
		fi
		echo ";; SERVER: 127.0.0.11"'
	stub ip '
		case "$*" in
			"link show")
				echo "1: lo: <LOOPBACK,UP,LOWER_UP> mtu 65536 qdisc noqueue state UNKNOWN mode DEFAULT"
				echo "    link/loopback 00:00:00:00:00:00 brd 00:00:00:00:00:00"
				echo "2: eth0@if9: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 qdisc noqueue state UP mode DEFAULT"
				echo "3: wg0: <POINTOPOINT,NOARP,UP,LOWER_UP> mtu 1420 qdisc noqueue state UNKNOWN mode DEFAULT" ;;
			"route show default") echo "default via 172.17.0.1 dev eth0" ;;
			"route s t all") echo "0.0.0.0/1 via 10.8.0.1 dev wg0" ;;
		esac'
	stub ifconfig '
		case "$1" in
			eth0) echo "        inet 172.17.0.2  netmask 255.255.0.0  broadcast 172.17.255.255" ;;
			wg0) echo "        inet 10.8.0.2  netmask 255.255.255.255  destination 10.8.0.2" ;;
			"") echo "eth0: flags=4163<UP,BROADCAST,RUNNING,MULTICAST>  mtu 1500" ;;
		esac'
	stub wg '
		case "$*" in
			genkey) echo private-key ;;
			pubkey) echo "public-of-$(cat)" ;;
			"show interfaces") [ -f "$STATE/wg-up" ] && echo wg0 ;;
			show) [ -f "$STATE/wg-up" ] && echo "peer: abc" ;;
		esac
		exit 0'
	stub wg-quick '
		case "$1" in
			up) touch "$STATE/wg-up" ;;
			down) rm -f "$STATE/wg-up" ;;
		esac'
	# the timestamps on the log, which take longer than all the rest of init.sh
	stub ts 'exec cat'
	stub iptables-nft
	stub iptables-legacy
	local name
	for name in nc usermod groupmod lsmod insmod netstat pgrep natpmpc; do
		stub "$name"
	done
	stub /sbin/modprobe
	stub /usr/bin/supervisord 'env > "$STATE/env"'
	stub /usr/bin/qbittorrent-nox 'touch "$STATE/qbittorrent-up"'
	fake_iptables
}

# Keeps policies and rules in $STATE/iptables, a file per table, in the form -S prints. The
# real one also reorders and expands them, which .github/scripts/test-vpn.sh covers.
fake_iptables() {
	local backend name
	for backend in nft legacy; do
		stub "/usr/bin/xtables-$backend-multi" '
			family=${0##*/}
			table=filter
			if [ "$1" = -t ]; then table=$2; shift 2; fi
			rules="$STATE/iptables/${family%%-*}-$table"
			[ -f "$rules" ] || printf -- "-P %s ACCEPT\n" INPUT FORWARD OUTPUT > "$rules"
			action=$1
			case "$action" in
				-P) sed -i "s/^-P $2 .*/-P $2 $3/" "$rules" ;;
				-A|-I) shift; echo "-A $*" >> "$rules" ;;
				-C) shift; grep -qxF -e "-A $*" "$rules" || exit 1 ;;
				-D) shift; grep -vxF -e "-A $*" "$rules" > "$rules.new"; mv "$rules.new" "$rules" ;;
				-N) echo "-N $2" >> "$rules" ;;
				-F) sed -i "/^-A $2 /d" "$rules" ;;
				-S) cat "$rules" ;;
			esac'
	done
	for name in iptables ip6tables; do
		ln -sf xtables-nft-multi "/usr/bin/$name"
	done
}

# has TEXT / lacks TEXT: whether what run printed contains it. bats' run sets output and status
# shellcheck disable=SC2154
has() {
	[[ "$output" == *"$1"* ]] || { echo "expected in the output: $1"; return 1; }
}
lacks() {
	[[ "$output" != *"$1"* ]] || { echo "not expected in the output: $1"; return 1; }
}

# not COMMAND...: fails if it succeeds. bats doesn't notice a bare "! command" failing
not() {
	! "$@"
}

# exits STATUS: the status run got
# shellcheck disable=SC2154
exits() {
	(( status == $1 )) || { echo "expected status $1, got $status"; return 1; }
}

# called TEXT [TIMES] / not_called TEXT: whether a stub was called with it
called() {
	local times
	times=$(grep -cF -e "$1" "$CALLS" || true)
	if [[ -n "${2:-}" ]]; then
		(( times == $2 )) || { echo "expected $2 calls, got $times: $1"; return 1; }
	else
		(( times > 0 )) || { echo "expected a call: $1"; cat "$CALLS"; return 1; }
	fi
}
not_called() {
	called "$1" 0
}

# rule RULE [TABLE] / no_rule TEXT: whether iptables has exactly this rule or policy, or
# has none that contains the text
rule() {
	grep -qxF -e "$1" "$STATE/iptables/iptables-${2:-filter}" || {
		echo "expected the rule: $1"
		cat "$STATE/iptables/iptables-${2:-filter}"
		return 1
	}
}
no_rule() {
	! grep -F -e "$1" "$STATE"/iptables/iptables-*
}
