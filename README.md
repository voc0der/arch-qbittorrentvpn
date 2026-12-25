# arch-qbittorrentvpn

[![Since](https://img.shields.io/badge/since-10%2F30%2F2026-2563EB?style=flat-square&logo=github&logoColor=white)](https://github.com/voc0der/arch-qbittorrentvpn)
[![License](https://img.shields.io/github/license/voc0der/arch-qbittorrentvpn?label=&style=flat-square&logo=opensourceinitiative)](LICENSE)
[![Build](https://img.shields.io/github/actions/workflow/status/voc0der/arch-qbittorrentvpn/publish-ghcr.yml?branch=main&label=build&style=flat-square&logo=githubactions)](https://github.com/voc0der/arch-qbittorrentvpn/actions/workflows/publish-ghcr.yml)
[![Coverage](https://img.shields.io/badge/coverage-100%25-brightgreen?style=flat-square&logo=gnubash&logoColor=white)](CONTRIBUTING.md#unit-tests-and-coverage)
[![Image](https://img.shields.io/badge/ghcr.io-arch--qbittorrentvpn-2496ED?style=flat-square&logo=docker&logoColor=white)](https://github.com/voc0der/arch-qbittorrentvpn/pkgs/container/arch-qbittorrentvpn)

qBittorrent behind a WireGuard tunnel, with an iptables kill switch that blocks all traffic while the tunnel is down. On PIA and ProtonVPN it requests a forwarded port, keeps it alive, and sets qBittorrent's listening port to match whenever it changes. Set `ENABLE_QBITTORRENT=no` and the same image runs as a plain VPN container that other containers share.

A maintained fork of binhex's [arch-qbittorrentvpn](https://github.com/binhex/arch-qbittorrentvpn) and [arch-int-vpn](https://github.com/binhex/arch-int-vpn), which binhex retired in November 2026, and of the [arch-base](https://github.com/binhex/arch-base) image they built on. See [changes from binhex](#changes-from-binhex).

## Setup

### qBittorrent

```yaml
services:
  qbittorrentvpn:
    image: ghcr.io/voc0der/arch-qbittorrentvpn:latest
    container_name: qbittorrentvpn
    privileged: true
    sysctls:
      - net.ipv4.conf.all.src_valid_mark=1
    ports:
      - 8080:8080
    volumes:
      - ./config:/config
      - /path/to/downloads:/data
    environment:
      - VPN_PROV=pia
      - VPN_USER=p1234567
      - VPN_PASS=your-pia-password
      - LAN_NETWORK=192.168.1.0/24
      - PUID=1000
      - PGID=1000
    restart: unless-stopped
```

Open `http://<host>:8080` and sign in as `admin`. Until you set a password, qBittorrent writes a temporary one to `/config/supervisord.log` at each start.

### VPN only

With `ENABLE_QBITTORRENT=no` nothing but the VPN runs. Other containers join its network with `network_mode: service:<name>`, so all of their traffic goes through the tunnel and the kill switch. Publish their ports on the VPN container and list them in `VPN_INPUT_PORTS`.

```yaml
services:
  vpn:
    image: ghcr.io/voc0der/arch-qbittorrentvpn:latest
    privileged: true
    sysctls:
      - net.ipv4.conf.all.src_valid_mark=1
    ports:
      - 9696:9696
    volumes:
      - ./vpn:/config
    environment:
      - ENABLE_QBITTORRENT=no
      - VPN_PROV=pia
      - VPN_USER=p1234567
      - VPN_PASS=your-pia-password
      - LAN_NETWORK=192.168.1.0/24
      - VPN_INPUT_PORTS=9696
    restart: unless-stopped

  prowlarr:
    image: lscr.io/linuxserver/prowlarr:latest
    network_mode: service:vpn
    depends_on:
      - vpn
    volumes:
      - ./prowlarr:/config
    restart: unless-stopped
```

> [!NOTE]
> qBittorrent accepts unauthenticated requests from localhost, which the container needs to set the forwarded port through its API. Any container sharing qBittorrent's network counts as localhost, so only put containers you trust there.

### WireGuard config

WireGuard needs `privileged: true` and the `src_valid_mark` sysctl, as in the examples.

- **PIA:** the config is generated on first start at `/config/wireguard/wg0.conf`, connecting to `netherlands.pvt.site`. To change region, edit its `Endpoint` line, or list several in `VPN_ENDPOINTS`, choosing regions that support port forwarding. When a connection fails, the next attempt goes to a random other address of the region, or with `VPN_ENDPOINTS` to a random other region.
- **Other providers:** put the `.conf` from your provider in `/config/wireguard/`. Any name works; it is renamed to `wg0.conf`.

## Configuration

### VPN

- **VPN_ENABLED** — `no` runs without the tunnel or the kill switch (default: `yes`)
- **VPN_PROV** — `pia`, `protonvpn`, `airvpn` or `custom` (required)
- **VPN_USER** / **VPN_PASS** — provider credentials. PIA uses them to generate the WireGuard config and to forward a port. ProtonVPN only forwards a port when the username ends in `+pmp`
- **VPN_ENDPOINTS** — PIA only: regions to connect to, comma separated, e.g. `ca-toronto.pvt.site,ca-montreal.pvt.site`. The first is used at start; after a connection fails, a random other one is. It takes over from the config's `Endpoint` line, which then only shows the region last used (default: that `Endpoint`)
- **LAN_NETWORK** — your LAN in CIDR form, comma separated for more than one, e.g. `192.168.1.0/24`. Traffic to these networks bypasses the tunnel, which is how replies reach you (required)
- **DOCKER_NETWORK** — Docker networks in CIDR form, comma separated, e.g. `172.20.0.0/16`, whose addresses `VPN_INPUT` and `VPN_OUTPUT` entries may use, for other containers, those on this container's own network included. That is all it does: it adds no routes and changes no other rules
- **KILLSWITCH_SETTING** — `strict` lets other containers on this container's own Docker network through the kill switch only as `VPN_INPUT` and `VPN_OUTPUT` list them. `lax` lets that whole network through, both ways and on every port, as binhex's image did: simpler, but any container on the network can reach every port. The internet and your LAN stay blocked either way. Any other value stops the container (default: `strict`)
- **NAME_SERVERS** — DNS servers, comma separated, asked through the tunnel (default: `1.1.1.1,1.0.0.1`). Docker's own resolver asks the host's DNS outside the tunnel, so it is blocked, and other containers can't be reached by name; use `EXTRA_HOSTS` for that
- **STRICT_PORT_FORWARD** — `no` skips requesting a forwarded port from PIA or ProtonVPN (default: `yes`)
- **VPN_INPUT** — who may connect from outside the tunnel to this container or the containers sharing its network, e.g. to a web UI, as comma separated `address:port` entries such as `192.168.1.10:7878,192.168.1.0/24:8989`. The address is the client, a host or a network inside `LAN_NETWORK` or `DOCKER_NETWORK`; `0.0.0.0` lets any client in. A port can be a range, `6881-6889`, and an entry can end in `/tcp` or `/udp` (default: both). Do **not** put the VPN's forwarded port here: these ports are routed outside the tunnel, so it would expose your real IP
- **VPN_INPUT_PORTS** — shorthand for `0.0.0.0:<port>` entries in `VPN_INPUT`, ports any client may connect to, e.g. `7878,8989`. Both can be set; they are merged
- **VPN_OUTPUT** — what this container and the containers sharing its network may connect to outside the tunnel, e.g. a local indexer, as `address:port` entries such as `192.168.1.5:443`. The address is a host or a network inside `LAN_NETWORK` or `DOCKER_NETWORK`; `0.0.0.0` means anywhere in `LAN_NETWORK`. Ranges and `/tcp` or `/udp` work as in `VPN_INPUT` (default: `tcp`). The kill switch blocks the rest
- **VPN_OUTPUT_PORTS** — shorthand for `0.0.0.0:<port>` entries in `VPN_OUTPUT`, ports open on every `LAN_NETWORK`, e.g. `443`. Both can be set; they are merged
- **USERSPACE_WIREGUARD** — `yes` uses boringtun instead of the kernel's WireGuard, for hosts without the module (default: `no`)

An entry in `VPN_INPUT` or `VPN_OUTPUT` that is malformed, or whose address is outside both `LAN_NETWORK` and `DOCKER_NETWORK`, stops the container with an error naming it.

Nothing gets past the kill switch without an entry, and that includes other containers on this container's own Docker network, which binhex's image let through on every port (`KILLSWITCH_SETTING=lax` does the same). Two of these containers that talk to each other each need one: `VPN_OUTPUT` on the one that connects, `VPN_INPUT` on the one it connects to.

Peers that come in through the tunnel can connect only to the port PIA or ProtonVPN forwards, not to the WebUI or to anything else sharing the network. Other providers don't tell the container which port they forward, so with those, peers can connect to any port except the WebUI's and those in `VPN_INPUT`.

### qBittorrent

- **ENABLE_QBITTORRENT** — `no` runs only the VPN (default: `yes`)
- **WEBUI_PORT** — port the WebUI listens on inside the container and that the kill switch lets in (default: `8080`)

### Container

- **PUID** / **PGID** — user and group that own `/config` (default: `99` / `100`)
- **UMASK** — umask for files the apps create (default: `000`)
- **EXTRA_HOSTS** — entries to add to `/etc/hosts`, which the containers sharing this one's network use too. Separate entries with commas: each is an address followed by the names it answers for, as in a hosts file, e.g. `10.2.7.10 example.com auth.example.com,10.2.7.11 nas.example.com`. New lines separate entries too, so a YAML `|` block can hold one per line. A malformed entry stops the container
- **ENABLE_STARTUP_SCRIPTS** — `yes` runs every `*.sh` in `/config/qbittorrentvpn/scripts/` at startup, before the VPN comes up (default: `no`)
- **DEBUG** — `true` logs more detail (default: `false`)

### Paths

- `/config` — qBittorrent's profile (`qBittorrent/`), the WireGuard config (`wireguard/`) and `supervisord.log`
- `/data` — downloads

## Changes from binhex

- **One image, built from Arch itself.** The base system binhex shipped as `arch-base` and the VPN layer from `arch-int-vpn` are built here, so no binhex image is involved, including the VPN images binhex removes on 1 March 2027. The build starts from the Arch Linux (amd64) or Arch Linux ARM (arm64) root filesystem tarball.
- **Signatures checked.** The root filesystem tarball has to be signed by the Arch Linux or Arch Linux ARM release key, and pacman checks every package's signature, which arch-base turned off. dumb-init and boringtun are pinned, and the build no longer downloads binhex's scripts repository.
- **Smaller.** The image is a single layer, without the compilers, headers and git that arch-base's cleanup left in, or the GPU drivers (mesa and LLVM) that Arch's Qt package depends on and qBittorrent never loads.
- **WireGuard only.** OpenVPN is gone, along with `VPN_OPTIONS`. `VPN_CLIENT` can be left out; any value other than `wireguard` stops the container with an error.
- **No Privoxy or microsocks.** `ENABLE_PRIVOXY`, `ENABLE_SOCKS`, `SOCKS_USER`, `SOCKS_PASS` and ports 8118/9118 are gone; setting them does nothing.
- **`ENABLE_QBITTORRENT`** replaces arch-privoxyvpn as a VPN-only container.
- **A tighter kill switch.** It goes on before anything else at startup, so containers sharing the network can't get out ahead of it. The VPN servers and PIA's login sites are open outside the tunnel on the ports in use only, not on every port, and DNS only while a server's name is being looked up.
- **PIA login over verified HTTPS.** It is sent only to a site with a valid certificate.
- **PIA failover.** A failed connection is retried at a random other address, or with `VPN_ENDPOINTS` a random other region, rather than at the same server. A PIA answer with no server key is no longer written into `wg0.conf`, where it left a blank `PublicKey`.
- **No AUR at startup.** The example startup script installs packages from the Arch repositories only.
- **qBittorrent 5.3** config layout: HTTPS detection and localhost auth.
- **Published to GHCR** for amd64 and arm64, and rebuilt daily whenever the Arch repos have a new qBittorrent. Every publish is a [release](https://github.com/voc0der/arch-qbittorrentvpn/releases) whose notes say why it was built and what changed, and its version is an image tag too, such as `ghcr.io/voc0der/arch-qbittorrentvpn:1.0.0`, for pinning.

## Building

```bash
docker buildx build --build-arg APPNAME=qbittorrentvpn --build-arg RELEASETAG=dev -t arch-qbittorrentvpn:dev .
```

To change the image, see [CONTRIBUTING.md](CONTRIBUTING.md): naming, the checks to run, and the security scans every PR goes through.

## License

[GPL-3.0](LICENSE), as upstream. Based on binhex's work.
