import http.client, json, os, sys, tempfile, threading, unittest
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ezer_apns, ezer_gateway
import http.server


class FakeApns:
    configured = True
    def __init__(self): self.result, self.calls = (200, ""), []
    def send(self, token, env, ext, caller):
        self.calls.append((token, env, ext, caller)); return self.result


class GatewayTest(unittest.TestCase):
    def setUp(self):
        self.apns = FakeApns()
        self.gw = ezer_gateway.Gateway(b"s" * 32, os.path.join(tempfile.mkdtemp(), "t.json"), self.apns)
        self.srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), ezer_gateway.make_handler(self.gw, False))
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.tok = "ab" * 32

    def tearDown(self): self.srv.shutdown()

    def post(self, path, body):
        c = http.client.HTTPConnection("127.0.0.1", self.srv.server_port)
        c.request("POST", path, json.dumps(body)); r = c.getresponse()
        return r.status, json.loads(r.read())

    def register(self): return self.post("/v1/register", {"token": self.tok, "env": "sandbox"})[1]

    def test_register_and_wake(self):
        r = self.register(); self.assertTrue(r["ok"])
        st, _ = self.post("/v1/wake", {"id": r["id"], "secret": r["secret"], "ext": "123456", "caller": "+99 1"})
        self.assertEqual(st, 200); self.assertEqual(self.apns.calls, [(self.tok, "sandbox", "123456", "991")])

    def test_wrong_secret_and_unknown(self):
        r = self.register()
        self.assertEqual(self.post("/v1/wake", {"id": r["id"], "secret": "x", "ext": "123456"})[0], 401)
        other = self.gw.secret_for("A" * 22)
        self.assertEqual(self.post("/v1/wake", {"id": "A" * 22, "secret": other, "ext": "123456"})[0], 404)
        self.assertEqual(self.apns.calls, [])

    def test_token_rotation_keeps_id(self):
        r = self.register()
        r2 = self.post("/v1/register", {"token": "cd" * 32, "env": "production", "id": r["id"], "secret": r["secret"]})[1]
        self.assertEqual((r2["id"], r2["secret"]), (r["id"], r["secret"]))
        self.post("/v1/wake", {"id": r["id"], "secret": r["secret"], "ext": "123456"})
        self.assertEqual(self.apns.calls[0][:2], ("cd" * 32, "production"))
        self.assertEqual(self.post("/v1/register", {"token": self.tok, "env": "sandbox", "id": r["id"], "secret": "bad"})[0], 401)

    def test_dead_token_forgotten(self):
        r = self.register(); self.apns.result = (410, "Unregistered")
        self.assertEqual(self.post("/v1/wake", {"id": r["id"], "secret": r["secret"], "ext": "123456"})[0], 410)
        self.assertEqual(self.post("/v1/wake", {"id": r["id"], "secret": r["secret"], "ext": "123456"})[0], 404)

    def test_rate_limit_and_validation(self):
        r = self.register()
        codes = [self.post("/v1/wake", {"id": r["id"], "secret": r["secret"], "ext": "123456"})[0] for _ in range(12)]
        self.assertEqual(codes.count(200), 10); self.assertEqual(codes[-1], 429)
        self.assertEqual(self.post("/v1/register", {"token": "zz", "env": "sandbox"})[0], 400)
        self.assertEqual(self.post("/v1/register", {"token": self.tok, "env": "nope"})[0], 400)

    def test_no_key_yet(self):
        self.apns.configured = False; r = self.register()
        self.assertEqual(self.post("/v1/wake", {"id": r["id"], "secret": r["secret"], "ext": "123456"})[0], 503)


if __name__ == "__main__":
    unittest.main()
