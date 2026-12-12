# Runbook: TLS Certificate Incidents

## 1. First step: triage in one command

```bash
./scripts/check_cert.sh; echo "exit=$?"
```

| Exit code | Meaning | Go to |
|-----------|---------|-------|
| 0 | Healthy | nothing to do |
| 1 | Cannot read a certificate from the endpoint | section 6 |
| 2 | Certificate expired or about to expire | section 2 |
| 3 | Certificate on disk differs from the one served (reload missed) | section 3 |
| 4 | Broken chain or untrusted issuer | section 4 |

## 2. Expired or expiring certificate (exit 2)

Symptoms: clients fail with `certificate has expired`; Prometheus alert `CertExpiringSoon` or `CertProbeFailing`.

1. Confirm what is served and the current time:
   ```bash
   openssl s_client -connect localhost:8443 -servername localhost </dev/null 2>/dev/null | openssl x509 -noout -dates -serial
   date -u
   ```
2. Check the renewer: `docker logs cc-renew --tail 20` (is it running, are there `renew failed` lines?).
3. A certificate that has already expired cannot be renewed over mTLS. Re-issue from the CA: `./scripts/issue_cert.sh` then `docker exec cc-nginx nginx -s reload`.
4. Verify: `./scripts/check_cert.sh` returns 0 and `probe_success` is 1 in Prometheus.
5. Find out why renewal stopped (host suspended, container stopped, CA unreachable).

## 3. Renewed on disk but not reloaded (exit 3)

Symptoms: `ls` shows a fresh certificate but clients still get the old one.

1. Compare serials: `openssl x509 -in certs/site.crt -noout -serial` (disk) vs `openssl s_client ... | openssl x509 -noout -serial` (wire).
2. Reload the server: `docker exec cc-nginx nginx -s reload`.
3. Verify serials match. The renewer sends a reload after each renewal; if it did not, check `docker logs cc-renew`.

## 4. Broken chain (exit 4)

Symptoms: some clients fail with `unable to get local issuer certificate`, others work (cached intermediates).

1. Count certificates the server sends: `openssl s_client -connect localhost:8443 -servername localhost -showcerts </dev/null 2>/dev/null | grep -c 'BEGIN CERTIFICATE'` (expected 2: leaf + intermediate).
2. Make sure Nginx uses the full chain file (`ssl_certificate /certs/site.crt`), not a leaf-only file.
3. Reload Nginx and re-run `check_cert.sh`.

## 5. Prevention in place

- Short-lived certificates (5 minutes) with automatic renewal and reload (`renew/renew.sh`).
- Re-issue fallback when the certificate is already expired.
- `restart: unless-stopped` on the renewer.
- Blackbox probe + alerts: `CertExpiringSoon` (under 90s left), `CertProbeFailing`.
- Grafana dashboard `Cert Countdown`.

## 6. Cannot read certificate (exit 1)

Check that Nginx is up (`docker ps`), port 8443 is mapped, and the CA container is running.
