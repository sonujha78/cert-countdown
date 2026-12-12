#!/bin/sh
CA=https://cc-step-ca:9000
ROOT=/certs/root_ca.crt
CRT=/certs/site.crt
KEY=/certs/site.key
echo "$(date -u +%T) renewer started"
while true; do
  if step certificate needs-renewal "$CRT" --expires-in 150s >/dev/null 2>&1; then
    if step ca renew "$CRT" "$KEY" --ca-url "$CA" --root "$ROOT" --force >/dev/null 2>&1; then
      echo "$(date -u +%T) renewed via mTLS"
    else
      echo "$(date -u +%T) renew failed (cert expired?), re-issuing from CA"
      step ca certificate localhost "$CRT" "$KEY" --ca-url "$CA" --root "$ROOT" \
        --provisioner admin --provisioner-password-file /secrets/provisioner_password \
        --not-after 5m --force >/dev/null 2>&1 && echo "$(date -u +%T) re-issued"
    fi
    chmod 644 "$CRT"
    kill -HUP 1 && echo "$(date -u +%T) nginx reloaded"
  fi
  sleep 20
done
