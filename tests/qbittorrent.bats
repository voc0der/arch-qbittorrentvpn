# run/nobody: the watchdog that starts qBittorrent and keeps its port and address in step
# with the VPN's
load helper

config=/config/qBittorrent/config/qBittorrent.conf

# what the root scripts have written by the time the tunnel is up
setup_vpn() {
	echo 10.8.0.2 > /tmp/getvpnip
	echo 51413 > /tmp/getvpnport
	echo 203.0.113.77 > /tmp/getvpnextip
	printf -- '-P %s DROP\n' INPUT FORWARD OUTPUT > /tmp/getiptables
	reply api/v2/app/setPreferences ''
}

# watchdog [NAME=VALUE...]: runs until it has gone around LOOPS times (1). qBittorrent runs
# once it's been started
watchdog() {
	stub pgrep '[ -f "$STATE/qbittorrent-up" ]'
	stub netstat 'echo "tcp6 0 0 :::8080 :::* LISTEN"'
	run env VPN_ENABLED=yes VPN_PROV=pia VPN_DEVICE_TYPE=wg0 ENABLE_QBITTORRENT=yes WEBUI_PORT=8080 APPLICATION=qbittorrent \
		"$@" bash /home/nobody/watchdog.sh
}

# loops N [COMMAND]: ends the watchdog after N rounds, and runs COMMAND after the first.
# The waits for qBittorrent stay real, if shorter, as it starts in the background
loops() {
	export LOOPS="$1" AFTER="${2:-}"
	sleep() {
		echo "sleep $*" >> "$CALLS"
		[[ "$1" == 30s ]] || { command sleep 0.2; return; }
		local round
		round=$(grep -c '^sleep 30s' "$CALLS")
		(( round >= LOOPS )) && exit 99
		(( round > 1 )) || eval "$AFTER"
	}
	export -f sleep
}

@test "qBittorrent starts bound to the tunnel, on the forwarded port" {
	setup_vpn
	loops 2
	watchdog DEBUG=true
	exits 99
	called 'qbittorrent-nox --webui-port=8080 --profile=/config' 1
	grep -qxF 'Session\Interface=wg0' "$config"
	grep -qxF 'Session\InterfaceName=wg0' "$config"
	grep -qxF 'WebUI\LocalHostAuth=false' "$config"
	# once: nothing has changed the second time around
	called 'json={"listen_port": 51413} http://localhost:8080/api/v2/app/setPreferences' 1
	has 'qBittorrent incoming port is 51413'
	has 'qBittorrent IP is 10.8.0.2'
}

@test "an existing config is bound to the tunnel and otherwise kept" {
	setup_vpn
	mkdir -p "${config%/*}" /config/qBittorrent/data/BT_backup
	touch "${config%/*}/lockfile" /config/qBittorrent/data/BT_backup/session.lock
	printf '%s\r\n' '[BitTorrent]' 'Session\Interface=eth0' 'Session\Port=6881' '[Preferences]' '[WebUI]' 'HTTPS\Enabled=true' 'LocalHostAuth=true' > "$config"
	loops 1
	watchdog
	has 'config file already exists'
	[[ "$(cat "$config")" == '[BitTorrent]
Session\InterfaceName=wg0
Session\Interface=wg0
Session\Port=6881
[Preferences]
General\Locale=en
[WebUI]
HTTPS\Enabled=true
LocalHostAuth=false' ]]
	[[ ! -e "${config%/*}/lockfile" && ! -e /config/qBittorrent/data/BT_backup/session.lock ]]
	called 'https://localhost:8080/api/v2/app/setPreferences' 2
}

@test "a config that doesn't name an interface is bound to the tunnel too" {
	setup_vpn
	mkdir -p "${config%/*}"
	printf '[Preferences]\nGeneral\\Locale=de' > "$config"
	loops 1
	watchdog
	[[ "$(cat "$config")" == '[Preferences]
General\Locale=de
[BitTorrent]
Session\InterfaceName=wg0
Session\Interface=wg0' ]]
	# with the VPN off there is no tunnel to bind it to
	printf '[Preferences]\nGeneral\\Locale=de\n' > "$config"
	watchdog VPN_ENABLED=no VPN_DEVICE_TYPE=
	[[ "$(cat "$config")" == $'[Preferences]\nGeneral\\Locale=de' ]]
}

@test "a port qBittorrent refuses is reported, and tried again" {
	setup_vpn
	rm -r "$STATE/curl"/*
	export -f reply
	loops 3 'reply random_port ""; reply listen_port ""'
	watchdog
	(( $(grep -cF "didn't accept 51413 as its incoming port" <<< "$output") == 1 ))
	# not sent the first time, as random_port was refused. Then once, and that did it
	called 'json={"random_port": false}' 2
	called 'json={"listen_port": 51413}' 1
	called 'qbittorrent-nox --webui-port' 1
	# refused only the port itself
	setup
	setup_vpn
	rm -r "$STATE/curl"/*
	reply random_port ''
	loops 2
	watchdog
	(( $(grep -cF "didn't accept 51413 as its incoming port" <<< "$output") == 2 ))
}

@test "a new forwarded port reaches the running qBittorrent" {
	setup_vpn
	loops 2 'echo 60000 > /tmp/getvpnport'
	watchdog
	has 'qBittorrent incoming port 51413 and VPN incoming port 60000 different'
	called '{"listen_port": 60000}' 1
	called 'qbittorrent-nox --webui-port' 1
}

@test "a new tunnel address is noticed" {
	setup_vpn
	loops 2 'echo 10.8.0.3 > /tmp/getvpnip'
	watchdog DEBUG=true
	has 'listening interface IP 10.8.0.2 and VPN provider IP 10.8.0.3 different'
	has 'qBittorrent IP is 10.8.0.3'
}

@test "a port that isn't known leaves qBittorrent's as it is" {
	setup_vpn
	: > /tmp/getvpnport
	loops 1
	watchdog
	called '{"listen_port": 6881}' 1
}

@test "the forwarded port is checked from outside every half hour" {
	setup_vpn
	loops 62
	watchdog
	# open neither time the sites were asked, as there is no answer
	called 'https://ifconfig.co/port/51413' 1
	[[ -e /tmp/portclosed ]]
}

@test "without a tunnel address qBittorrent isn't started" {
	setup_vpn
	: > /tmp/getvpnip
	loops 1
	watchdog
	has 'VPN IP not detected'
	not_called qbittorrent-nox
}

@test "ENABLE_QBITTORRENT=no never starts it" {
	setup_vpn
	loops 1
	watchdog ENABLE_QBITTORRENT=no DEBUG=true
	has 'VPN incoming port is 51413'
	lacks 'qBittorrent'
	watchdog ENABLE_QBITTORRENT=no VPN_ENABLED=no
	not_called qbittorrent-nox
}

@test "with the VPN off it starts without a port to set" {
	loops 1
	watchdog VPN_ENABLED=no VPN_PROV=
	called 'qbittorrent-nox --webui-port=8080' 1
	not_called curl
}

@test "it waits for the process and for the WebUI" {
	loops 1
	# up at the third look, and listening at the second
	stub pgrep '[ "$(grep -c "^pgrep" "$CALLS")" -ge 4 ]'
	stub netstat '[ "$(grep -c "^netstat" "$CALLS")" -ge 2 ] && echo "tcp6 0 0 :::8080 :::* LISTEN"'
	run env VPN_ENABLED=no ENABLE_QBITTORRENT=yes WEBUI_PORT=8080 DEBUG=true bash /home/nobody/watchdog.sh
	has '10 retries left'
	called 'sleep 1s' 2
	called 'sleep 0.1' 1
	has 'listening on port 8080'
}

@test "a qBittorrent that won't start is run once more to show why" {
	loops 1
	stub /usr/bin/qbittorrent-nox 'echo "cannot open shared object"; exit 127'
	watchdog VPN_ENABLED=no
	has 'too many retries'
	has 'cannot open shared object'
	called 'sleep 1s' 11
	exits 99
}
