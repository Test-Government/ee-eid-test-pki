#!/usr/bin/env bash
# Issue (or keep) a CA's delegated OCSP responder certificate.
#   gen-ocsp-signer.sh <ca-id>
# The CA must already be built. Output, under <CA_HOME>/ocsp/:
#   <ca-id>-ocsp.key   responder key (EC P-256 by default)
#   <ca-id>-ocsp.crt   certificate issued by the CA: EKU id-kp-OCSPSigning (critical),
#                      id-pkix-ocsp-nocheck, CN "<CA CN> OCSP RESPONDER YYYYMM"
# The real Estonian eID responders sign with such a delegated certificate, not with the CA
# key (docs §4.3), and relying software checks for the EKU on whatever certificate signed the
# response. Unlike the CAs this one is never pinned: it chains to the pinned CA, so trust does
# not depend on it, and it is re-issued whenever it is missing, was issued by another CA key
# (FRESH_CA, new fixtures) or is within OCSP_SIGNER_RENEW_DAYS of expiry. Idempotent.
#
# Knobs (env): OCSP_SIGNER_DAYS (validity, default 365), OCSP_SIGNER_RENEW_DAYS (default 30),
# OCSP_SIGNER_KEY_ALG / OCSP_SIGNER_KEY_PARAM (default ec / prime256v1).
source "$(dirname "$0")/../lib/common.sh"

id="${1:?usage: gen-ocsp-signer.sh <ca-id>}"
cd_out
load_ca "$id"
[ -f "$CA_HOME/ca.cnf" ] && [ -f "$CA_HOME/$CA_ID.crt" ] || die "CA '$id' not built yet"

: "${OCSP_SIGNER_DAYS:=365}"
: "${OCSP_SIGNER_RENEW_DAYS:=30}"
: "${OCSP_SIGNER_KEY_ALG:=ec}"
: "${OCSP_SIGNER_KEY_PARAM:=prime256v1}"

d="$CA_HOME/ocsp"
key="$d/$CA_ID-ocsp.key"
crt="$d/$CA_ID-ocsp.crt"
cnf="$d/ocsp-signer.cnf"
csr="$d/$CA_ID-ocsp.csr"
mkdir -p "$d"
chmod 700 "$d" 2>/dev/null || true

# Keep a usable one: key present, issued by the CA as it is now, not about to expire.
if [ -f "$key" ] && [ -f "$crt" ] \
   && openssl verify -partial_chain -CAfile "$CA_HOME/$CA_ID.crt" "$crt" >/dev/null 2>&1 \
   && openssl x509 -in "$crt" -noout -checkend "$((OCSP_SIGNER_RENEW_DAYS * 86400))" >/dev/null 2>&1; then
  log "OCSP signer exists, keeping: $crt"
  exit 0
fi

signer_cn="$CA_CN OCSP RESPONDER $(date -u +%Y%m)"
log "issuing delegated OCSP signer: $signer_cn"

rm -f "$key" "$crt" "$csr"
gen_key "$OCSP_SIGNER_KEY_ALG" "$OCSP_SIGNER_KEY_PARAM" "$key"

render_template "$TEMPLATE_DIR/ocsp-signer.cnf.tmpl" "$cnf" \
  "ORG_C=$ORG_C" "ORG_O=$ORG_O" "ORG_ORGID=$ORG_ORGID" "SIGNER_CN=$signer_cn"

openssl req -new -config "$cnf" -key "$key" -out "$csr"

openssl ca -batch \
  -config "$CA_HOME/ca.cnf" \
  -extfile "$cnf" -extensions ext_ocsp_signer \
  -md "$CA_DIGEST" -days "$OCSP_SIGNER_DAYS" -notext \
  -in "$csr" -out "$crt"
annotate_cert "$crt"

log "done: $PKI_OUT/$crt"
