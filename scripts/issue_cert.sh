#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
docker run --rm --network cc-net \
  -v "$PWD/certs:/certs" -v "$PWD/ca/data:/ca:ro" \
  smallstep/step-cli step ca certificate localhost /certs/site.crt /certs/site.key \
  --ca-url https://cc-step-ca:9000 --root /ca/certs/root_ca.crt \
  --provisioner admin --provisioner-password-file /ca/secrets/provisioner_password \
  --not-after "${1:-5m}" --force
