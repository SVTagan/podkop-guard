#!/usr/bin/env python3
"""Loopback-only SOCKS5 fixture: one synthetic HTTP target, no forwarding."""
import socketserver


def read_exact(sock, size):
    data = b""
    while len(data) < size:
        chunk = sock.recv(size - len(data))
        if not chunk:
            raise EOFError
        data += chunk
    return data


class Peer(socketserver.BaseRequestHandler):
    def handle(self):
        sock = self.request
        sock.settimeout(4)
        try:
            version, count = read_exact(sock, 2)
            methods = read_exact(sock, count)
            if version != 5 or 0 not in methods:
                return
            sock.sendall(b"\x05\x00")
            if read_exact(sock, 4) != b"\x05\x01\x00\x03":
                return
            name = read_exact(sock, read_exact(sock, 1)[0])
            port = int.from_bytes(read_exact(sock, 2), "big")
            if (name, port) != (b"pg-fixture.example.com", 18080):
                sock.sendall(b"\x05\x02\x00\x01\x00\x00\x00\x00\x00\x00")
                return
            sock.sendall(b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00")
            header = b""
            while b"\r\n\r\n" not in header and len(header) < 4096:
                chunk = sock.recv(min(1024, 4096 - len(header)))
                if not chunk:
                    return
                header += chunk
            if b"\r\n\r\n" not in header or not header.startswith(b"GET /pg-probe HTTP/"):
                return
            body = b"PG_PODKOP_LAB_PEER_OK\n"
            sock.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: "
                         + str(len(body)).encode() + b"\r\n\r\n" + body)
            print("PASS_LAB_PEER_FIXED_TARGET", flush=True)
        except (OSError, EOFError):
            return


if __name__ == "__main__":
    with socketserver.TCPServer(("127.0.0.1", 19080), Peer) as server:
        print("LAB_PEER_READY", flush=True)
        server.serve_forever()
