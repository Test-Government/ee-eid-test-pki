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
# The CA signs it outside its database: no entry in db/index.txt, no step of db/serial (the
# serial is random, 16 bytes), so the certificates the CA issues are the same with and without
# a responder certificate, and nothing here races with a leaf being issued. Its status is
# never asked for: it carries id-pkix-ocsp-nocheck.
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

# Issue into temporary files and move them into place only when everything succeeded: a
# failed renewal leaves the certificate in use untouched.
newkey="$key.new"; newcrt="$crt.new"
rm -f "$newkey" "$newcrt" "$csr"
trap 'rm -f "$newkey" "$newcrt" "$csr"' EXIT
gen_key "$OCSP_SIGNER_KEY_ALG" "$OCSP_SIGNER_KEY_PARAM" "$newkey"

render_template "$TEMPLATE_DIR/ocsp-signer.cnf.tmpl" "$cnf" \
  "ORG_C=$ORG_C" "ORG_O=$ORG_O" "ORG_ORGID=$ORG_ORGID" "SIGNER_CN=$signer_cn"

openssl req -new -config "$cnf" -key "$newkey" -out "$csr"

# Random positive serial of exactly 16 bytes (first byte forced into 0x40-0x7F).
rnd="$(openssl rand -hex 16 | tr 'a-f' 'A-F')"
serial="$(printf '%02X%s' "$(( (16#${rnd:0:2} & 0x3F) | 0x40 ))" "${rnd:2}")"

openssl x509 -req -in "$csr" \
  -CA "$CA_HOME/$CA_ID.crt" -CAkey "$CA_HOME/private/$CA_ID.key" \
  -set_serial "0x$serial" \
  -extfile "$cnf" -extensions ext_ocsp_signer \
  "-$CA_DIGEST" -days "$OCSP_SIGNER_DAYS" \
  -out "$newcrt"
openssl verify -partial_chain -CAfile "$CA_HOME/$CA_ID.crt" "$newcrt" >/dev/null \
  || die "the new OCSP signer does not verify against '$CA_ID'"
annotate_cert "$newcrt"
mv -f "$newkey" "$key"
mv -f "$newcrt" "$crt"

log "done: $PKI_OUT/$crt"
