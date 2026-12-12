#!/usr/bin/env bash
# Exit codes: 0 healthy, 1 cannot read cert, 2 expired/expiring, 3 stale (disk != wire), 4 broken chain
cd "$(dirname "$0")/.."
HOST=${HOST:-localhost}; PORT=${PORT:-8443}
CRT=${CRT:-certs/site.crt}; ROOT=${ROOT:-certs/root_ca.crt}
MIN=${MIN_REMAINING:-60}

out=$(openssl s_client -connect "$HOST:$PORT" -servername "$HOST" -CAfile "$ROOT" </dev/null 2>&1)
wire_pem=$(echo "$out" | openssl x509 2>/dev/null)
if [ -z "$wire_pem" ]; then echo "CRITICAL: cannot read certificate from $HOST:$PORT"; exit 1; fi

wire_serial=$(echo "$wire_pem" | openssl x509 -noout -serial | cut -d= -f2)
wire_end=$(echo "$wire_pem" | openssl x509 -noout -enddate | cut -d= -f2)
remaining=$(( $(date -d "$wire_end" +%s) - $(date +%s) ))
rc=0

if [ "$remaining" -lt 0 ]; then
  echo "CRITICAL [expired]: wire cert expired ${remaining#-}s ago"; rc=2
elif [ "$remaining" -lt "$MIN" ]; then
  echo "WARNING  [expiring]: only ${remaining}s left (threshold ${MIN}s)"; rc=2
else
  echo "OK       [expiry]: ${remaining}s left"
fi

disk_serial=$(openssl x509 -in "$CRT" -noout -serial 2>/dev/null | cut -d= -f2)
if [ "$disk_serial" != "$wire_serial" ]; then
  echo "CRITICAL [stale]: disk serial ($disk_serial) != wire serial ($wire_serial), reload missed?"; rc=3
else
  echo "OK       [serial]: disk and wire match"
fi

verify=$(echo "$out" | grep -m1 "Verify return code")
if echo "$verify" | grep -qE "code: (19|20|21)"; then
  echo "CRITICAL [chain]: $verify"; rc=4
else
  echo "OK       [chain]: $verify"
fi
exit $rc
