#!/usr/bin/env bash
# Chain-verify the Mobile-ID sample leaves, check them against the profile of the
# certificates SK DEMO issues under TEST of EID-Q 2021E (docs §3.2), and decode them.
# Read-only. Build first with:
#   pki/scripts/build-mobileid.sh
source "$(dirname "$0")/../lib/common.sh"
cd_out

ROOT="ca/community-rootg1e/community-rootg1e.crt"
INTER="community-eidq2021e"
IFS=$'\t' read -r CODE SURNAME GIVEN <<<"$(sample_identity "$INTER")"
L="leaves/mobileid/$INTER/PNOEE-$CODE"

decode() {  # decode <label> <crt>
  echo
  echo "########## $1 ##########"
  openssl x509 -in "$2" -noout -text -nameopt utf8,sep_comma_plus \
    -certopt no_pubkey,no_sigdump,no_version,no_serial,no_validity,no_aux 2>&1 \
    | grep -vE '^\s*$'
}

if [ ! -f "$L/PNOEE-$CODE-auth.crt" ] || [ ! -f "$L/PNOEE-$CODE-sign.crt" ]; then
  warn "no Mobile-ID sample leaves under $L"
  warn "build them first:  pki/scripts/build-mobileid.sh"
  exit 0
fi

echo "===== CHAIN VERIFICATION ====="
for t in auth sign; do
  printf '%-64s ' "verify: $INTER $t"
  openssl verify -CAfile "$ROOT" -untrusted "ca/$INTER/$INTER.crt" "$L/PNOEE-$CODE-$t.crt"
done

# --- profile checks ---------------------------------------------------------
load_ca "$INTER"   # LEAF_* knobs: what the issuer's env says the leaves are
fail=0
check() {  # check <label> <expected> <actual>
  if [ "$2" = "$3" ]; then
    echo "  PASS: $1"
  else
    echo "  FAIL: $1"; echo "        expected: $2"; echo "        actual:   $3"; fail=1
  fi
}
epoch() {  # epoch <notBefore=|notAfter= line of `x509 -dateopt iso_8601`> -> seconds
  local d="${1#*=}"
  date -u -d "${d%Z}" +%s 2>/dev/null || echo 0
}

# Extensions in certificate order, by the names `openssl asn1parse` gives their OIDs.
EXT_NAMES='X509v3 Basic Constraints|X509v3 Authority Key Identifier|Authority Information Access|X509v3 Certificate Policies|qcStatements|X509v3 CRL Distribution Points|X509v3 Subject Key Identifier|X509v3 Key Usage|X509v3 Extended Key Usage|X509v3 Subject Alternative Name|X509v3 Subject Directory Attributes'
EXT_AUTH='X509v3 Basic Constraints|X509v3 Authority Key Identifier|Authority Information Access|X509v3 Certificate Policies|X509v3 CRL Distribution Points|X509v3 Subject Key Identifier|X509v3 Key Usage'
EXT_SIGN='X509v3 Basic Constraints|X509v3 Authority Key Identifier|Authority Information Access|X509v3 Certificate Policies|qcStatements|X509v3 CRL Distribution Points|X509v3 Subject Key Identifier|X509v3 Key Usage'

echo
echo "===== PROFILE (as SK DEMO's Mobile-ID leaves under EID-Q 2021E) ====="
for t in auth sign; do
  crt="$L/PNOEE-$CODE-$t.crt"
  text="$(openssl x509 -in "$crt" -noout -text -nameopt utf8,sep_comma_plus)"

  check "$t: signed ecdsa-with-SHA256" "ecdsa-with-SHA256" \
    "$(awk '/Signature Algorithm:/ {print $3; exit}' <<<"$text")"
  check "$t: key on NIST P-256" "prime256v1" \
    "$(awk '/ASN1 OID:/ {print $3; exit}' <<<"$text")"

  serial="$(openssl x509 -in "$crt" -noout -serial)"; serial="${serial#serial=}"
  check "$t: serial number of $LEAF_SERIAL_BYTES bytes" "$((LEAF_SERIAL_BYTES * 2)) hex digits" "${#serial} hex digits"

  nb="$(epoch "$(openssl x509 -in "$crt" -noout -startdate -dateopt iso_8601)")"
  na="$(epoch "$(openssl x509 -in "$crt" -noout -enddate   -dateopt iso_8601)")"
  check "$t: validity of 1830 days less one second" "$LEAF_VALIDITY_SECONDS" "$((na - nb))"

  subject="$(openssl x509 -in "$crt" -noout -subject -nameopt sep_multiline,lname,utf8)"
  check "$t: subject order" "countryName commonName surname givenName serialNumber" \
    "$(sed -n 's/^[[:space:]]\{1,\}\([A-Za-z]*\)=.*/\1/p' <<<"$subject" | tr '\n' ' ' | sed 's/ $//')"
  check "$t: CN is GIVENNAME,SURNAME" "$GIVEN,$SURNAME" \
    "$(sed -n 's/^[[:space:]]\{1,\}commonName=//p' <<<"$subject")"

  exts="$(openssl asn1parse -in "$crt" | sed -n 's/.*OBJECT  *:\(.*\)$/\1/p' \
            | sed 's/^1\.3\.6\.1\.5\.5\.7\.1\.3$/qcStatements/' \
            | grep -E "^($EXT_NAMES)$" | tr '\n' '|' | sed 's/|$//' || true)"
  if [ "$t" = auth ]; then
    check "$t: extensions and their order (no EKU, no SAN, no qcStatements)" "$EXT_AUTH" "$exts"
    check "$t: keyUsage" "critical: Digital Signature" \
      "$(awk '/X509v3 Key Usage:/ {c=$NF; getline; sub(/^ +/, ""); print c ": " $0; exit}' <<<"$text")"
  else
    check "$t: extensions and their order (no EKU, no SAN)" "$EXT_SIGN" "$exts"
    check "$t: keyUsage" "critical: Non Repudiation" \
      "$(awk '/X509v3 Key Usage:/ {c=$NF; getline; sub(/^ +/, ""); print c ": " $0; exit}' <<<"$text")"
  fi
done

echo
echo "===== decoded (auth = no qcStatements; sign = qcStatements) ====="
decode "$INTER AUTH" "$L/PNOEE-$CODE-auth.crt"
decode "$INTER SIGN" "$L/PNOEE-$CODE-sign.crt"

[ "$fail" = 0 ] || die "Mobile-ID profile checks failed (see FAIL above)"
