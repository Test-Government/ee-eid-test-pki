# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

Test PKI for Estonian eID (`ee-eid-test-pki`) — a Docker-packaged, easy-to-use PKI that
reproduces the real Estonian eID hierarchies **as faithfully as possible** for testing
Estonian systems. Covers three eID means: ID-card, Mobile-ID, Smart-ID. Licensed MIT.

## Read these first

- **`docs/real-world-pki.md`** — the fidelity spec: a map of the *real* Estonian eID PKI (CA
  hierarchies, cert profiles, keyUsage/EKU/policy OIDs, qcStatements, DN structure,
  endpoints) plus, in §6, the concrete rebuild targets and locked decisions. It is
  **AI-generated and not thoroughly verified**, as its own banner says: start from §2–§4 when
  writing configs, but check any value you rely on against a live or demo certificate or the
  operators' documentation, and mind its **[C]** / **[U]** confidence marks. The values §3.2
  marks **DEMO** were read from certificates SK's DEMO service issues.
- **`pki/README.md`** — how the generation toolkit is laid out and used.

## Key facts that drive the design

- **Two hierarchies, four roots.** ID-card is its own government chain — current
  `EEGovCA2025→ESTEID2025` (Zetes, EC P-384) *and* legacy `EE-GovCA2018→ESTEID2018` (SK,
  EC P-521). Mobile-ID/Smart-ID hang off SK `ROOT G1E → EID-Q/EID-NQ`; legacy Mobile-ID off
  `EE Certification Centre Root CA → EID-SK 2016` (RSA CAs, EC P-256 leaves, §3.2b — follows a
  **production** certificate, with its own template `leaf-mobileid-eidsk2016.cnf.tmpl`).
- **Every identity = two leaves:** auth (`digitalSignature`[+`keyAgreement` for ID-card],
  NCP+; ID-card auth is qualified → `qcStatements` = QcCompliance + QcPDS) and sign
  (`nonRepudiation`, QCP-n-qSCD, full qcStatements incl. QcSSCD + QcType=esign). See
  docs/real-world-pki.md §3.1/§3.1b. (Mobile-ID/Smart-ID auth carry no qcStatements — §3.2/§3.3.)
- **Mobile-ID leaves follow SK DEMO's certificates field for field** (§3.2): subject order
  `C, CN, surname, givenName, serialNumber` with CN `GIVENNAME,SURNAME`, a fixed extension
  order, ecdsa-with-SHA256 from the P-384 issuer, a random 16-byte serial, 1830 days less one
  second. The Mobile-ID mock compares exactly these with DEMO; change them only against a
  real certificate.
- **Naming:** our CAs use a `COMMUNITY ` CN prefix + neutral `O=EE eID Community Test PKI`
  so they never collide with the official SK/Zetes `TEST of …` CAs. Never reuse the real
  operators' `O`/`organizationIdentifier`. **CA ids/filenames/URL paths/bundles also carry a
  `community-` prefix** (e.g. `community-esteid2025.crt`, `/trust/community-roots.pem`) so
  downloaded artifacts don't clash with a client's real CA files either.
- Real leaf keys (no shortcuts): ID-card EC P-384, Mobile-ID EC P-256, Smart-ID RSA-6144.

## Build & verify

Requires OpenSSL 3.x + bash; scripts **must** stay LF. On Windows, run via Git-Bash:

```bash
# from repo root — ID-card family
"C:\Program Files\Git\bin\bash.exe" pki/scripts/build-idcard.sh   # build both chains + sample identity
"C:\Program Files\Git\bin\bash.exe" pki/scripts/verify-idcard.sh  # decode + chain-verify (read-only)

# Smart-ID family (chain B). CAs only by default; sample leaves opt-in (RSA-6144 is slow):
SMARTID_SAMPLE=1 bash pki/scripts/build-smartid.sh                # add SMARTID_KEY_BITS=2048 for a fast dev run
bash pki/scripts/verify-smartid.sh                               # decode + chain-verify (read-only)

# Mobile-ID family (chain B, issuer EID-Q 2021E). Sample identity always issued (EC P-256 is fast):
bash pki/scripts/build-mobileid.sh
bash pki/scripts/verify-mobileid.sh                              # chain-verify + profile checks (PASS/FAIL) + decode

# issue a custom identity (auth + sign) — CA ids carry a "community-" prefix:
pki/scripts/gen-leaf.sh community-esteid2025 <code> <SURNAME> <GIVEN> auth
pki/scripts/gen-leaf.sh community-esteid2025 <code> <SURNAME> <GIVEN> sign
```

All generated material goes under `pki/out/` (git-ignored — never commit keys/certs).

## Architecture (generation toolkit)

Data-driven: each CA is one `pki/config/ca/<id>.env` (the "CA registry"). `pki/lib/common.sh`
loads a CA env, renders an OpenSSL config from `pki/config/templates/*.tmpl` via dependency-free
`@TOKEN@` substitution, and generates keys. `gen-ca.sh` builds roots (self-signed) and
intermediates (CSR signed by the parent, extensions from `ext-intermediate.cnf.tmpl` with the
*parent's* revocation URLs). `gen-leaf.sh` renders a per-leaf config from `leaf-<family>.cnf.tmpl`
(person DN + issuer URLs + generation-specific profile knobs from the issuer's env) and signs it.
Note: `openssl ca` emits the subject DN in the `policy` section's field order (Mobile-ID leaves
are signed with `-preserveDN`, so theirs is the template's `req_dn` order). Extensions come out
in the order of the template's `ext_*` section. Every issued
`.crt` and the trust bundles are written as a human-readable `x509 -text` dump followed by
the PEM (via `annotate_cert` in `lib/common.sh`); readers ignore text before the BEGIN line.

## Docker

`docker build -t ee-eid-test-pki .` produces a self-contained image that bakes the PKI at
build time and serves it: HTTP on **8080** (`/certs/<ca>.crt`, `/crl/<ca>.crl`, `/trust/`),
OCSP on **8081** (`/<ca>`, one responder per CA), and a management API on **8082** (nginx →
fcgiwrap → `management/api/dispatch.sh`: toggle OCSP/CRL, issue/fetch/revoke leaves, issue a CRL
anew), and
metrics on **8083** (`/metrics`, Prometheus text format, from `docker/metrics.js` run by
nginx's njs module: a request is counted when its access log line is written, so every
`log_format` ends with `$pki_observe`). CRL and
OCSP requests are logged to stdout (custom `crl`/`ocsp` nginx log formats). Endpoint URLs
baked into certs come from `PKI_HTTP_BASE` / `PKI_OCSP_BASE` (default `host.docker.internal`),
overridable at **build** time (`--build-arg`) or **run** time (`-e … -e REGENERATE=1`); an
override applies to newly-issued leaves only (pinned CA certs keep their frozen URLs — see
`docs/docker.md`). Every CA's CRL is issued anew at each start (`CRL_REISSUE_ON_START`, default
`1`): a baked one would be as old as the image. Smoke test: `docker/smoke-test.sh <dir-with-copied-/pki/out>`.
`docker-compose.yml` runs it standalone. The container runs as uid 101 with no capability and
writes only under `/pki/out` and `/run/pki` (the entry point renders the whole nginx
configuration there); CI starts it with every capability dropped. Keep it that way: no
`apk add`, no write outside those two paths at run time.

## Gate and chart

`devbox run ci` (`devbox.json`, `scripts/ci.sh`) is the gate that needs no Docker: shellcheck,
hadolint, actionlint and `scripts/chart.sh`, which lints, renders, validates and unit-tests
`helm/ee-eid-test-pki` and holds it to the image (the Dockerfile's `USER`, the entry point's
ports and paths, `/metrics`, the variables of `docs/docker.md`). The workflow runs it as the job `gate`
beside the image's own `test` job. `helm/ee-eid-test-pki/README.md` is written by helm-docs
from `README.md.gotmpl` and `values.yaml`: change those and commit what the gate regenerates.
A change of the image's user, ports or writable paths is a change of the chart as well.

## Pinned CA set (stable trust anchor)

CA key+cert pairs are **committed** under `pki/fixtures/ca/<id>/` (test-only, non-secret)
and adopted by every build, so the trust anchor is identical across rebuilds/teammates.
`gen-ca.sh` uses a fixture when present; **`FRESH_CA=1`** (build arg or env) mints a new set,
and `REGENERATE=1` regenerates at container start (onto a mounted `/pki/out` volume to
persist). Rotate the shared pin with `pki/scripts/pin-cas.sh`, then commit `pki/fixtures/`.
The `.gitignore` re-includes `pki/fixtures/` despite the global `*.key` rule.

## Status / what's next

ID-card, **Smart-ID** and **Mobile-ID** families done and verified; the Mobile-ID issuer is
`community-eidq2021e` (`EID-Q 2021E`, under chain B's `ROOT G1E`) issuing EC P-256 leaves with
no EKU and no SAN, a sample identity baked in by default. Docker image built, serves CRL+OCSP+trust
bundles (smoke test green). Smart-ID adds chain B (SK `ROOT G1E → EID-Q 2024E` qualified +
`EID-NQ 2021E` non-qualified): RSA-6144 leaves, custom auth EKU `1.3.6.1.4.1.62306.5.7.0`, SAN
account number, qcStatements on qualified-sign only; SK policy/EKU OIDs kept **real** (SK DEMO
does — unlike the ESTEID2025 `2.999.` test prefix, docs §4.2). Sample Smart-ID leaves are
**opt-in** (`SMARTID_SAMPLE=1`; RSA-6144 keygen is slow), so the default image ships chain B
CAs but no baked Smart-ID identities. PKCS#12 export (`gen-p12.sh`) and a **management API on :8082** (nginx →
fcgiwrap → `management/api/dispatch.sh`: REST — toggle OCSP/CRL, issue/fetch/revoke leaves,
set OCSP status good/revoked/unknown) are in. The API is **spec-first**
(`management/api/openapi.yaml`, OpenAPI 3.0) and conformance-tested with Schemathesis via
`docker/conformance.sh` (passes clean). OCSP responders sign with the CA key; with
`OCSP_SIGNER=delegated` they sign with a per-CA **delegated responder certificate**
(`gen-ocsp-signer.sh`; never pinned, issued when a responder starts, outside the CA's
database). The CA key stays the
default so that consumers of the image see no change they did not ask for. Later: an
LDAP cert directory, and a UI (`management/ui/`, served same-origin). Full roadmap:
`docs/ROADMAP.md`.
