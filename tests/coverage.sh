#!/usr/bin/env bash
# Runs the unit tests for run/ and reports how many of its lines they cover.
#
# Each tests/*.bats file runs in a container of its own, all at the same time, and kcov
# merges what they covered. Nothing is mounted from here, so a remote docker daemon works
# too. The containers and the volume the counts are collected in are removed at exit.
#
# Usage: tests/coverage.sh [MINIMUM]
# Fails if a test fails, or if less than MINIMUM percent of the lines are covered.

set -euo pipefail

cd "$(dirname "$0")/.."

minimum="${1:-0}"
image=arch-qbittorrentvpn:tests
prefix="unittest-$$"
logs=$(mktemp -d)

cleanup() {
	docker ps -aq --filter "name=^${prefix}-" | xargs -r docker rm -f > /dev/null
	docker volume rm -f "$prefix" > /dev/null
	rm -rf "$logs"
}
trap cleanup EXIT

docker build --quiet --file tests/Dockerfile --tag "$image" . > /dev/null
docker volume create "$prefix" > /dev/null

declare -A pids
for file in tests/*.bats; do
	name=$(basename "$file" .bats)
	# TMPDIR because init.sh, which some of the tests run, empties /tmp. The time limit is
	# for a script that loops forever; bats' own needs sleep, which the tests stub
	docker run --rm --name "${prefix}-${name}" --volume "$prefix:/coverage" --env TMPDIR=/var/tmp "$image" \
		timeout --kill-after=5 180 kcov --include-path=/repo/run --bash-parse-files-in-dir=/repo/run "/coverage/$name" \
		bats --timing --print-output-on-failure "$file" > "$logs/$name" 2>&1 &
	pids[$name]=$!
done

failed=false
for name in "${!pids[@]}"; do
	wait "${pids[$name]}" || failed=true
	echo "## $name"
	# only bats' own lines: kcov also prints pieces of the values it traces
	grep -E '^(1\.\.|ok |not ok |#)' "$logs/$name" || cat "$logs/$name"
	echo
done
if [[ "$failed" == true ]]; then
	echo "::error::A unit test failed"
	exit 1
fi

# Per script: the lines covered, and the numbers of those that aren't
report=$(docker run --rm --name "${prefix}-merge" --volume "$prefix:/coverage" "$image" bash -c '
	kcov --merge /coverage/merged /coverage/*/ > /dev/null
	cd /coverage/merged/kcov-merged
	jq -r ".files | sort_by(.file)[] | [(.file | ltrimstr(\"/repo/\")), .covered_lines, .total_lines] | @tsv" coverage.json |
		while IFS=$'"'\t'"' read -r file covered total; do
			missed=$(awk -v name="filename=\"[^\"]*${file##*/}\"" "
				/<class / { inside = \$0 ~ name }
				inside && /<line / && /hits=\"0\"/ { match(\$0, /number=\"[0-9]+/); printf \"%s%s\", sep, substr(\$0, RSTART + 8, RLENGTH - 8); sep = \" \" }
			" cobertura.xml)
			echo "| $file | $covered/$total | $missed |"
		done
	jq -r "\"\(.covered_lines) \(.total_lines)\"" coverage.json')

read -r covered total <<< "$(tail -n 1 <<< "$report")"
percent=$(awk -v c="$covered" -v t="$total" 'BEGIN { printf "%.2f", 100 * c / t }')
summary="### Unit test coverage of run/: ${percent}% (${covered}/${total} lines)

| Script | Lines | Not covered |
|---|---|---|
$(sed '$d' <<< "$report")"

echo "$summary"
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
	echo "$summary" >> "$GITHUB_STEP_SUMMARY"
fi

if ! awk -v p="$percent" -v m="$minimum" 'BEGIN { exit !(p >= m) }'; then
	echo "::error::Coverage is ${percent}%, below the minimum of ${minimum}%"
	exit 1
fi
