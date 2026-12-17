# Roadmap

Planned and in-progress work for `ee-eid-test-pki`. This is a forward-looking summary;
the authoritative build order and cert-profile details live in
[`CLAUDE.md`](../CLAUDE.md) ("Status / what's next") and
[`docs/real-world-pki.md`](real-world-pki.md).

## Done

- **ID-card family** — current `EEGovCA2025 → ESTEID2025` (EC P-384) and legacy
  `EE-GovCA2018 → ESTEID2018` (EC P-521), each issuing an auth + sign leaf; verified against
  real reference certificates.
- **Docker image** — serves CA certs, CRLs, OCSP, and trust bundles; pinned (committed) CA set
  for a stable shared trust anchor.
- **Management API** (:8082) — toggle OCSP/CRL, issue / fetch / revoke leaves, set per-leaf
  OCSP status; spec-first ([`management/api/openapi.yaml`](../management/api/openapi.yaml)) and
  conformance-tested with Schemathesis ([`docker/conformance.sh`](../docker/conformance.sh)).
- **Smart-ID family** — chain B (SK `ROOT G1E → EID-Q 2024E` qualified + `EID-NQ 2021E`
  non-qualified), RSA-6144 leaves with the custom auth EKU `1.3.6.1.4.1.62306.5.7.0`, SAN
  account number, qcStatements on qualified-sign only; SK OIDs kept real (§4.2). Default image
  ships the CAs; sample leaves are opt-in (`SMARTID_SAMPLE=1` — RSA-6144 keygen is slow).
  Verified against §3.3.
- **Delegated OCSP responder certificates** — with `OCSP_SIGNER=delegated` each responder
  signs with a per-CA certificate (EKU `id-kp-OCSPSigning`, `id-pkix-ocsp-nocheck`,
  CN `<CA> OCSP RESPONDER YYYYMM`) instead of the CA key; issued when a responder starts,
  renewed before expiry, never pinned
  ([`docs/docker.md`](docker.md#ocsp-responder-certificates)). The default stays the CA key.
  Not reproduced: the real responders' monthly rotation and `ArchiveCutoff`.
- **Mobile-ID family** — issuer `EID-Q 2021E` under chain B's `ROOT G1E`; EC P-256 leaves, no
  EKU, no SAN, qcStatements on the sign leaf only. The leaf follows the certificates SK DEMO
  issues, down to the subject and extension order, the ecdsa-with-SHA256 signature, the
  16-byte serial and the validity of 1830 days less one second
  ([`docs/real-world-pki.md §3.2`](real-world-pki.md)). A sample identity is baked into the
  default image. Not reproduced: RSA-2048 leaves.
- **Legacy Mobile-ID chain** — `EE Certification Centre Root CA → EID-SK 2016`, the Mobile-ID
  issuer before `EID-Q 2021E` (until 2024-08-12); its certificates run five years, so
  production systems meet them until about 2029. Pinned: the root `community-eeccrca`
  (RSA-2048, SHA-1 self-signature) and the issuer `community-eidsk2016` (RSA-4096), whose
  EC P-256 leaves follow a production certificate of `EID-SK 2016`
  ([`docs/real-world-pki.md §3.2b`](real-world-pki.md)). A sample identity is baked into the
  default image. Not reproduced: the issuer certificate's nameConstraints, qcStatements and
  extension order; leaves from before 2019-06-05; Smart-ID's legacy leaves under the same
  issuer. Not planned: `ESTEID-SK 2015`, the issuer before it.

## Planned — infrastructure & fidelity

### LDAP certificate directory
Reproduce the real EE eID directories (`esteid.ldap.sk.ee`, `ldap.eidpki.ee`,
`ldap-test.eidpki.ee`) that publish issued end-entity certificates (lookup by
isikukood / `serialNumber`, `userCertificate;binary`). Planned as a **separate container**
(compose sibling), sharing the issued-cert data via a read-only `/pki/out` volume and kept in
sync with the same reload-trigger pattern the OCSP responder already uses. Requires a
DN/DIT/schema fidelity-mapping section in [`docs/real-world-pki.md`](real-world-pki.md) first.

### Current CRLs: re-issue periodically
**Done.** A container issues every CA's CRL anew at each start (`CRL_REISSUE_ON_START`, default
`1`), and `POST /crl` / `POST /cas/{ca}/crl` of the management API do the same on demand.
`gen-crl.sh` takes a per-CA `flock`, so two callers never write one CRL at once. Before, a
container served the CRLs of its image's build, formally expired a week after it; TARA-Login,
which accepts revocation data at most 24 h old, rejected them (seen 2026-12-14, image
`sha-9d69af2`).

**Open.** A container that keeps running still serves a CRL as old as its start, or its last
status change, or its last `POST /crl`: after 24 h TARA-Login rejects it again, after seven days
it is expired. Two ways, not decided:
- a loop in the entrypoint next to `ocsp_reloader` (`CRL_REISSUE_INTERVAL`, default `12h`, `0`
  off): works for `docker run` and compose as well, nothing to install;
- a Kubernetes CronJob of the chart that calls `POST /crl`: visible and scheduled in the
  cluster, but Kubernetes only, and one more pod and image.

**Known limits.**
- The lock covers CRL generation, not the API's multi-step index change (`_idx_set`): a re-issue
  can publish a CRL that misses a status change being written at that moment; the status
  handler's own `gen-crl.sh` call replaces it right after.
- `flock` does not serialise pods that share a volume; the chart's default is one replica.
- Consumers get the change only with a new image tag.

## Planned — management console

### Management API backend
The current backend is an interim bash CGI. A future rewrite is shortlisted to **Go**,
**Python (FastAPI)**, or **Javalin (JVM)**, decided against the same OpenAPI contract and
Schemathesis conformance tests (both backend-agnostic).

### Admin UI (`management/ui/`)
A static admin UI served same-origin by nginx on :8082, consuming the JSON API (list
identities, issue, revoke, toggle OCSP/CRL). Kept **decoupled** from the backend (JSON API +
static UI), so it doesn't constrain the backend choice — likely starting from a spec-driven
console (Swagger UI / Redoc) and, if wanted, a lightweight static UI.
