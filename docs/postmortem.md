# Postmortem: Certificate expiry after host suspend

## Summary
The HTTPS endpoint became unavailable because its 5-minute certificate expired while the host was suspended. The renewal daemon could not renew an already expired certificate, so the service stayed down until the certificate was re-issued manually. Monitoring detected it correctly.

## Impact
Lab service unavailable for the duration of the outage (clients got `certificate has expired`).

## Timeline (UTC)
- 13:57 Renewal daemon renews the certificate; next renewal planned in ~2m40s.
- ~13:58 Host suspended (laptop sleep); all containers frozen.
- 14:02 Certificate expires.
- 17:19 Host resumes; renewal daemon retries every minute and fails: `certificate expired`.
- 17:23 Blackbox probe reports `probe_success 0` with `x509: certificate has expired or is not yet valid`.
- 17:26 Manual recovery: fix file ownership, re-issue certificate, reload Nginx, restart renewer. Probe back to 1.

## Root cause
`step ca renew` authenticates with the existing certificate (mTLS). Once the certificate has expired, renewal is rejected. The daemon had no fallback to re-enroll.

## What went well
- Blackbox exporter showed the exact reason (`certificate has expired`).
- Disk-vs-wire serial comparison and `check_cert.sh` made diagnosis fast.

## What went wrong
- No fallback path when the certificate was already expired.
- No restart policy on the renewer container.
- Cert files written by the renewer were root-owned and unreadable for the operator.

## Action items (done)
1. Renewer rewritten (`renew/renew.sh`): renew via mTLS, re-issue from the CA if that fails, reload Nginx after every change.
2. `restart: unless-stopped` added.
3. Renewer sets `chmod 644` on the public certificate.
4. Verified by pausing the renewer past expiry and unpausing: the service self-healed.
5. Alerts added: `CertExpiringSoon`, `CertProbeFailing`.

## Related incidents reproduced in this lab
- A: certificate expired (fixed by re-issue + reload, then prevented by automation).
- B: renewed on disk but Nginx not reloaded (disk and wire serials differ).
- C: leaf-only chain (`unable to get local issuer certificate`), fixed by serving the full chain.

## Lessons
- Alert on `probe_success` as well as time-to-expiry; the expiry metric disappears once a probe fails.
- Always compare the certificate on the wire with the one on disk.
- Automation needs a recovery path for the state where it cannot self-renew.
