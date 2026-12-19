from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from sys import argv


class RedirectFixture(BaseHTTPRequestHandler):
    def do_GET(self):
        redirects = {
            "/same": "/small",
            "/cross": f"http://localhost:{self.server.server_port}/small",
            "/outside": "http://127.0.0.1:1/small",
            "/redirect-one": "/redirect-two",
            "/redirect-two": "/redirect-three",
            "/redirect-three": "/small",
        }
        location = redirects.get(self.path)
        if location:
            self.send_response(302)
            self.send_header("Location", location)
            self.send_header("Content-Length", "0")
            self.end_headers()
        elif self.path == "/small":
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"ok")
        else:
            self.send_error(404)


with ThreadingHTTPServer(("127.0.0.1", 0), RedirectFixture) as server:
    Path(argv[1]).write_text(str(server.server_port), encoding="utf-8")
    server.serve_forever()
