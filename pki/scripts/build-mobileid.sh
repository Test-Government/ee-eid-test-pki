#!/usr/bin/env bash
# Build the Mobile-ID issuer (chain B) and a sample identity:
#   COMMUNITY TEST of SK ID Solutions ROOT G1E
#     └─ EID-Q 2021E   → Mobile-ID leaves (EC P-256)
#
# The sample identity is always issued, as for the ID-card: EC P-256 keygen is instant.
source "$(dirname "$0")/../lib/common.sh"
SCRIPTS="$PKI_DIR/scripts"

ROOT="community-rootg1e"
INTER="community-eidq2021e"

# The root is shared with Smart-ID. One that is already built is kept as it is: with
# FRESH_CA=1 gen-ca.sh mints a new root on every call, which would orphan the issuers
# build-smartid.sh has just signed with it.
if [ -f "$PKI_OUT/ca/$ROOT/$ROOT.crt" ] && [ -f "$PKI_OUT/ca/$ROOT/private/$ROOT.key" ] \
   && [ -f "$PKI_OUT/ca/$ROOT/ca.cnf" ]; then
  log "root $ROOT already built, keeping it"
else
  bash "$SCRIPTS/gen-ca.sh"  "$ROOT"
  bash "$SCRIPTS/gen-crl.sh" "$ROOT"
  bash "$SCRIPTS/gen-ocsp-signer.sh" "$ROOT"
fi

log "=== building Mobile-ID issuer: $ROOT -> $INTER ==="
bash "$SCRIPTS/gen-ca.sh"  "$INTER"
bash "$SCRIPTS/gen-crl.sh" "$INTER"
bash "$SCRIPTS/gen-ocsp-signer.sh" "$INTER"

IFS=$'\t' read -r code surname given <<<"$(sample_identity "$INTER")"
log "=== issuing sample Mobile-ID identity under $INTER ==="
bash "$SCRIPTS/gen-leaf.sh" "$INTER" "$code" "$surname" "$given" auth
bash "$SCRIPTS/gen-leaf.sh" "$INTER" "$code" "$surname" "$given" sign

log "Mobile-ID chain built. Output under: $PKI_OUT"
