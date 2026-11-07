#!/usr/bin/env python3
"""EzerPhone push gateway: the one place that holds the APNs key of the app's publisher.

  POST /v1/register  {"token": hex VoIP token, "env": "production"|"sandbox", ["id", "secret"]}
                     -> {"ok": true, "id": ..., "secret": ...}
      The app registers its device token and gets an opaque id and a secret. With id+secret given, the token of
      that id is replaced (token rotation) and the same id/secret come back.
  POST /v1/wake      {"id", "secret", "ext": number, "caller": number}
                     -> 200 push sent | 401 wrong secret | 404 unknown id | 410 token dead (forget this id) |
                        429 too many pushes | 502 APNs trouble | 503 gateway has no APNs key yet
      Called by a PBX: the app gave it the id and secret together with its account, so the PBX never sees the
      device token. The secret is HMAC(GATEWAY_SECRET, id): nothing but the token is stored here.
  GET  /healthz      ok

Config (environment): GATEWAY_SECRET (hex, >= 32 bytes), APNS_KEY_FILE, APNS_KEY_ID, APNS_TEAM_ID, APNS_TOPIC
(bundle id + ".voip"); optional GATEWAY_BIND (default 127.0.0.1), GATEWAY_PORT (8450), GATEWAY_DATA
(/var/lib/ezer-gateway/tokens.json), GATEWAY_TRUST_XFF=1 when a reverse proxy in front terminates TLS.
Plain HTTP on purpose: put it behind a TLS reverse proxy. Python 3.11+, see ezer_apns.py for dependencies.
"""
import base64, hashlib, hmac, http.server, json, os, re, secrets, sys, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ezer_apns

TOKEN_RE = re.compile(r"[0-9a-fA-F]{64,200}")
ID_RE = re.compile(r"[A-Za-z0-9_-]{22}")
EXT_RE = re.compile(r"[0-9]{3,12}")
MAX_ENTRIES = 200_000
MAX_BODY = 4096


class Gateway:
    def __init__(self, secret, data_file, apns):
        self.secret = secret
        self.data_file = data_file
        self.apns = apns
        self.lock = threading.Lock()
        self.db = self._load()
        self.hits = {}                    # key -> [timestamps]

    def _load(self):
        try:
            with open(self.data_file) as f:
                return json.load(f)
        except (FileNotFoundError, ValueError):
            return {}

    def _save(self):
        os.makedirs(os.path.dirname(self.data_file), exist_ok=True)
        tmp = self.data_file + ".tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            json.dump(self.db, f)
        os.replace(tmp, self.data_file)

    def secret_for(self, ident):
        mac = hmac.new(self.secret, ident.encode(), hashlib.sha256).digest()[:24]
        return base64.urlsafe_b64encode(mac).rstrip(b"=").decode()

    def _allowed(self, key, limit, per=60):
        now = time.time()
        recent = [t for t in self.hits.get(key, []) if now - t < per]
        if len(recent) >= limit:
            self.hits[key] = recent
            return False
        recent.append(now)
        self.hits[key] = recent
        if len(self.hits) > 50_000:           # forget idle keys
            self.hits = {k: v for k, v in self.hits.items() if v and now - v[-1] < per}
        return True

    def register(self, d, client):
        token, env = str(d.get("token", "")), str(d.get("env", "production"))
        if not TOKEN_RE.fullmatch(token) or env not in ezer_apns.HOSTS:
            return 400, {"ok": False, "error": "bad token"}
        ident, secret = str(d.get("id", "")), str(d.get("secret", ""))
        with self.lock:
            if ident:
                if not ID_RE.fullmatch(ident) or not hmac.compare_digest(secret, self.secret_for(ident)):
                    return 401, {"ok": False, "error": "denied"}
            else:
                if not self._allowed("reg:" + client, 20):
                    return 429, {"ok": False, "error": "try later"}
                if len(self.db) >= MAX_ENTRIES:
                    return 503, {"ok": False, "error": "full"}
                ident = base64.urlsafe_b64encode(secrets.token_bytes(16)).rstrip(b"=").decode()
            self.db[ident] = {"token": token.lower(), "env": env, "updated": int(time.time())}
            self._save()
        return 200, {"ok": True, "id": ident, "secret": self.secret_for(ident)}

    def wake(self, d):
        ident, secret = str(d.get("id", "")), str(d.get("secret", ""))
        ext = str(d.get("ext", ""))
        caller = re.sub(r"[^0-9]", "", str(d.get("caller", "")))[:20]
        if not ID_RE.fullmatch(ident) or not hmac.compare_digest(secret, self.secret_for(ident)):
            return 401, {"ok": False, "error": "denied"}
        if not EXT_RE.fullmatch(ext):
            return 400, {"ok": False, "error": "bad number"}
        with self.lock:
            entry = self.db.get(ident)
            if not entry:
                return 404, {"ok": False, "error": "unknown"}
            if not self._allowed("wake:" + ident, 10):
                return 429, {"ok": False, "error": "too many"}
        if not self.apns.configured:
            return 503, {"ok": False, "error": "no key"}
        status, reason = self.apns.send(entry["token"], entry["env"], ext, caller)
        if status == 200:
            return 200, {"ok": True}
        print("apns %s for %s: %s" % (status, ident[:6], reason), flush=True)
        if ezer_apns.dead_token(status, reason):
            with self.lock:
                if self.db.get(ident, {}).get("token") == entry["token"]:
                    self.db.pop(ident, None)
                    self._save()
            return 410, {"ok": False, "error": "dead"}
        return 502, {"ok": False, "error": "apns"}


def make_handler(gw, trust_xff):
    class H(http.server.BaseHTTPRequestHandler):
        timeout = 15
        server_version = "ezergateway"
        sys_version = ""

        def _send(self, code, obj):
            body = (obj if isinstance(obj, str) else json.dumps(obj)).encode()
            self.send_response(code)
            self.send_header("Content-Type", "text/plain" if isinstance(obj, str) else "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def client(self):
            if trust_xff:
                return self.headers.get("X-Forwarded-For", "").split(",")[0].strip() or self.client_address[0]
            return self.client_address[0]

        def do_GET(self):
            self._send(200, "ok") if self.path == "/healthz" else self._send(404, "not found")

        def do_POST(self):
            if self.path not in ("/v1/register", "/v1/wake"):
                return self._send(404, "not found")
            n = int(self.headers.get("Content-Length") or 0)
            if n <= 0 or n > MAX_BODY:
                return self._send(400, {"ok": False})
            try:
                d = json.loads(self.rfile.read(n))
                if not isinstance(d, dict):
                    raise ValueError
            except ValueError:
                return self._send(400, {"ok": False})
            code, obj = gw.register(d, self.client()) if self.path == "/v1/register" else gw.wake(d)
            self._send(code, obj)

        def log_message(self, *a):
            pass
    return H


def main():
    secret = bytes.fromhex(os.environ["GATEWAY_SECRET"])
    if len(secret) < 32:
        sys.exit("GATEWAY_SECRET must be at least 32 bytes of hex")
    apns = ezer_apns.Apns(*(os.environ.get(k, "") for k in ("APNS_KEY_FILE", "APNS_KEY_ID", "APNS_TEAM_ID", "APNS_TOPIC")))
    gw = Gateway(secret, os.environ.get("GATEWAY_DATA", "/var/lib/ezer-gateway/tokens.json"), apns)
    srv = http.server.ThreadingHTTPServer((os.environ.get("GATEWAY_BIND", "127.0.0.1"), int(os.environ.get("GATEWAY_PORT", "8450"))),
                                          make_handler(gw, os.environ.get("GATEWAY_TRUST_XFF") == "1"))
    srv.daemon_threads = True
    print("gateway up, APNs %s" % ("configured" if apns.configured else "NOT configured"), flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
