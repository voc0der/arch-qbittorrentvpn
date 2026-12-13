#!/usr/bin/env bash
# Writes the notes for a release of the image to stdout, in Markdown: what the image is,
# why it was released, the commits since the previous release, and which packages changed.
#
# Inputs, from the environment:
#   TAG                this release's tag, e.g. v1.0.3
#   PREVIOUS_TAG       the release before it; empty for the first
#   EVENT              what ran the workflow: push, schedule, workflow_dispatch or release
#   SKIP_IF_CURRENT    true for a manual run that rebuilt only because qBittorrent changed
#   REASON             the reason given for a manual run, if any
#   SHA                the commit the image was built from
#   IMAGE              the image's name, e.g. ghcr.io/voc0der/arch-qbittorrentvpn
#   PACKAGES           a directory with this build's packages-<arch>.txt (pacman -Q)
#   PREVIOUS_PACKAGES  a directory with the previous release's, if it has them
#
# A release made by hand (EVENT=release) gets no "Why": its own notes say that.
# Needs the git history back to PREVIOUS_TAG.

set -euo pipefail
export LC_ALL=C

: "${TAG:?}" "${EVENT:?}" "${SHA:?}" "${IMAGE:?}" "${PACKAGES:?}"
previous_tag=${PREVIOUS_TAG:-}
previous_packages=${PREVIOUS_PACKAGES:-}
version=${TAG#v}
arches=(amd64 arm64)

# One line per package that differs between two pacman -Q lists: "name old → new",
# or the version with "(added)" or "(removed)".
package_changes() {
  join -a 1 -a 2 -e '-' -o 0,1.2,2.2 <(sort -k1,1 "$1") <(sort -k1,1 "$2") \
    | awk '$2 != $3 {
        if ($2 == "-") print "- " $1 " " $3 " (added)"
        else if ($3 == "-") print "- " $1 " " $2 " (removed)"
        else print "- " $1 " " $2 " → " $3
      }'
}

package_version() {
  awk -v name="$1" '$1 == name { print $2 }' "$2"
}

have_previous_packages=true
for arch in "${arches[@]}"; do
  [[ -n "$previous_packages" && -s "$previous_packages/packages-$arch.txt" ]] || have_previous_packages=false
done

qbittorrent=$(package_version qbittorrent-nox "$PACKAGES/packages-amd64.txt")
qbittorrent_before=''
if [[ "$have_previous_packages" == true ]]; then
  qbittorrent_before=$(package_version qbittorrent-nox "$previous_packages/packages-amd64.txt")
fi
qbittorrent_changed=false
if [[ -n "$qbittorrent_before" && "$qbittorrent_before" != "$qbittorrent" ]]; then
  qbittorrent_changed=true
fi

echo "\`$IMAGE:$version\`, also tagged \`latest\` and \`sha-${SHA:0:7}\`, for amd64 and arm64, with qBittorrent $qbittorrent."

if [[ -z "$previous_tag" ]]; then
  echo
  echo 'The first release of this image.'
fi

if [[ "$EVENT" != release && -n "$previous_tag" ]]; then
  echo
  echo '## Why'
  echo
  case "$EVENT" in
    schedule | workflow_dispatch)
      if [[ "$EVENT" == schedule || "${SKIP_IF_CURRENT:-}" == true ]]; then
        if [[ "$EVENT" == schedule ]]; then who='The daily check'; else who='A manual check'; fi
        if [[ "$qbittorrent_changed" == true ]]; then
          echo "The Arch repos have a new qBittorrent, $qbittorrent_before → $qbittorrent. $who found it and rebuilt the image."
        else
          echo "$who found a qBittorrent in the Arch repos other than the published image's, and rebuilt the image."
        fi
      else
        if [[ -n "${REASON:-}" ]]; then
          echo "Rebuilt by hand: ${REASON}"
        else
          echo 'Rebuilt by hand.'
        fi
        echo
        echo 'A rebuild installs the newest version of every package. The ones that changed are listed below.'
      fi
      ;;
    push)
      echo 'Changes to the image were pushed to `main`, listed below.'
      if [[ "$qbittorrent_changed" == true ]]; then
        echo
        echo "The rebuild also picked up a new qBittorrent, $qbittorrent_before → $qbittorrent."
      fi
      ;;
    *)
      echo "Published by a \`$EVENT\` run."
      ;;
  esac
fi

if [[ -n "$previous_tag" ]]; then
  echo
  echo "## Changes since $previous_tag"
  echo
  changes=$(git log --no-merges --format='- %s (%h)' "$previous_tag..$SHA")
  echo "${changes:-None: the image was rebuilt from the same code.}"
fi

if [[ "$have_previous_packages" == true ]]; then
  echo
  echo '## Package updates'
  echo
  amd64=$(package_changes "$previous_packages/packages-amd64.txt" "$PACKAGES/packages-amd64.txt")
  arm64=$(package_changes "$previous_packages/packages-arm64.txt" "$PACKAGES/packages-arm64.txt")
  if [[ "$amd64" == "$arm64" ]]; then
    echo "${amd64:-None.}"
  else
    echo '### amd64'
    echo
    echo "${amd64:-None.}"
    echo
    echo '### arm64'
    echo
    echo "${arm64:-None.}"
  fi
fi
echo
echo 'Every installed package and its version is in the attached `packages-amd64.txt` and `packages-arm64.txt`.'
