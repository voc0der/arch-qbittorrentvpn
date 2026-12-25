# Contributing

For what the image does and how to configure it, see [README.md](./README.md).

## Rules

- Keep branches, commits, and PRs focused. Do not mix unrelated local changes into the same PR.
- Use semantic names by default.

## Naming

- Branches: `fix/<scope>-<summary>`, `feat/<scope>-<summary>`, `refactor/<scope>-<summary>`
- Commits: `fix(scope): summary`, `feat(scope): summary`, `refactor(scope): summary`
- PR titles: `fix(scope): summary`, `feat(scope): summary`, `refactor(scope): summary`

Scopes in use: `build` (the Dockerfile and `build/`), `scripts` (`run/`), `config`
(`config/`), `ci` (`.github/` and `tests/`), `deps` and `docs`. Renovate follows them too: its branches
are `fix/deps-<update>`, and its commits and PR titles `fix(deps): <update>`.

## Before Opening a PR

- Run ShellCheck when a script changes:

  ```bash
  image="$(sed -n 's/^ *SHELLCHECK_IMAGE: //p' .github/workflows/shellcheck.yml)"
  git ls-files -z '*.sh' | xargs -0 docker run --rm -v "$PWD:/mnt:ro" -w /mnt "$image" --severity=warning
  ```

- Run the unit tests when a script in `run/` changes (see
  [Unit tests and coverage](#unit-tests-and-coverage)):

  ```bash
  tests/coverage.sh
  ```

- Build the image and start it when anything that goes into it changes:

  ```bash
  docker buildx build --load --build-arg APPNAME=qbittorrentvpn --build-arg RELEASETAG=dev -t arch-qbittorrentvpn:dev .
  mkdir -p /tmp/qbt/config
  docker run --rm --privileged -e VPN_ENABLED=no -v /tmp/qbt/config:/config -p 127.0.0.1:8080:8080 arch-qbittorrentvpn:dev
  ```

  The WebUI should answer on <http://127.0.0.1:8080> within a few seconds. A PR that changes
  the image runs this check, and a second one with `ENABLE_QBITTORRENT=no`, on both
  architectures (see [publish-ghcr.yml](.github/workflows/publish-ghcr.yml)).

- Run the VPN start and leak tests, the tunnel tests and the PIA tests against the build when
  the VPN scripts, the firewall or anything they use changes. A PR that changes the image runs
  them too, on both architectures:

  ```bash
  .github/scripts/test-vpn.sh arch-qbittorrentvpn:dev
  .github/scripts/test-tunnel.sh arch-qbittorrentvpn:dev
  .github/scripts/test-pia.sh arch-qbittorrentvpn:dev
  ```

  The first start the image with the VPN on and a WireGuard server that never answers, then
  check that it starts with the kill switch's DROP policies, that HTTP, ping and DNS can't
  reach the internet past the tunnel, and that `VPN_INPUT`, `VPN_OUTPUT` and `DOCKER_NETWORK` allow
  just what they list, both to the docker host standing in for a LAN host and to two
  neighbours on the container's own docker network, and that `KILLSWITCH_SETTING` is strict
  when it isn't set while `lax` lets that network through and nothing more. Each check that
  something is blocked comes with a control that the same thing works with the VPN off; a
  network that blocks it by itself, such as outside DNS, skips that check with a warning.

  The tunnel tests connect it, to a container that stands in for ProtonVPN and forwards a
  port. A peer behind that has to reach qBittorrent on the forwarded port, follow it when it
  changes, and get no answer from the WebUI or any other port. Nor may it get through the
  container to the docker host, the LAN or the docker network. DNS has to go through the
  tunnel, for an app sharing the container's network too. Hosts outside the tunnel try
  every kind of port too, also from the `VPN_INPUT` and `VPN_OUTPUT` ports themselves, where
  a new connection could pass for a reply, and so does the container on its way out.

  The PIA tests log in to stand-ins for PIA's sites and regions, connect and get a port
  forwarded, then put the container through what happens to it in use: an app sharing its
  network that starts right after it, a tunnel that goes down under traffic, a region that
  can't be looked up, a login site without a valid certificate, a port qBittorrent refuses, a
  restart, IPv6, and a host without the kernel's WireGuard. The stand-ins answer as PIA's API
  does today, so a change to how the image uses that API needs a try against PIA itself too.

  On an Ubuntu docker host with an AppArmor profile for `wg-quick` in `/etc/apparmor.d`, no
  tunnel can come up until it is unloaded, as publish-ghcr.yml does. The tunnel tests and the
  PIA tests share [tunnel-lib.sh](.github/scripts/tunnel-lib.sh) and
  [test-tunnel.py](.github/scripts/test-tunnel.py), which plays the other ends.

- Run zizmor when a workflow changes (see [zizmor](#zizmor)).

## Unit tests and coverage

[tests/](tests) covers the scripts in `run/`, everything the container runs from init.sh
on. [tests/coverage.sh](tests/coverage.sh) runs them in containers, a `*.bats` file in
each and all at once, prints the coverage of each script with the lines it missed, and
takes under a minute. [Tests](.github/workflows/tests.yml) runs it on PRs and pushes that
change `run/`, `tests/` or the config files, and fails below **99.5%** of lines
(`COVERAGE_MINIMUM` there), without rounding.

The tests run whole scripts where they can. What reaches the network, the kernel or a
service (`curl`, `iptables`, `wg-quick`, `sleep` and so on) is a stub that logs how it was
called; [helper.bash](tests/helper.bash) has them and the checks. So the tests show that
the scripts ask for the right rules, not that the rules work, which is what the VPN start
and leak tests on the built image are for.

The badge in the README is a **manually updated** number, the total coverage.sh prints as a
whole percent. Refresh it in the same commit as a change that moves it. It counts `run/`
only: the scripts in `build/` run in every image build, and those in `.github/` in CI.

To run one file, or one test by its name:

```bash
docker build --file tests/Dockerfile --tag arch-qbittorrentvpn:tests .
docker run --rm --env TMPDIR=/var/tmp arch-qbittorrentvpn:tests bats tests/firewall.bats --filter lax
```

## Security scans

Each of these workflows fails on findings. Fix a finding where you can; each tool's way
to record a reviewed false positive is described below. Renovate merges its own PRs only
once every check passes, so add any new workflow that runs on PRs to the `workflow_run`
list in [renovate.yml](.github/workflows/renovate.yml).

| Workflow | Finds | Runs on |
| --- | --- | --- |
| Gitleaks | Credentials in committed changes: a PR's or a push's own commits, or the whole history | PRs, pushes to `main`, weekly |
| zizmor | Workflow problems such as injection, broad permissions, persisted credentials, and unpinned actions | PRs and pushes that change `.github/`, weekly |
| ShellCheck | Word splitting and globbing, variables never set or never read, and other mistakes in the shell scripts | PRs and pushes that change a `*.sh` file |
| Container Scan | Known vulnerabilities that have a fix, in the published `latest` image for amd64 and arm64 (Grype) | Daily |

PRs that change the image also run **publish ghcr image**, which builds it on both
architectures, smoke-tests it and runs the VPN start and leak tests, the tunnel tests and the
PIA tests, without publishing anything. Pushes to `main` run the same before they publish, and
the unit tests and ShellCheck with it.

### Gitleaks

A PR's run scans the PR's own commits, and a push to `main` the commits it added. The
weekly run, a manual run, and any change to the Gitleaks image, `.gitleaks.toml` or
`.gitleaksignore` scan the whole history instead, which takes seconds here: only a new
rule or a narrower exception can turn up something in a commit already scanned. Findings
are redacted in the log. Locally it reads only committed changes:

```bash
image="$(sed -n 's/^ *GITLEAKS_IMAGE: //p' .github/workflows/gitleaks.yml)"
docker run --rm -v "$PWD:/repo:ro" "$image" git /repo --log-opts=origin/main..HEAD --redact --verbose   # this branch
docker run --rm -v "$PWD:/repo:ro" "$image" git /repo --log-opts=HEAD --redact --verbose                # everything
```

Neither exception file exists yet, since nothing has needed one. A reviewed placeholder
goes in a `.gitleaks.toml` at the repository root, which extends the default rules
(`[extend] useDefault = true`) with an allowlist that matches both the file and the exact
value. Revoke a real credential first, then remove it from the PR branch's commits. If it
has already reached `main`, add the finding's `Fingerprint` to a `.gitleaksignore`
instead, with the reason above it.

### zizmor

zizmor runs the release that zizmor-action pins. Its online audits, which also check the
pinned actions for known vulnerabilities, need a GitHub token; without one, zizmor runs
offline. Every action is pinned to a commit, with the version in a comment that Renovate
reads and updates. Silence a reviewed finding with `# zizmor: ignore[<audit>]` on the
flagged line and the reason above it. Use [.github/zizmor.yml](.github/zizmor.yml) only
where that line can't take the comment, such as a `uses:` line that ends in the version
comment.

```bash
GH_TOKEN="$(gh auth token)" uvx zizmor .
```

### ShellCheck

ShellCheck runs the release pinned in [shellcheck.yml](.github/workflows/shellcheck.yml)
on every tracked `*.sh` file. Warnings and errors fail it; run it without `--severity` to
see the notes and style suggestions too. The scripts source each other by their paths
inside the image, which ShellCheck can't follow, so a variable that one script sets and
another reads shows up as unset or unused. Silence a reviewed finding with a
`# shellcheck disable=SC<code>` line right above the command, and the reason above that:

```bash
# watchdog.sh sources this file and reads qbittorrent_port
# shellcheck disable=SC2034
qbittorrent_port="${VPN_INCOMING_PORT}"
```

A script that dumb-init starts directly (`#!/usr/bin/dumb-init /bin/bash`) needs a
`# shellcheck shell=bash` line under the shebang, or ShellCheck stops at the first line.

### Container Scan

Grype matches the image's pacman packages against the
[Arch Linux security tracker](https://security.archlinux.org) and fails on high or
critical vulnerabilities that have a fix. One the tracker lists without a fixed version
doesn't fail it. The published image changes only on a push to `main` or when Arch ships
a new qBittorrent, so a failing scan means a rebuild is due. A manual run of the build
installs the newest version of every package and releases the result, with the reason in
its notes:

```bash
gh workflow run publish-ghcr.yml -f reason='Container Scan: <package> fix in Arch'
```

The tracker follows Arch's x86_64 packages. If only arm64 fails and a rebuild doesn't
clear it, Arch Linux ARM hasn't packaged the fixed version yet, and the first run after
it does will pass. Record a reviewed false positive as an `ignore` rule in a
`.grype.yaml` at the repository root, with the reason. To scan the published image or a
local build the same way with [Grype](https://github.com/anchore/grype):

```bash
grype registry:ghcr.io/voc0der/arch-qbittorrentvpn:latest --platform linux/arm64 --fail-on high --only-fixed
grype docker:arch-qbittorrentvpn:dev --fail-on high --only-fixed
```

## Releases

Every image [publish-ghcr.yml](.github/workflows/publish-ghcr.yml) publishes is also a
GitHub release, tagged `vX.Y.Z`, and the image is tagged `X.Y.Z` as well as `latest` and
`sha-<commit>`. A push to `main` that changes the image, the daily check finding a new
qBittorrent, and a manual run each release the next patch version. The notes say why it
was released, list the commits since the previous release, and list the packages that
changed ([release-notes.sh](.github/scripts/release-notes.sh)). Each release carries the
full package lists, `packages-amd64.txt` and `packages-arm64.txt`, for the next one to
compare with.

To release a version of your own, such as a new minor or major version, draft a release on
GitHub with a new `vX.Y.Z` tag on `main` and publish it. That builds and publishes the image
as `X.Y.Z` and `latest`, and adds the same details below your notes. Automatic releases
carry on from the highest tag. A manual run can give its reason for the notes:

```bash
gh workflow run publish-ghcr.yml -f reason='Container Scan: openssl fix in Arch'
```

## Root filesystem

The image starts from the Arch Linux bootstrap tarball (amd64) or the Arch Linux ARM
tarball (arm64), whichever is the latest release when it builds.
[fetch.sh](build/rootfs/fetch.sh) unpacks it only once its signature checks out against
the key in [build/rootfs/keys](build/rootfs/keys), whose fingerprint the script also pins.
[base.sh](build/root/base.sh) then sets up pacman and the base system, as binhex/arch-base
did but with package signature checks on, and [install.sh](build/root/install.sh) adds the
VPN and qBittorrent. The pacman mirrors for each architecture are in
[build/pacman](build/pacman), which the daily qBittorrent check reads too.

A build that fails with `No mirror served a ... signed by` most likely means a new key signs
the releases. Arch names its release signing key on <https://archlinux.org/download/>.
Confirm the new key's fingerprint from at least two independent sources, such as the
distribution's keyring package (`archlinux-keyring` or `archlinuxarm-keyring`), Arch's WKD
and a keyserver. Then replace the key file and the fingerprint in fetch.sh in one commit.

## Dependency updates

[Renovate](.github/renovate.json5) runs from [renovate.yml](.github/workflows/renovate.yml)
with a token from the Renovate GitHub App: the `RENOVATE_APP_CLIENT_ID` repository
variable and the `RENOVATE_APP_PRIVATE_KEY` secret. It runs hourly, after every push to
`main`, and when a check finishes on one of its branches. It keeps current the actions,
the scanner images, the Alpine image the Dockerfile fetches the root filesystem with, and
boringtun-cli. Each action is pinned to a commit with its version in a comment, each image
to a digest, and each scanner image and build tool sits under a `# renovate:` comment.
dumb-init, last released in 2021, is pinned in base.sh with its checksums and is updated
by hand.

- Minor, patch and digest updates merge themselves three days after release, once every
  check on the PR has passed. Security updates don't wait.
- Majors wait on the Dependency Dashboard issue until approved there.
- Images on ghcr.io, such as Gitleaks, give Renovate no release date, so their updates
  open without the wait and stay open for review.
