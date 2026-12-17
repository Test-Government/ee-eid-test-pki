#!/usr/bin/env bash
# Build the Mobile-ID issuers and a sample identity under each:
#   COMMUNITY TEST of SK ID Solutions ROOT G1E          (chain B, shared with Smart-ID)
#     └─ EID-Q 2021E   → Mobile-ID leaves (EC P-256)
#   COMMUNITY TEST of EE Certification Centre Root CA   (legacy chain B)
#     └─ EID-SK 2016   → legacy Mobile-ID leaves (EC P-256, signed sha256WithRSA)
#
# The sample identity is always issued, as for the ID-card: EC P-256 keygen is instant.
source "$(dirname "$0")/../lib/common.sh"
SCRIPTS="$PKI_DIR/scripts"

ROOT="community-rootg1e"
INTER="community-eidq2021e"
LEGACY_ROOT="community-eeccrca"
LEGACY_INTER="community-eidsk2016"

# The root is shared with Smart-ID. One that is already built is kept as it is: with
# FRESH_CA=1 gen-ca.sh mints a new root on every call, which would orphan the issuers
# build-smartid.sh has just signed with it.
if [ -f "$PKI_OUT/ca/$ROOT/$ROOT.crt" ] && [ -f "$PKI_OUT/ca/$ROOT/private/$ROOT.key" ] \
   && [ -f "$PKI_OUT/ca/$ROOT/ca.cnf" ]; then
  log "root $ROOT already built, keeping it"
else
  bash "$SCRIPTS/gen-ca.sh"  "$ROOT"
  bash "$SCRIPTS/gen-crl.sh" "$ROOT"
fi

log "=== building Mobile-ID issuer: $ROOT -> $INTER ==="
bash "$SCRIPTS/gen-ca.sh"  "$INTER"
bash "$SCRIPTS/gen-crl.sh" "$INTER"

log "=== building legacy Mobile-ID issuer: $LEGACY_ROOT -> $LEGACY_INTER ==="
bash "$SCRIPTS/gen-ca.sh"  "$LEGACY_ROOT"
bash "$SCRIPTS/gen-crl.sh" "$LEGACY_ROOT"
bash "$SCRIPTS/gen-ca.sh"  "$LEGACY_INTER"
bash "$SCRIPTS/gen-crl.sh" "$LEGACY_INTER"

for inter in "$INTER" "$LEGACY_INTER"; do
  IFS=$'\t' read -r code surname given <<<"$(sample_identity "$inter")"
  log "=== issuing sample Mobile-ID identity under $inter ==="
  bash "$SCRIPTS/gen-leaf.sh" "$inter" "$code" "$surname" "$given" auth
  bash "$SCRIPTS/gen-leaf.sh" "$inter" "$code" "$surname" "$given" sign
done

log "Mobile-ID chains built. Output under: $PKI_OUT"
