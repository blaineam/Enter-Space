# Security Audit

- **Last audit:** 2026-12-09 (AI-assisted, Claude, iterative loop)
- **Audited commit:** 2fbbb2c10cfa40f9a51ecf803b10911f148920f0
- **Result:** clean with accepted risks
- **Method:** see AUDIT-PROMPT.md template (checklist + fix-until-clean loop)

## Findings fixed
| # | Severity | Area | Summary | Fix commit |
|---|----------|------|---------|------------|
| 1 | Medium | Path traversal | Restoring a backup used file paths from the manifest stored on the backup destination. A tampered or shared destination could list `../` or absolute paths and make a restore write outside the chosen folder. `backup.SafeRel` now rejects such paths (reported as failed items), with a unit test. | 2fbbb2c |
| 2 | Low | CSRF/Origin | The API's origin check accepted any `http://localhost:*` origin; it now accepts only this daemon's own port (the X-ESL header, session cookie and Host check were already in place). | 2fbbb2c |
| 3 | Low | Validation | Drive names `.` and `..` are rejected (they would resolve to the mount root's parent). | 2fbbb2c |
| 4 | Low | Supply chain | GitHub Actions in ci.yml and release.yml pinned to commit SHAs (were version tags). | 2fbbb2c |

go vet, go test ./..., govulncheck (0 called vulnerabilities) and gitleaks over full history (no leaks) were clean. e2e mount tests were not run locally (CI/Soren own them).

## Accepted risks (do not re-raise)
- Local control UI is served on 127.0.0.1 with one-time login codes, bearer token in a 0600 api.json, Host/Origin/X-ESL checks and CSP; any process running as the same user can read api.json and drive the daemon. That is the user's own trust boundary.
- `PUT /api/rclone-conf` and the rclone config flow let an authenticated UI user write arbitrary rclone configuration (including rclone backends that run commands such as `crypt`/`sftp` with `ssh` option). Same boundary as above.
- Android `MANAGE_EXTERNAL_STORAGE` is required to back up the phone's files; the DocumentsProvider is protected by `MANAGE_DOCUMENTS`.
- Windows installer bundles the unmodified WinFsp MSI after a pinned SHA-256 check.

## Owner action required
- None.

## History
| Date | Commit | Passes | Result |
|------|--------|--------|--------|
| 2026-12-09 | 2fbbb2c | 2 | clean with accepted risks |

## License worker follow-up (2026-12-14, `server/license-worker`; superseded by the Licensing service, never deployed)
| Severity | Finding | Fix |
|---|---|---|
| High | `/suite/*` verified Apple JWS only as "signed by something under the pinned root": no marker-OID check, no CA check on the issuers, no validity dates. Any certificate Apple issued under that root (including a developer certificate used as a fake intermediate) could sign a forged transaction or REFUND notification: guess-link someone else's subscription by id, or revoke other people's devices. | Chain must be leaf + intermediate + pinned root, every certificate valid now, issuers must be CAs and the leaf must not be, leaf marker `1.2.840.113635.100.6.11.1` and intermediate marker `1.2.840.113635.100.6.2.1` required. |
| Medium | Sandbox transactions were always accepted, so TestFlight testers and sandbox accounts (free) could unlock Ultimate on Windows/Android. | Production only unless `SUITE_ALLOW_SANDBOX=1`. |
| Low | Webhook verification used an empty key when the secret var was missing (WebCrypto happens to throw, which failed closed by accident). | Explicit refusal. |
| Low | A Lemon Squeezy test-mode order could mint a key if its variant id was mapped (the code tested a non-existent attribute). | Test-mode events are ignored. |

Accepted: the `revoked` list and per-subscription link lists are read-modify-write on KV (eventually consistent), so two simultaneous refunds or redeems can lose an entry; impact is one extra device or one missed revocation until the next event. No rate limiting on `/suite/*` (every state-changing route needs an Apple-signed JWS or a 40-bit single-use code). Deploy only after the first real App Store notification has been checked against the marker rule.
