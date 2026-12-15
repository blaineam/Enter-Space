# Client certificates (mTLS)

Enter Space can present a TLS client certificate to a remote whose server
requires one (mutual TLS), for example a WebDAV or HTTP server behind a reverse
proxy that enforces client authentication.

## How it works

The feature uses rclone's own per-remote options; there is no separate TLS
layer. When a certificate is assigned to a remote, the app writes these keys
into that remote's section of `rclone.conf`:

| Remote type | Keys |
|---|---|
| WebDAV, HTTP and other types using rclone's shared HTTP transport | `override.client_cert`, `override.client_key`, `override.client_pass` (obscured), `override.ca_cert` |
| FTP | `client_cert`, `client_key` (plain keys, FTP has its own TLS options) |

`ca_cert` is optional and is only needed when the server certificate is not
signed by a CA the system already trusts.

## Storage

- The certificate, its private key and any passphrase are stored in the
  Keychain. They are iCloud-synced when sync is turned on.
- The files rclone reads live in the App Group container under `client-certs/`
  (`<uuid>.crt`, `<uuid>.key`, and the CA file when one is set). They are
  materialised from the Keychain items.

### Relative paths and the working directory

The paths written to `rclone.conf` are relative, for example
`client-certs/<uuid>.crt`. rclone resolves them against the process working
directory, and the app changes into the App Group container at startup.

This is deliberate. `rclone.conf` is synced between devices, and the App Group
container path differs per device (and per install). An absolute path written on
one device would point nowhere on another. A relative path stays valid as long as
each device materialises the files in its own `client-certs/`.

Consequence: anything that runs rclone against this config must run with the
App Group container as its working directory (the app, its extensions and the
helper do).

## Import formats

- PEM certificate plus a separate PEM private key.
- A combined PEM (certificate and key in one file).
- PKCS#12 (`.p12` / `.pfx`), converted to PEM on import.
- Encrypted private keys (for example PKCS#8 with AES-256) are supported. The
  passphrase is stored obscured in `client_pass` (`override.client_pass`).

## QA

```
soren run "Enter Space" client-cert-mtls
```

`Scripts/client-cert-mtls-qa.sh` is hermetic. It builds rclone from the fork
(cached per fork commit), generates a throwaway CA, server certificate
(SAN 127.0.0.1) and client certificates with openssl, starts a python3 server
requiring client certificates on a random loopback port, and asserts:

- a valid certificate with relative paths works from the right working directory;
- no certificate fails with `certificate required`;
- an untrusted (self-signed) client certificate is rejected;
- the wrong working directory cannot find the relative files;
- an encrypted key works with an obscured `client_pass` and fails with a wrong one;
- FTP-style plain `client_cert` keys are not used by an HTTP remote;
- a certificate on one remote does not apply to another remote in the same config;
- without `ca_cert` the server certificate is rejected by system trust.

It prints `SKIP` and exits 0 if go, openssl or python3 is missing.

Every assertion runs twice: against the python3 server (plain `http` backend)
and against `rclone serve webdav --client-ca` started through
`Scripts/mtls-stub.sh` (its own throwaway PKI, `webdav` backend).

### End to end through the app's code

```
soren run "Enter Space" client-cert-e2e
```

`Scripts/client-cert-e2e-qa.sh` runs `EnterSpaceTests/ClientCertificateE2ETests`
in the isolated `.syncqa` identity (same rules as `sync-engine`: a skip or a
short test count FAILS the suite). It starts the mTLS stub and a QA
`rclone rcd` built from the fork whose working directory is the certificate
root (the test sets `RcloneWorkingConfig.testDirectory` to the same directory,
so the relative `client-certs/<uuid>.crt` paths the app writes resolve as they
do in production). The addresses reach the sandboxed host through an
`info.json` in its container. The tests drive the real
`ClientCertificateManager` imports and `ClientCertificateApply` (through a
`RemoteConfigStore` that talks to the daemon over rc) and then list a real
`webdav` remote:

- PEM pair + CA bundle lists `hello.txt`; the stored paths are relative;
- None removes the options and the server answers `certificate required`;
- a certificate from another CA is rejected;
- a PKCS#12 bundle (`importPKCS12`, passphrase `testpw`) lists;
- an encrypted key lists with its passphrase (stored obscured) and fails with a
  wrong one; switching to a plain identity removes the stale `client_pass`;
- two remotes at the same URL: only the one with a certificate connects.

### Verifying by hand with the stub

`Scripts/mtls-stub.sh` is the same server for manual checks in the real app:

```
Scripts/mtls-stub.sh start      # https://localhost:18543, requires client certificates
Scripts/mtls-stub.sh verify     # proves the stub: trusted cert in, none/untrusted out
Scripts/mtls-stub.sh status     # URL, files directory and the steps below
Scripts/mtls-stub.sh stop
```

`status` prints the walkthrough: import `client.crt` + `client.key` (or
`client.p12` with passphrase `testpw`, or `client.crt` + `client-encrypted.key`
with passphrase `pw`, optionally `ca.crt` as the CA) under Settings > Client
Certificates, add a WebDAV remote at the printed URL, then Edit > Client
Certificate. `hello.txt` should list; with None it must fail with "certificate
required"; with `untrusted.crt`/`untrusted.key` it must be rejected. For a real
device start it with `--bind 0.0.0.0 --san IP:<the Mac's LAN or Tailscale
address>`. `MTLS_STUB_DIR` overrides where it keeps its files.

## Platforms

| Platform | Behaviour |
|---|---|
| macOS, iOS, iPadOS | Full: import, pick per remote (New and Edit), manage in Settings. The File Provider extension and FSKit mount read the same files. |
| Apple TV | Uses certificates, cannot import them. The files are written to `Library/Caches/rclone/client-certs` (the group root is read-only on tvOS) from the identities iCloud Keychain delivers; the TV app re-checks with backoff after launch because Keychain delivery can lag. Import and pick on a Mac or iPhone. |
| CarPlay | Streams through the iPhone app's own rclone, so a remote with a certificate works there as soon as it works on the phone. No separate setup. |
| Apple Watch | The watch never talks to remotes (it shows what the phone syncs), so there is nothing to configure. |

The working directory that makes the relative paths resolve is
`RcloneWorkingConfig.directoryURL` (the directory holding the working
rclone.conf), so the certificate files and the config always share a root.

## Known limits

- SFTP does not use this feature; it authenticates with SSH keys.
- A certificate is assigned per remote. Several remotes using the same
  certificate each get their own config entries.
- Deleting a certificate that remotes still use breaks those remotes: their
  config keeps pointing at files that no longer exist.
- The File Provider extension cannot read the Keychain. The app writes each
  certificate's files at launch and when iCloud delivers new data, so on a
  device that received a synced remote but whose app has not run since, the
  Files location cannot present the certificate until the app opens once.
