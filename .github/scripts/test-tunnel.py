"""The other ends of test-tunnel.sh's connections, run inside its containers.

serve PORT...   answers on these ports, tcp and udp, as an app in the container would
internet PORT   what is behind the VPN server: DNS that gives every name the internet
                peer's address, that peer's web server, which answers with the caller's
                address, and NAT-PMP, as ProtonVPN has it, which forwards the port in
                /tmp/port, PORT at first
knock PROTOCOL SOURCE SOURCE_PORT ADDRESS PORT
                connects and prints what came back: open (an answer), refused (none
                listening, but nothing stopped it), or silent (dropped). SOURCE_PORT 0 is
                any
lookup NAME     prints the address the system's resolver has for a name, or none
"""
import socket
import struct
import sys
import threading
import time

PEER = "198.51.100.7"
GATEWAY = "10.2.0.1"
# a DHT ping: qBittorrent answers it, and serve answers anything
PING = b"d1:ad2:id20:abcdefghij0123456789e1:q4:ping1:t2:aa1:y1:qe"


def bound(kind, address, port):
    sock = socket.socket(socket.AF_INET, kind)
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


def knock(protocol, source, source_port, address, port):
    kind = socket.SOCK_STREAM if protocol == "tcp" else socket.SOCK_DGRAM
    sock = bound(kind, source, int(source_port))
    sock.settimeout(3)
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
    if command == "serve":
        jobs = [(tcp, "0.0.0.0", int(port), web) for port in args]
        jobs += [(udp, "0.0.0.0", int(port), lambda data: data) for port in args]
    else:
        with open("/tmp/port", "w") as file:
            file.write(args[0])
        jobs = [(tcp, PEER, 80, web), (udp, GATEWAY, 53, dns), (udp, GATEWAY, 5351, nat_pmp)]
    for function, *rest in jobs:
        threading.Thread(target=function, args=rest, daemon=True).start()
    while True:
        time.sleep(3600)


main()
