from http.server import BaseHTTPRequestHandler, HTTPServer
import json, socket

class H(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"service": "cert-countdown-app", "host": socket.gethostname(), "status": "ok"}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass

HTTPServer(("0.0.0.0", 8080), H).serve_forever()
