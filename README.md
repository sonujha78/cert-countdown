# Cert Countdown

**A TLS certificate expiry incident lab: reproduce, diagnose, fix, automate, monitor.**

![License: MIT](https://img.shields.io/badge/license-MIT-green)
![Docker Compose](https://img.shields.io/badge/runs%20on-Docker%20Compose-2496ED)
![No Kubernetes](https://img.shields.io/badge/kubernetes-not%20needed-lightgrey)

Expired TLS certificates are one of the most common (and most embarrassing) production outages. The pattern is almost always the same: renewal was manual or half-automated, nobody was alerted early enough, or the certificate was renewed on disk but the web server kept serving the old one.

This project reproduces that class of incident on a laptop, fixes it the way a production team would, and leaves behind automation, monitoring, alerting, a runbook and a postmortem. Everything runs locally with Docker Compose.

![Grafana dashboard: the sawtooth is the certificate being renewed automatically](docs/images/grafana-dashboard.png)

*The sawtooth is the real thing: every drop is a 5-minute certificate counting down, every jump is an automatic renewal. The site stayed `200 OK` the whole time.*

---

## Table of contents

1. [Why I built this](#why-i-built-this)
2. [What it does](#what-it-does)
3. [Architecture](#architecture)
4. [Tech stack](#tech-stack)
5. [Repository layout](#repository-layout)
6. [Quick start](#quick-start)
7. [Build story, step by step](#build-story-step-by-step)
8. [The four incidents](#the-four-incidents)
9. [Monitoring and alerting](#monitoring-and-alerting)
10. [check_cert.sh health check](#check_certsh-health-check)
11. [Design notes and honest trade-offs](#design-notes-and-honest-trade-offs)
12. [How this maps to production](#how-this-maps-to-production)
13. [What I learned](#what-i-learned)
14. [Cleanup](#cleanup)
15. [License](#license)

---

## Why I built this

Certificate outages are rarely caused by exotic bugs. They happen because a renewal step silently stops working, and nobody notices until customers do. I wanted a small, safe place where I could break this on purpose and practice the whole on-call loop: **detect, diagnose, fix, prevent**.

The trick that makes the lab practical: certificates are issued with a **5-minute lifetime**. Instead of waiting 90 days to see what happens at expiry, the failure shows up in minutes.

## What it does

- Runs a private certificate authority (**smallstep step-ca**) in Docker.
- Serves a small backend app over HTTPS through **Nginx**, using certificates from that CA.
- Reproduces three classic certificate incidents on demand, plus a fourth that happened for real during the build.
- Renews certificates automatically and reloads Nginx afterwards.
- Recovers on its own even when the certificate has already expired (re-issue fallback).
- Probes the endpoint with **Prometheus + Blackbox Exporter**, alerts through **Alertmanager**, and shows everything in **Grafana**.
- Ships a one-command health check (`scripts/check_cert.sh`) with distinct exit codes for each failure type.
- Includes a runbook and a postmortem in `docs/`.

## Architecture

```mermaid
flowchart LR
    subgraph Clients
        C["curl / browser"]
    end
    subgraph Edge
        N["Nginx<br/>TLS termination :8443"]
    end
    A["Backend app<br/>Python :8080"]
    subgraph PKI
        CA["step-ca<br/>private CA :9000"]
        R["Renewer<br/>renew.sh"]
    end
    subgraph Observability
        B["Blackbox Exporter<br/>:9115"]
        P["Prometheus<br/>:9090"]
        AM["Alertmanager<br/>:9093"]
        G["Grafana<br/>:3000"]
    end
    S["check_cert.sh"]

    C -->|HTTPS| N
    N -->|HTTP| A
    R -->|"renew via mTLS, or re-issue via admin provisioner"| CA
    R -->|"writes site.crt and key, then SIGHUP"| N
    B -->|"TLS probe"| N
    P -->|"scrape /probe"| B
    P -->|alerts| AM
    G -->|PromQL| P
    S -->|"openssl s_client + disk compare"| N
```

### How the renewer decides what to do

```mermaid
flowchart TD
    L["wake up every 20s"] --> Q{"less than 150s left<br/>or already expired?"}
    Q -- no --> L
    Q -- yes --> R{"renew over mTLS<br/>succeeds?"}
    R -- yes --> H["SIGHUP Nginx<br/>(reload certificate)"]
    R -- no --> I["re-issue from the CA<br/>using the admin provisioner"]
    I --> H
    H --> L
```

The renewer shares Nginx's PID namespace, so it can send `kill -HUP 1` to the Nginx master process without needing the Docker socket.

## Tech stack

| Tool | Role |
|------|------|
| Ubuntu + Docker Compose | Host and runtime for every component |
| Nginx | TLS-terminating reverse proxy |
| Python (standard library) | Tiny backend app behind Nginx |
| smallstep step-ca | Private certificate authority |
| step CLI (container) | Issues and renews certificates |
| OpenSSL | Inspection and diagnosis (`s_client`, `x509`, `verify`) |
| Prometheus + Blackbox Exporter | Probes the HTTPS endpoint, exposes `probe_ssl_earliest_cert_expiry` |
| Alertmanager | Receives alerts from Prometheus |
| Grafana | Dashboard (time to expiry, probe status) |
| Bash | `issue_cert.sh`, `renew.sh`, `check_cert.sh` |

## Repository layout

```
cert-countdown/
├── README.md
├── LICENSE
├── docker-compose.yml
├── app/               # tiny backend service (Python) + Dockerfile
├── nginx/             # nginx.conf (TLS config, full-chain certificate)
├── ca/                # step-ca data lives in ca/data (git-ignored)
├── certs/             # mounted volume with certs and keys (git-ignored)
├── renew/renew.sh     # renewal daemon with re-issue fallback
├── monitoring/        # prometheus.yml, alerts.yml, blackbox.yml, alertmanager.yml
├── grafana/           # provisioned datasource + dashboard JSON
├── scripts/           # issue_cert.sh, check_cert.sh
└── docs/              # runbook.md, postmortem.md, images/
```

Private keys, certificates and CA data are never committed. `.gitignore` covers `certs/`, `ca/data/`, `*.key`, `*.pem` and `.env`.

Ports used: `8443` (site), `9000` (CA), `9090` (Prometheus), `9115` (Blackbox), `9093` (Alertmanager), `3000` (Grafana). All containers, the network and the volume paths are prefixed `cc-` so they are easy to find and clean up.

## Quick start

Prerequisites: Docker, Docker Compose plugin, Git, OpenSSL, curl, Python 3.

```bash
git clone https://github.com/sonujha78/cert-countdown.git
cd cert-countdown
mkdir -p ca/data certs
```

**1. Start only the CA first.** The `renew` service mounts a password file that does not exist yet, so bring up the CA on its own:

```bash
docker compose up -d step-ca
sleep 15
docker logs cc-step-ca 2>&1 | grep -A1 "administrative password"
```

The admin password is printed once. Save it for the issue script (this file is git-ignored):

```bash
printf '%s' '<paste-the-admin-password-here>' > ca/data/secrets/provisioner_password
```

**2. Set the certificate lifetime to 5 minutes** and restart the CA:

```bash
python3 - << 'EOF'
import json
p = 'ca/data/config/ca.json'
c = json.load(open(p))
for pr in c['authority']['provisioners']:
    if pr['type'] == 'ACME':
        pr['claims'] = {"minTLSCertDuration": "5m", "maxTLSCertDuration": "1h", "defaultTLSCertDuration": "5m"}
json.dump(c, open(p, 'w'), indent=4)
EOF
docker restart cc-step-ca
```

**3. Trust the lab root CA (only inside the repo folder, never system-wide) and issue the first certificate:**

```bash
cp ca/data/certs/root_ca.crt certs/root_ca.crt
chmod 644 certs/root_ca.crt
./scripts/issue_cert.sh
```

**4. Start everything and test:**

```bash
docker compose up -d --build
sleep 20
curl --cacert certs/root_ca.crt https://localhost:8443/
./scripts/check_cert.sh; echo "exit=$?"
```

Open Grafana at http://localhost:3000/d/cert-countdown and Prometheus at http://localhost:9090.

## Build story, step by step

| # | Step | What happened |
|---|------|---------------|
| 1 | Repo | Public repo, MIT license, description and topics set |
| 2 | Skeleton | Cloned locally, folder layout and `.gitignore` (keys and certs never committed) |
| 3 | Prerequisites | Verified Docker, Compose, Git, OpenSSL, curl and that all lab ports were free |
| 4 | Private CA | Started step-ca in Docker, set the certificate lifetime to 5 minutes |
| 5 | Trust | Copied the lab root CA into `certs/` and used `curl --cacert`; nothing added to the system trust store |
| 6 | Service | Python backend + Nginx TLS proxy on `:8443`; first certificate issued with a step-cli container |
| 7 | Incident A | Watched the certificate expire live |
| 8 | Fix A | Diagnosed with `openssl`, re-issued and reloaded |
| 9 | Incident B | Renewed on disk without reloading Nginx |
| 10 | Fix B | Reloaded Nginx, compared disk and wire serials |
| 11 | Incident C | Served a leaf-only chain |
| 12 | Fix C | Served the full chain |
| 13 | Automation | Renewal daemon renews every ~3 minutes and reloads Nginx |
| 14 | Monitoring | Prometheus and Blackbox Exporter probing the endpoint |
| 15 | Alerting | Alert rules and Alertmanager |
| 16 | Alert test | Stopped the renewer on purpose and watched alerts fire |
| 17 | Hardening | Renewer rewritten with an expired-certificate fallback and restart policy |
| 18 | Proof | Paused the renewer past expiry; the system healed itself on unpause |
| 19 | Dashboard | Grafana dashboard provisioned as code |
| 20 | Health check | `check_cert.sh` tested against every failure type |
| 21 | Docs | Runbook and postmortem |

## The four incidents

### Incident A: the certificate expired

With a 5-minute lifetime, expiry happens while you watch. A loop hitting the site every 20 seconds:

```
17:22:51 200
17:23:11 curl: (60) SSL certificate OpenSSL verify result: certificate has expired (10)
```

Diagnosis and fix:

```bash
openssl s_client -connect localhost:8443 -servername localhost </dev/null 2>/dev/null | openssl x509 -noout -dates -serial
date -u
./scripts/issue_cert.sh
docker exec cc-nginx nginx -s reload
```

### Incident B: renewed on disk, never reloaded

The most deceptive variant, because `ls` shows a fresh file. The certificate on **disk** was valid, while the one on the **wire** (what clients get) was the old, expired one:

```
--- DISK ---   serial=5D975F5A59A1184D6D4789071246E18A   notAfter=12:07:39
--- WIRE ---   serial=A53EB1B9CEF8B78EA8CC62B562FABAEB   notAfter=12:06:06   (expired)
```

The site returned `000` once the wire certificate expired, even though a valid certificate was sitting on disk. Fix: reload Nginx, then confirm both serials match.

```bash
docker exec cc-nginx nginx -s reload
openssl x509 -in certs/site.crt -noout -serial
openssl s_client -connect localhost:8443 -servername localhost </dev/null 2>/dev/null | openssl x509 -noout -serial
```

**Lesson:** always compare the certificate on the wire with the one on disk. "Renewed" is not the same as "deployed".

### Incident C: broken certificate chain

Nginx was pointed at the leaf certificate only, without the intermediate:

```
curl: (60) SSL certificate OpenSSL verify result: unable to get local issuer certificate (20)
 0 s:CN=localhost
Verify return code: 21 (unable to verify the first certificate)
```

Some clients cache intermediates and keep working, which is why this one hides well in production. Fix: serve the full chain file (leaf + intermediate), then confirm two certificates are sent and `Verify return code: 0 (ok)`.

### Incident D: the real one (host suspend)

This was not planned. During the build the laptop went to sleep for several hours. The renewer's last successful renewal was at 13:57 UTC, the certificate expired at 14:02 UTC, and when the laptop woke up at 17:19 UTC the renewer failed on every attempt:

```
ERROR: error renewing certificate: The request lacked necessary authorization to be completed: certificate expired on 2026-12-12 14:02:28 +0000 UTC
```

Why: `step ca renew` authenticates with the existing certificate over mTLS. Once that certificate is expired, renewal is rejected, and there is nothing left to authenticate with. The Blackbox probe caught it with a precise reason (`x509: certificate has expired or is not yet valid`).

**The fix was to harden the renewer** (`renew/renew.sh`): try a normal renewal first, and if that fails, re-issue a fresh certificate from the CA using the admin provisioner, then reload Nginx. `restart: unless-stopped` was added too.

**Proof:** `docker pause cc-renew` (a good stand-in for laptop sleep), wait for the certificate to expire (`probe_success=0`), then `docker unpause`. Log output:

```
17:56:39 renew failed (cert expired?), re-issuing from CA
17:56:39 re-issued
17:56:39 nginx reloaded
```

and `probe_success` went back to `1` without any manual action.

## Monitoring and alerting

Blackbox Exporter probes `https://cc-nginx:8443` with the lab root CA and exposes `probe_success` and `probe_ssl_earliest_cert_expiry`. Prometheus evaluates two alert rules:

| Alert | Expression | Meaning |
|-------|-----------|---------|
| `CertExpiringSoon` | `probe_ssl_earliest_cert_expiry - time() < 90` for 15s | Renewal has stalled (the certificate normally has about 3 minutes left at its lowest) |
| `CertProbeFailing` | `probe_success == 0` for 30s | Expired certificate, broken chain, or server down |

Alerts were tested for real by stopping the renewer:

```
23:14:10 remaining=93s alerts=-
23:14:30 remaining=73s alerts=CertExpiringSoon:pending
23:14:50 remaining=53s alerts=CertExpiringSoon:firing
23:15:50 remaining=n/a  alerts=CertProbeFailing:pending
23:16:30 remaining=n/a  alerts=CertProbeFailing:firing
```

Note the last two lines: once the certificate expires the probe fails and the expiry metric disappears, so `CertExpiringSoon` goes away. That is exactly why an alert on `probe_success` is needed as well.

## check_cert.sh health check

One command that tells you which kind of certificate problem you have:

```bash
./scripts/check_cert.sh; echo "exit=$?"
```

| Exit code | Meaning |
|-----------|---------|
| 0 | Healthy |
| 1 | Cannot read a certificate from the endpoint |
| 2 | Expired or about to expire (default threshold 60s, override with `MIN_REMAINING`) |
| 3 | Stale: the certificate on disk differs from the one served (missed reload) |
| 4 | Broken chain or untrusted issuer |

Example output when the disk and wire serials differ:

```
OK       [expiry]: 272s left
CRITICAL [stale]: disk serial (61AD0C65...) != wire serial (61EA7BBF...), reload missed?
OK       [chain]: Verify return code: 0 (ok)
exit=3
```

The full response procedure for each code is in [`docs/runbook.md`](docs/runbook.md). The postmortem for the real incident is in [`docs/postmortem.md`](docs/postmortem.md).

## Design notes and honest trade-offs

- **Issuance uses the admin (JWK) provisioner, not ACME.** step-ca also exposes an ACME provisioner (enabled, with the same 5-minute lifetime), but ACME's HTTP-01 challenge needs the CA to reach the client by its hostname, which is awkward on a single-host Docker network. Using the JWK provisioner kept the lab simple while still exercising the real lifecycle (issue, renew, reload, expire). In production you would use ACME (certbot, cert-manager, ACM).
- **Renewal is mTLS-based** (`step ca renew`). That is efficient, but it needs a still-valid certificate, which is exactly what Incident D showed.
- **The provisioner password sits in a git-ignored file** that is mounted into the renewer. Fine for a lab; in production this belongs in a secrets manager.
- **The renewer runs as root** so it can signal the Nginx master process through the shared PID namespace. A production setup would prefer a proper reload API or an orchestrator-native mechanism.
- **Five-minute certificates are deliberately extreme.** They turn a 90-day failure mode into a failure you can watch in minutes.

## How this maps to production

| In this lab | In production |
|-------------|---------------|
| step-ca | Let's Encrypt, an internal CA, AWS ACM / Private CA |
| `renew.sh` + SIGHUP | certbot with a deploy hook, cert-manager on Kubernetes, ACM managed renewal |
| Blackbox probe on the endpoint | Same pattern, one probe per public hostname |
| `CertExpiringSoon` (< 90s) | Alert at 14 / 7 / 3 days before expiry |
| `check_cert.sh` | A runbook command or a scheduled synthetic check |
| Disk vs wire serial comparison | The first thing to check whenever "we renewed it but clients still fail" |

## What I learned

1. Short-lived certificates plus automation beat long-lived certificates plus calendar reminders.
2. Renewed is not deployed: always check the certificate on the wire, not on disk.
3. A missing intermediate hides well because some clients cache it. Always test with a clean trust store.
4. Alert on `probe_success` as well as on time-to-expiry, because the expiry metric disappears when the probe fails.
5. Automation needs a recovery path for the state where it cannot renew itself.
6. Hosts sleep, containers pause and daemons die. Restart policies and fallbacks are part of the design, not extras.

## Cleanup

Everything in this lab is prefixed `cc-`. To remove it completely:

```bash
docker compose down -v --remove-orphans
docker rmi cc-app:latest smallstep/step-ca smallstep/step-cli prom/prometheus prom/blackbox-exporter prom/alertmanager grafana/grafana nginx:1.27-alpine python:3.12-alpine
cd .. && sudo rm -rf cert-countdown
```

(Only remove an image if no other project of yours uses it.)

## License

[MIT](LICENSE)
