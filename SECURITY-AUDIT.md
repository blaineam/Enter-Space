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
