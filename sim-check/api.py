import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        p = self.path.split("?")[0]
        if p == "/data/runtime.json": o = {"schemaVersion": 1, "monitor": "local"}
        elif p == "/api/auth/session": o = {"state": "configured", "authenticated": True, "localAccess": True}
        elif p == "/api/device/state": o = {"state": "parked", "maxAgeMs": 3000}
        elif p.startswith("/api/navigation"): o = {"enabled": True, "hasKey": True, "isMetric": False, "status": "noDestination", "revision": "1", "destination": None, "favorites": [], "recents": [], "location": None, "route": [], "instruction": None}
        else: o = {"page": "hub", "view": "search", "parked": True, "rows": []}
        b = json.dumps(o).encode()
        self.send_response(200); self.send_header("content-type", "application/json"); self.send_header("content-length", str(len(b))); self.end_headers(); self.wfile.write(b)
    do_POST = do_GET
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
