# Golden vectors

`swift-p256.json` is written by a `DarkoRelayTests` case (Wave 2) from Swift
`SecKeyCreateSignature(.ecdsaSignatureMessageX962SHA256)` / CryptoKit, and checked by
`test/auth.test.ts` ("Swift golden vectors"). Until it exists that test is skipped.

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

Include at least one signature whose `r` needs a leading `0x00` and one whose `s` encodes
in 31 bytes or fewer.
