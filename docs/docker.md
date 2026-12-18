# Running the test PKI in Docker

The image bakes the PKI at **build time** (CA keys/certs are fixed for a given build, so a
consuming project's truststore keeps working across restarts) and serves it:

| Port | Protocol | Endpoints |
|---|---|---|
| 8080 | HTTP | `/certs/<ca>.crt` (caIssuers, **DER**), `/crl/<ca>.crl`, `/trust/` (`community-roots.pem`, `community-cas.pem`), `/` (index) |
| 8081 | OCSP | `/<ca>` — one responder per CA (e.g. `/community-esteid2025`, `/community-esteid2018`), see [OCSP responder certificates](#ocsp-responder-certificates) |
| 8082 | HTTP | Management API: toggle OCSP/CRL, issue/fetch/revoke leaves — see [Management API](#management-api-port-8082) |
| 8083 | HTTP | `/metrics`, Prometheus text format — see [Metrics](#metrics-port-8083) |

`<ca>` is a CA id. All ids/filenames/paths carry a **`community-`** prefix so they never
clash with a client's real Estonian CA files: `community-eegovca2025`,
`community-esteid2025`, `community-eegovca2018`, `community-esteid2018` (ID-card), plus
`community-rootg1e`, `community-eidq2024e`, `community-eidnq2021e` (Smart-ID),
`community-eidq2021e` (Mobile-ID, under the same `community-rootg1e`), and the legacy
Mobile-ID chain `community-eeccrca`, `community-eidsk2016`.

## Published image and tags

`.github/workflows/ci.yml` publishes the image to **`ghcr.io/test-government/ee-eid-test-pki`**
for `linux/amd64` and `linux/arm64`, once its gate and its test job have passed, from every
push to `main` and from a `v<version>` git tag. A pull request publishes nothing, the workflow
cannot be started by hand, and a re-run of a run publishes nothing.

- **`sha-<short>`**: the image built from one commit; `<short>` is the first seven characters
  of the commit id. It is not moved afterwards.
- **`<version>`**: the image built from the commit a `v<version>` git tag is on. The
  repository has no such tag.
- **No `latest`.** The workflow does not write it. The tag of that name in the registry is
  the image of commit `2cd8218` and stays there until an owner deletes it.

So pin the `sha-` tag together with the digest; the tag says which commit, the digest is what
gets pulled:

```
ghcr.io/test-government/ee-eid-test-pki:sha-<short>@sha256:<digest>
```

The same run publishes the Helm chart, with that image as its default: see
[`helm/ee-eid-test-pki`](../helm/ee-eid-test-pki/README.md), "Versions".

`docker buildx imagetools inspect ghcr.io/test-government/ee-eid-test-pki:sha-<short>` prints
the digest. [Upgrading](#upgrading) lists what a newer image changes for a consumer of an
older one.

## Build & run standalone

```bash
docker build -t ee-eid-test-pki .
docker run --rm -p 8080:8080 -p 8081:8081 -p 8082:8082 -p 8083:8083 ee-eid-test-pki
# or:
docker compose up --build
```

Smoke-test a running instance:

```bash
docker cp <container>:/pki/out /tmp/eidpki-out
docker/smoke-test.sh /tmp/eidpki-out            # HTTP + CRL + OCSP + API checks (use a FRESH container: it issues + revokes a leaf)
```

The script checks who signed the OCSP responses, so it has to know the container's mode:
against a container started with `OCSP_SIGNER=delegated`, run it with
`SMOKE_OCSP_SIGNER=delegated` (see [OCSP responder certificates](#ocsp-responder-certificates)).

## Endpoint URLs baked into certs

Issued certs embed AIA / CRL / OCSP URLs built from two bases:

| Var | Default | Used for |
|---|---|---|
| `PKI_HTTP_BASE` | `http://host.docker.internal:8080` | `/certs/<ca>.crt` (caIssuers), `/crl/<ca>.crl` |
| `PKI_OCSP_BASE` | `http://host.docker.internal:8081` | OCSP responder URLs |

The default `host.docker.internal` resolves from sibling containers to the host's published
ports (Docker Desktop / Rancher; on plain Linux add
`extra_hosts: ["host.docker.internal:host-gateway"]`). Override both to bake a compose
**service name** or a **public URL** instead.

**At build time** — bakes the base into every cert in the image:

```bash
docker build -t ee-eid-test-pki \
  --build-arg PKI_HTTP_BASE=https://pki.example.com \
  --build-arg PKI_OCSP_BASE=https://ocsp.example.com .
```

**At run time** — the runtime image re-exports both vars, so you can override per
deployment and regenerate (needs a writable `/pki/out`; mount a volume to persist):

```bash
docker run --rm -p 8080:8080 -p 8081:8081 -p 8082:8082 \
  -e PKI_HTTP_BASE=https://pki.example.com \
  -e PKI_OCSP_BASE=https://ocsp.example.com \
  -e REGENERATE=1 \
  ee-eid-test-pki
```

Serving is plain HTTP on 8080/8081; for a real `https://` public URL, terminate TLS at a
reverse proxy / ingress in front and forward to those ports.

### Scope: leaves vs. pinned CA certs

An overridden base is baked into **newly-issued leaf certs**. The **pinned CA certs**
(root + intermediate) keep the URLs frozen when they were pinned — so an intermediate's own
CRL/OCSP/AIA URLs stay at the pinned value. On divergence the build prints a warning:

```
[pki:warn] pinned CA 'community-esteid2025' embeds 'http://host.docker.internal:8080/crl/...',
           which does not match PKI_HTTP_BASE='https://pki.example.com'.
           The configured URL base applies to newly-issued LEAVES only, not this pinned CA cert.
```

(The divergence check compares the pinned cert's CRL URL against `PKI_HTTP_BASE`; it does not
separately check `PKI_OCSP_BASE`, on the assumption both bases move together.)

This is usually fine — the **root** is the trust anchor and carries no URLs, so it's
URL-independent and its fingerprint stays stable across deployments. Override it only if a
relying party follows the **intermediate's** revocation URLs:

| Goal | How |
|---|---|
| CA certs carry the configured URL, fresh isolated CAs | add `--build-arg FRESH_CA=1` (or `-e FRESH_CA=1 -e REGENERATE=1`) — new trust anchor |
| CA certs carry the configured URL, keep a shared anchor | rebuild with the URL + `FRESH_CA=1`, then re-pin (`pki/scripts/pin-cas.sh`) and commit `pki/fixtures/` |
| Bring your own CA certs (already have the right URLs) | replace `pki/fixtures/ca/<id>/` or mount into `/pki/out` (see *Pinned CA identity* below) |

## Environment variables

Every variable the Dockerfile, the entrypoint, the toolkit and the management API read.
**Build** = `docker build --build-arg`; **run** = `docker run -e` (or `environment:` in
compose). A variable that is not a build argument cannot be given to `docker build`: the
Dockerfile passes only the arguments it declares.

| Variable | Default | Set at | Effect |
|---|---|---|---|
| `PKI_HTTP_BASE` | `http://host.docker.internal:8080` | build, run | base of the caIssuers and CRL URLs in issued certificates. A build value is also the container's default. At run time the baked sample leaves take it only with `REGENERATE=1` — see [above](#endpoint-urls-baked-into-certs) |
| `PKI_OCSP_BASE` | `http://host.docker.internal:8081` | build, run | base of the OCSP URLs, as `PKI_HTTP_BASE` |
| `FRESH_CA` | unset | build, run | `1` = mint a new CA set instead of adopting the pinned one. It acts when the PKI is generated: at build, or at start with `REGENERATE=1` or an empty `/pki/out` |
| `REGENERATE` | `0` | run | `1` = run `build-all.sh` at every start: the CAs are adopted again (or minted, with `FRESH_CA=1`), the sample leaves are issued again (same keys, new certificates and serial numbers; the earlier ones stay valid in the CA's index), CRLs and trust bundles are rewritten. Leaves issued otherwise are kept. Without it the PKI is generated at start only when `/pki/out/ca` is missing (an empty volume) |
| `CRL_REISSUE_ON_START` | `1` | run | `1` = every CA's CRL is issued anew at each start, before anything serves it: new `thisUpdate`, `nextUpdate` seven days later, the next CRL number, the same revoked entries. A baked CRL is as old as the image and expires a week after its build. `0` = the CRLs stay as they are, for a test that needs an old one; any other value stops the container. A container that keeps running does not issue them again by itself: `POST /crl` of the management API does, and the Helm chart calls it on a schedule (its `crlReissue`); with `docker run` or compose that call is yours to schedule |
| `SMARTID_SAMPLE` | `0` | run | `1` = the generation also issues the two Smart-ID sample identities (RSA-6144, slow). Not a build argument, so it needs `REGENERATE=1` or an empty `/pki/out` |
| `SMARTID_KEY_BITS` | `6144` | run | RSA key size of Smart-ID leaves, read whenever one is issued; `2048` for speed. Not a build argument |
| `PERSON_C` | `EE` | per command | country of a leaf: subject `C` and the `PNO<CC>-` prefix. For `gen-leaf.sh` / `gen-p12.sh` (`docker exec -e PERSON_C=LT …`); the management API sets it from `?country=` |
| `P12_LEGACY` | `0` | per command, run | `1` = `gen-p12.sh` writes the PKCS#12 with RC2/3DES — see [Export a PKCS#12](#export-a-pkcs12-p12) |
| `OCSP_SIGNER` | `ca` | run | `ca` or `delegated`; any other value stops the container before anything is generated — see [OCSP responder certificates](#ocsp-responder-certificates) |
| `OCSP_SIGNER_DAYS`, `OCSP_SIGNER_RENEW_DAYS`, `OCSP_SIGNER_KEY_ALG`, `OCSP_SIGNER_KEY_PARAM` | `365`, `30`, `ec`, `prime256v1` | run | the delegated responder certificates, same section |
| `ORG_C`, `ORG_O`, `ORG_ORGID` | `EE`, `EE eID Community Test PKI`, `NTREE-00000000` | run | subject of CAs that are minted (`FRESH_CA=1`) and of delegated responder certificates. The pinned CA certificates keep theirs. Not build arguments |
| `PKI_OUT` | `/pki/out` | set by the image | where the generated PKI lives. Mount a volume there instead of changing it: the baked PKI is at that path |
| `PKI_DIR`, `PKI_RUN` | `/pki`, `/run/pki` | — | read by the management API only; the entrypoint uses these paths as they are, so leave both unset |
| `ALPINE_IMAGE`, `NGINX_IMAGE` | `alpine:3.24`, `nginx:1.30-alpine` | build | base images, e.g. from a registry mirror |
| `APK_MIRROR` | unset | build | replaces `https://dl-cdn.alpinelinux.org/alpine` for `apk` |
| `SWAGGER_UI_VERSION` | `5.17.14` | build | the `swagger-ui-dist` release fetched into the image for `/docs` |

`docker/smoke-test.sh` runs on the host and reads `SMOKE_OCSP_SIGNER` (`ca` by default): set
it to `delegated` against a container started with `OCSP_SIGNER=delegated`.

## User, capabilities and writable paths

The container runs as **uid 101, gid 101** (the base image's `nginx` user) and needs no
capability: nothing listens below port 1024, and nginx starts its workers under the user it
runs as. It starts with every capability dropped and privilege escalation off:

```bash
docker run --rm --cap-drop ALL --security-opt no-new-privileges \
  -p 8080:8080 -p 8081:8081 -p 8082:8082 ee-eid-test-pki
```

It writes in two places:

| Path | What | Lifetime |
|---|---|---|
| `/pki/out` | the PKI: CA databases, issued leaves, CRLs, trust bundles, delegated responder certificates | kept; generated on an empty directory |
| `/run/pki` | outage flags, responder pid files, the fcgiwrap socket, the rendered nginx configuration, nginx's temporary files | cleared at every start |

So the root filesystem can be read-only when both are volumes that uid 101 can write, with a
writable `/tmp` beside them: nothing is kept there, but a shell may put a temporary file
there. A named Docker volume takes the image's content and ownership the first time it is used; an
empty directory of any other kind (a bind mount, a Kubernetes `emptyDir`) has to be writable
by uid 101 (in Kubernetes: `fsGroup: 101`), and the entry point then generates the PKI into
it from the pinned CA set.

`--user 0` still starts the container as root, for a volume that only root can write.

## Baked sample identities

The default image carries four identities, an authentication and a signature certificate each
(eight leaves). Smart-ID identities are generated only with `SMARTID_SAMPLE=1`.

| Family | Issuing CA | Personal code | Surname | Given name | In the default image |
|---|---|---|---|---|---|
| ID-card | `community-esteid2025` | `38910239121` | `MÖLDER` | `HUGO MARTIN` | yes |
| ID-card | `community-esteid2018` | `38001085718` | `JÕEORG` | `JAAK-KRISTJAN` | yes |
| Mobile-ID | `community-eidq2021e` | `38001085718` | `JÕEORG` | `JAAK-KRISTJAN` | yes |
| Mobile-ID (legacy issuer) | `community-eidsk2016` | `38001085718` | `JÕEORG` | `JAAK-KRISTJAN` | yes |
| Smart-ID | `community-eidq2024e`, `community-eidnq2021e` | `40404040009` | `SMITH` | `MARY ÄNN` | no (`SMARTID_SAMPLE=1`) |

All are Estonian (`PNOEE-<code>`). The Mobile-ID identity is the person who holds the
ESTEID2018 card, so that personal code appears under three issuers. Files:
`/pki/out/leaves/<family>/<ca>/PNOEE-<code>/PNOEE-<code>-{auth,sign}.crt` with the keys in
`private/` beside them (`<family>` is `idcard`, `mobileid` or `smartid`); over the management
API, `GET /cas/<ca>/leaves/<code>/{auth,sign}.crt` or `.p12`.

## Use from another project's docker compose

Add the image as a service and (optionally) trust its roots on startup:

```yaml
services:
  eid-test-pki:
    image: ee-eid-test-pki:latest        # or build: ../ee-eid-test-pki
    ports: ["8080:8080", "8081:8081", "8082:8082"]   # 8082 = test management API (drop if unused)

  your-app:
    # ...
    depends_on: [eid-test-pki]
    # fetch trust anchors, e.g. in an init step:
    #   curl -fsS http://eid-test-pki:8080/trust/community-roots.pem -o /truststore/ee-eid-roots.pem
```

If `your-app` validates a leaf and follows its AIA/CRL/OCSP URLs, those must be reachable
at the baked hostname — keep the default `host.docker.internal` with published ports, or
rebuild with the service name as shown above.

## Pinned CA identity & overriding it

The CA key+cert set is **pinned**: committed under `pki/fixtures/ca/<id>/` and reused by
every build, so the trust anchor is **identical across rebuilds and across teammates**
(the `community-eegovca2025` root fingerprint is stable). Add it to a truststore once and it
keeps working. These are **test-only, non-secret keys** deliberately kept in git.

Override the pinned set when you want your own isolated CA:

| Goal | How |
|---|---|
| Fresh random CA at **build** time | `docker build --build-arg FRESH_CA=1 -t my-pki .` |
| Fresh random CA at **run** time (persisted) | mount a volume at `/pki/out` and run with `-e REGENERATE=1 -e FRESH_CA=1` |
| **Bring your own** keys, shared | replace the files in `pki/fixtures/ca/<id>/` and rebuild |
| **Bring your own** *secret* keys at **build** time | pass a tar of your `ca/` dir as a BuildKit secret — see below |
| **Bring your own** keys, no rebuild | mount them into a `/pki/out` volume at `ca/<id>/<id>.crt` + `private/<id>.key` |
| **Rotate** the shared pin | `pki/scripts/pin-cas.sh` → commit `pki/fixtures/` (consumers must re-import) |

Without a mounted volume, a fresh set only lives inside that container; mount `/pki/out`
to persist it across restarts.

### Bring your own secret CA fixtures at build time

To bake in your own CA set without committing the keys to git or leaking them into build
metadata, pass them as a **BuildKit secret**. The build extracts the tar over
`pki/fixtures/ca/` before generation, and `gen-ca.sh` adopts them like the committed set:

```bash
# tar up your fixtures — same layout as pki/fixtures/ca/<id>/<id>.{key,crt}
tar -cf ca-fixtures.tar -C <your-fixtures>/ca .

docker build --secret id=ca_fixtures,src=ca-fixtures.tar -t ee-eid-test-pki .
```

The secret is mounted only for the generation step, so the keys never appear in build args,
`docker history`, or the build-context cache. When no secret is given the build uses the
committed pinned set unchanged (`required=false`).

Two constraints:

- **Bring a complete, consistent set.** Adopted certs are used **as-is (not re-signed)**, so
  each intermediate must already be signed by the root you also supply, or the chain breaks.
- **The final image still contains the CA private keys** (the container issues leaves), so
  the build secret protects git/build metadata only — treat the resulting image as sensitive
  (private registry, restricted pulls).

In Jenkins, store the tar as a **Secret file** credential and bind it:

```groovy
withCredentials([file(credentialsId: 'eid-ca-fixtures', variable: 'CA_FIXTURES')]) {
    sh 'docker build --secret id=ca_fixtures,src="$CA_FIXTURES" -t ${DOCKER_IMAGE_FULL_NAME}:latest .'
}
```

#### Generating the tar (`export-ca-fixtures.sh`)

Don't have a set yet? Mint one with the toolkit and package it in the required layout with
[`pki/scripts/export-ca-fixtures.sh`](../pki/scripts/export-ca-fixtures.sh) (it reads the
generated CA set under `$PKI_OUT/ca` and remaps `private/<id>.key` into the fixtures layout).
The tar holds **private keys — treat it as secret, do not commit it.**

Locally — mint a fresh set carrying your URLs, then package it:

```bash
FRESH_CA=1 \
PKI_HTTP_BASE=https://gsso-taramock-01.dev.riaint.ee:8080 \
PKI_OCSP_BASE=https://gsso-taramock-01.dev.riaint.ee:8081 \
  pki/scripts/build-all.sh
pki/scripts/export-ca-fixtures.sh ca-fixtures.tar
```

Or from an already-built image as a one-shot that starts no server — the tar lands in a
mounted dir on the host. The URLs baked into the exported CA certs come from the
`PKI_HTTP_BASE`/`PKI_OCSP_BASE` env at export time, so **build one generic image (default
URLs) and override per environment** to produce a separate CA set for each:

```bash
mkdir -p export
for env in \
  "test:https://pki-test.example.ee" \
  "stage:https://pki-stage.example.ee" \
  "prod:https://pki.example.ee" ; do
  name="${env%%:*}"; host="${env#*:}"
  docker run --rm \
    -e FRESH_CA=1 \
    -e PKI_HTTP_BASE="$host:8080" \
    -e PKI_OCSP_BASE="$host:8081" \
    -v "$PWD/export:/export" \
    --entrypoint bash <your-image> \
    -c "bash /pki/scripts/build-all.sh && \
        bash /pki/scripts/export-ca-fixtures.sh /export/ca-fixtures-$name.tar"
done
# -> ./export/ca-fixtures-test.tar, -stage.tar, -prod.tar
```

Drop the two `-e PKI_*` lines to just use the image's baked-in URLs. `FRESH_CA=1` mints
**new random keys each run**, so generate each environment's tar **once**, keep it, and reuse
it — otherwise that environment's trust anchor changes every time. Feed each result back in
with `--secret id=ca_fixtures,src=…` as above. (On Git-Bash, prefix `docker run` with
`MSYS_NO_PATHCONV=1` and pass the volume path via `cygpath -m`.)

## Trusting the CAs

- **Bundle over HTTP:** `GET /trust/community-roots.pem` (roots) or `/trust/community-cas.pem` (roots + intermediates).
- **Individual:** `GET /certs/<ca>.crt` (e.g. `/certs/community-eegovca2025.crt`) — served as
  **DER** (this is the AIA `caIssuers` endpoint, so Windows/browsers can build the path). Use
  the `/trust/*.pem` bundles above if you want PEM.
- **From the image:** `docker cp <container>:/pki/out/trust/community-roots.pem .`

## Issue identities at runtime

CA keys are baked in, so you can mint more identities without rebuilding (they chain to
the pinned root):

```bash
docker exec <container> pki/scripts/gen-leaf.sh community-esteid2025 38910239121 MÖLDER "HUGO MARTIN" auth
docker exec <container> pki/scripts/gen-leaf.sh community-esteid2025 38910239121 MÖLDER "HUGO MARTIN" sign
```

A leaf issued with the script is not known to the running OCSP responder, which read the CA's
index when it started: it answers `unknown` for that leaf until the responder is restarted.
The management API queues that restart itself when it issues.

### Mobile-ID

The issuer is `community-eidq2021e`. With the script, in the container:

```bash
docker exec <container> pki/scripts/gen-leaf.sh community-eidq2021e 38910239121 MÖLDER "HUGO MARTIN" auth
docker exec <container> pki/scripts/gen-leaf.sh community-eidq2021e 38910239121 MÖLDER "HUGO MARTIN" sign
```

Over the [management API](#management-api-port-8082): both leaves in one call, then the
signature certificate with its key and chain as PKCS#12:

```bash
API=http://eid-test-pki:8082
curl -X POST "$API/cas/community-eidq2021e/leaves" \
     -d '{"code":"38910239121","surname":"MÖLDER","given":"HUGO MARTIN","type":"both"}'
curl -o mid-sign.p12 "$API/cas/community-eidq2021e/leaves/38910239121/sign.p12?password=test"
```

What it does and does not do:

- The subject is `C`, `CN=<GIVEN>,<SURNAME>`, `surname`, `givenName`, `serialNumber=PNO<CC>-<code>`;
  the key is EC P-256, the certificate signed ecdsa-with-SHA256, valid 1830 days less one
  second, with a random 16-byte serial number. There is no EKU and no SAN.
- **`email` is ignored** (the API's field and the script's sixth argument): a Mobile-ID
  certificate has no place for it.
- The certificate carries no phone number. Which phone number an identity answers to is the
  business of whatever stands in for the Mobile-ID service, not of this PKI.
- The private key is generated in the container and handed out in the `.p12`, to anyone who
  can reach the API.
- Issuing an identity that exists keeps its key and writes a new certificate over the file;
  the earlier certificate stays valid in the CA's index.
- `?country=` (the script: `PERSON_C`) takes any two uppercase letters. The sample identity
  and `verify-mobileid.sh` are Estonian; no other country is checked by a test.

### Persisting

Mount a volume at `/pki/out` to persist generated material across restarts. On an empty
volume the entrypoint regenerates on first start — by default it re-adopts the **pinned**
CAs (same identity); add `-e FRESH_CA=1` for a new random set. Force regeneration anytime
with `-e REGENERATE=1`.

## Export a PKCS#12 (`.p12`)

Bundle an issued leaf (key + cert + full CA chain) into a `.p12` for import into a browser,
keystore or test client:

```bash
#   gen-p12.sh <issuer-id> <personal-code> <auth|sign> [password]
docker exec <container> pki/scripts/gen-p12.sh community-esteid2025 38910239121 sign
# copy it out (password defaults to "test"):
docker cp <container>:/pki/out/leaves/idcard/community-esteid2025/PNOEE-38910239121/PNOEE-38910239121-sign.p12 .
```

The leaf must exist first (`gen-leaf.sh`). Set `-e P12_LEGACY=1` for RC2/3DES encryption if
importing into old stacks (Java 8, legacy Windows CryptoAPI) that can't read OpenSSL 3.x's
AES defaults. Mount a `/pki/out` volume to keep the file after the container stops.

## OCSP responder certificates

By default each CA's responder signs with the CA key and certificate (responder == issuer).
With `-e OCSP_SIGNER=delegated` it signs with a **delegated responder certificate** issued by
that CA (`/pki/out/ca/<ca>/ocsp/<ca>-ocsp.crt`), as the real eID responders do
(RFC 6960 §4.2.2.2):

- subject `CN=<CA CN> OCSP RESPONDER YYYYMM` under the community organisation;
- `extendedKeyUsage` critical `OCSPSigning`, `keyUsage` critical `digitalSignature`,
  `id-pkix-ocsp-nocheck`; EC P-256, valid 365 days;
- sent along in every response, so a client that trusts the CA can verify the delegation.
  Clients that insist on the `OCSPSigning` EKU on the certificate that signed the response
  (DSS / DigiDoc4j do) need this: of the CA certificates only `ESTEID2018` carries that EKU.

The certificate is **not pinned**: it chains to the pinned CA, so nothing has to trust it by
itself; do not put it into a truststore or trust list as an anchor of its own. It exists only
with `OCSP_SIGNER=delegated`: nothing is issued at image build, and the default mode issues
none. A responder gets its certificate when it starts, and a new one when the old one is
missing, was issued by another CA key (`FRESH_CA`, bring-your-own fixtures) or has under 30
days left; a running container checks hourly and restarts a responder whose certificate has
come that close to expiry.

The CA signs it outside its database: it has a random 16-byte serial, no entry in the CA's
index and does not move the CA's serial counter, so the leaves a CA issues are the same in
both modes. Asked for the responder certificate's own status, a responder answers `unknown`.

If a responder certificate cannot be issued, that CA's responder signs with the CA key and
the log says so: a `WARN` line, and `(signer: CA key)` on the responder's start line.

| Env | Default | |
|---|---|---|
| `OCSP_SIGNER` | `ca` | `ca` = sign with the CA key and certificate (responder == issuer); `delegated` = sign with the CA's delegated responder certificate. Any other value stops the container |
| `OCSP_SIGNER_DAYS` | `365` | validity of a newly issued responder certificate |
| `OCSP_SIGNER_RENEW_DAYS` | `30` | re-issue when fewer days are left. Keep it below `OCSP_SIGNER_DAYS`: at or above it every certificate is due for renewal the moment it is issued, so each responder gets a new one on every start and restart (after each issued leaf and status change) and all responders restart hourly |
| `OCSP_SIGNER_KEY_ALG` / `OCSP_SIGNER_KEY_PARAM` | `ec` / `prime256v1` | responder key |

## Logging (CRL & OCSP requests)

Revocation lookups are logged to the container's stdout/stderr — tail them with
`docker logs -f <container>`.

**CRL** — every `GET /crl/<ca>.crl` produces one nginx line (custom `crl` log format):

```
2026-07-15T07:49:09+00:00 [crl]  client=127.0.0.1 ca=community-esteid2025 "GET /crl/community-esteid2025.crl HTTP/1.1" status=200 bytes=412 rt=0.001s ua="curl/8.5.0"
```

`ca=` is the requested CA, `rt=` the response time. A `status=404` here means the CA id in
the URL doesn't exist.

**OCSP** — each request produces one nginx `ocsp` access line (client, method, target CA,
status, proxied-responder status, bytes, timing):

```
2026-07-15T07:49:10+00:00 [ocsp] client=127.0.0.1 method=POST "POST /community-esteid2025 HTTP/1.1" status=200 upstream=200 bytes=1543 rt=0.004s
```

The per-CA responder process logs only startup and errors (tagged `[ocsp:<ca>]`), not each
request/response. Requests to `/certs`, `/trust` and `/` use nginx's default combined access
log.

## Metrics (port 8083)

`GET /metrics` answers in the Prometheus text format, always and without authentication. nginx
counts and serves them itself (`docker/metrics.js`, run by the njs module of the base image):
there is no exporter process and nothing to switch on.

```bash
curl -s http://localhost:8083/metrics
```

| Metric | Type | Labels | What |
|---|---|---|---|
| `http_server_requests_seconds` | histogram | `listener`, `method`, `uri`, `status` | every request on ports 8080, 8081 and 8082, with the time nginx took for it. The request rate is `_count`, the latency `_bucket` and `_sum` |
| `pki_ocsp_responder_seconds` | histogram | `ca` | the part of an OCSP request spent at that CA's responder, waiting for it included |
| `pki_ocsp_responder_up` | gauge | `ca` | 1 while the CA's responder process runs |
| `pki_ocsp_responder_starts_total` | counter | `ca` | times the responder was started: once with the container, again after every certificate its CA issued and every status change |
| `pki_identities_issued` | gauge | `ca` | identities the PKI holds under that issuing CA, the baked samples included |
| `pki_crl_this_update_timestamp_seconds` | gauge | `ca` | when the CA's current CRL was issued (its `thisUpdate`), as seconds since the epoch. `time()` minus this is the CRL's age |
| `pki_crl_next_update_timestamp_seconds` | gauge | `ca` | when the CA's current CRL runs out (its `nextUpdate`) |
| `process_cpu_seconds_total` | counter | | CPU time of all processes of the container together (the control group's figure, so short-lived processes are in it) |
| `process_resident_memory_bytes` | gauge | | resident memory of all processes together; a page two processes share is counted twice |
| `pki_process_cpu_seconds_total` | counter | `process`, `ca` | CPU time by kind of long-lived process: `nginx`, `ocsp-responder` (one per `ca`), `fcgiwrap`, `entrypoint`. It does not go back when a responder is restarted |
| `pki_process_resident_memory_bytes` | gauge | `process`, `ca` | resident memory by kind of process |

The labels of `http_server_requests_seconds`:

- `listener`: `http` (8080), `ocsp` (8081) or `management` (8082). Requests for `/metrics`
  itself are not counted.
- `uri`: a template, never the path as it was asked. `/`, `/certs/{ca}.crt`, `/crl/{ca}.crl`,
  `/trust/{file}` on `http`; the CA's own path on `ocsp` (`/community-esteid2025`; a `GET`
  with the request in its path is counted under its CA); the API's routes on `management`
  (`/cas/{ca}/leaves`, `/cas/{ca}/leaves/{code}/{type}.p12`, …); `NOT_FOUND` for every other
  path.
- `status`: the status the client got. An outage switched on through the management API is
  `503`, a responder that is not running `502`.
- `method`: the request method, `OTHER` for one that is not a common HTTP method.

The buckets are 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30 and 60 seconds.
nginx measures in milliseconds. The names, labels and buckets of
`http_server_requests_seconds`, and `process_cpu_seconds_total` and
`process_resident_memory_bytes`, are the same in every Test-Government mock, so that one
dashboard reads all of them.

**Reading the OCSP responders.** Each CA has one `openssl ocsp` process, and it answers one
request at a time. Under load on one CA the time in `pki_ocsp_responder_seconds{ca=…}` grows
while nginx's own share (`http_server_requests_seconds` less that) stays flat, and
`rate(pki_process_cpu_seconds_total{process="ocsp-responder",ca=…}[1m])` approaches 1: that
responder is the limit, whatever the rest of the container does. A responder is also restarted
after each certificate its CA issues: requests that arrive in that moment are `502`, and
`pki_ocsp_responder_starts_total` says how often it happened.

**What the counting costs.** A request is counted when nginx writes its access log line, by a
few additions in shared memory.
Measured once, roughly, inside a container of the image (3 CPUs, a machine
shared with other builds; four `curl` processes, each 5,000 requests on one kept-alive
connection, three rounds, the image started twice with the counting and twice with
`$pki_observe` taken out of the log formats):

| Requests | With the counting | Without |
|---|---|---|
| OCSP `POST` to one CA | 490 to 1,050 per second | 530 to 1,110 per second |
| `GET` of a CRL (a static file) | 2,500 to 4,000 per second | 2,500 to 6,700 per second |

For OCSP the two do not differ beyond the spread between rounds: the single responder process
of the CA decides the rate, not nginx. For a static file, where nginx is all there is, the
counting may cost up to a quarter at several thousand requests per second; the spread of this
measurement does not allow a closer figure.

What a scrape reads at that moment: `/proc` of the container's processes and the entries of
the leaf directories (one directory read per issuing CA, whatever the number of identities).

## Management API (port 8082)

A small HTTP API (nginx → fcgiwrap → a bash dispatcher) lets a test suite drive the PKI
without `docker exec`: simulate revocation-endpoint outages, revoke certs, and issue/fetch
identities. **Test-only: it is unauthenticated and can issue and revoke certificates — only
expose it on a trusted network.** The outage toggles are runtime state under `/run/pki`, which
the container clears when it starts: every restart begins healthy.

The API is **REST-shaped**: resource identifiers in the path, mutation payloads in a JSON
**request body**, GET filters in the query string. Responses default to **plain text**; send
`Accept: application/json` (or append `?format=json`) for **JSON** (for a UI / client).
Meaningful HTTP status codes (`200/201/400/404/500`; the `503` you get when OCSP/CRL is
disabled comes from those endpoints on 8080/8081, not this API). JSON errors are
`{"error": "...", "status": N}`.

| Method & path | Body | Effect |
|---|---|---|
| `GET /health` | — | liveness probe (`{"status":"ok"}`) |
| `GET /cas` | — | list CAs (id, type, family, parent, key) + per-CA OCSP/CRL state |
| `GET /ocsp` · `GET /crl` | — | availability status |
| `PUT /ocsp` · `PUT /crl` | `{"enabled":false}` | global outage toggle (**503** when disabled) |
| `PUT /cas/{ca}/ocsp` · `PUT /cas/{ca}/crl` | `{"enabled":false}` | per-CA outage toggle |
| `POST /crl` · `POST /cas/{ca}/crl` | — | issue the CRL anew, every CA's or one CA's (a root has one too): new `thisUpdate` and `nextUpdate`, the next CRL number, the same revoked entries. JSON answers `{ca, crlNumber, thisUpdate, nextUpdate}`, for every CA under `reissued` |
| `GET /leaves` `[?ca=ID]` | — | list leaves (JSON adds subject, serial, notAfter, status) |
| `GET /cas/{ca}/leaves` | — | list a CA's leaves |
| `POST /cas/{ca}/leaves` | `{"code","surname","given","type","email"?}` | issue an identity (`type` = `auth`/`sign`/`both`) |
| `GET /cas/{ca}/leaves/{code}/{type}.crt` | — | download the leaf certificate (PEM) |
| `GET /cas/{ca}/leaves/{code}/{type}.p12 [?password=PW]` | — | download as PKCS#12 (default pass `test`) |
| `PUT /cas/{ca}/leaves/{code}/{type}/status` | `{"status","reason"?}` | set OCSP status `good`/`revoked`/`unknown` |
| `GET /cas/{ca}/revocations` | — | list revoked entries (cert serial, personal code, time, reason) |

Leaf endpoints (issue / `.crt` / `.p12` / status) take an optional **`?country=<CC>`** (default
`EE`) — the ETSI `PNO<CC>-` serialNumber prefix + subject `C`. Any two uppercase letters are
taken, under every issuer: the countries of the real services (Smart-ID EE/LV/LT/BE, Mobile-ID
EE/LT, the ID-card EE) are not enforced.

Examples (from a test suite / another container on the same network):

```bash
API=http://eid-test-pki:8082
CA=community-esteid2025

# Simulate OCSP being down for one CA, then restore it:
curl -X PUT "$API/cas/$CA/ocsp" -d '{"enabled":false}'    # OCSP now 503s for that CA
curl -X PUT "$API/cas/$CA/ocsp" -d '{"enabled":true}'

# Take all CRLs offline (test hard-fail / cache behaviour), then restore:
curl -X PUT "$API/crl" -d '{"enabled":false}'
curl -X PUT "$API/crl" -d '{"enabled":true}'

# Issue an identity, fetch its p12, then set its signing cert revoked:
curl -X POST "$API/cas/$CA/leaves" \
     -d '{"code":"38910239121","surname":"MÖLDER","given":"HUGO MARTIN","type":"both"}'
curl -o molder.p12 "$API/cas/$CA/leaves/38910239121/sign.p12?password=test"
curl -X PUT "$API/cas/$CA/leaves/38910239121/sign/status" \
     -d '{"status":"revoked","reason":"keyCompromise"}'
# a few seconds later, OCSP for that cert reports "revoked" and it appears in the CRL.
# Un-revoke / set unknown the same way: {"status":"good"} or {"status":"unknown"}.

# JSON for a UI / programmatic client:
curl -H "Accept: application/json" "$API/cas"
curl "$API/leaves?ca=$CA&format=json"
```

JSON `GET /leaves` returns, per leaf: `ca`, `family` (`idcard`/`mobileid`/`smartid`),
`country`, `code`, `serialNumber` (`PNO<country>-<code>`), `surname`, `givenName`, `type`,
`certSerial`, `notAfter`, `status` (`good`/`revoked`, plus `revokedAt` / `revocationReason`
when revoked), and `download` URLs — enough to render an identity table without scraping text
or decoding certs client-side. A personal code alone does not name a leaf: the same code can
exist under several issuers (the baked `38001085718` does) and countries, so select by `ca`
as well.

**OCSP status** (`PUT …/status`) drives the responder via the CA index: `good` = valid,
`revoked` = revoked (optional `reason`), `unknown` = removed from the index (the responder
answers `unknown`; a later `good`/`revoked` restores it). `good` also serves as **un-revoke**.
Issuing and any status change regenerate the CRL and restart the OCSP responder in the
background (openssl caches its index at startup), so the new answer — including for a freshly
issued leaf — appears within ~1–2s.

Outage toggles live under `/run/pki` and reset to healthy on every restart. Issued leaves and status
changes live in the writable `/pki/out` layer: they survive a `docker restart` of the same
container but are lost when it's recreated (e.g. `--rm`) unless you mount a volume at `/pki/out`.

### Contract & conformance

The API is specified in [`management/api/openapi.yaml`](../management/api/openapi.yaml)
(OpenAPI 3.0, **spec-first** — the durable contract; the bash CGI is an interim
implementation). The running container serves this spec at `/openapi.yaml` and an interactive
**Swagger UI at `/docs`** (both on :8082). Conformance-test a running instance against it:

```bash
docker/conformance.sh                                    # fast (~1–2 min); default base http://host.docker.internal:8082
docker/conformance.sh http://host.docker.internal:8082 full   # thorough (all phases)
```

It runs [Schemathesis](https://schemathesis.readthedocs.io/) (as a container) — property-based
tests that fail on any response-schema / status-code / content-type drift or server error, so
the spec and code can't silently diverge. (The RFC method-negotiation checks are excluded: the
CGI returns 404 for unknown method/path rather than 405 + `Allow`, out of scope for a test tool.)

## Upgrading

**The container no longer runs as root** but as uid 101 — see
[User, capabilities and writable paths](#user-capabilities-and-writable-paths). What a
consumer of an older image has to look at:

- **A `/pki/out` volume or bind mount written by an older image belongs to root**, and uid 101
  cannot write it. Hand it over once (`chown -R 101:101` on its content), or run with
  `--user 0`.
- **`docker exec` runs as uid 101.** The toolkit's scripts need nothing more; installing a
  package in a running container does (`docker exec -u 0`).
- **A Kubernetes security context that sets `runAsUser: 0` and adds `CHOWN`, `KILL`,
  `SETUID`, `SETGID`** can go: `runAsNonRoot: true` with all capabilities dropped is enough.
- **The nginx configuration is `/run/pki/nginx.conf`**, written whole at every start. A file
  mounted into `/etc/nginx/conf.d` is not read.

What changes for a consumer of an image built before the Mobile-ID issuer
(`community-eidq2021e`) existed. The seven other CA certificates and their keys are the same,
so a truststore built from `/trust/community-roots.pem` keeps working.

- **An eighth CA.** `/trust/community-cas.pem` has eight certificates and `GET /cas` eight
  entries. `/trust/community-roots.pem` is unchanged: the new CA is an intermediate under
  `community-rootg1e`.
- **Two more baked leaves.** `GET /leaves` lists six where it listed four. The new ones belong
  to `38001085718`, who already has the two ESTEID2018 leaves: that code now appears under two
  issuers. A consumer that picked a leaf by personal code alone must also look at `ca` (or
  `family`).
- **New endpoints for the new CA:** OCSP at `:8081/community-eidq2021e`,
  `/crl/community-eidq2021e.crl` and `/certs/community-eidq2021e.crt` on 8080.
- **A `/pki/out` volume written by an older image does not get the new CA by itself.** The
  entrypoint generates only when `/pki/out/ca` is missing, so the volume keeps seven CAs:
  no responder, CRL or bundle entry for `community-eidq2021e`, and issuing under it fails
  (`500`), although `GET /cas` lists it (that list comes from the image's configuration).
  Start once with `-e REGENERATE=1`. That adopts the pinned CAs again (same certificates),
  builds the new one, keeps the leaves you issued and issues the sample leaves again: same
  keys, new certificates and serial numbers. Not on a volume that holds CAs of your own
  (`FRESH_CA=1`, or files you mounted): there `REGENERATE=1` writes the pinned set over them,
  and with `FRESH_CA=1` mints another new set.
- **A bring-your-own `ca_fixtures` tar made before this change has seven CAs.** The build
  extracts it over the committed fixtures, so the committed, public `community-eidq2021e`
  stays beside your CAs: it was signed by the committed `community-rootg1e`, does not chain to
  your root, and its key is public. Add a Mobile-ID issuer of your own to the set: either mint
  the whole set anew ([`export-ca-fixtures.sh`](#generating-the-tar-export-ca-fixturessh)),
  or add one under your root as [`pki/fixtures/README.md`](../pki/fixtures/README.md)
  describes ("Rotate / add").
- **Management API, contract 1.1.0.** `community-eidq2021e` is a valid `{ca}`. A `surname` or
  `given` over 128 characters, or an `email` over 254, is answered `400`. A Smart-ID identity
  whose `SURNAME,GIVENNAME` is longer than 64 characters is issued; it used to fail with
  `500`. A `{ca}` path segment with characters outside `A-Z a-z 0-9 . _ -` is answered `404`.

What changes for a consumer of an image built before the legacy Mobile-ID chain
(`community-eeccrca` → `community-eidsk2016`) existed. The eight other CA certificates and their
keys are the same.

- **A fourth root.** `/trust/community-roots.pem` has four certificates where it had three, and
  `/trust/community-cas.pem` and `GET /cas` ten where they had eight. A truststore built from the
  old bundle keeps working for the old chains; import the bundle again to trust leaves of
  `community-eidsk2016`.
- **RSA CAs, and a SHA-1 self-signature.** `community-eeccrca` (RSA-2048) signs its own
  certificate with SHA-1, as the real root does; what it issues is signed with SHA-384, and
  `community-eidsk2016` (RSA-4096) signs leaves, CRL and OCSP responses with SHA-256. Chain
  validation does not check a trust anchor's own signature, but a tool that inspects the
  certificates it imports may warn about or refuse the root.
- **Two more baked leaves.** `GET /leaves` lists eight where it listed six. They belong to
  `38001085718` again, so that code now appears under three issuers, two of them in the family
  `mobileid`: pick a Mobile-ID leaf by `ca`, `family` no longer names one issuer.
- **Leaves without a CRL distribution point.** Leaves of `community-eidsk2016` name an OCSP
  responder only, as the real ones do. The CA's CRL is still served.
- **New endpoints for the new CAs:** OCSP at `:8081/community-eeccrca` and
  `:8081/community-eidsk2016`, and their `/crl/<ca>.crl` and `/certs/<ca>.crt` on 8080.
- **A `/pki/out` volume written by an older image** keeps eight CAs, as described above for
  seven: start once with `-e REGENERATE=1`, with the same caveat for a volume that holds CAs of
  your own.
- **A bring-your-own `ca_fixtures` tar made before this change has eight CAs.** The committed,
  public `community-eeccrca` and `community-eidsk2016` stay beside your CAs, this time as a
  whole chain: the public root is in `/trust/community-roots.pem`, and anyone can issue under
  it. Mint the whole set anew
  ([`export-ca-fixtures.sh`](#generating-the-tar-export-ca-fixturessh)), or add the two to
  your set with `pin-cas.sh community-eeccrca community-eidsk2016`
  ([`pki/fixtures/README.md`](../pki/fixtures/README.md), "Rotate / add").
- **Management API.** `community-eeccrca` and `community-eidsk2016` are valid `{ca}` values, the
  second also an issuing CA. Nothing else in the contract changes.

OCSP signing is unchanged unless asked for: the responders sign with the CA key, and
`OCSP_SIGNER=delegated` is opt-in ([OCSP responder certificates](#ocsp-responder-certificates)).
