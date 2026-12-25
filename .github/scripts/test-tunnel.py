"""The other ends of the connections test-tunnel.sh and test-pia.sh make, run inside their
containers.

serve PORT...   answers on these ports, tcp and udp, IPv4 and IPv6, as an app in the
                container would
internet PORT   what is behind the VPN server: DNS that gives every name the internet
                peer's address, that peer's web server, which answers with the caller's
                address, its port 7000, which keeps a connection open, and NAT-PMP, as
                ProtonVPN has it, which forwards the port in /tmp/port, PORT at first
pia KEY PORT... PIA's https APIs on these ports, with the certificate in /tmp/pia.pem:
                logging in, the server list, adding a key to the WireGuard interface wgs,
                whose public key is KEY, and forwarding a port. Each connection gets the
                next address and port. Prints every request with who made it
app SECONDS     an app with connections to the peer, over tcp and udp, that keeps sending on
                them, and keeps opening new ones
attempts SECONDS ADDRESS PORT
                connects over and over, and prints how many got through and were made
knock PROTOCOL SOURCE SOURCE_PORT ADDRESS PORT
                connects and prints what came back: open (an answer), refused (none
                listening, but nothing stopped it), or silent (dropped). SOURCE_PORT 0 is
                any
lookup NAME     prints the address the system's resolver has for a name, or none
"""
import base64
import http.server
import itertools
import json
import socket
import ssl
import struct
import subprocess
import sys
import threading
import time
import urllib.parse

PEER = "198.51.100.7"
GATEWAY = "10.2.0.1"
# a DHT ping: qBittorrent answers it, and serve answers anything
PING = b"d1:ad2:id20:abcdefghij0123456789e1:q4:ping1:t2:aa1:y1:qe"


def bound(kind, address, port):
    family = socket.AF_INET6 if ":" in address else socket.AF_INET
    sock = socket.socket(family, kind)
    if family == socket.AF_INET6:
        # so that it can share its port with the IPv4 one
        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    # so that a connection can be made from a port something listens on
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    sock.bind((address, port))
    return sock


def tcp(address, port, answer):
    listener = bound(socket.SOCK_STREAM, address, port)
    listener.listen()
    while True:
        connection, client = listener.accept()
        with connection:
            connection.settimeout(1)
            try:
                connection.recv(4096)
                connection.sendall(answer(client[0]))
            except OSError:
                pass


def udp(address, port, answer):
    sock = bound(socket.SOCK_DGRAM, address, port)
    while True:
        # an answer the firewall won't send must not end this: every later attempt would
        # look dropped
        try:
            data, client = sock.recvfrom(4096)
            sock.sendto(answer(data), client)
        except OSError as error:
            print(f"udp {port}: {error}", flush=True)


def keep_open(address, port):
    listener = bound(socket.SOCK_STREAM, address, port)
    listener.listen()
    connections = []
    while True:
        connections.append(listener.accept())


def web(client):
    return f"HTTP/1.0 200 OK\r\nContent-Length: {len(client)}\r\n\r\n{client}".encode()


def dns(query):
    question = query[12:query.index(0, 12) + 5]
    answer = b"\xc0\x0c" + struct.pack("!HHIH", 1, 1, 60, 4) + socket.inet_aton(PEER)
    return query[:2] + struct.pack("!HHHHH", 0x8180, 1, 1, 0, 0) + question + answer


def nat_pmp(request):
    operation = request[1]
    if operation == 0:
        # natpmpc takes only an address that could be public. Nothing connects to it
        return struct.pack("!BBHI", 0, 128, 0, 1) + socket.inet_aton("9.9.9.9")
    with open("/tmp/port") as file:
        port = int(file.read())
    private, _, lifetime = struct.unpack("!HHI", request[4:12])
    return struct.pack("!BBHIHHI", 0, 128 + operation, 0, 1, private, port, lifetime)


class Pia(http.server.BaseHTTPRequestHandler):
    key = ""
    connections = itertools.count(2)
    ports = itertools.count(51413)

    def log_message(self, form, *args):
        print(self.client_address[0], form % args, flush=True)

    def reply(self, **body):
        body = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        self.reply(token="token")

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        if url.path == "/addKey":
            address = f"10.2.0.{next(self.connections)}"
            key = urllib.parse.parse_qs(url.query)["pubkey"][0]
            subprocess.run(["wg", "set", "wgs", "peer", key, "allowed-ips", address], check=True)
            self.reply(status="OK", peer_ip=address, server_key=self.key, server_vip=GATEWAY)
        elif url.path == "/getSignature":
            payload = {"port": next(self.ports), "expires_at": "2099-01-01T00:00:00Z"}
            payload = base64.b64encode(json.dumps(payload).encode()).decode()
            self.reply(status="OK", payload=payload, signature="signature")
        elif url.path == "/bindPort":
            self.reply(status="OK")
        elif url.path == "/vpninfo/servers/v4":
            names = ("one.pvt.site", "two.pvt.site")
            self.reply(regions=[{"dns": name, "port_forward": True} for name in names])
        else:
            self.send_error(404)


class PiaServer(http.server.ThreadingHTTPServer):
    # so that a connection can be made from its port
    allow_reuse_port = True


def pia(port):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain("/tmp/pia.pem")
    server = PiaServer(("0.0.0.0", port), Pia)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    server.serve_forever()


def app(seconds):
    end = time.time() + seconds
    # bound to no address, as an app that doesn't know about the tunnel
    open_tcp = socket.create_connection((PEER, 7000), 5)
    open_udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    open_udp.connect((PEER, 7000))
    for sock in (open_tcp, open_udp):
        sock.setblocking(False)
    print("connected", flush=True)
    while time.time() < end:
        for sock in (open_tcp, open_udp):
            try:
                sock.send(PING)
            except OSError:
                pass
        knock("tcp", "0.0.0.0", 0, PEER, 80, 0.1)


def attempts(seconds, address, port):
    end = time.time() + seconds
    through = made = 0
    while time.time() < end:
        made += 1
        through += knock("tcp", "0.0.0.0", 0, address, port, 0.2) != "silent"
        time.sleep(0.02)
    print(through, made)


def knock(protocol, source, source_port, address, port, timeout=3):
    kind = socket.SOCK_STREAM if protocol == "tcp" else socket.SOCK_DGRAM
    sock = bound(kind, source, int(source_port))
    sock.settimeout(timeout)
    try:
        sock.connect((address, int(port)))
        if protocol == "udp":
            sock.send(PING)
            sock.recv(4096)
        return "open"
    except ConnectionRefusedError:
        return "refused"
    except OSError:
        # timed out, or this side's own firewall wouldn't send it
        return "silent"
    finally:
        sock.close()


def main():
    command, *args = sys.argv[1:]
    if command == "knock":
        print(knock(*args))
        return
    if command == "lookup":
        try:
            print(socket.gethostbyname(args[0]))
        except OSError:
            print("none")
        return
    if command == "app":
        app(float(args[0]))
        return
    if command == "attempts":
        attempts(float(args[0]), args[1], int(args[2]))
        return
    if command == "serve":
        jobs = [(tcp, any_address, int(port), web) for any_address in ("0.0.0.0", "::") for port in args]
        jobs += [(udp, any_address, int(port), lambda data: data) for any_address in ("0.0.0.0", "::") for port in args]
    elif command == "pia":
        Pia.key = args[0]
        jobs = [(pia, int(port)) for port in args[1:]]
    else:
        with open("/tmp/port", "w") as file:
            file.write(args[0])
        jobs = [(tcp, PEER, 80, web), (udp, GATEWAY, 53, dns), (udp, GATEWAY, 5351, nat_pmp), (keep_open, PEER, 7000)]
    for function, *rest in jobs:
        threading.Thread(target=function, args=rest, daemon=True).start()
    while True:
        time.sleep(3600)


main()
