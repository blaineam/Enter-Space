# Android signing identity

Package: `io.github.blaineam.enterspacelight`. Release APKs are signed in CI from the
`ANDROID_KEYSTORE_BASE64` / `ANDROID_KEYSTORE_PASSWORD` repository secrets; the keystore
itself is never in the repo. Fingerprints of the certificate that signed v0.3.0
(`apksigner verify --print-certs`, certificate DN `CN=Enter Space Light`):

- SHA-256: `8eb7767d97dca0fc98682b59307c2f76d6a33ddf03f35bb983923531bb5862e0`
- SHA-1: `84a44049b28dafbba6683599585d0d6ea94621bc`

Used for Google's Android developer verification (Play Console → Manage account →
Android developer verification). Keep an offline copy of the keystore: losing it means
losing the ability to ship updates under this identity.
