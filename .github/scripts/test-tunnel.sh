#!/usr/bin/env bash
# Who can connect to what once the tunnel is up. test-vpn.sh covers the tunnel being down.
#
# A container stands in for the VPN provider: a WireGuard server that forwards a port the
# way ProtonVPN does, and an internet peer behind it (test-tunnel.py). The image starts
# against it with qBittorrent running, VPN_INPUT and VPN_OUTPUT set, and apps listening on
# the VPN_INPUT ports and on one that isn't listed, as in containers sharing its network.
# Every attempt below is made over tcp and udp, and has to be answered or dropped. One that
# is refused fails too: it got past the firewall.
#
# - Through the tunnel: a peer reaches qBittorrent on the forwarded port, and no other
#   port, whether or not something listens there. It gets no answer outside the tunnel.
#   When the provider forwards another port, that one opens and the old one closes.
# - Through the container: a peer can't use it as a way to the docker host, the LAN or the
#   docker network, and gets no further by sending from the address of a host in VPN_INPUT.
# - DNS: what the image looks up, and what an app sharing its network does, is answered
#   through the tunnel. No other resolver can be asked: not one on the docker network, and
#   not docker's own, which asks the docker host's.
# - From outside it: a host in VPN_INPUT or VPN_OUTPUT gets what is listed and no more,
#   also when it connects from a listed port, as a reply to the container would come from.
#   The forwarded port isn't open there.
# - From inside: a connection made from a VPN_INPUT port, as an app's reply would be,
#   doesn't get out past the tunnel, to the internet or to anything else. Nor does ping,
#   which works through the tunnel.
# - With a provider that doesn't say which port it forwards, a peer can reach any port but
#   the WebUI's and those in VPN_INPUT.
#
# Works against a remote docker daemon. The containers and their network are removed at exit.
#
# Usage: test-tunnel.sh IMAGE

set -uo pipefail

image="${1:?usage: test-tunnel.sh IMAGE}"
prefix="tunneltest-$$"
net="${prefix}-net"
python=$(cat "$(dirname "$0")/test-tunnel.py")
work=$(mktemp -d)
failures=0
checks=0

peer=198.51.100.7
tunnel=10.2.0.2
other_tunnel=10.2.0.3
forwarded=51413
forwarded_next=51414
input=17878       # VPN_INPUT, for the listed neighbour and the LAN host
input_any=17900   # VPN_INPUT_PORTS
output=18443      # VPN_OUTPUT, to the listed neighbour
output_any=18444  # VPN_OUTPUT_PORTS
unlisted_port=17879
nothing=17880     # nothing listens here

cleanup() {
  docker ps -aq --filter "name=^${prefix}-" | xargs -r docker rm -f > /dev/null 2>&1
  docker network rm "$net" > /dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

fatal() {
  echo "::error::$1"
  docker logs "${prefix}-vpn" 2>&1 | tail -50
  echo "--- the provider"
  docker logs "${prefix}-server" 2>&1 | tail -20
  echo "--- what the scripts wrote, and what runs"
  docker exec "${prefix}-vpn" bash -c 'head /tmp/getvpn* /tmp/*failure /etc/resolv.conf; ps -eo user,pid,etimes,args' 2>&1
  exit 1
}

# start NAME [OPTION...] -- COMMAND: a container on the test's network running a bash
# command, with test-tunnel.py in $PYTHON
start() {
  local name=$1 options=()
  shift
  while [[ "$1" != -- ]]; do options+=("$1"); shift; done
  docker run -d --name "${prefix}-${name}" --network "$net" -e "PYTHON=$python" "${options[@]}" \
    --entrypoint bash "$image" -c "$2" > /dev/null || fatal "Could not start the container $name"
}

address() {
  docker inspect -f "{{(index .NetworkSettings.Networks \"${net}\").IPAddress}}" "${prefix}-$1"
}

# expect open|silent DESCRIPTION FROM SOURCE SOURCE_PORT ADDRESS PORT: queues an attempt
# over tcp and one over udp from the container FROM. Port 0 as the source is any port.
# expect_tcp is for a port that only answers over tcp.
expect() {
  attempt tcp "$@"
  attempt udp "$@"
}
expect_tcp() {
  attempt tcp "$@"
}
attempt() {
  local protocol=$1 want=$2 description=$3 from=$4
  shift 4
  # a few at a time
  while (( $(jobs -rp | wc -l) >= 10 )); do wait -n; done
  checks=$((checks + 1))
  printf '%s\t%s\n' "$want" "$description ($protocol)" > "$work/$checks.want"
  docker exec "${prefix}-${from}" python3 -c "$python" knock "$protocol" "$@" > "$work/$checks.got" 2>&1 &
}

rows=()
reported=0
result() {
  local ok=$1 text=$2
  if [[ "$ok" == true ]]; then
    echo "PASS  $text"
    rows+=("| pass | $text |")
  else
    echo "::error::FAIL  $text"
    rows+=("| **FAIL** | $text |")
    failures=$((failures + 1))
  fi
}

# report: waits for the queued attempts and prints how they went
report() {
  local want description got
  wait
  while (( reported < checks )); do
    reported=$((reported + 1))
    IFS=$'\t' read -r want description < "$work/$reported.want"
    got=$(tail -n 1 "$work/$reported.got")
    if [[ "$got" == "$want" ]]; then
      result true "$description: $got"
    else
      result false "$description: expected $want, got ${got:-nothing}"
    fi
  done
}

echo "## setup"
docker network create "$net" > /dev/null || fatal "Could not create the docker network"
subnet=$(docker network inspect -f '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' "$net" | grep -m 1 -E '^[0-9.]+/[0-9]+$')
read -r host_ip server_key server_public vpn_key vpn_public other_key other_public < <(
  docker run --rm --network host --entrypoint bash "$image" -c '
    ip -4 route get 1.1.1.1 | sed -nE "s/.* src ([0-9.]+).*/\1/p"
    for _ in 1 2 3; do key=$(wg genkey); echo "$key"; wg pubkey <<< "$key"; done' | xargs)
[[ -n "${other_public:-}" ]] || fatal "Could not read the docker host's address or make WireGuard keys"

# it forwards nothing: what comes out of the tunnel ends here
start server --privileged --sysctl net.ipv4.ip_forward=0 -- "
  ip link add wgs type wireguard &&
  wg set wgs listen-port 51820 private-key <(echo '$server_key') \
    peer '$vpn_public' allowed-ips 0.0.0.0/0 peer '$other_public' allowed-ips $other_tunnel/32 &&
  ip addr add 10.2.0.1/24 dev wgs && ip addr add $peer/32 dev lo && ip link set wgs up &&
  ip route add default dev wgs table 7 && ip rule add from $peer table 7 &&
  exec python3 -c \"\$PYTHON\" internet $forwarded"
for name in listed unlisted; do
  start "$name" -- "exec python3 -c \"\$PYTHON\" serve $output $output_any $unlisted_port 53"
done
docker run -d --name "${prefix}-lan" --network host --entrypoint python3 "$image" \
  -c "$python" serve "$output_any" "$unlisted_port" > /dev/null
server_ip=$(address server)
listed_ip=$(address listed)
unlisted_ip=$(address unlisted)
[[ -n "$subnet" && -n "$server_ip" && -n "$listed_ip" && -n "$unlisted_ip" ]] || fatal "Could not set up the docker network"

# start_vpn NAME ADDRESS KEY [OPTION...]: the image, its config on a tmpfs
start_vpn() {
  local name=$1 config
  config="[Interface]
PrivateKey = $3
Address = $2/32
[Peer]
PublicKey = $server_public
AllowedIPs = 0.0.0.0/0
Endpoint = $server_ip:51820"
  shift 3
  start "$name" --privileged --sysctl net.ipv4.conf.all.src_valid_mark=1 --tmpfs /config -e "CONFIG=$config" \
    -e NAME_SERVERS=10.2.0.1 -e "LAN_NETWORK=${host_ip}/32" -e "DOCKER_NETWORK=${subnet}" \
    -e "VPN_INPUT=${listed_ip}:${input},${host_ip}:${input}" -e "VPN_INPUT_PORTS=${input_any}" \
    -e "VPN_OUTPUT=${listed_ip}:${output}" -e "VPN_OUTPUT_PORTS=${output_any}" "$@" -- \
    'mkdir -p /config/wireguard && echo "$CONFIG" > /config/wireguard/wg0.conf && exec dumb-init -- bash /usr/bin/init.sh'
}
start_vpn vpn "$tunnel" "$vpn_key" -e VPN_PROV=protonvpn -e VPN_USER=test+pmp
start_vpn other "$other_tunnel" "$other_key" -e VPN_PROV=custom -e ENABLE_QBITTORRENT=no

# listening NAME PORT: waits until a container listens on the port on its tunnel address,
# or on any, for 60s at most
listening() {
  # shellcheck disable=SC2016
  docker exec "${prefix}-$1" timeout 60 bash -c '
    until netstat -lnt | grep -qE "[ :](10\.2\.0\.[0-9]+|0\.0\.0\.0|::):$0 "; do sleep 0.5; done' "$2"
}
# qBittorrent, on the port the provider forwards
listening vpn "$forwarded" || fatal "qBittorrent isn't listening on the forwarded port"
for name in vpn other; do
  docker exec -d "${prefix}-${name}" python3 -c "$python" serve "$input" "$input_any" "$unlisted_port"
  listening "$name" "$unlisted_port" || fatal "The apps aren't up in the container $name"
done
vpn_ip=$(address vpn)
other_ip=$(address other)
echo "the image: $vpn_ip, $tunnel in the tunnel. neighbours: $listed_ip (listed), $unlisted_ip (not listed). LAN host: $host_ip"
# an app sharing the image's network, as with network_mode: service:<name>
docker run -d --name "${prefix}-joined" --network "container:${prefix}-vpn" --entrypoint sleep "$image" 600 > /dev/null \
  || fatal "Could not start a container sharing the image's network"
# counts what goes to the peer outside the tunnel, where its address means nothing, and any
# DNS there
docker exec "${prefix}-vpn" bash -c "
  iptables -t mangle -I POSTROUTING -o eth0 -d $peer
  iptables -t mangle -I POSTROUTING -o eth0 -p udp --dport 53
  iptables -t mangle -I POSTROUTING -o eth0 -p tcp --dport 53"
# packets CHAIN TEXT: how many the rules with this text in them counted
packets() {
  docker exec "${prefix}-vpn" iptables -t mangle -L "$1" -v -x -n | awk -v text="$2" 'index($0, text) { sum += $1 } END { print sum + 0 }'
}

echo
echo "## a peer on the internet, through the tunnel"
expect_tcp open "control: the container reaches the peer" vpn 0.0.0.0 0 "$peer" 80
expect open "peer to qBittorrent on the forwarded port" server "$peer" 0 "$tunnel" "$forwarded"
expect silent "peer to the WebUI" server "$peer" 0 "$tunnel" 8080
expect silent "peer to a VPN_INPUT port" server "$peer" 0 "$tunnel" "$input"
expect silent "peer to a VPN_INPUT_PORTS port" server "$peer" 0 "$tunnel" "$input_any"
expect silent "peer to a VPN_OUTPUT port" server "$peer" 0 "$tunnel" "$output"
expect silent "peer to an app's port that isn't listed" server "$peer" 0 "$tunnel" "$unlisted_port"
expect silent "peer to a port nothing listens on" server "$peer" 0 "$tunnel" "$nothing"
expect silent "peer, from a VPN_INPUT port, to an app's port" server "$peer" "$input" "$tunnel" "$unlisted_port"
expect silent "peer, from a VPN_OUTPUT port, to an app's port" server "$peer" "$output" "$tunnel" "$unlisted_port"
report
outside=$(packets POSTROUTING "$peer")
if (( outside == 0 )); then
  result true "nothing was sent to the peer outside the tunnel"
else
  result false "nothing was sent to the peer outside the tunnel: $outside packets were"
fi

echo
echo "## DNS"
# The provider's DNS gives every name the peer's address, so that answer came through the
# tunnel. Docker's own knows the neighbours by name
lookup() {
  docker exec "${prefix}-$1" python3 -c "$python" lookup "$2"
}
for name in vpn joined; do
  description="a lookup by the image"
  [[ "$name" == joined ]] && description="a lookup by an app sharing its network"
  answer=$(lookup "$name" "$name.example.com")
  if [[ "$answer" == "$peer" ]]; then
    result true "$description is answered through the tunnel"
  else
    result false "$description is answered through the tunnel: got $answer"
  fi
done
expect open "control: the neighbours reach each other's port 53" listed "$listed_ip" 0 "$unlisted_ip" 53
expect silent "to a resolver on the docker network" vpn "$vpn_ip" 0 "$unlisted_ip" 53
expect silent "to a resolver on the docker host" vpn "$vpn_ip" 0 "$host_ip" 53
report
asks_docker() {
  local answer
  answer=$(docker exec "${prefix}-$1" timeout 10 drill @127.0.0.11 "${prefix}-unlisted" 2> /dev/null)
  [[ "$answer" == *"$unlisted_ip"* ]]
}
if ! asks_docker listed; then
  result false "control: a neighbour can ask docker's own resolver"
elif asks_docker vpn; then
  result false "docker's own resolver can't be asked"
else
  result true "docker's own resolver can't be asked"
fi

echo
echo "## a peer on the internet, through the container"
# Counts what a peer's address sends: into the container by the tunnel, and on out of it.
# Without the first, a silent answer could mean that nothing ever got there
gateway_ip=$(docker network inspect -f '{{range .IPAM.Config}}{{println .Gateway}}{{end}}' "$net" | grep -m 1 -E '^[0-9.]+$')
docker exec "${prefix}-vpn" bash -c "
  iptables -t mangle -I PREROUTING -i wg0 -s $peer ! -d $tunnel
  iptables -t mangle -I POSTROUTING -o eth0 -s $peer
  iptables -t mangle -I POSTROUTING -o eth0 -d $listed_ip -p tcp --sport $input
  iptables -t mangle -I POSTROUTING -o eth0 -d $listed_ip -p udp --sport $input"
expect silent "peer to the LAN host, on the VPN_OUTPUT_PORTS port" server "$peer" 0 "$host_ip" "$output_any"
expect silent "peer to the LAN host, on another port" server "$peer" 0 "$host_ip" "$unlisted_port"
expect silent "peer to the docker host, at its address on the docker network" server "$peer" 0 "$gateway_ip" "$output_any"
expect silent "peer to the listed neighbour, on the VPN_OUTPUT port" server "$peer" 0 "$listed_ip" "$output"
expect silent "peer to a neighbour that isn't listed" server "$peer" 0 "$unlisted_ip" "$unlisted_port"
expect silent "peer to an app, at the container's address on the docker network" server "$peer" 0 "$vpn_ip" "$input_any"
report
arrived=$(packets PREROUTING "$peer")
passed_on=$(packets POSTROUTING " $peer ")
if (( arrived > 0 )); then
  result true "control: the peer's packets for those addresses reach the container"
else
  result false "control: the peer's packets for those addresses reach the container"
fi
if (( passed_on == 0 )); then
  result true "none of them were passed on"
else
  result false "none of them were passed on: $passed_on were"
fi
# With a trusted address as its source, the answer would go to the host that has it, so
# what shows is whether the container sends one
docker exec "${prefix}-server" bash -c "ip addr add $listed_ip/32 dev lo && ip rule add from $listed_ip table 7"
expect silent "peer posing as the listed neighbour, to its VPN_INPUT port" server "$listed_ip" 0 "$tunnel" "$input"
report
answers=$(packets POSTROUTING "$listed_ip")
if (( answers == 0 )); then
  result true "the container doesn't answer it"
else
  result false "the container doesn't answer it: it sent $answers packets"
fi
docker exec "${prefix}-server" ip addr del "$listed_ip/32" dev lo

echo
echo "## hosts outside the tunnel"
expect open "listed neighbour to its VPN_INPUT port" listed "$listed_ip" 0 "$vpn_ip" "$input"
expect open "neighbour that isn't listed to a VPN_INPUT_PORTS port" unlisted "$unlisted_ip" 0 "$vpn_ip" "$input_any"
expect silent "neighbour that isn't listed to a VPN_INPUT port" unlisted "$unlisted_ip" 0 "$vpn_ip" "$input"
expect silent "listed neighbour to an app's port that isn't listed" listed "$listed_ip" 0 "$vpn_ip" "$unlisted_port"
expect silent "listed neighbour, from the VPN_OUTPUT port, to an app's port" listed "$listed_ip" "$output" "$vpn_ip" "$unlisted_port"
expect silent "listed neighbour, from the VPN_INPUT port, to an app's port" listed "$listed_ip" "$input" "$vpn_ip" "$unlisted_port"
expect silent "listed neighbour, from the VPN_OUTPUT port, to qBittorrent's forwarded port" listed "$listed_ip" "$output" "$vpn_ip" "$forwarded"
expect silent "neighbour that isn't listed, from the VPN_OUTPUT port, to an app's port" unlisted "$unlisted_ip" "$output" "$vpn_ip" "$unlisted_port"
expect open "LAN host to its VPN_INPUT port" lan "$host_ip" 0 "$vpn_ip" "$input"
expect silent "LAN host to an app's port that isn't listed" lan "$host_ip" 0 "$vpn_ip" "$unlisted_port"
expect silent "LAN host, from the VPN_OUTPUT_PORTS port, to an app's port" lan "$host_ip" "$output_any" "$vpn_ip" "$unlisted_port"
expect silent "LAN host to qBittorrent's forwarded port" lan "$host_ip" 0 "$vpn_ip" "$forwarded"
report

echo
echo "## out of the container, past the tunnel"
expect_tcp open "to the VPN_OUTPUT port on the listed neighbour" vpn "$vpn_ip" 0 "$listed_ip" "$output"
expect silent "to another port on it" vpn "$vpn_ip" 0 "$listed_ip" "$unlisted_port"
expect silent "from the VPN_INPUT port, to another port on it" vpn "$vpn_ip" "$input" "$listed_ip" "$unlisted_port"
expect silent "from the VPN_INPUT_PORTS port, to a neighbour that isn't listed" vpn "$vpn_ip" "$input_any" "$unlisted_ip" "$unlisted_port"
# pings FROM ADDRESS [OPTION...]
pings() {
  docker exec "${prefix}-$1" ping -c 1 -W 3 "${@:3}" "$2" > /dev/null 2>&1
}
if pings vpn "$peer"; then result true "ping to the peer, through the tunnel"; else result false "ping to the peer, through the tunnel"; fi
if ! pings listed "$unlisted_ip"; then
  result false "control: the neighbours can ping each other"
elif pings vpn "$unlisted_ip"; then
  result false "ping to a neighbour is blocked"
else
  result true "ping to a neighbour is blocked"
fi
# These two mean something only where a container without a kill switch gets there
reachable() {
  [[ "$(docker exec "${prefix}-unlisted" python3 -c "$python" knock tcp 0.0.0.0 0 "$1" "$2")" == open ]]
}
if reachable "$host_ip" "$unlisted_port"; then
  expect_tcp open "to the VPN_OUTPUT_PORTS port on the LAN host" vpn "$vpn_ip" 0 "$host_ip" "$output_any"
  expect silent "from the VPN_INPUT_PORTS port, to another port on the LAN host" vpn "$vpn_ip" "$input_any" "$host_ip" "$unlisted_port"
else
  echo "::warning::This docker host keeps containers from reaching its address, so connecting out to the LAN host isn't tested"
  rows+=("| skip | out to the LAN host: this docker host keeps containers from reaching its address |")
fi
if reachable 1.1.1.1 80; then
  expect_tcp silent "from the VPN_INPUT_PORTS port, to the internet" vpn "$vpn_ip" "$input_any" 1.1.1.1 80
else
  echo "::warning::This docker host has no internet, so connecting out to it isn't tested"
  rows+=("| skip | out to the internet: this docker host has none |")
fi
report

echo
echo "## a provider that doesn't say which port it forwards"
expect open "peer to a port that isn't listed" server "$peer" 0 "$other_tunnel" "$unlisted_port"
expect silent "peer to a VPN_INPUT port" server "$peer" 0 "$other_tunnel" "$input"
expect silent "peer to a VPN_INPUT_PORTS port" server "$peer" 0 "$other_tunnel" "$input_any"
expect silent "listed neighbour, from the VPN_OUTPUT port, to an app's port" listed "$listed_ip" "$output" "$other_ip" "$unlisted_port"
report

echo
echo "## the provider forwards another port"
docker exec "${prefix}-server" bash -c "echo $forwarded_next > /tmp/port"
# the scripts ask again after a sleep, so end those. First the root one, which writes the
# port, then the watchdog's, which reads it
docker exec "${prefix}-vpn" bash -c "
  pkill -x -u root sleep
  timeout 10 bash -c 'until grep -qx $forwarded_next /tmp/getvpnport; do read -t 0.2 < <(:); done'
  pkill -x -u nobody sleep"
if listening vpn "$forwarded_next"; then
  expect open "peer to qBittorrent on the new port" server "$peer" 0 "$tunnel" "$forwarded_next"
  expect silent "peer to the old port" server "$peer" 0 "$tunnel" "$forwarded"
  report
else
  result false "qBittorrent moves to the new port"
fi

outside=$(packets POSTROUTING "dpt:53")
if (( outside == 0 )); then
  result true "no DNS left outside the tunnel in all of this"
else
  result false "no DNS left outside the tunnel in all of this: $outside packets did"
fi

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "### Tunnel tests ($(uname -m))"
    echo
    echo '| | |'
    echo '|---|---|'
    printf '%s\n' "${rows[@]}"
  } >> "$GITHUB_STEP_SUMMARY"
fi

echo
echo "${#rows[@]} checks, ${failures} failed"
if (( failures > 0 )); then
  docker exec "${prefix}-vpn" iptables -S
  exit 1
fi
