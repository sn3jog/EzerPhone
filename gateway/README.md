# EzerPhone push gateway

Apple allows only the publisher of an app to send it a VoIP push, with one APNs key. So that any PBX can still wake
EzerPhone, the publisher runs this small gateway; the PBX never sees the device token.

```
phone ──register token──────────────▶ gateway   (gets id + secret)
phone ──account + gateway,id,secret─▶ PBX        POST <pbx>/push.php
call to the number: PBX ──wake(id, secret, number, caller)─▶ gateway ──VoIP push──▶ APNs ──▶ phone
phone: reports the call to CallKit, registers again, the PBX then delivers the INVITE
```

## API (`ezer_gateway.py`)
- `POST /v1/register` `{"token": hex, "env": "production"|"sandbox", ["id","secret"]}` -> `{"ok":true,"id","secret"}`.
  With `id`+`secret` the token of that id is replaced (token rotation).
- `POST /v1/wake` `{"id","secret","ext","caller"}` -> `200` sent, `401` wrong secret, `404` unknown id, `410` token dead
  (forget the id), `429` too many (10/min per id), `502` APNs trouble, `503` no APNs key configured.
- `GET /healthz`.

The secret is `HMAC-SHA256(GATEWAY_SECRET, id)`, so only tokens are stored (`tokens.json`, mode 0600).

## Install (Debian/Ubuntu)
```
apt install python3-httpx python3-h2 python3-cryptography
useradd -r -s /usr/sbin/nologin ezergateway
install -d /usr/local/lib/ezer-gateway /etc/ezer-gateway
install -m 644 ezer_gateway.py ezer_apns.py /usr/local/lib/ezer-gateway/
install -m 644 ezer-gateway.service /etc/systemd/system/
install -m 640 -o root -g ezergateway AuthKey_XXXX.p8 /etc/ezer-gateway/apns.p8
cat > /etc/ezer-gateway/env <<ENV
GATEWAY_SECRET=$(openssl rand -hex 32)
APNS_KEY_FILE=/etc/ezer-gateway/apns.p8
APNS_KEY_ID=<Key ID>
APNS_TEAM_ID=<Team ID>
APNS_TOPIC=<bundle id>.voip
GATEWAY_TRUST_XFF=1
ENV
chmod 640 /etc/ezer-gateway/env && chgrp ezergateway /etc/ezer-gateway/env
systemctl enable --now ezer-gateway
```
Keep `GATEWAY_SECRET` for good: changing it invalidates every secret handed out. Put a TLS reverse proxy in front
(nginx `proxy_pass http://127.0.0.1:8450;` with `proxy_set_header X-Forwarded-For $remote_addr;`) and give the app that
URL as `SecretsConfig.pushGateway` before building.

## What a PBX needs
Accept `POST /push.php` from the app (`{"u": number, "p": SIP password, "gw", "id", "secret"}`, verify the password,
store `gw/id/secret`, accept only gateways you trust), and on a call to that number call `/v1/wake`, then wait until the
phone has registered again before dialling. `ops/server` in the private repository has a working Asterisk implementation.

## Tests
`python3 test_gateway.py`
