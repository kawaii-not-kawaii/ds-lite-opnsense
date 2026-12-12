#!/usr/bin/env python3
"""Registration server for freebsd_integration.sh: logs requests, always accepts.

usage: fake_provider.py <address> <port> <logfile> [<cert.pem> <key.pem>]
"""
import http.server
import socket
import ssl
import sys

address, port, logfile = sys.argv[1:4]


class Server(http.server.ThreadingHTTPServer):
    address_family = socket.AF_INET6


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(logfile, 'a') as log:
            log.write(f'{self.client_address[0]} {self.path} {self.headers.get("Authorization", "-")}\n')
        self.send_response(200)
        self.send_header('Content-Length', '3')
        self.end_headers()
        self.wfile.write(b'OK\n')

    def log_message(self, *args):
        pass


server = Server((address, int(port)), Handler)
if len(sys.argv) > 4:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(sys.argv[4], sys.argv[5])
    server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
