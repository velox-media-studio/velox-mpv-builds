#!/usr/bin/env python3
"""Serve a directory over HTTP on 127.0.0.1 and publish the chosen port."""
import http.server
import os
import sys


class Handler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass


def main():
    if len(sys.argv) != 3:
        print("usage: http_server.py <dir> <port-file>", file=sys.stderr)
        return 2
    directory, port_file = sys.argv[1], sys.argv[2]
    handler = lambda *args, **kwargs: Handler(  # noqa: E731
        *args, directory=directory, **kwargs
    )
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    tmp = port_file + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write(str(server.server_address[1]))
    os.replace(tmp, port_file)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
