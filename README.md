# arch-qbittorrentvpn

[![Since](https://img.shields.io/badge/since-10%2F30%2F2026-2563EB?style=flat-square&logo=github&logoColor=white)](https://github.com/voc0der/arch-qbittorrentvpn)
[![License](https://img.shields.io/github/license/voc0der/arch-qbittorrentvpn?label=&style=flat-square&logo=opensourceinitiative)](LICENSE)
[![Build](https://img.shields.io/github/actions/workflow/status/voc0der/arch-qbittorrentvpn/publish-ghcr.yml?branch=ghcr-build&label=build&style=flat-square&logo=githubactions)](https://github.com/voc0der/arch-qbittorrentvpn/actions/workflows/publish-ghcr.yml)
[![Image](https://img.shields.io/badge/ghcr.io-arch--qbittorrentvpn-2496ED?style=flat-square&logo=docker&logoColor=white)](https://github.com/voc0der/arch-qbittorrentvpn/pkgs/container/arch-qbittorrentvpn)

qBittorrent behind a WireGuard or OpenVPN tunnel, with an iptables kill switch that blocks all traffic while the tunnel is down. On PIA and ProtonVPN it requests a forwarded port, keeps it alive, and sets qBittorrent's listening port to match whenever it changes. Set `ENABLE_QBITTORRENT=no` and the same image runs as a plain VPN container that other containers share.

A maintained fork of binhex's [arch-qbittorrentvpn](https://github.com/binhex/arch-qbittorrentvpn) and [arch-int-vpn](https://github.com/binhex/arch-int-vpn), which binhex retired in November 2026. See [changes from binhex](#changes-from-binhex).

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
      - VPN_CLIENT=wireguard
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
      - VPN_CLIENT=wireguard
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

### VPN config files

**WireGuard** needs `privileged: true` and the `src_valid_mark` sysctl, as in the examples.

- **PIA:** the config is generated on first start at `/config/wireguard/wg0.conf`, connecting to `nl-amsterdam.privacy.network`. To change region, edit its `Endpoint` line, choosing a region that supports port forwarding.
- **Other providers:** put the `.conf` from your provider in `/config/wireguard/`. Any name works; it is renamed to `wg0.conf`.

**OpenVPN** needs `cap_add: [NET_ADMIN]` instead of `privileged`. Put a single `.ovpn` file in `/config/openvpn/`, along with any certificates it references. PIA's are in [openvpn.zip](https://www.privateinternetaccess.com/openvpn/openvpn.zip).

## Configuration

### VPN

- **VPN_ENABLED** — `no` runs without the tunnel or the kill switch (default: `yes`)
- **VPN_PROV** — `pia`, `protonvpn`, `airvpn` or `custom` (required)
- **VPN_CLIENT** — `wireguard` or `openvpn` (default: `openvpn`)
- **VPN_USER** / **VPN_PASS** — provider credentials. PIA uses them to generate the WireGuard config and to forward a port. ProtonVPN only forwards a port when the username ends in `+pmp`
- **LAN_NETWORK** — your LAN in CIDR form, comma separated for more than one, e.g. `192.168.1.0/24`. Traffic to these networks bypasses the tunnel, which is how replies reach you (required)
- **NAME_SERVERS** — DNS servers, comma separated (default: `1.1.1.1,1.0.0.1`)
- **STRICT_PORT_FORWARD** — `no` skips requesting a forwarded port from PIA or ProtonVPN (default: `yes`)
- **VPN_INPUT_PORTS** — ports of containers sharing this network that should accept connections from outside it, e.g. a web UI. Do **not** put the VPN's forwarded port here: ports listed here are routed outside the tunnel, so it would expose your real IP
- **VPN_OUTPUT_PORTS** — ports on `LAN_NETWORK` that containers in this network may connect to, e.g. a local indexer. The kill switch blocks the rest
- **VPN_OPTIONS** — extra OpenVPN command-line options
- **USERSPACE_WIREGUARD** — `yes` uses boringtun instead of the kernel's WireGuard, for hosts without the module (default: `no`)

### qBittorrent

- **ENABLE_QBITTORRENT** — `no` runs only the VPN (default: `yes`)
- **WEBUI_PORT** — port the WebUI listens on inside the container and that the kill switch lets in (default: `8080`)

### Container

- **PUID** / **PGID** — user and group that own `/config` (default: `99` / `100`)
- **UMASK** — umask for files the apps create (default: `000`)
- **ENABLE_STARTUP_SCRIPTS** — `yes` runs every `*.sh` in `/config/qbittorrentvpn/scripts/` at startup, before the VPN comes up (default: `no`)
- **DEBUG** — `true` logs more detail (default: `false`)

### Paths

- `/config` — qBittorrent's profile (`qBittorrent/`), the VPN configs (`openvpn/`, `wireguard/`) and `supervisord.log`
- `/data` — downloads

## Changes from binhex

- **One image.** The VPN layer binhex shipped as `arch-int-vpn` is built in, so nothing depends on the archived VPN images, which binhex removes on 1 March 2027. It builds on [binhex/arch-base](https://github.com/binhex/arch-base), which binhex still maintains for the non-VPN images.
- **No Privoxy or microsocks.** `ENABLE_PRIVOXY`, `ENABLE_SOCKS`, `SOCKS_USER`, `SOCKS_PASS` and ports 8118/9118 are gone; setting them does nothing.
- **`ENABLE_QBITTORRENT`** replaces arch-privoxyvpn as a VPN-only container.
- **qBittorrent 5.3** config layout: HTTPS detection and localhost auth.
- **Published to GHCR** for amd64 and arm64, and rebuilt daily whenever the Arch repos have a new qBittorrent.

## Building

```bash
docker buildx build --build-arg APPNAME=qbittorrentvpn --build-arg RELEASETAG=dev -t arch-qbittorrentvpn:dev .
```

## License

[GPL-3.0](LICENSE), as upstream. Based on binhex's work.
