# Golden vectors

`swift-p256.json` holds signatures made by Swift (`SecKeyCreateSignature(.ecdsaSignatureMessageX962SHA256)` and
CryptoKit), which `test/auth.test.ts` ("Swift golden vectors") verifies. It is a frozen fixture: signatures are
randomized, so nothing regenerates it.

```json
{
  "generator": "DarkoRelayTests.RelaySignerVectorTests",
  "vectors": [
    {
      "name": "r has a leading 0x00",
      "pub": "<base64 X9.63 point, 65 bytes>",
      "message": "<the exact UTF-8 string signed, e.g. authMessage(...)>",
      "der": "<base64 X9.62 DER signature>",
      "fingerprint": "<optional: hex QUICIdentity.fingerprint(p256PublicKey:)>",
      "room": "<optional: hex SHA-256(\"darko-display.relay.v1|\" + fingerprint)>"
    }
  ]
}
```

Among them are an `r` and an `s` with a leading `0x00`, and an `r` and an `s` that encode in 31 bytes or fewer.
