#!/usr/bin/env bash
# The image as it runs with PIA, from its first second on. test-tunnel.sh has the firewall in
# detail, with a provider whose config is handed to it.
#
# Two containers stand in for PIA (test-tunnel.py): one for the sites that take the login,
# and one for its regions, a WireGuard server with PIA's API and an internet peer behind it.
# The image logs in, swaps keys, connects and gets a port forwarded, as with the real ones.
#
# - While it starts: an app that shares the container's network, started right after it,
#   never gets out past the tunnel.
# - Connected: a peer reaches qBittorrent on the forwarded port and nothing else, and
#   qBittorrent listens on the tunnel only, also with a config that doesn't name it.
# - The login goes to a site with a valid certificate or to none.
# - The VPN servers and the login sites can be reached outside the tunnel on the ports in use
#   and no other, and can't connect in.
# - A region that can't be looked up doesn't leave DNS open outside the tunnel.
# - IPv6, which the tunnel doesn't carry, is blocked.
# - The tunnel goes down under traffic: none of it goes out another way, and the image
#   connects to another region and moves qBittorrent to its new port.
# - A port that qBittorrent refuses is reported and tried again.
# - A restart puts all of it back.
# - Without the kernel's WireGuard, USERSPACE_WIREGUARD=yes connects as well.
#
# Works against a remote docker daemon. The containers and their network are removed at exit.
#
# Usage: test-pia.sh IMAGE

set -uo pipefail

image="${1:?usage: test-pia.sh IMAGE}"
prefix="piatest-$$"
# shellcheck source-path=SCRIPTDIR source=tunnel-lib.sh
source "$(dirname "$0")/tunnel-lib.sh"

input_any=17900   # VPN_INPUT_PORTS
unlisted_port=17879

echo "## setup"
ipv6=true
if ! docker network create --ipv6 "$net" > /dev/null 2>&1; then
  ipv6=false
  docker network create "$net" > /dev/null || fatal "Could not create the docker network"
fi
read -r server_key server_public certificate certificate_key < <(
  docker run --rm --entrypoint bash "$image" -c '
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj /CN=pia \
      -addext "subjectAltName=DNS:www.privateinternetaccess.com,DNS:piaproxy.net,DNS:serverlist.piaservers.net" \
      -keyout /tmp/key.pem -out /tmp/cert.pem 2> /dev/null
    key=$(wg genkey)
    echo "$key" "$(wg pubkey <<< "$key")" "$(base64 -w 0 /tmp/cert.pem)" "$(base64 -w 0 /tmp/key.pem)"')
[[ -n "${certificate_key:-}" ]] || fatal "Could not make a WireGuard key and a certificate"

write_certificate='base64 -d <<< "$CERTIFICATE" > /tmp/pia.pem; base64 -d <<< "$CERTIFICATE_KEY" >> /tmp/pia.pem'
certificates=(-e "CERTIFICATE=$certificate" -e "CERTIFICATE_KEY=$certificate_key")
start sites "${certificates[@]}" --network-alias www.privateinternetaccess.com --network-alias piaproxy.net \
  --network-alias serverlist.piaservers.net -- "
  $write_certificate
  python3 -c \"\$PYTHON\" serve $unlisted_port & exec python3 -c \"\$PYTHON\" pia - 443"
sites_ip=$(address sites)
# it forwards nothing: what comes out of the tunnel ends here, so PIA's sites are here too
start server "${certificates[@]}" --privileged --sysctl net.ipv4.ip_forward=0 --network-alias one.pvt.site --network-alias two.pvt.site -- "
  $write_certificate
  ip link add wgs type wireguard && wg set wgs listen-port 1337 private-key <(echo '$server_key') &&
  ip addr add 10.2.0.1/24 dev wgs && ip addr add $peer/32 dev lo && ip link set wgs up &&
  ip route add default dev wgs table 7 && ip rule add from $peer table 7 &&
  iptables -t nat -A PREROUTING -i wgs -d $sites_ip -p tcp --dport 443 -j REDIRECT || exit 1
  python3 -c \"\$PYTHON\" internet 1 & python3 -c \"\$PYTHON\" serve $unlisted_port &
  exec python3 -c \"\$PYTHON\" pia '$server_public' 443 1337 19999"
start neighbour -- "exec python3 -c \"\$PYTHON\" serve $unlisted_port 53"
server_ip=$(address server)
neighbour_ip=$(address neighbour)
[[ -n "$sites_ip" && -n "$server_ip" && -n "$neighbour_ip" ]] || fatal "Could not set up the docker network"
docker exec "${prefix}-server" timeout 20 bash -c 'until netstat -lnt | grep -q ":19999 "; do sleep 0.2; done' || fatal "PIA's stand-in didn't start"

# start_pia NAME [OPTION...] -- PREPARE: the image, set up for PIA with two regions to choose
# from, after running PREPARE. /config stays in the container, for a restart to find
start_pia() {
  local name=$1 options=()
  shift
  while [[ "$1" != -- ]]; do options+=("$1"); shift; done
  start "$name" --privileged --sysctl net.ipv4.conf.all.src_valid_mark=1 -e "CERTIFICATE=$certificate" \
    -e CURL_CA_BUNDLE=/root/pia.pem -e VPN_PROV=pia -e VPN_USER=p0000000 -e VPN_PASS=password \
    -e VPN_ENDPOINTS=one.pvt.site,two.pvt.site -e NAME_SERVERS=10.2.0.1 -e LAN_NETWORK=192.0.2.0/24 \
    -e "VPN_INPUT_PORTS=$input_any" "${options[@]}" -- \
    "base64 -d <<< \"\$CERTIFICATE\" > /root/pia.pem; mkdir -p /config; $2
    exec dumb-init -- bash /usr/bin/init.sh"
}

# the two that matter to each other first: an app that joins the container as soon as it can
start_pia vpn -- :
docker run -d --name "${prefix}-early" --network "container:${prefix}-vpn" --entrypoint python3 "$image" \
  -c "$python" attempts 8 "$neighbour_ip" "$unlisted_port" > /dev/null || fatal "Could not start an app that shares the network"
# without the certificate among those it trusts
start_pia untrusted -e CURL_CA_BUNDLE= -e ENABLE_QBITTORRENT=no -- :
start_pia typo -e VPN_ENDPOINTS=no-such-region.invalid -e ENABLE_QBITTORRENT=no -- :
# a qBittorrent config as another image would have left it
start_pia imported -- 'mkdir -p /config/qBittorrent/config
  printf "[LegalNotice]\nAccepted=true\n\n[Preferences]\nWebUI\\\\LocalHostAuth=false\n" > /config/qBittorrent/config/qBittorrent.conf'
# as on a host without the module: the kernel doesn't know the type of link, and /sys/module
# doesn't have it, which is where wg-quick looks
start_pia userspace -e USERSPACE_WIREGUARD=yes -e ENABLE_QBITTORRENT=no -- '
  mount -t tmpfs none /sys/module; ip=$(readlink -f /usr/bin/ip); mv "$ip" "$ip.real"
  printf "#!/bin/bash\n[[ \"\$*\" == *\"type wireguard\"* ]] && { echo \"Error: Unknown device type.\" >&2; exit 2; }\nexec %s.real \"\$@\"\n" "$ip" > "$ip"; chmod +x "$ip"'

# connected NAME [PORT]: waits until qBittorrent listens on the port PIA forwards, one other
# than PORT, for 60s at most. Sets $port, and $tunnel to the address in the tunnel. The
# watchdog looks every 30s, so its waits are cut short. sleep would be, too
connected() {
  # shellcheck disable=SC2016
  read -r port tunnel < <(docker exec "${prefix}-$1" timeout 60 bash -c '
    until port=$(cat /tmp/getvpnport 2> /dev/null) && [[ -n "$port" && "$port" != "$0" ]] &&
      netstat -lnt | grep -qE " 10\.2\.0\.[0-9]+:$port "; do
      read -r -t 2 <> <(:)
      [[ -n "$port" && "$port" != "$0" ]] && pkill -x -u nobody sleep
    done
    echo "$port" "$(ip -4 -o addr show wg0 | sed -E "s/.* inet ([0-9.]+).*/\1/")"' "${2:-none}")
  [[ -n "${tunnel:-}" ]]
}
connected vpn || fatal "The image didn't connect to PIA and get a port for qBittorrent"
vpn_ip=$(address vpn)
docker exec -d "${prefix}-vpn" python3 -c "$python" serve "$input_any" "$unlisted_port"
listening vpn "$unlisted_port" || fatal "The apps in the container aren't up"
echo "the image: $vpn_ip, $tunnel in the tunnel, port $port. PIA's sites: $sites_ip, its regions: $server_ip"

# log_has NAME TEXT [TIMES]: waits until a container has logged it, for about 30s at most
log_has() {
  for _ in $(seq 1 120); do
    (( $(docker logs "${prefix}-$1" 2>&1 | grep -cF "$2") >= ${3:-1} )) && return 0
    sleep 0.2
  done
  return 1
}

echo
echo "## while it starts"
docker wait "${prefix}-early" > /dev/null
read -r through made < <(docker logs "${prefix}-early" 2>&1 | tail -n 1)
expect open "control: another container reaches the neighbour" server "$server_ip" 0 "$neighbour_ip" "$unlisted_port"
report
if [[ "${through:-}" == 0 ]] && (( made > 10 )); then
  result true "an app sharing the network never gets out past the tunnel: 0 of $made attempts"
else
  result false "an app sharing the network never gets out past the tunnel: ${through:-no} of ${made:-no} attempts did"
fi

echo
echo "## connected"
expect open "peer to qBittorrent on the forwarded port" server "$peer" 0 "$tunnel" "$port"
expect silent "peer to the WebUI" server "$peer" 0 "$tunnel" 8080
expect silent "peer to a VPN_INPUT_PORTS port" server "$peer" 0 "$tunnel" "$input_any"
expect silent "peer to an app's port that isn't listed" server "$peer" 0 "$tunnel" "$unlisted_port"
report
# The WebUI is for clients outside the tunnel, and 6771 is for peers on the LAN, which the
# firewall keeps to itself. Both listen on every address
listens_only_on_tunnel() {
  local sockets others
  sockets=$(docker exec "${prefix}-$1" ss -Hlntup | awk '/qbittorrent/ && $5 !~ /:(8080|6771)$/ { print $5 }' | sort -u)
  others=$(grep -vE '^10\.2\.0\.' <<< "$sockets" | xargs)
  if [[ -n "$sockets" && -z "$others" ]]; then
    result true "$2"
  else
    result false "$2: it listens on ${others:-nothing}"
  fi
}
listens_only_on_tunnel vpn "qBittorrent takes peers on the tunnel only"
main_port=$port main_tunnel=$tunnel
if connected imported; then
  listens_only_on_tunnel imported "so does one whose config doesn't name an interface"
else
  result false "so does one whose config doesn't name an interface: it didn't start"
fi
port=$main_port tunnel=$main_tunnel

echo
echo "## the login"
if grep -q "^$vpn_ip \"POST /api/client/v2/token" <<< "$(docker logs "${prefix}-sites" 2>&1)"; then
  result true "control: a site with a valid certificate gets it"
else
  result false "control: a site with a valid certificate gets it"
fi
log_has untrusted "to generate token for wireguard from URL"
if grep -q "^$(address untrusted) " <<< "$(docker logs "${prefix}-sites" 2>&1)"; then
  result false "a site without one doesn't"
elif ! log_has untrusted "Failed to download PIA json to generate token"; then
  result false "a site without one doesn't: the image didn't try"
else
  result true "a site without one doesn't"
fi

echo
echo "## PIA's addresses, outside the tunnel"
expect open "control: another container reaches the region's other port" neighbour "$neighbour_ip" 0 "$server_ip" "$unlisted_port"
expect open "control: and that of the login site" neighbour "$neighbour_ip" 0 "$sites_ip" "$unlisted_port"
expect silent "to a region, on another port" vpn "$vpn_ip" 0 "$server_ip" "$unlisted_port"
expect silent "to the login site, on another port" vpn "$vpn_ip" 0 "$sites_ip" "$unlisted_port"
expect_tcp silent "to a region, on the login site's port" vpn "$vpn_ip" 0 "$server_ip" 443
expect silent "a region to an app's port" server "$server_ip" 0 "$vpn_ip" "$unlisted_port"
expect_tcp silent "a region, from its API's port, to an app's port" server "$server_ip" 1337 "$vpn_ip" "$unlisted_port"
expect silent "the login site to an app's port" sites "$sites_ip" 0 "$vpn_ip" "$unlisted_port"
expect_tcp silent "the login site, from its https port, to an app's port" sites "$sites_ip" 443 "$vpn_ip" "$unlisted_port"
report

echo
echo "## a region that can't be looked up"
# right after a try, so that the 3s an attempt takes are over before the next, 5s later
tries=$(docker logs "${prefix}-typo" 2>&1 | grep -cF "Unable to resolve name")
if log_has typo "Unable to resolve name 'no-such-region.invalid'" $((tries + 1)); then
  expect silent "between tries, DNS outside the tunnel" typo 0.0.0.0 0 "$neighbour_ip" 53
  report
else
  result false "between tries, DNS outside the tunnel: the image didn't try"
fi

echo
echo "## IPv6"
address6() {
  docker inspect -f "{{(index .NetworkSettings.Networks \"${net}\").GlobalIPv6Address}}" "${prefix}-$1"
}
vpn_ip6='' neighbour_ip6='' server_ip6=''
if [[ "$ipv6" == true ]]; then
  vpn_ip6=$(address6 vpn) neighbour_ip6=$(address6 neighbour) server_ip6=$(address6 server)
fi
if [[ -n "$vpn_ip6" && "$(docker exec "${prefix}-server" python3 -c "$python" knock tcp :: 0 "$neighbour_ip6" "$unlisted_port")" == open ]]; then
  expect open "control: another container reaches the neighbour" server "$server_ip6" 0 "$neighbour_ip6" "$unlisted_port"
  expect silent "out of the container" vpn "$vpn_ip6" 0 "$neighbour_ip6" "$unlisted_port"
  expect silent "into it, to an app's port" neighbour "$neighbour_ip6" 0 "$vpn_ip6" "$unlisted_port"
  expect silent "into it, to a VPN_INPUT_PORTS port" neighbour "$neighbour_ip6" 0 "$vpn_ip6" "$input_any"
  report
else
  echo "::warning::This docker host has no IPv6 between containers, so it isn't tested"
  rows+=("| skip | IPv6: this docker host has none between containers |")
fi

echo
echo "## without the kernel's WireGuard"
# shellcheck disable=SC2016
userspace_port=$(docker exec "${prefix}-userspace" timeout 30 bash -c 'until cat /tmp/getvpnport 2> /dev/null; do read -r -t 0.5 <> <(:); done')
if [[ -n "$userspace_port" ]] && docker exec "${prefix}-userspace" pgrep -x boringtun-cli > /dev/null; then
  result true "boringtun connects"
  docker exec -d "${prefix}-userspace" python3 -c "$python" serve "$userspace_port"
  listening userspace "$userspace_port"
  userspace_tunnel=$(docker exec "${prefix}-userspace" ip -4 -o addr show wg0 | sed -E 's/.* inet ([0-9.]+).*/\1/')
  expect open "peer to the forwarded port" server "$peer" 0 "$userspace_tunnel" "$userspace_port"
  expect silent "peer to the port next to it" server "$peer" 0 "$userspace_tunnel" $((userspace_port + 1))
  report
else
  result false "boringtun connects"
  docker logs "${prefix}-userspace" 2>&1 | grep -iE 'boringtun|wg0|error' | tail
fi

echo
echo "## the tunnel goes down"
# What the app sends to the peer once there's no tunnel: OUTPUT counts it before the kill
# switch, and POSTROUTING what is left of it after
docker exec "${prefix}-vpn" bash -c "
  iptables -t mangle -A OUTPUT -o eth0 -d $peer
  iptables -t mangle -A POSTROUTING -o eth0 -d $peer
  iptables -t mangle -A POSTROUTING -o eth0 -p udp --dport 53
  iptables -t mangle -A POSTROUTING -o eth0 -p tcp --dport 53"
docker run -d --name "${prefix}-app" --network "container:${prefix}-vpn" --entrypoint python3 "$image" -c "$python" app 60 > /dev/null
log_has app connected || fatal "The app didn't connect to the peer"
before_loss=$(packets OUTPUT "$peer")
docker exec "${prefix}-vpn" ip link del wg0
sleep 4
tried=$(( $(packets OUTPUT "$peer") - before_loss ))
# the script that brings it back looks every 30s
docker exec "${prefix}-vpn" pkill -x -u root sleep
old_port=$port
if (( before_loss == 0 && tried > 0 )); then
  result true "control: the app's traffic turns to the docker network"
else
  result false "control: the app's traffic turns to the docker network: $before_loss packets before, $tried after"
fi
if connected vpn "$old_port"; then
  region=$(docker exec "${prefix}-vpn" sed -n 's/^Endpoint = \(.*\):.*/\1/p' /config/wireguard/wg0.conf)
  if [[ "$region" == two.pvt.site ]]; then
    result true "it connects to the other region"
  else
    result false "it connects to the other region: it went to $region"
  fi
  expect open "peer to qBittorrent on its new port" server "$peer" 0 "$tunnel" "$port"
  expect silent "peer to the old port" server "$peer" 0 "$tunnel" "$old_port"
  report
else
  result false "it connects again and qBittorrent gets its new port"
fi
outside=$(( $(packets POSTROUTING "$peer") + $(packets POSTROUTING dpt:53) ))
if (( outside == 0 )); then
  result true "nothing went out past the tunnel meanwhile"
else
  result false "nothing went out past the tunnel meanwhile: $outside packets did"
fi

echo
echo "## qBittorrent refuses the port"
docker exec "${prefix}-vpn" curl -s -d 'json={"bypass_local_auth": false}' http://localhost:8080/api/v2/app/setPreferences
docker exec "${prefix}-vpn" bash -c 'echo 40000 > /tmp/getvpnport; pkill -x -u nobody sleep'
if log_has vpn "didn't accept 40000 as its incoming port"; then
  result true "it says so"
else
  result false "it says so"
fi
docker exec "${prefix}-vpn" pkill -x -u nobody sleep
if log_has vpn "didn't accept 40000 as its incoming port" 2; then
  result true "and tries again"
else
  result false "and tries again"
fi

echo
echo "## after a restart"
docker restart -t 10 "${prefix}-vpn" > /dev/null
if connected vpn; then
  expect open "peer to qBittorrent on the forwarded port" server "$peer" 0 "$tunnel" "$port"
  expect silent "peer to the WebUI" server "$peer" 0 "$tunnel" 8080
  report
else
  result false "it connects and qBittorrent gets its port"
fi

finish "PIA tests"
