"""APNs sender shared by the push gateway and the PBX helper (ezer_push.py).

HTTP/2 + ES256 provider token, no third-party JWT library. Needs python3-httpx, python3-h2, python3-cryptography.
"""
import base64, json, time, uuid

HOSTS = {"production": "https://api.push.apple.com", "sandbox": "https://api.sandbox.push.apple.com"}


def _b64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode()


class Apns:
    def __init__(self, key_file, key_id, team_id, topic):
        self.key_file, self.key_id, self.team_id, self.topic = key_file, key_id, team_id, topic
        self._jwt, self._jwt_at, self._client = None, 0, None

    @property
    def configured(self):
        return all((self.key_file, self.key_id, self.team_id, self.topic))

    def _provider_token(self):
        """Apple wants the token renewed between every 20 and 60 minutes."""
        if self._jwt and time.time() - self._jwt_at < 2400:
            return self._jwt
        from cryptography.hazmat.primitives import hashes, serialization
        from cryptography.hazmat.primitives.asymmetric import ec
        from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature
        with open(self.key_file, "rb") as f:
            key = serialization.load_pem_private_key(f.read(), password=None)
        head = _b64(json.dumps({"alg": "ES256", "kid": self.key_id}).encode())
        body = _b64(json.dumps({"iss": self.team_id, "iat": int(time.time())}).encode())
        r, s = decode_dss_signature(key.sign(("%s.%s" % (head, body)).encode(), ec.ECDSA(hashes.SHA256())))
        self._jwt = "%s.%s.%s" % (head, body, _b64(r.to_bytes(32, "big") + s.to_bytes(32, "big")))
        self._jwt_at = time.time()
        return self._jwt

    def send(self, token, env, ext, caller):
        """VoIP push. Returns (http status or 0 on a network error, Apple's reason or the error text)."""
        if self._client is None:
            import httpx
            self._client = httpx.Client(http2=True, timeout=5.0)
        payload = {"aps": {"content-available": 1}, "ext": ext, "caller": caller, "uuid": str(uuid.uuid4())}
        headers = {"authorization": "bearer " + self._provider_token(), "apns-push-type": "voip", "apns-topic": self.topic,
                   "apns-priority": "10", "apns-expiration": str(int(time.time()) + 30)}
        try:
            r = self._client.post("%s/3/device/%s" % (HOSTS[env], token), json=payload, headers=headers)
        except Exception as e:
            return 0, str(e)
        reason = ""
        if r.status_code != 200:
            try:
                reason = r.json().get("reason", "")
            except ValueError:
                pass
        return r.status_code, reason


def dead_token(status, reason):
    """The app was removed or the token rotated: the stored token is useless."""
    return status == 410 or reason in ("BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic")
