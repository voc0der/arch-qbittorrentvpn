#!/usr/bin/env bash
# Decides whether the published image needs a rebuild to pick up a newer qBittorrent.
#
# The image installs qbittorrent-nox from the Arch repos at build time, so a rebuild
# only helps once Arch (x86_64) or Arch Linux ARM (aarch64) has packaged a release.
# For each platform this compares the version in the repos now, read from the same
# sync databases pacman reads during the build, with the version recorded in the
# published image's qbittorrent-nox.version label. Any difference, or a missing
# label, means rebuild.
#
# Usage: check-qbittorrent.sh IMAGE
# In Actions it sets rebuild=true|false in $GITHUB_OUTPUT and writes a table to
# $GITHUB_STEP_SUMMARY; run locally, it prints both.

set -euo pipefail

image="${1:?usage: $0 IMAGE}"
package=qbittorrent-nox
label=qbittorrent-nox.version

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Prints the version of $package that pacman would install for this architecture.
# Repos are searched in the order the image's pacman.conf lists them, and the first
# that carries the package wins. Each repo database is fetched from the first mirror
# that answers; the %s in a mirror is the repo name.
repo_version() {
  local arch=$1 repo mirror url db="$tmp/$1.db" version
  local -a repos mirrors
  case "$arch" in
    x86_64)
      repos=(core extra)
      mirrors=(
        'https://geo.mirror.pkgbuild.com/%s/os/x86_64'
        'https://fastly.mirror.pkgbuild.com/%s/os/x86_64'
        'https://mirrors.kernel.org/archlinux/%s/os/x86_64'
      )
      ;;
    aarch64)
      # The image's own mirrorlist plus fl.us, ordered so the ones that answered
      # over HTTPS when this was written (de3, ca.us, fl.us) come first.
      repos=(core extra alarm aur)
      mirrors=(
        'https://de3.mirror.archlinuxarm.org/aarch64/%s'
        'https://ca.us.mirror.archlinuxarm.org/aarch64/%s'
        'https://fl.us.mirror.archlinuxarm.org/aarch64/%s'
        'https://de4.mirror.archlinuxarm.org/aarch64/%s'
        'https://de5.mirror.archlinuxarm.org/aarch64/%s'
        'https://eu.mirror.archlinuxarm.org/aarch64/%s'
      )
      ;;
    *)
      echo "::error::No repos configured for $arch" >&2
      return 1
      ;;
  esac

  for repo in "${repos[@]}"; do
    rm -f "$db"
    for mirror in "${mirrors[@]}"; do
      # shellcheck disable=SC2059 # the mirror is the format string
      url="$(printf "$mirror" "$repo")/$repo.db"
      if curl -fsSL --retry 2 --connect-timeout 20 --max-time 180 -o "$db" "$url"; then
        break
      fi
      rm -f "$db"
      echo "::warning::Could not download $url, trying the next mirror" >&2
    done
    if [[ ! -s "$db" ]]; then
      echo "::error::No mirror served the $arch $repo database" >&2
      return 1
    fi
    # Entries are named <pkgname>-<pkgver>-<pkgrel>/; pkgver and pkgrel never
    # contain a hyphen, so this matches $package and not, say, $package-git.
    version=$(tar -tf "$db" | sed -nE "s|^${package}-([^-/]+-[^-/]+)/\$|\1|p")
    if [[ -n "$version" ]]; then
      echo "$version"
      return 0
    fi
  done

  echo "::error::$package is not in any $arch repo (${repos[*]})" >&2
  return 1
}

# Per-platform image configs of the published image, keyed like "linux/amd64".
# If there is no published image yet, every platform reads as unlabelled.
if ! configs=$(docker buildx imagetools inspect "$image" --format '{{json .Image}}'); then
  echo "::warning::Could not read $image; treating it as out of date" >&2
  configs='{}'
fi

# Informational only: the newest upstream release, which Arch may not have packaged yet.
upstream=$(gh api repos/qbittorrent/qBittorrent/releases/latest --jq '.tag_name' 2>/dev/null || true)
upstream=${upstream#release-}

rebuild=false
rows=''
# platform and the pacman architecture it builds from; keep in step with the build matrix.
for pair in linux/amd64:x86_64 linux/arm64:aarch64; do
  platform=${pair%%:*}
  arch=${pair#*:}
  available=$(repo_version "$arch")
  published=$(jq -r --arg p "$platform" --arg l "$label" '.[$p].config.Labels[$l] // empty' <<< "$configs")
  if [[ "$available" == "$published" ]]; then
    status='up to date'
  else
    status='**rebuild**'
    rebuild=true
  fi
  rows+="| $platform | $available | ${published:-none} | $status |"$'\n'
done

summary="### qBittorrent version check

| Platform | Arch repos | Published image | |
|---|---|---|---|
${rows}
Latest upstream release: ${upstream:-unknown}. Image: \`$image\`."

if [[ "$rebuild" == true ]]; then
  summary+=$'\n\nThe Arch repos have a different qBittorrent than the published image, so the image will be rebuilt.'
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "rebuild=$rebuild" >> "$GITHUB_OUTPUT"
  echo "$summary" >> "$GITHUB_STEP_SUMMARY"
else
  echo "$summary"
  echo
  echo "rebuild=$rebuild"
fi
