#!/usr/bin/env bash
# Chain-verify the Mobile-ID sample leaves of both issuers, check them against the profile
# of the certificates SK DEMO issues under TEST of EID-Q 2021E (docs §3.2) and under
# TEST of EID-SK 2016 (docs §3.2b), and decode them.
# Read-only. Build first with:
#   pki/scripts/build-mobileid.sh
source "$(dirname "$0")/../lib/common.sh"
cd_out

INTERS=(community-eidq2021e community-eidsk2016)

decode() {  # decode <label> <crt>
  echo
  echo "########## $1 ##########"
  openssl x509 -in "$2" -noout -text -nameopt utf8,sep_comma_plus \
    -certopt no_pubkey,no_sigdump,no_version,no_serial,no_validity,no_aux 2>&1 \
    | grep -vE '^\s*$'
}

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
# The legacy issuer's leaves (LEAF_PROFILE=eidsk2016): another order, qcStatements on both.
EXT_AUTH_EIDSK2016='X509v3 Basic Constraints|X509v3 Key Usage|X509v3 Certificate Policies|X509v3 Subject Key Identifier|X509v3 Authority Key Identifier|Authority Information Access|qcStatements'
EXT_SIGN_EIDSK2016='X509v3 Basic Constraints|X509v3 Key Usage|X509v3 Certificate Policies|X509v3 Subject Key Identifier|qcStatements|X509v3 Authority Key Identifier|Authority Information Access'

checked=0
for INTER in "${INTERS[@]}"; do
  load_ca "$INTER"   # CA_PARENT + the LEAF_* knobs: what the issuer's env says the leaves are
  ROOT="ca/$CA_PARENT/$CA_PARENT.crt"
  IFS=$'\t' read -r CODE SURNAME GIVEN <<<"$(sample_identity "$INTER")"
  L="leaves/mobileid/$INTER/PNOEE-$CODE"

  if [ ! -f "$L/PNOEE-$CODE-auth.crt" ] || [ ! -f "$L/PNOEE-$CODE-sign.crt" ]; then
    warn "no Mobile-ID sample leaves under $L"
    warn "build them first:  pki/scripts/build-mobileid.sh"
    continue
  fi
  checked=$((checked + 1))

  echo
  echo "===== CHAIN VERIFICATION: $INTER ====="
  for t in auth sign; do
    printf '%-64s ' "verify: $INTER $t"
    openssl verify -CAfile "$ROOT" -untrusted "ca/$INTER/$INTER.crt" "$L/PNOEE-$CODE-$t.crt"
  done

  # What the env declares, in the words `openssl x509 -text` uses.
  digest="${LEAF_DIGEST:-$CA_DIGEST}"
  case "$CA_KEY_ALG" in
    ec)  exp_sig="ecdsa-with-${digest^^}" ;;
    rsa) exp_sig="${digest}WithRSAEncryption" ;;
  esac
  case "$LEAF_KEY_ALG" in
    ec)  exp_key="$LEAF_KEY_PARAM" ;;
    rsa) exp_key="($LEAF_KEY_PARAM bit)" ;;
  esac
  exp_validity="${LEAF_VALIDITY_SECONDS:-$((LEAF_VALIDITY_DAYS * 86400))}"
  case "$LEAF_PROFILE" in
    eidsk2016) exp_auth="$EXT_AUTH_EIDSK2016"; exp_sign="$EXT_SIGN_EIDSK2016" ;;
    *)         exp_auth="$EXT_AUTH";           exp_sign="$EXT_SIGN" ;;
  esac

  echo
  echo "===== PROFILE: $INTER ====="
  for t in auth sign; do
    crt="$L/PNOEE-$CODE-$t.crt"
    text="$(openssl x509 -in "$crt" -noout -text -nameopt utf8,sep_comma_plus)"

    check "$t: signed $exp_sig" "$exp_sig" \
      "$(awk '/Signature Algorithm:/ {print $3; exit}' <<<"$text")"
    if [ "$LEAF_KEY_ALG" = ec ]; then
      check "$t: key on $exp_key" "$exp_key" \
        "$(awk '/ASN1 OID:/ {print $3; exit}' <<<"$text")"
    else
      check "$t: RSA key of $LEAF_KEY_PARAM bits" "$exp_key" \
        "$(awk '/Public-Key:/ {print $2 " " $3; exit}' <<<"$text")"
    fi

    serial="$(openssl x509 -in "$crt" -noout -serial)"; serial="${serial#serial=}"
    check "$t: serial number of $LEAF_SERIAL_BYTES bytes" "$((LEAF_SERIAL_BYTES * 2)) hex digits" "${#serial} hex digits"

    nb="$(epoch "$(openssl x509 -in "$crt" -noout -startdate -dateopt iso_8601)")"
    na="$(epoch "$(openssl x509 -in "$crt" -noout -enddate   -dateopt iso_8601)")"
    if [ -n "$LEAF_VALIDITY_YEARS" ]; then
      IFS=- read -r vy vm vd <<<"$(TZ="$LEAF_NOT_AFTER_TZ" date -d "@$nb" +%Y-%m-%d)"
      [ "$vm-$vd" = "02-29" ] && vd=28
      check "$t: validity of $LEAF_VALIDITY_YEARS calendar years, to the end of that day in Estonia" \
        "$((vy + LEAF_VALIDITY_YEARS))-$vm-$vd 23:59:59" \
        "$(TZ="$LEAF_NOT_AFTER_TZ" date -d "@$na" '+%Y-%m-%d %H:%M:%S')"
    else
      check "$t: validity of $exp_validity seconds" "$exp_validity" "$((na - nb))"
    fi

    subject="$(openssl x509 -in "$crt" -noout -subject -nameopt sep_multiline,lname,utf8)"
    check "$t: subject order" "countryName commonName surname givenName serialNumber" \
      "$(sed -n 's/^[[:space:]]\{1,\}\([A-Za-z]*\)=.*/\1/p' <<<"$subject" | tr '\n' ' ' | sed 's/ $//')"
    check "$t: CN is GIVENNAME,SURNAME" "$GIVEN,$SURNAME" \
      "$(sed -n 's/^[[:space:]]\{1,\}commonName=//p' <<<"$subject")"

    exts="$(openssl asn1parse -in "$crt" | sed -n 's/.*OBJECT  *:\(.*\)$/\1/p' \
              | sed 's/^1\.3\.6\.1\.5\.5\.7\.1\.3$/qcStatements/' \
              | grep -E "^($EXT_NAMES)$" | tr '\n' '|' | sed 's/|$//' || true)"
    if [ "$t" = auth ]; then
      check "$t: extensions and their order (no EKU, no SAN)" "$exp_auth" "$exts"
      check "$t: keyUsage" "critical: Digital Signature" \
        "$(awk '/X509v3 Key Usage:/ {c=$NF; getline; sub(/^ +/, ""); print c ": " $0; exit}' <<<"$text")"
    else
      check "$t: extensions and their order (no EKU, no SAN)" "$exp_sign" "$exts"
      check "$t: keyUsage" "critical: Non Repudiation" \
        "$(awk '/X509v3 Key Usage:/ {c=$NF; getline; sub(/^ +/, ""); print c ": " $0; exit}' <<<"$text")"
    fi
  done
done

[ "$checked" -gt 0 ] || exit 0

echo
echo "===== decoded ====="
for INTER in "${INTERS[@]}"; do
  IFS=$'\t' read -r CODE _ _ <<<"$(sample_identity "$INTER")"
  L="leaves/mobileid/$INTER/PNOEE-$CODE"
  [ -f "$L/PNOEE-$CODE-sign.crt" ] || continue
  decode "$INTER AUTH" "$L/PNOEE-$CODE-auth.crt"
  decode "$INTER SIGN" "$L/PNOEE-$CODE-sign.crt"
done

[ "$fail" = 0 ] || die "Mobile-ID profile checks failed (see FAIL above)"
