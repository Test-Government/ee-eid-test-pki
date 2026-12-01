# management — test PKI management console

Runtime-only surface served by the container (wired up in
[`../docker/entrypoint.sh`](../docker/entrypoint.sh)); **not** part of the `pki/` generation
toolkit. Kept as its own top-level unit so the API and its UI live together.

- **`api/dispatch.sh`** — CGI backend (nginx → fcgiwrap) exposing the management API on
  **:8082**: toggle OCSP/CRL, issue/fetch/revoke leaves, list CAs. Plain text by default,
  JSON via `Accept: application/json` or `?format=json`. Copied into the image as
  `/usr/local/bin/pki-api.cgi`. Full route docs: [`../docs/docker.md`](../docs/docker.md).
  **No authentication:** it issues certificates and hands out their private keys.
- **`api/openapi.yaml`** — the **contract** (spec-first), served at `/openapi.yaml`. The
  `dispatch.sh` implementation is interim (bash); a Go/Java backend could be generated from /
  validated against this same spec. Conformance-test the running API against it with
  [`../docker/conformance.sh`](../docker/conformance.sh) (Schemathesis) — catches spec/code
  drift.
- **`ui/swagger/index.html`** — the Swagger UI page served at **`/docs`** on :8082, same-origin
  with the API, so "Try it out" calls the container it came from. It loads the spec from
  `/openapi.yaml`; the Swagger UI assets are fetched into the image at build
  (`SWAGGER_UI_VERSION` in the `Dockerfile`), so the page needs no network at run time.
- **`ui/`** otherwise — *(planned)* a static admin UI, served same-origin by nginx on :8082 and
  consuming the JSON API above (list identities, issue, revoke, toggle OCSP/CRL): no CORS
  needed. See [`../docs/ROADMAP.md`](../docs/ROADMAP.md).
