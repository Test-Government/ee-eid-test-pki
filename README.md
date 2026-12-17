# ee-eid-test-pki

A Docker-packaged **test PKI** that reproduces the real Estonian eID certificate hierarchies as faithfully as possible,
for testing systems that consume Estonian eID. It issues natural-person authentication + signature certificates, serves
CRLs, OCSP and trust bundles, and exposes a small management API to issue / fetch / revoke identities and simulate
revocation-endpoint outages.

> **Test only.** The CA keys are non-secret and committed to the repo on purpose, to give a
> stable shared trust anchor across rebuilds. The management API on port 8082 has **no
> authentication**: whoever can reach it can issue certificates under these CAs, download
> their private keys (`.p12`) and revoke them. Expose it on a trusted network only.

## Status

- **ID-card** family complete — current `EEGovCA2025 → ESTEID2025` (EC P-384)
  and legacy `EE-GovCA2018 → ESTEID2018` (EC P-521), each issuing an auth + sign leaf.
- **Smart-ID** family complete — SK `ROOT G1E` with `EID-Q 2024E` (qualified) and
  `EID-NQ 2021E` (non-qualified), RSA-6144 leaves. Sample leaves are opt-in (`SMARTID_SAMPLE=1`), so the default image
  ships chain B's CAs but no baked Smart-ID identities.
- **Mobile-ID** family complete — SK `ROOT G1E` with `EID-Q 2021E`, EC P-256 leaves, built to the profile of the
  certificates SK DEMO issues. A sample identity is baked into the default image.
  The legacy issuer `EID-SK 2016` under `EE Certification Centre Root CA` (RSA CAs, EC P-256 leaves) is there
  too, built to the profile of a production certificate.

Our CAs use a neutral `O=EE eID Community Test PKI` identity and a `COMMUNITY` / `community-`
naming prefix so they never collide with the real production/test CAs.

## CA hierarchies

Currently supported chains (all CAs carry the `COMMUNITY` / `community-` prefix, shown short here). Every identity is
two leaves — an authentication and a signature certificate — under its issuer.

```mermaid
flowchart LR
    subgraph A["ID-card family · government · Chain A"]
        G18["EE-GovCA2018<br/><i>root · EC P-521</i>"]
        E18["ESTEID2018<br/><i>intermediate · EC P-521</i>"]
        G25["EEGovCA2025<br/><i>root · EC P-384</i>"]
        E25["ESTEID2025<br/><i>intermediate · EC P-384</i>"]
        A18a(["auth leaf · EC P-384"])
        A18s(["sign leaf · EC P-384"])
        A25a(["auth leaf · EC P-384"])
        A25s(["sign leaf · EC P-384"])
        G18 --> E18
        E18 --> A18a & A18s
        G25 --> E25
        E25 --> A25a & A25s
    end

    subgraph B["Smart-ID and Mobile-ID families · SK · Chain B"]
        RG1["ROOT G1E<br/><i>root · EC P-521</i>"]
        EQ["EID-Q 2024E<br/><i>intermediate · Smart-ID qualified · EC P-384</i>"]
        ENQ["EID-NQ 2021E<br/><i>intermediate · Smart-ID non-qualified · EC P-384</i>"]
        EM["EID-Q 2021E<br/><i>intermediate · Mobile-ID · EC P-384</i>"]
        SQa(["auth leaf · RSA-6144"])
        SQs(["sign leaf · RSA-6144"])
        SNQa(["auth leaf · RSA-6144"])
        SNQs(["sign leaf · RSA-6144"])
        Ma(["auth leaf · EC P-256"])
        Ms(["sign leaf · EC P-256"])
        RG1 --> EQ
        RG1 --> ENQ
        RG1 --> EM
        EQ --> SQa & SQs
        ENQ --> SNQa & SNQs
        EM --> Ma & Ms
    end
```

## Quick start (Docker)

```bash
docker build -t ee-eid-test-pki .
docker run --rm -p 8080:8080 -p 8081:8081 -p 8082:8082 ee-eid-test-pki
# or: docker compose up --build
```

Or pull the prebuilt image (default test CAs) from GHCR, no build needed. It is published per
commit of `main` as `sha-<short commit>`; there is no `latest` to follow
([docs/docker.md](docs/docker.md), "Published image and tags"):

```bash
docker run --rm -p 8080:8080 -p 8081:8081 -p 8082:8082 ghcr.io/test-government/ee-eid-test-pki:sha-<short>
```

| Port | What it serves |
|---|---|
| 8080 | HTTP — CA certs (`/certs/<ca>.crt`, DER), CRLs (`/crl/<ca>.crl`), trust bundles (`/trust/`) |
| 8081 | OCSP — one responder per CA (`/<ca>`), signing with the CA key; `OCSP_SIGNER=delegated` switches to a delegated responder certificate per CA |
| 8082 | Management API (**test only**) — toggle OCSP/CRL, issue / fetch / revoke leaves; Swagger UI at `/docs`, spec at `/openapi.yaml` |
| 8083 | Metrics — `GET /metrics`, Prometheus text format: requests and latency per endpoint and status, each OCSP responder, issued identities, CPU and memory ([docs/docker.md](docs/docker.md#metrics-port-8083)) |

## Kubernetes

[`helm/ee-eid-test-pki`](helm/ee-eid-test-pki/README.md) is a Helm chart of the image: one pod
that meets the Pod Security "restricted" profile, one Service with the three ports under the
names `http`, `ocsp` and `management`. Every push to `main` publishes it to
`oci://ghcr.io/test-government/charts/ee-eid-test-pki` with the image of that commit as its
default; from a checkout, name the image (`image.tag`, `image.digest`).

## Runtime architecture

A single container, running as an unprivileged user, fronts everything with nginx: static files
on :8080, per-CA OCSP responders on :8081, and the management API (fcgiwrap → `dispatch.sh`)
on :8082. Issued leaves bake their
AIA / CRL / OCSP URLs pointing back at :8080 / :8081, so a consuming system resolves revocation
data from the same container it trusts.

```mermaid
flowchart LR
  ops["Client / CI / operator"]
  client["Consuming system<br/><i>trusts + validates certs</i>"]

  ops -->|"REST :8082"| nginx
  client -->|":8080 GET /trust /certs /crl"| nginx
  client -->|":8081 OCSP query"| nginx

  subgraph C["ee-eid-test-pki container"]
    nginx["nginx"]
    files[("/pki/out<br/>certs · CRLs · trust bundles · CA index")]
    resp["OCSP responders<br/><i>openssl ocsp — one per CA</i>"]
    api["fcgiwrap → dispatch.sh<br/><i>management API</i>"]
    reload["reloader loop<br/><i>watches *.reload</i>"]

    nginx -->|"static"| files
    nginx -->|"proxy"| resp
    nginx -->|"CGI"| api
    api -->|"issue / revoke · 503 flags"| files
    api -.->|"drop .reload"| reload
    reload -.->|"restart"| resp
    resp -->|"reads CA index"| files
  end
```

## Build locally (without Docker)

Requires OpenSSL 3.x and bash (on Windows, Git-Bash).

```bash
pki/scripts/build-idcard.sh    # build both chains + a sample identity
pki/scripts/verify-idcard.sh   # decode + chain-verify (read-only)
pki/scripts/build-mobileid.sh  # build the Mobile-ID issuer + a sample identity
pki/scripts/verify-mobileid.sh # chain-verify + profile checks + decode (read-only)
```

## Layout

- **`pki/`** — the generation toolkit: data-driven OpenSSL scripts, the CA registry, templates, and committed pinned
  fixtures. See [pki/README.md](pki/README.md).
- **`docker/`** — container packaging & init (`entrypoint.sh`, `smoke-test.sh`).
- **`management/`** — what the container serves on :8082: the management API, its OpenAPI spec and a Swagger UI at
  `/docs` (an admin UI is planned). See [management/README.md](management/README.md).
- **`docs/`** — [`docker.md`](docs/docker.md) (running & consuming the image),
  [`real-world-pki.md`](docs/real-world-pki.md) (AI composed real world reference for basis), and [
  `ROADMAP.md`](docs/ROADMAP.md) (planned work).

## Licence, contributing, security

- **Licence:** MIT, see [`LICENSE`](LICENSE).
- **Contributing:** [CONTRIBUTING.md](https://github.com/Test-Government/.github/blob/main/CONTRIBUTING.md) of the
  Test-Government organisation.
- **Security:** [SECURITY.md](https://github.com/Test-Government/.github/blob/main/SECURITY.md); report a
  vulnerability with "Report a vulnerability" on this repository's Security tab.
