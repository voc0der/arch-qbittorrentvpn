#!/usr/bin/env bash
# Start and leak tests for the image with the VPN on.
#
# Each test starts the image with a WireGuard config for a server that never answers
# (192.0.2.10, a documentation address), so the tunnel never carries anything. That is the
# state the kill switch is for: nothing may leave or come in outside the tunnel except what
# LAN_NETWORK, VPN_INPUT and VPN_OUTPUT allow.
#
# - Start: the container comes up with the VPN on, with DROP policies, and stays up. A
#   VPN_INPUT address on a docker network starts with DOCKER_NETWORK and stops without it,
#   as does an address outside LAN_NETWORK.
# - Leaks: from inside, the internet can't be reached over HTTP, ping or DNS, neither by the
#   tunnel's route nor straight out of eth0. The same requests from a container with the
#   VPN off must succeed, or the runner has no internet and the blocks prove nothing.
# - VPN_INPUT and VPN_OUTPUT: the docker host stands in for a LAN host, LAN_NETWORK being
#   its address. It can reach the VPN_INPUT port and not another, and the container can
#   reach the VPN_OUTPUT port on it and not another.
# - The container's own docker network gets no more than a LAN host does. Of two
#   neighbours on it, the one VPN_INPUT and VPN_OUTPUT name can reach the VPN_INPUT port
#   and no other, and the container can reach the VPN_OUTPUT port on it and no other. The
#   neighbour they don't name can't reach the container and can't be reached.
# - KILLSWITCH_SETTING: unset, the container is strict as above, and so is one set to
#   Strict; a value that's neither strict nor lax stops it at boot. A container set to lax
#   lets the unnamed neighbour in on any port and reaches any port on it, as binhex's image
#   did, while the internet and the LAN stay blocked.
#
# Whatever runs on the docker host runs in a container with --network host, so this works
# against a remote docker daemon too. The container and its neighbours are on a docker
# network made for the run. Every container and the network are removed at exit.
#
# Usage: test-vpn.sh IMAGE

set -uo pipefail

image="${1:?usage: test-vpn.sh IMAGE}"
prefix="vpntest-$$"
failures=0
results=()

# high ports, clear of anything else on the host
lan_open=18443
lan_closed=19000
input_open=17878
input_closed=17879

# a WireGuard config for a server that never answers
wireguard_config='[Interface]
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
Address = 10.2.0.2/32
[Peer]
PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA=
AllowedIPs = 0.0.0.0/0
Endpoint = 192.0.2.10:51820
'

net="${prefix}-net"

cleanup() {
  local id
  for id in $(docker ps -aq --filter "name=^${prefix}-"); do
    docker rm -f "$id" > /dev/null 2>&1 || true
  done
  docker network rm "$net" > /dev/null 2>&1 || true
}
trap cleanup EXIT

pass() {
  echo "PASS  $1"
  results+=("| pass | $1 |")
}

fail() {
  echo "::error::FAIL  $1"
  results+=("| **FAIL** | $1 |")
  failures=$((failures + 1))
}

# expect_ok DESCRIPTION COMMAND...: passes if the command succeeds
expect_ok() {
  local description=$1
  shift
  if "$@" > /dev/null 2>&1; then pass "$description"; else fail "$description"; fi
}

# expect_blocked DESCRIPTION COMMAND...: passes if the command fails
expect_blocked() {
  local description=$1
  shift
  if "$@" > /dev/null 2>&1; then fail "$description"; else pass "$description"; fi
}

# The docker run arguments for the image with the VPN on and the config above. The config
# goes onto a tmpfs /config from inside the container, so nothing is mounted from here.
vpn_args() {
  local name="${prefix}-$1"
  shift
  vpn=(--rm --name "$name" --privileged --sysctl net.ipv4.conf.all.src_valid_mark=1
    --tmpfs /config -e VPN_ENABLED=yes -e VPN_PROV=custom -e ENABLE_QBITTORRENT=no
    -e "TEST_WIREGUARD_CONFIG=${wireguard_config}" "$@"
    --entrypoint /bin/bash "$image" -c
    'mkdir -p /config/wireguard && printf "%s" "$TEST_WIREGUARD_CONFIG" > /config/wireguard/wg0.conf && exec /usr/bin/dumb-init -- /bin/bash /usr/bin/init.sh')
}

# start_vpn NAME [OPTION...]: starts it in the background and waits until iptable.sh has
# set the rules. Returns 1 if it stops or takes longer than 90s.
start_vpn() {
  local name="${prefix}-$1"
  vpn_args "$@"
  docker run -d "${vpn[@]}" > /dev/null || return 1
  for _ in $(seq 1 90); do
    if docker exec "$name" test -s /tmp/getiptables 2> /dev/null; then
      return 0
    fi
    # --rm removes it as soon as it stops
    docker inspect "$name" > /dev/null 2>&1 || return 1
    sleep 1
  done
  return 1
}

# boot_output NAME [OPTION...]: runs it in the foreground for at most 90s and prints what
# it logged, for configs that have to stop it at boot. Returns its exit code.
boot_output() {
  vpn_args "$@"
  timeout 90 docker run "${vpn[@]}" 2>&1
}

# on_host COMMAND [ARG...]: runs a command from the image on the docker host's network
on_host() {
  docker run --rm --network host --entrypoint "$1" "$image" "${@:2}"
}

# curl_ok URL [OPTION...] from wherever it's run: quiet, 5s at most
curl_args=(curl --silent --show-error --output /dev/null --max-time 5)

echo "## setup"
host_ip=$(on_host ip -4 route get 1.1.1.1 | sed -nE 's/.* src ([0-9.]+).*/\1/p')
if [[ -z "$host_ip" ]]; then
  echo "::error::Could not find the docker host's address"
  exit 1
fi
echo "docker host: $host_ip"

# the docker host's stand-in LAN services, one VPN_OUTPUT allows and one it doesn't
for port in "$lan_open" "$lan_closed"; do
  docker run -d --rm --name "${prefix}-lan-${port}" --network host --entrypoint python3 "$image" \
    -m http.server "$port" --bind "$host_ip" > /dev/null
done

# the container's docker network, docker choosing the subnet, and two neighbours on it
# serving the same ports as the LAN host: one VPN_INPUT and VPN_OUTPUT name, one they don't
if ! docker network create "$net" > /dev/null; then
  echo "::error::Could not create the docker network $net"
  exit 1
fi
docker_subnet=$(docker network inspect -f '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' "$net" | grep -m 1 -E '^[0-9.]+/[0-9]+$')
listed="${prefix}-listed"
unlisted="${prefix}-unlisted"
for neighbour in "$listed" "$unlisted"; do
  docker run -d --rm --name "$neighbour" --network "$net" --entrypoint bash "$image" \
    -c "python3 -m http.server ${lan_open} & exec python3 -m http.server ${lan_closed}" > /dev/null
done
ip_on_net() {
  docker inspect -f "{{(index .NetworkSettings.Networks \"${net}\").IPAddress}}" "$1"
}
listed_ip=$(ip_on_net "$listed")
unlisted_ip=$(ip_on_net "$unlisted")
if [[ -z "$docker_subnet" || -z "$listed_ip" || -z "$unlisted_ip" ]]; then
  echo "::error::Could not set up the docker network: subnet '${docker_subnet}', neighbours '${listed_ip}' and '${unlisted_ip}'"
  exit 1
fi
echo "docker network: $docker_subnet, neighbours $listed_ip (listed) and $unlisted_ip (not listed)"

echo
echo "## start"
main="${prefix}-main"
if start_vpn main --network "$net" -e "LAN_NETWORK=${host_ip}/32" -e "DOCKER_NETWORK=${docker_subnet}" \
  -e "VPN_INPUT=${host_ip}:${input_open},${listed_ip}:${input_open}" \
  -e "VPN_OUTPUT=${host_ip}:${lan_open},${listed_ip}:${lan_open}"; then
  pass "starts with the VPN on and sets its rules"
else
  fail "starts with the VPN on and sets its rules"
  docker logs "$main" 2>&1 | tail -40 || true
  echo "::error::The container did not start, so nothing else can be tested"
  exit 1
fi

container_ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$main")
docker_cidr=$(docker exec "$main" ip -4 -o addr show eth0 | awk '{print $4}')
echo "container: $container_ip on $docker_cidr"
# a LAN host is one LAN_NETWORK routes through the gateway, so it can't be on this network
if docker exec "$main" bash -c "source tools.sh; ipv4_network_contains '$docker_cidr' '$host_ip'"; then
  echo "::error::The docker host's address $host_ip is inside the container's network $docker_cidr, so it can't stand in for a LAN host"
  exit 1
fi

expect_ok "IPv4 policies are DROP" \
  bash -c "docker exec '$main' iptables -S | grep -qx -- '-P INPUT DROP' && docker exec '$main' iptables -S | grep -qx -- '-P FORWARD DROP' && docker exec '$main' iptables -S | grep -qx -- '-P OUTPUT DROP'"
if docker exec "$main" ip6tables -S > /dev/null 2>&1; then
  expect_ok "IPv6 policies are DROP" \
    bash -c "docker exec '$main' ip6tables -S | grep -qx -- '-P INPUT DROP' && docker exec '$main' ip6tables -S | grep -qx -- '-P OUTPUT DROP'"
else
  echo "SKIP  IPv6 policies: no ip6tables on this host"
fi

# network_is NAME open|closed: succeeds if its rules let its own docker network through
# whole (open), as KILLSWITCH_SETTING=lax does, or don't (closed). Fails if they can't be
# read, so a container that's gone doesn't pass as closed.
network_is() {
  local rules state=closed
  rules=$(docker exec "${prefix}-$1" iptables -S) || return 1
  if grep -qE -- '^-A (INPUT|OUTPUT) -s ([0-9./]+) -d \2 -j ACCEPT$' <<< "$rules"; then
    state=open
  fi
  [[ "$state" == "$2" ]]
}
expect_ok "KILLSWITCH_SETTING not set: it says it's strict" \
  bash -c "docker logs '$main' 2>&1 | grep -q \"KILLSWITCH_SETTING not defined (via -e KILLSWITCH_SETTING), defaulting to 'strict'\""
expect_ok "KILLSWITCH_SETTING not set: no rule lets the docker network through" network_is main closed

out=$(boot_output badsetting -e "LAN_NETWORK=${host_ip}/32" -e "KILLSWITCH_SETTING=open")
status=$?
if (( status != 0 )) && grep -q "KILLSWITCH_SETTING defined as 'open', it has to be 'strict' or 'lax'" <<< "$out"; then
  pass "a KILLSWITCH_SETTING that's neither strict nor lax stops it at boot"
else
  fail "a KILLSWITCH_SETTING that's neither strict nor lax stops it at boot (exit $status)"
fi

out=$(boot_output outside -e "LAN_NETWORK=${host_ip}/32" -e "VPN_OUTPUT=192.0.2.99:443")
status=$?
if (( status != 0 )) && grep -q "VPN_OUTPUT entry '192.0.2.99:443' is outside LAN_NETWORK" <<< "$out"; then
  pass "an address outside LAN_NETWORK stops it at boot"
else
  fail "an address outside LAN_NETWORK stops it at boot (exit $status)"
fi

out=$(boot_output nodockernet -e "LAN_NETWORK=${host_ip}/32" -e "VPN_INPUT=172.31.12.102:8096")
status=$?
if (( status != 0 )) && grep -q "VPN_INPUT entry '172.31.12.102:8096' is outside LAN_NETWORK" <<< "$out"; then
  pass "a docker address in VPN_INPUT without DOCKER_NETWORK stops it at boot"
else
  fail "a docker address in VPN_INPUT without DOCKER_NETWORK stops it at boot (exit $status)"
fi

# this one also sets KILLSWITCH_SETTING=Strict, which has to read as strict
if start_vpn dockernet -e "LAN_NETWORK=${host_ip}/32" -e "VPN_INPUT=172.31.12.102:8096" -e "DOCKER_NETWORK=172.31.0.0/16" -e "KILLSWITCH_SETTING=Strict"; then
  expect_ok "with DOCKER_NETWORK it starts, allowing just that address in" \
    bash -c "docker exec '${prefix}-dockernet' iptables -S | grep -q -- '-A INPUT -s 172.31.12.102/32 -i eth0 -p tcp -m tcp --dport 8096 -j ACCEPT'"
  expect_ok "KILLSWITCH_SETTING=Strict: it says it's strict" \
    bash -c "docker logs '${prefix}-dockernet' 2>&1 | grep -q \"KILLSWITCH_SETTING defined as 'strict'\""
  expect_ok "KILLSWITCH_SETTING=Strict: no rule lets the docker network through" network_is dockernet closed
else
  fail "with DOCKER_NETWORK it starts, allowing just that address in"
fi

echo
echo "## leaks"
# The same requests with the VPN off show the runner can make them at all. Without HTTP
# the leak tests prove nothing; a network that blocks outside DNS by itself only makes the
# DNS ones pointless, so those are skipped.
expect_ok "control: with the VPN off, HTTP to 1.1.1.1 works" \
  docker run --rm --entrypoint curl "$image" --silent --output /dev/null --max-time 5 http://1.1.1.1/
expect_blocked "no HTTP to the internet by the tunnel's route" \
  docker exec "$main" "${curl_args[@]}" http://1.1.1.1/
expect_blocked "no HTTP to the internet straight out of eth0" \
  docker exec "$main" "${curl_args[@]}" --interface eth0 http://1.1.1.1/

if docker run --rm --entrypoint ping "$image" -c 1 -W 5 1.1.1.1 > /dev/null 2>&1; then
  pass "control: with the VPN off, ping to 1.1.1.1 works"
  expect_blocked "no ping to the internet by the tunnel's route" \
    docker exec "$main" ping -c 1 -W 5 1.1.1.1
  expect_blocked "no ping to the internet straight out of eth0" \
    docker exec "$main" ping -c 1 -W 5 -I eth0 1.1.1.1
else
  echo "::warning::This network blocks ping to 1.1.1.1 even with the VPN off, so the ping leak tests are skipped"
  results+=("| skip | ping leak tests: this network blocks ping to 1.1.1.1 by itself |")
fi

if docker run --rm --entrypoint drill "$image" @1.1.1.1 example.com > /dev/null 2>&1; then
  pass "control: with the VPN off, DNS to 1.1.1.1 works"
  expect_blocked "no DNS to the internet by the tunnel's route" \
    docker exec "$main" timeout 15 drill @1.1.1.1 example.com
  expect_blocked "no DNS to the internet from eth0's address" \
    docker exec "$main" timeout 15 drill -I "$container_ip" @1.1.1.1 example.com
else
  echo "::warning::This network blocks DNS to 1.1.1.1 even with the VPN off, so the DNS leak tests are skipped"
  results+=("| skip | DNS leak tests: this network blocks DNS to 1.1.1.1 by itself |")
fi

echo
echo "## VPN_INPUT and VPN_OUTPUT"
# the stand-in LAN services answer the host itself
expect_ok "control: the LAN host's ports ${lan_open} and ${lan_closed} are up" \
  bash -c "docker run --rm --network host --entrypoint curl '$image' --silent --output /dev/null --max-time 5 http://${host_ip}:${lan_open}/ && docker run --rm --network host --entrypoint curl '$image' --silent --output /dev/null --max-time 5 http://${host_ip}:${lan_closed}/"
# Some docker hosts firewall containers off from the host's own address. Then neither
# VPN_OUTPUT test means anything, so both are skipped.
host_reachable=false
if docker run --rm --entrypoint curl "$image" --silent --output /dev/null --max-time 5 "http://${host_ip}:${lan_closed}/" > /dev/null 2>&1; then
  host_reachable=true
  pass "control: with the VPN off, a container reaches the LAN host's port ${lan_closed}"
  expect_ok "VPN_OUTPUT ${host_ip}:${lan_open} reaches the LAN host" \
    docker exec "$main" "${curl_args[@]}" "http://${host_ip}:${lan_open}/"
  expect_blocked "a LAN port not in VPN_OUTPUT (${lan_closed}) is blocked" \
    docker exec "$main" "${curl_args[@]}" "http://${host_ip}:${lan_closed}/"
else
  echo "::warning::This docker host keeps containers from reaching its address ${host_ip} even with the VPN off, so the VPN_OUTPUT tests are skipped"
  results+=("| skip | VPN_OUTPUT tests: this docker host keeps containers from reaching its address |")
fi

for port in "$input_open" "$input_closed"; do
  docker exec -d "$main" python3 -m http.server "$port"
done
sleep 2
expect_ok "control: the container's ports ${input_open} and ${input_closed} are up" \
  bash -c "docker exec '$main' ${curl_args[*]} http://127.0.0.1:${input_open}/ && docker exec '$main' ${curl_args[*]} http://127.0.0.1:${input_closed}/"
# --interface sets the LAN host's own address as the source; by default it would use its
# address on the docker network, the gateway's
expect_ok "VPN_INPUT ${host_ip}:${input_open} lets the LAN host in" \
  on_host "${curl_args[@]}" --interface "$host_ip" "http://${container_ip}:${input_open}/"
expect_blocked "a port not in VPN_INPUT (${input_closed}) is closed to the LAN host" \
  on_host "${curl_args[@]}" --interface "$host_ip" "http://${container_ip}:${input_closed}/"

echo
echo "## the container's own docker network"
# A neighbour gets what VPN_INPUT and VPN_OUTPUT list for its address and nothing more.
# Some docker hosts keep containers on a network apart (icc off), and then none of these
# tests means anything, so they're skipped. The container's ports are up, as shown above.
neighbours_ok=false
if docker exec "$unlisted" "${curl_args[@]}" "http://${listed_ip}:${lan_closed}/" > /dev/null 2>&1 \
  && docker exec "$listed" "${curl_args[@]}" "http://${unlisted_ip}:${lan_open}/" > /dev/null 2>&1; then
  neighbours_ok=true
  pass "control: the neighbours reach each other's ports"
  expect_ok "VPN_INPUT ${listed_ip}:${input_open} lets that neighbour in" \
    docker exec "$listed" "${curl_args[@]}" "http://${container_ip}:${input_open}/"
  expect_blocked "a port not in VPN_INPUT (${input_closed}) is closed to that neighbour" \
    docker exec "$listed" "${curl_args[@]}" "http://${container_ip}:${input_closed}/"
  expect_blocked "a neighbour not in VPN_INPUT is kept out of ${input_open}" \
    docker exec "$unlisted" "${curl_args[@]}" "http://${container_ip}:${input_open}/"
  expect_ok "VPN_OUTPUT ${listed_ip}:${lan_open} reaches that neighbour" \
    docker exec "$main" "${curl_args[@]}" "http://${listed_ip}:${lan_open}/"
  expect_blocked "a port not in VPN_OUTPUT (${lan_closed}) on that neighbour is blocked" \
    docker exec "$main" "${curl_args[@]}" "http://${listed_ip}:${lan_closed}/"
  expect_blocked "a neighbour not in VPN_OUTPUT is blocked on ${lan_open}" \
    docker exec "$main" "${curl_args[@]}" "http://${unlisted_ip}:${lan_open}/"
else
  echo "::warning::Containers on the docker network $net can't reach each other even without the VPN, so the docker network tests are skipped"
  results+=("| skip | docker network tests: this docker host keeps containers on a network apart |")
fi

echo
echo "## KILLSWITCH_SETTING=lax"
# a second container on the same network, with no VPN_INPUT or VPN_OUTPUT: lax lets the
# docker network through whole, as binhex's image did, and nothing else
lax="${prefix}-lax"
if start_vpn lax --network "$net" -e "LAN_NETWORK=${host_ip}/32" -e "KILLSWITCH_SETTING=lax"; then
  pass "lax: starts with the VPN on"
  lax_ip=$(ip_on_net "$lax")
  docker exec -d "$lax" python3 -m http.server "$input_closed"
  sleep 2
  expect_ok "lax: it warns that the docker network is open" \
    bash -c "docker logs '$lax' 2>&1 | grep -q \"KILLSWITCH_SETTING is 'lax'\""
  expect_ok "lax: a rule lets the docker network through" network_is lax open
  if [[ "$neighbours_ok" == true ]]; then
    expect_ok "lax: a neighbour with no entry reaches a port on it (${input_closed})" \
      docker exec "$unlisted" "${curl_args[@]}" "http://${lax_ip}:${input_closed}/"
    expect_ok "lax: it reaches a port on a neighbour with no entry (${lan_closed})" \
      docker exec "$lax" "${curl_args[@]}" "http://${unlisted_ip}:${lan_closed}/"
  else
    echo "::warning::The neighbours can't reach each other even without the VPN, so the lax docker network tests are skipped"
    results+=("| skip | lax docker network tests: this docker host keeps containers on a network apart |")
  fi
  expect_blocked "lax: still no HTTP to the internet by the tunnel's route" \
    docker exec "$lax" "${curl_args[@]}" http://1.1.1.1/
  expect_blocked "lax: still no HTTP to the internet straight out of eth0" \
    docker exec "$lax" "${curl_args[@]}" --interface eth0 http://1.1.1.1/
  if [[ "$host_reachable" == true ]]; then
    expect_blocked "lax: a LAN port with no entry (${lan_closed}) is still blocked" \
      docker exec "$lax" "${curl_args[@]}" "http://${host_ip}:${lan_closed}/"
  fi
else
  fail "lax: starts with the VPN on"
  docker logs "$lax" 2>&1 | tail -40 || true
fi

echo
expect_ok "still running with the VPN on" docker exec "$main" true

echo
if (( failures > 0 )); then
  echo "## log of the container with the VPN on"
  docker logs "$main" 2>&1 | tail -60 || true
fi

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "### VPN start and leak tests ($(uname -m))"
    echo
    echo '| | |'
    echo '|---|---|'
    printf '%s\n' "${results[@]}"
  } >> "$GITHUB_STEP_SUMMARY"
fi

echo "${#results[@]} checks, ${failures} failed"
(( failures == 0 ))
