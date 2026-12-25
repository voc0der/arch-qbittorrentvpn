# shellcheck shell=bash
# What test-tunnel.sh and test-pia.sh share: containers on a docker network made for the run,
# connection attempts between them, and the report. The script sets $image and $prefix,
# which starts the name of everything it makes, and sources this.
#
# So those two are set there, and $peer is used there
# shellcheck disable=SC2154,SC2034

net="${prefix}-net"
python=$(cat "$(dirname "${BASH_SOURCE[0]}")/test-tunnel.py")
work=$(mktemp -d)
failures=0
checks=0

# an address behind the VPN server, for the internet
peer=198.51.100.7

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

# listening NAME PORT: waits until a container listens on the port on its tunnel address,
# or on any, for 60s at most
listening() {
  # shellcheck disable=SC2016
  docker exec "${prefix}-$1" timeout 60 bash -c '
    until netstat -lnt | grep -qE "[ :](10\.2\.0\.[0-9]+|0\.0\.0\.0|::):$0 "; do sleep 0.5; done' "$2"
}

# packets CHAIN TEXT: how many the rules with this text in them counted
packets() {
  docker exec "${prefix}-vpn" iptables -t mangle -L "$1" -v -x -n | awk -v text="$2" 'index($0, text) { sum += $1 } END { print sum + 0 }'
}

# finish TITLE: prints the totals, and the rules if a check failed. Ends the script
finish() {
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
      echo "### $1 ($(uname -m))"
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
  exit 0
}
