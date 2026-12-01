#!/usr/bin/env bash
# Smoke-test a running eid-test-pki container's HTTP + CRL + OCSP + API endpoints.
#   smoke-test.sh <out-dir> [http-base] [ocsp-base] [api-base]
#   SMOKE_OCSP_SIGNER=delegated  the container runs with OCSP_SIGNER=delegated (default: ca)
# <out-dir> is a copy of the container's /pki/out (docker cp eidpki:/pki/out <dir>),
# needed because OCSP/verify require the container's own CA + leaf certs.
# The management-API section mutates container state (issues + revokes a leaf),
# so run it against a FRESH container.
set -uo pipefail   # deliberately no -e: this script tallies pass/fail itself and must run every check

OUT="${1:?usage: smoke-test.sh <out-dir> [http-base] [ocsp-base] [api-base]}"
HTTP="${2:-http://localhost:8080}"
OCSP="${3:-http://localhost:8081}"
API="${4:-http://localhost:8082}"
cd "$OUT"

CAS=(community-eegovca2025 community-esteid2025 community-eegovca2018 community-esteid2018 \
     community-rootg1e community-eidq2024e community-eidnq2021e community-eidq2021e)
# Baked sample identities, one "<family> <issuing CA> <personal code>" each (Smart-ID leaves
# are opt-in, SMARTID_SAMPLE=1). The codes mirror sample_identity in pki/lib/common.sh;
# kept as a copy here since smoke-test runs without the toolkit.
SAMPLES=("idcard community-esteid2025 38910239121" "idcard community-esteid2018 38001085718" \
         "mobileid community-eidq2021e 38001085718")

pass=0; fail=0
ok()  { echo "  PASS: $1"; pass=$((pass+1)); }
bad() { echo "  FAIL: $1"; fail=$((fail+1)); }

echo "=== HTTP: trust bundle + CA cert ==="
curl -fsS "$HTTP/trust/community-roots.pem" -o /tmp/community-roots.pem \
  && grep -q "BEGIN CERTIFICATE" /tmp/community-roots.pem \
  && ok "GET /trust/community-roots.pem" || bad "GET /trust/community-roots.pem"
curl -fsS "$HTTP/certs/community-esteid2025.crt" -o /tmp/e25.crt \
  && openssl x509 -inform DER -in /tmp/e25.crt -noout -subject >/dev/null 2>&1 \
  && ok "GET /certs/community-esteid2025.crt (DER)" || bad "GET /certs/community-esteid2025.crt"

echo "=== HTTP: CRLs (decode) ==="
for ca in "${CAS[@]}"; do
  if curl -fsS "$HTTP/crl/$ca.crl" -o "/tmp/$ca.crl" \
     && openssl crl -inform DER -in "/tmp/$ca.crl" -noout -issuer >/dev/null 2>&1; then
    ok "CRL $ca (valid DER)"
  else
    bad "CRL $ca"
  fi
done

echo "=== OCSP: every baked leaf ==="
for sample in "${SAMPLES[@]}"; do
  read -r family inter code <<<"$sample"
  L="leaves/$family/$inter/PNOEE-$code"
  for t in auth sign; do
    out="$(openssl ocsp -issuer "ca/$inter/$inter.crt" \
             -cert "$L/PNOEE-$code-$t.crt" \
             -url "$OCSP/$inter" -CAfile trust/community-cas.pem -no_nonce 2>&1)"
    if echo "$out" | grep -q ": good" && echo "$out" | grep -q "Response verify OK"; then
      ok "OCSP $inter $t -> good, response verified"
    else
      bad "OCSP $inter $t"; echo "$out" | sed 's/^/      /'
    fi
  done
done

echo "=== OCSP: who signs, every CA ==="
# Every responder is asked about a serial it does not know: the answer ("unknown") is signed
# like any other, must verify against the trust bundle, and its Responder Id names the signer.
# By default that is the CA itself.
# With OCSP_SIGNER=delegated in the container it is the CA's delegated responder certificate,
# "<CA> OCSP RESPONDER YYYYMM", which must be on disk with EKU OCSP Signing and ocsp-nocheck.
for ca in "${CAS[@]}"; do
  resp="$(openssl ocsp -issuer "ca/$ca/$ca.crt" -serial 1 \
            -url "$OCSP/$ca" -CAfile trust/community-cas.pem -no_nonce -resp_text 2>&1)"
  rid="$(echo "$resp" | grep -m1 "Responder Id:")"
  if ! echo "$resp" | grep -q "OCSP Response Status: successful" || [ -z "$rid" ]; then
    bad "OCSP $ca answers a signed response"; echo "$resp" | head -5 | sed 's/^/      /'
    continue
  fi
  if echo "$resp" | grep -q "Response verify OK"; then
    ok "OCSP $ca response verified"
  else
    bad "OCSP $ca response verified"; echo "$resp" | grep -i "verif\|error" | head -5 | sed 's/^/      /'
  fi
  if [ "${SMOKE_OCSP_SIGNER:-ca}" != "delegated" ]; then
    if echo "$rid" | grep -q "OCSP RESPONDER"; then
      bad "OCSP $ca signed with the CA key"; echo "      $rid"
    else
      ok "OCSP $ca signed with the CA key"
    fi
  else
    signer="ca/$ca/ocsp/$ca-ocsp.crt"
    ext="$(openssl x509 -in "$signer" -noout -text 2>&1)"
    if echo "$rid" | grep -q "OCSP RESPONDER [0-9]\{6\}" \
       && echo "$ext" | grep -q "OCSP Signing" && echo "$ext" | grep -q "OCSP No Check"; then
      ok "OCSP $ca signed by a delegated responder certificate"
    else
      bad "OCSP $ca signed by a delegated responder certificate"; echo "      $rid"
    fi
  fi
done

echo "=== What the image bakes, the same in both OCSP modes ==="
# The baked ID-card leaves are the first two certificates of their issuing CA: serials 1000
# (auth) and 1001 (sign). A responder certificate must not take a serial of the CA's counter.
for inter in community-esteid2025 community-esteid2018; do
  case "$inter" in community-esteid2025) code=38910239121;; *) code=38001085718;; esac
  for pair in "auth 1000" "sign 1001"; do
    read -r t want <<<"$pair"
    got="$(openssl x509 -in "leaves/idcard/$inter/PNOEE-$code/PNOEE-$code-$t.crt" -noout -serial 2>&1)"
    [ "$got" = "serial=$want" ] && ok "$inter baked $t leaf has serial $want" \
      || bad "$inter baked $t leaf has serial $want (got: $got)"
  done
done
# Responder certificates exist only where delegated signing was asked for.
if [ "${SMOKE_OCSP_SIGNER:-ca}" != "delegated" ]; then
  found="$(find ca -path '*/ocsp/*-ocsp.crt' 2>/dev/null | head -3)"
  [ -z "$found" ] && ok "no delegated responder certificates in the default mode" \
    || bad "no delegated responder certificates in the default mode (found: $found)"
fi

echo "=== Management API (:8082) ==="
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }

CA=community-esteid2025; L="$API/cas/$CA/leaves"
[ "$(code "$API/")" = 200 ] && ok "GET / (API up)" || bad "GET / (API up)"

# CRL global outage round-trip, observable on :8080
curl -fsS -X PUT "$API/crl" -d '{"enabled":false}' >/dev/null 2>&1
[ "$(code "$HTTP/crl/$CA.crl")" = 503 ] && ok "CRL disabled -> 503" || bad "CRL disabled -> 503"
curl -fsS -X PUT "$API/crl" -d '{"enabled":true}' >/dev/null 2>&1
[ "$(code "$HTTP/crl/$CA.crl")" = 200 ] && ok "CRL re-enabled -> 200" || bad "CRL re-enabled -> 200"

# OCSP per-CA outage, observable on :8081
curl -fsS -X PUT "$API/cas/$CA/ocsp" -d '{"enabled":false}' >/dev/null 2>&1
[ "$(code "$OCSP/$CA")" = 503 ] && ok "OCSP disabled -> 503" || bad "OCSP disabled -> 503"
curl -fsS -X PUT "$API/cas/$CA/ocsp" -d '{"enabled":true}' >/dev/null 2>&1

# Issue a new identity, fetch its cert + p12
TC=50001029996
curl -fsS -X POST "$L" -d "{\"code\":\"$TC\",\"surname\":\"KASK\",\"given\":\"MARI\",\"type\":\"both\"}" >/dev/null 2>&1 \
  && ok "POST issue (both)" || bad "POST issue (both)"
[ "$(code "$L/$TC/sign.crt")" = 200 ] && ok "GET leaf .crt" || bad "GET leaf .crt"
if curl -fsS "$L/$TC/sign.p12?password=test" -o /tmp/api.p12 2>/dev/null \
   && openssl pkcs12 -in /tmp/api.p12 -nokeys -passin pass:test -noout >/dev/null 2>&1; then
  ok "GET leaf .p12"
else bad "GET leaf .p12"; fi

# Set the sign leaf revoked; verify via OCSP (fetch the leaf from the API since
# $OUT is a static copy that lacks the just-issued cert).
curl -fsS -X PUT "$L/$TC/sign/status" -d '{"status":"revoked","reason":"keyCompromise"}' >/dev/null 2>&1 \
  && ok "PUT status=revoked" || bad "PUT status=revoked"
sleep 2   # let the entrypoint reloader restart the responder with the new index
curl -fsS "$L/$TC/sign.crt" -o /tmp/rev.crt 2>/dev/null
if openssl ocsp -issuer "ca/community-esteid2025/community-esteid2025.crt" \
     -cert /tmp/rev.crt -url "$OCSP/community-esteid2025" \
     -CAfile trust/community-cas.pem -no_nonce 2>&1 | grep -q ": revoked"; then
  ok "OCSP revoked leaf -> revoked"
else bad "OCSP revoked leaf -> revoked"; fi

# Back-to-back status changes must produce distinct CRL lastUpdate (and so a newer
# Last-Modified) — otherwise If-Modified-Since clients get 304 and keep a stale CRL.
crl_last_update() {
  curl -fsS "$HTTP/crl/$CA.crl" -o /tmp/lu.crl 2>/dev/null \
    && openssl crl -inform DER -in /tmp/lu.crl -noout -lastupdate 2>/dev/null
}
curl -fsS -X PUT "$L/$TC/auth/status" -d '{"status":"revoked"}' >/dev/null 2>&1
lu1="$(crl_last_update)"
curl -fsS -X PUT "$L/$TC/auth/status" -d '{"status":"good"}' >/dev/null 2>&1
lu2="$(crl_last_update)"
[ -n "$lu1" ] && [ -n "$lu2" ] && [ "$lu1" != "$lu2" ] \
  && ok "back-to-back status changes -> distinct CRL lastUpdate ($lu1 / $lu2)" \
  || bad "back-to-back status changes -> distinct CRL lastUpdate ($lu1 / $lu2)"

echo "=== Management API: what it refuses ==="
# A name over the 128 characters the spec allows is a bad request, not a failed issue (500).
LONG="$(printf 'A%.0s' $(seq 1 129))"
[ "$(code -X POST "$L" -d "{\"code\":\"$TC\",\"surname\":\"$LONG\",\"given\":\"MARI\",\"type\":\"auth\"}")" = 400 ] \
  && ok "POST issue, surname of 129 characters -> 400" || bad "POST issue, surname of 129 characters -> 400"
[ "$(code -X POST "$L" -d "{\"code\":\"$TC\",\"surname\":\"KASK\",\"given\":\"$LONG\",\"type\":\"auth\"}")" = 400 ] \
  && ok "POST issue, given name of 129 characters -> 400" || bad "POST issue, given name of 129 characters -> 400"
# A CA path segment that is not an id (here "ä", percent-encoded) is no CA: 404, and nothing is
# switched. Taken for "no CA given", this request would turn every CA's CRL off.
[ "$(code -X PUT "$API/cas/%C3%A4/crl" -d '{"enabled":false}')" = 404 ] \
  && ok "PUT /cas/<not an id>/crl -> 404" || bad "PUT /cas/<not an id>/crl -> 404"
if [ "$(code "$HTTP/crl/$CA.crl")" = 200 ]; then
  ok "CRLs still served after it"
else
  bad "CRLs still served after it"
  curl -fsS -X PUT "$API/crl" -d '{"enabled":true}' >/dev/null 2>&1   # do not fail the checks below for it
fi

echo "=== Management API: Mobile-ID issuer, the way the Mobile-ID mock calls it ==="
# Fetch the PKCS#12 first (404: no such leaf yet), have both leaves issued in one call,
# fetch again. Country in the query, JSON asked for, PKCS#12 password "test".
MCA=community-eidq2021e; ML="$API/cas/$MCA/leaves"
[ "$(code "$ML/$TC/auth.p12?password=test&country=EE")" = 404 ] \
  && ok "GET Mobile-ID .p12 before issue -> 404" || bad "GET Mobile-ID .p12 before issue -> 404"
[ "$(code -X POST -H 'Content-Type: application/json' -H 'Accept: application/json' "$ML?country=EE" \
       -d "{\"code\":\"$TC\",\"surname\":\"KASK\",\"given\":\"MARI\",\"type\":\"both\"}")" = 201 ] \
  && ok "POST issue Mobile-ID (both) -> 201" || bad "POST issue Mobile-ID (both) -> 201"
for t in auth sign; do
  if curl -fsS "$ML/$TC/$t.p12?password=test&country=EE" -o "/tmp/mid-$t.p12" 2>/dev/null \
     && openssl pkcs12 -in "/tmp/mid-$t.p12" -nokeys -clcerts -passin pass:test 2>/dev/null \
          | openssl x509 -noout -text >"/tmp/mid-$t.txt" 2>/dev/null; then
    ok "GET Mobile-ID $t .p12"
  else bad "GET Mobile-ID $t .p12"; fi
  grep -q "Signature Algorithm: ecdsa-with-SHA256" "/tmp/mid-$t.txt" 2>/dev/null \
    && grep -q "ASN1 OID: prime256v1" "/tmp/mid-$t.txt" 2>/dev/null \
    && ok "Mobile-ID $t leaf: EC P-256, signed ecdsa-with-SHA256" \
    || bad "Mobile-ID $t leaf: EC P-256, signed ecdsa-with-SHA256"
done
openssl pkcs12 -in /tmp/mid-sign.p12 -nocerts -nodes -passin pass:test >/tmp/mid-sign.key.pem 2>/dev/null
grep -q "PRIVATE KEY" /tmp/mid-sign.key.pem 2>/dev/null \
  && ok "Mobile-ID sign .p12 carries the private key" || bad "Mobile-ID sign .p12 carries the private key"

echo
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
