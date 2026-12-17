#!/usr/bin/env bash
# Issue one natural-person leaf certificate (authentication OR signature). The leaf
# profile (subject DN, key, policies, SAN, qcStatements) is chosen by the issuing
# CA's family: idcard (docs §3.1/§3.1b), mobileid (§3.2) or smartid (§3.3).
#   gen-leaf.sh <issuer-ca-id> <personal-code> <surname> <given-name> <auth|sign> [arg6]
#   arg6: idcard   -> email          (default <code>@eesti.ee)
#         smartid  -> account number (default PNO<CC>-<code>-MOCK-<Q|NQ>)
#         mobileid -> ignored
# Country: subject C and the serialNumber PNO<CC>- prefix both come from PERSON_C
# (default EE). Smart-ID spans EE/LV/LT/BE — set e.g. PERSON_C=LT for a Lithuanian
# identity; Mobile-ID is issued in EE and LT. The ID-card is Estonian, so leave PERSON_C=EE.
# Example:
#   gen-leaf.sh community-esteid2025 38910239121 MÖLDER "HUGO MARTIN" auth
#   gen-leaf.sh community-eidq2021e 38001085718 JÕEORG JAAK-KRISTJAN sign
#   gen-leaf.sh community-eidsk2016 38001085718 JÕEORG JAAK-KRISTJAN sign   (legacy issuer)
#   PERSON_C=LT gen-leaf.sh community-eidq2024e 40504049999 KAZLAUSKAS JONAS auth
source "$(dirname "$0")/../lib/common.sh"

issuer="${1:?usage: gen-leaf.sh <issuer-ca-id> <personal-code> <surname> <given-name> <auth|sign> [email|account]}"
code="${2:?personal code}"
surname="${3:?surname}"
given="${4:?given name}"
type="${5:?auth|sign}"
[ "$type" = "auth" ] || [ "$type" = "sign" ] || die "type must be 'auth' or 'sign'"

cd_out
load_ca "$issuer"
[ "$CA_TYPE" = "intermediate" ] || die "'$issuer' is not an issuing CA"
[ -f "$CA_HOME/$CA_ID.crt" ] || die "issuer '$issuer' not built yet — run gen-ca.sh $issuer"
[ -n "$LEAF_KEY_ALG" ] || die "issuer '$issuer' env has no LEAF_* profile"

serialnr="PNO${PERSON_C}-$code"   # ETSI EN 319 412-1 semantics id; CC from PERSON_C (default EE)

leaf_dir="leaves/$CA_FAMILY/$CA_ID/$serialnr"
mkdir -p "$leaf_dir/private"
key="$leaf_dir/private/$serialnr-$type.key"
csr="$leaf_dir/$serialnr-$type.csr"
crt="$leaf_dir/$serialnr-$type.crt"
cnf="$leaf_dir/$serialnr-$type.cnf"

gen_key "$LEAF_KEY_ALG" "$LEAF_KEY_PARAM" "$key"

# CRL distribution point (present when the issuer sets LEAF_HAS_CDP=yes).
cdp_line=""
[ "$LEAF_HAS_CDP" = "yes" ] && cdp_line="crlDistributionPoints  = URI:$CA_CRL_URL"

# Family-specific leaf profile: subject DN, SAN, policies and qcStatements differ
# between ID-card (docs §3.1/§3.1b), Mobile-ID (§3.2) and Smart-ID (§3.3). Each family
# owns its own leaf-<family>.cnf.tmpl, selected by the issuing CA's CA_FAMILY.
ca_opts=()   # extra `openssl ca` options a family needs
case "$CA_FAMILY" in
  idcard)
    email="${6:-${code}@eesti.ee}"
    cn="$surname,$given,$code"
    # CPS qualifier sits on the ESTEID doc-type policy, present only if LEAF_CPS_URL set.
    cps_line=""
    [ -n "$LEAF_CPS_URL" ] && cps_line="CPS.1            = $LEAF_CPS_URL"
    # certificatePolicies ordering: ESTEID2018 lists the doc-type policy first;
    # ESTEID2025 lists the ETSI policy first (LEAF_POLICY_ETSI_FIRST).
    if [ "${LEAF_POLICY_ETSI_FIRST:-}" = "yes" ]; then
      policies_auth='@pol_ncp,@pol_doctype'; policies_sign='@pol_qcp,@pol_doctype'
    else
      policies_auth='@pol_doctype,@pol_ncp'; policies_sign='@pol_doctype,@pol_qcp'
    fi
    render_template "$TEMPLATE_DIR/leaf-idcard.cnf.tmpl" "$cnf" \
      "P_C=$PERSON_C" \
      "P_SERIALNUMBER=$serialnr" \
      "P_GIVENNAME=$given" \
      "P_SURNAME=$surname" \
      "P_CN=$cn" \
      "P_EMAIL=$email" \
      "LEAF_BC_CRIT=$LEAF_BC_CRIT" \
      "LEAF_EKU_CRIT=$LEAF_EKU_CRIT" \
      "CDP_LINE_AUTH=$cdp_line" \
      "CDP_LINE_SIGN=$cdp_line" \
      "LEAF_POLICY_OID=$LEAF_POLICY_OID" \
      "CPS_LINE=$cps_line" \
      "POLICIES_AUTH=$policies_auth" \
      "POLICIES_SIGN=$policies_sign" \
      "LEAF_QC_PDS_URL=$LEAF_QC_PDS_URL" \
      "ISSUER_CAISSUER_URL=$CA_CAISSUER_URL" \
      "ISSUER_OCSP_URL=$CA_OCSP_URL" ;;
  smartid)
    cn="$surname,$given"                           # CN = SURNAME,GIVENNAME (no space); code dropped in 2022 (§4.1)
    sid_suffix=Q; [ "${SMARTID_QUALIFIED:-}" = "yes" ] || sid_suffix=NQ
    account="${6:-$serialnr-MOCK-$sid_suffix}"     # SAN DirectoryName account/document number (PNO<CC>-<code>-MOCK-<Q|NQ>)
    # CPS qualifier on the SK policy (real SK certs carry it; same URL for qual + non-qual).
    sid_cps_line=""
    [ -n "$LEAF_CPS_URL" ] && sid_cps_line="CPS.1            = $LEAF_CPS_URL"
    if [ "${SMARTID_QUALIFIED:-}" = "yes" ]; then
      policies_auth='@pol_ncpplus,@pol_sid'; policies_sign='@pol_qcp,@pol_sid'
      qc_sign_line='qcStatements           = ASN1:SEQUENCE:qc_seq_sign'   # qualified sign only
    else
      policies_auth='@pol_ncp,@pol_sid'; policies_sign='@pol_ncp,@pol_sid'
      qc_sign_line=''                                                     # non-qualified: no qcStatements
    fi
    # dateOfBirth (subjectDirectoryAttributes id-pda-dateOfBirth) — derived from EE/LT-format
    # codes (first digit = century, next 6 = YYMMDD); omitted for other code formats.
    dob=""
    if [[ "$code" =~ ^[0-9]{11}$ ]]; then
      case "$PERSON_C" in
        EE|LT)
          case "${code:0:1}" in 1|2) cc=18;; 3|4) cc=19;; 5|6) cc=20;; 7|8) cc=21;; *) cc="";; esac
          if [ -n "$cc" ] && [ "$((10#${code:3:2}))" -ge 1 ] && [ "$((10#${code:3:2}))" -le 12 ] \
             && [ "$((10#${code:5:2}))" -ge 1 ] && [ "$((10#${code:5:2}))" -le 31 ]; then
            dob="$cc${code:1:6}"                    # YYYYMMDD
          fi ;;
      esac
    fi
    sda_line=""; [ -n "$dob" ] && sda_line="2.5.29.9 = ASN1:SEQUENCE:sda_seq"
    render_template "$TEMPLATE_DIR/leaf-smartid.cnf.tmpl" "$cnf" \
      "P_C=$PERSON_C" \
      "P_SERIALNUMBER=$serialnr" \
      "P_GIVENNAME=$given" \
      "P_SURNAME=$surname" \
      "P_CN=$cn" \
      "P_SID_ACCOUNT=$account" \
      "LEAF_AUTH_EKU_OID=$LEAF_AUTH_EKU_OID" \
      "POLICIES_AUTH=$policies_auth" \
      "POLICIES_SIGN=$policies_sign" \
      "SID_CPS_LINE=$sid_cps_line" \
      "CDP_LINE_AUTH=$cdp_line" \
      "CDP_LINE_SIGN=$cdp_line" \
      "QC_SIGN_LINE=$qc_sign_line" \
      "SDA_LINE=$sda_line" \
      "DOB=$dob" \
      "SID_POLICY_OID=$LEAF_SID_POLICY_OID" \
      "LEAF_QC_PDS_URL=$LEAF_QC_PDS_URL" \
      "ISSUER_CAISSUER_URL=$CA_CAISSUER_URL" \
      "ISSUER_OCSP_URL=$CA_OCSP_URL" ;;
  mobileid)
    cn="$given,$surname"                           # CN = GIVENNAME,SURNAME (no space, no code) — §4.1
    # CPS qualifier on the SK Mobile-ID policy.
    cps_line=""
    [ -n "$LEAF_CPS_URL" ] && cps_line="CPS.1            = $LEAF_CPS_URL"
    # Real Mobile-ID subjects run C, CN, surname, givenName, serialNumber. `openssl ca`
    # would reorder them to the CA's policy section; -preserveDN keeps the order of the
    # request, which is the template's.
    ca_opts+=(-preserveDN)
    # Real Mobile-ID leaves carry the authority key identifier BEFORE the subject key
    # identifier. OpenSSL (3.2 and later) evaluates a section's subjectKeyIdentifier in the
    # place of an authorityKeyIdentifier that precedes it, swapping the two. The template
    # therefore gives the subject key identifier by OID and value, which OpenSSL leaves where
    # it stands: SHA-1 of the public key's bit string (RFC 5280 4.2.1.2 method 1), the same
    # value `subjectKeyIdentifier = hash` yields. For an uncompressed EC point the bit string
    # is the tail of the SubjectPublicKeyInfo: 65 bytes on P-256.
    [ "$LEAF_KEY_ALG" = "ec" ] && [ "$LEAF_KEY_PARAM" = "prime256v1" ] \
      || die "mobileid: the subject key identifier is computed for EC P-256 keys only (issuer '$issuer' has $LEAF_KEY_ALG $LEAF_KEY_PARAM)"
    ski_hex="$(openssl pkey -in "$key" -pubout -outform DER | tail -c 65 | openssl dgst -sha1 -r | cut -c1-40)"
    [ "${#ski_hex}" = 40 ] || die "mobileid: could not compute the subject key identifier"
    # The legacy issuer has a template of its own (LEAF_PROFILE): its leaves order the
    # extensions, the policies and the qcStatements differently.
    render_template "$TEMPLATE_DIR/leaf-mobileid${LEAF_PROFILE:+-$LEAF_PROFILE}.cnf.tmpl" "$cnf" \
      "SKI_HEX=$ski_hex" \
      "P_C=$PERSON_C" \
      "P_CN=$cn" \
      "P_SURNAME=$surname" \
      "P_GIVENNAME=$given" \
      "P_SERIALNUMBER=$serialnr" \
      "CDP_LINE=$cdp_line" \
      "LEAF_POLICY_OID=$LEAF_POLICY_OID" \
      "CPS_LINE=$cps_line" \
      "LEAF_QC_PDS_URL=$LEAF_QC_PDS_URL" \
      "ISSUER_CAISSUER_URL=$CA_CAISSUER_URL" \
      "ISSUER_OCSP_URL=$CA_OCSP_URL" ;;
  *) die "unknown CA_FAMILY '$CA_FAMILY' for issuer '$issuer' (no leaf-$CA_FAMILY.cnf.tmpl)" ;;
esac

# Validity: whole days, or — when the issuer sets LEAF_VALIDITY_SECONDS — an exact
# notBefore/notAfter pair that many seconds apart, or — with LEAF_VALIDITY_YEARS — calendar
# years, to the end of that day.
if [ -n "$LEAF_VALIDITY_SECONDS" ]; then
  now="$(date -u +%s)"
  not_before="$(asn1_time "$now")"
  not_after="$(asn1_time "$((now + LEAF_VALIDITY_SECONDS))")"
  validity_opts=(-startdate "$not_before" -enddate "$not_after")
elif [ -n "$LEAF_VALIDITY_YEARS" ]; then
  # The last second of the same day LEAF_VALIDITY_YEARS on, in LEAF_NOT_AFTER_TZ.
  now="$(date -u +%s)"
  IFS=- read -r vy vm vd <<<"$(TZ="$LEAF_NOT_AFTER_TZ" date -d "@$now" +%Y-%m-%d)"
  [ "$vm-$vd" = "02-29" ] && vd=28
  not_after="$(TZ="$LEAF_NOT_AFTER_TZ" date -d "$((vy + LEAF_VALIDITY_YEARS))-$vm-$vd 23:59:59" +%s)"
  validity_opts=(-startdate "$(asn1_time "$now")" -enddate "$(asn1_time "$not_after")")
else
  validity_opts=(-days "$LEAF_VALIDITY_DAYS")
fi

log "creating $type CSR for $cn (issuer $CA_ID)"
openssl req -new -config "$cnf" -key "$key" -out "$csr"

# Certificate serial: the CA's counter (db/serial), or — when the issuer sets
# LEAF_SERIAL_BYTES — a random positive number of exactly that many bytes, handed to
# `openssl ca` through the same file (its -rand_serial is fixed at 20 bytes). The first
# byte is forced into 0x40–0x7F so the number is positive and never shorter.
if [ -n "$LEAF_SERIAL_BYTES" ]; then
  rnd="$(openssl rand -hex "$LEAF_SERIAL_BYTES" | tr 'a-f' 'A-F')"
  printf '%02X%s\n' "$(( (16#${rnd:0:2} & 0x3F) | 0x40 ))" "${rnd:2}" >"$CA_HOME/db/serial"
fi

log "signing $type leaf"
openssl ca -batch \
  -config "$CA_HOME/ca.cnf" \
  -extfile "$cnf" -extensions "ext_$type" \
  "${ca_opts[@]}" \
  -md "${LEAF_DIGEST:-$CA_DIGEST}" "${validity_opts[@]}" -notext \
  -in "$csr" -out "$crt"
annotate_cert "$crt"

log "done: $PKI_OUT/$crt"