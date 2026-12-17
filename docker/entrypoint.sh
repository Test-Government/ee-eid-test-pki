#!/usr/bin/env bash
# Container entrypoint: serve the baked PKI + a test management API.
#   :8080  HTTP — CA certs (/certs/<ca>.crt), CRLs (/crl/<ca>.crl), trust bundles (/trust/)
#   :8081  OCSP — one responder per CA at /<ca> (proxied to an internal openssl ocsp),
#          signing with the CA key (OCSP_SIGNER=delegated: with that CA's delegated
#          responder certificate)
#   :8082  Management API — toggle OCSP/CRL, issue/fetch/revoke leaves
#   :8083  Metrics — GET /metrics, Prometheus text format (docker/metrics.js, in nginx itself)
#
# Needs no privilege: the image runs it as uid 101 and no port is below 1024. It writes in
# two places only, $PKI_OUT and $RUN_DIR, so both can be volumes under a read-only root
# filesystem (which then wants a writable /tmp as well, for the shell's own temporary files).
set -Eeuo pipefail

PKI_OUT="${PKI_OUT:-/pki/out}"
CA_DIR="$PKI_OUT/ca"

# Runtime state: flags, responder pid/port files, the fcgiwrap socket, the rendered nginx
# configuration with its pid file and temporary directories. All of it is cleared at start:
# a restarted container (or one whose $RUN_DIR is a volume) begins healthy, with no outage
# flag and no pid file of a process that is gone.
RUN_DIR=/run/pki
NGINX_CONF="$RUN_DIR/nginx.conf"
FCGI_SOCK="$RUN_DIR/fcgiwrap.sock"
FLAGS_OCSP="$RUN_DIR/flags/ocsp"   # <ca> or 'disabled' file -> that OCSP 503s
FLAGS_CRL="$RUN_DIR/flags/crl"     # <ca> or 'disabled' file -> that CRL 503s
OCSPD="$RUN_DIR/ocspd"             # responder <id>.pid / <id>.port / <id>.reload / <id>.starts
rm -rf "$RUN_DIR/flags" "$OCSPD" "$RUN_DIR/tmp" "$FCGI_SOCK"
mkdir -p "$FLAGS_OCSP" "$FLAGS_CRL" "$OCSPD"

# Who signs OCSP responses (see the responders below). Checked before anything is generated
# or started: a value that is neither mode stops the container with the PKI as it was.
OCSP_SIGNER="${OCSP_SIGNER:-ca}"
case "$OCSP_SIGNER" in
  ca|delegated) ;;
  *) echo "[entrypoint] ERROR: OCSP_SIGNER must be 'ca' or 'delegated', not '$OCSP_SIGNER'" >&2; exit 1 ;;
esac

# What CRL_REISSUE_ON_START may be, checked like OCSP_SIGNER: before the PKI is touched.
CRL_REISSUE_ON_START="${CRL_REISSUE_ON_START:-1}"
case "$CRL_REISSUE_ON_START" in
  0|1) ;;
  *) echo "[entrypoint] ERROR: CRL_REISSUE_ON_START must be '1' or '0', not '$CRL_REISSUE_ON_START'" >&2; exit 1 ;;
esac

# Regenerate the PKI if it is missing (e.g. an empty volume was mounted) or if
# REGENERATE=1 is set. Baked material is used as-is otherwise, so CA certs stay
# stable across restarts (truststores in consuming projects keep working).
# The CRLs are the exception: a baked CRL is as old as the image and expires a week after the
# build, so every CA's CRL is issued anew at each start, before anything serves it. The CA keys
# and certificates are not touched. A CA whose CRL cannot be issued keeps the one it has.
# CRL_REISSUE_ON_START=0 leaves the CRLs as they are, for a test that needs an old one.
if [ "${REGENERATE:-0}" = "1" ] || [ ! -d "$CA_DIR" ]; then
  echo "[entrypoint] generating PKI..."
  bash /pki/scripts/build-all.sh
elif [ "$CRL_REISSUE_ON_START" = 1 ]; then
  echo "[entrypoint] issuing every CA's CRL anew..."
  for d in "$CA_DIR"/*/; do
    [ -f "$d/ca.cnf" ] || continue
    id="$(basename "$d")"
    crl_out="$(cd "$PKI_OUT" && bash /pki/scripts/gen-crl.sh "$id" 2>&1)" \
      || echo "[entrypoint] WARN: the CRL of '$id' could not be issued anew; the one it has is served: $(printf '%s' "$crl_out" | tail -1)" >&2
  done
fi

# ---------------------------------------------------------------------------
# OCSP responders. One per CA, signed directly by that CA key (responder ==
# issuer). OCSP_SIGNER=delegated makes each sign with its CA's delegated responder
# certificate instead (<ca>/ocsp/<ca>-ocsp.crt: EKU OCSPSigning + ocsp-nocheck,
# issued by the CA — as the real eID responders do), which is then sent along in
# every response. start_responder asks gen-ocsp-signer.sh for that certificate on every
# (re)start of a responder: it is issued when missing, issued by another CA key or about to
# expire, and kept otherwise. If that fails, the responder signs with the CA key, and says so.
# Managed via pid/port files so a revocation can restart just one
# (the openssl responder caches its index at startup and won't see new
# revocations otherwise). start_responder kills any prior instance first.
# ---------------------------------------------------------------------------
start_responder() {  # start_responder <id> <port>
  local id="$1" port="$2" d="$CA_DIR/$1" oldpid newpid i
  local rsigner="$d/$id.crt" rkey="$d/private/$id.key" signer="CA key"
  if [ "$OCSP_SIGNER" = "delegated" ]; then
    if bash /pki/scripts/gen-ocsp-signer.sh "$id" >/dev/null; then
      rsigner="$d/ocsp/$id-ocsp.crt"; rkey="$d/ocsp/$id-ocsp.key"; signer="delegated responder certificate"
    else
      echo "[entrypoint] WARN: no usable delegated OCSP signer for '$id'; its responder signs with the CA key" >&2
    fi
  fi
  echo "[entrypoint] OCSP responder for '$id' -> 127.0.0.1:$port (signer: $signer)"
  # Stop any prior instance and WAIT for it to release the port before rebinding
  # (openssl ocsp sets no SO_REUSEADDR; an immediate rebind can lose the race).
  if [ -f "$OCSPD/$id.pid" ]; then
    oldpid="$(cat "$OCSPD/$id.pid")"
    kill "$oldpid" 2>/dev/null || true
    for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$oldpid" 2>/dev/null || break; sleep 0.2; done
  fi
  # Tag the responder's own output (startup + errors) with the CA id; per-request
  # summaries come from the nginx 'ocsp' access log (no verbose -text here).
  for i in 1 2 3; do
    openssl ocsp -port "$port" -ignore_err \
      -index "$d/db/index.txt" \
      -CA "$d/$id.crt" \
      -rsigner "$rsigner" \
      -rkey "$rkey" \
      > >(sed "s/^/[ocsp:$id] /") 2>&1 &
    newpid=$!
    sleep 0.3
    if kill -0 "$newpid" 2>/dev/null; then
      echo "$newpid" >"$OCSPD/$id.pid"; echo "$port" >"$OCSPD/$id.port"
      # How often this responder was started, for /metrics.
      echo $(( $(cat "$OCSPD/$id.starts" 2>/dev/null || echo 0) + 1 )) >"$OCSPD/$id.starts"
      return 0
    fi
    echo "[entrypoint] OCSP responder '$id' failed to bind :$port (attempt $i), retrying" >&2
    sleep 0.5
  done
  echo "[entrypoint] WARN: OCSP responder '$id' could not start on :$port" >&2
  return 1
}

ocsp_locations=""
ocsp_ca_map=""   # request path -> CA id, for the metrics: only a CA that has a responder is a label
port=9001
for d in "$CA_DIR"/*/; do
  [ -d "$d" ] || continue
  id="$(basename "$d")"
  [ -f "$d/$id.crt" ] || continue
  # AIA caIssuers must serve a machine-parseable cert. Our .crt is an annotated
  # text+PEM dump that Windows CryptoAPI can't parse, so emit a clean DER for
  # /certs to serve (matches what real eID AIA endpoints return).
  openssl x509 -in "$d/$id.crt" -outform DER -out "$d/$id.der" 2>/dev/null || true
  start_responder "$id" "$port" || true   # non-fatal: nginx returns 502 if a responder is down
  # nginx routes: 503 if a global or per-CA disable flag exists, else proxy.
  ocsp_locations+="
    location = /$id {
        if (-f $FLAGS_OCSP/disabled) { return 503; }
        if (-f $FLAGS_OCSP/$id)      { return 503; }
        proxy_pass http://127.0.0.1:$port/;
    }
    location /$id/ {
        if (-f $FLAGS_OCSP/disabled) { return 503; }
        if (-f $FLAGS_OCSP/$id)      { return 503; }
        proxy_pass http://127.0.0.1:$port/;
    }"
  ocsp_ca_map+="
    ~^/${id//./\\.}(/|\$) $id;"
  port=$((port + 1))
done

# ---------------------------------------------------------------------------
# Reloader: watch for revocation-triggered reload requests and restart the
# affected responder. Runs in the container's main process tree so restarted
# responders survive (unlike a process spawned from a short-lived CGI request).
# ---------------------------------------------------------------------------
ocsp_reloader() {
  local tick=0 p cid crt
  while :; do
    # Hourly, with delegated signing: a responder whose certificate has come within its
    # renewal window (or is gone) is restarted, which renews it.
    tick=$((tick + 1))
    if [ "$OCSP_SIGNER" = "delegated" ] && [ $((tick % 3600)) -eq 0 ]; then
      for p in "$OCSPD"/*.port; do
        [ -e "$p" ] || continue
        cid="$(basename "${p%.port}")"; crt="$CA_DIR/$cid/ocsp/$cid-ocsp.crt"
        openssl x509 -in "$crt" -noout -checkend "$(( ${OCSP_SIGNER_RENEW_DAYS:-30} * 86400 ))" >/dev/null 2>&1 \
          || : >"$OCSPD/$cid.reload"
      done
    fi
    for f in "$OCSPD"/*.reload; do
      [ -e "$f" ] || continue
      local rid rport
      rid="$(basename "${f%.reload}")"
      rport="$(cat "$OCSPD/$rid.port" 2>/dev/null || true)"
      rm -f "$f"
      [ -n "$rport" ] || continue
      echo "[entrypoint] reloading OCSP responder '$rid'"
      start_responder "$rid" "$rport" || true
    done
    sleep 1
  done
}

# ---------------------------------------------------------------------------
# Management API executor: fcgiwrap behind nginx (see the :8082 server below).
# ---------------------------------------------------------------------------
echo "[entrypoint] starting fcgiwrap (management API on :8082)"
FCGIWRAP="$(command -v fcgiwrap || echo /usr/bin/fcgiwrap)"
spawn-fcgi -s "$FCGI_SOCK" -M 0666 -- "$FCGIWRAP" >/dev/null 2>&1 \
  || echo "[entrypoint] WARN: fcgiwrap failed to start; management API unavailable"

# ---------------------------------------------------------------------------
# Render nginx config: the whole of it, not a file under /etc/nginx/conf.d, so that the pid
# file and the temporary directories are where this user can write, there is no `user`
# directive (nothing to switch to, and no capability needed to do it), and the base image's
# own nginx.conf is not read at all.
# ---------------------------------------------------------------------------
mkdir -p "$RUN_DIR/tmp"
cat >"$NGINX_CONF" <<NGINX
load_module /usr/lib/nginx/modules/ngx_http_js_module.so;
worker_processes auto;
error_log /dev/stderr notice;
pid $RUN_DIR/nginx.pid;

events {
    worker_connections 1024;
}

http {
include /etc/nginx/mime.types;
default_type application/octet-stream;

client_body_temp_path $RUN_DIR/tmp/client_body;
proxy_temp_path       $RUN_DIR/tmp/proxy;
fastcgi_temp_path     $RUN_DIR/tmp/fastcgi;
uwsgi_temp_path       $RUN_DIR/tmp/uwsgi;
scgi_temp_path        $RUN_DIR/tmp/scgi;

# Metrics (docker/metrics.js). \$pki_observe is always empty: every log format below ends with
# it, so that writing a request's log line is what counts the request, with its final status
# and times. A server or location with an access log of another format would not be counted.
js_import pki_metrics from /usr/local/share/pki/metrics.js;
js_shared_dict_zone zone=pki_metrics:4m type=number;
js_set \$pki_observe pki_metrics.observe;
js_var \$pki_run_dir $RUN_DIR;
js_var \$pki_out_dir $PKI_OUT;
map \$uri \$pki_ocsp_ca {
    default "";$ocsp_ca_map
}

log_format main '\$remote_addr - \$remote_user [\$time_local] "\$request" \$status \$body_bytes_sent "\$http_referer" "\$http_user_agent" "\$http_x_forwarded_for"\$pki_observe';
log_format management '\$remote_addr - \$remote_user [\$time_local] "\$request" \$status \$body_bytes_sent "\$http_referer" "\$http_user_agent"\$pki_observe';
access_log /dev/stdout main;
sendfile on;
keepalive_timeout 65;

# Targeted access logs for revocation endpoints (-> container stdout).
log_format crl  '\$time_iso8601 [crl]  client=\$remote_addr ca=\$caid "\$request" status=\$status bytes=\$body_bytes_sent rt=\${request_time}s ua="\$http_user_agent"\$pki_observe';
log_format ocsp '\$time_iso8601 [ocsp] client=\$remote_addr method=\$request_method "\$request" status=\$status upstream=\$upstream_status bytes=\$body_bytes_sent rt=\${request_time}s\$pki_observe';

# HTTP: CA certificates, CRLs, trust bundles
server {
    listen 8080;
    server_name _;

    location = / {
        default_type text/plain;
        return 200 "ee-eid-test-pki\nHTTP  /certs/<ca>.crt  /crl/<ca>.crl  /trust/\nOCSP  :8081/<ca>\nAPI   :8082/ (management)\n";
    }

    # /certs/<ca>.crt  ->  clean DER (application/pkix-cert) for AIA caIssuers.
    # (The annotated text+PEM .crt is for humans; browsers/CryptoAPI need DER.)
    location ~ "^/certs/(?<caid>[A-Za-z0-9._-]+)\.crt$" {
        default_type application/pkix-cert;
        alias $CA_DIR/\$caid/\$caid.der;
    }

    # /crl/<ca>.crl  ->  /pki/out/ca/<ca>/crl/<ca>.crl  (503 if disabled via API)
    location ~ "^/crl/(?<caid>[A-Za-z0-9._-]+)\.crl$" {
        if (-f $FLAGS_CRL/disabled) { return 503; }
        if (-f $FLAGS_CRL/\$caid)   { return 503; }
        access_log /dev/stdout crl;
        default_type application/pkix-crl;
        alias $CA_DIR/\$caid/crl/\$caid.crl;
    }

    # Convenience trust bundles (community-roots.pem / community-cas.pem) with a directory listing.
    location /trust/ {
        alias $PKI_OUT/trust/;
        autoindex on;
        default_type application/x-pem-file;
    }
}

# OCSP: per-CA responders (POST to /<ca>, GET to /<ca>/<b64>); 503 if disabled.
server {
    listen 8081;
    server_name _;
    access_log /dev/stdout ocsp;
    $ocsp_locations
}

# Management API -> fcgiwrap -> /usr/local/bin/pki-api.cgi
server {
    listen 8082;
    server_name _;
    client_max_body_size 8m;
    access_log /dev/stdout management;
    absolute_redirect off;   # /docs -> /docs/ stays port-agnostic (host port may be mapped)

    # OpenAPI spec + Swagger UI (static, same-origin as the API).
    location = /openapi.yaml {
        default_type application/yaml;
        alias /srv/openapi.yaml;
    }
    location = /docs { return 301 /docs/; }
    location /docs/ {
        alias /srv/docs/;
        index index.html;
    }

    location / {
        fastcgi_pass unix:$FCGI_SOCK;
        include /etc/nginx/fastcgi_params;
        fastcgi_param SCRIPT_FILENAME /usr/local/bin/pki-api.cgi;
        fastcgi_param SCRIPT_NAME "";
        fastcgi_param PATH_INFO \$uri;
    }
}

# Metrics: what the three listeners above have answered, the processes, the identities held.
# No authentication, as everything here; its own requests are neither logged nor counted.
server {
    listen 8083;
    server_name _;
    access_log off;

    location = /metrics {
        js_content pki_metrics.render;
    }
    location / { return 404; }
}
}
NGINX

echo "[entrypoint] nginx config ready; starting services."

term() {
  echo "[entrypoint] shutting down..."
  [ -n "${nginx_pid:-}" ] && kill -QUIT "$nginx_pid" 2>/dev/null || true
  [ -n "${reloader_pid:-}" ] && kill "$reloader_pid" 2>/dev/null || true
  for p in "$OCSPD"/*.pid; do [ -e "$p" ] && kill "$(cat "$p")" 2>/dev/null || true; done
  pkill -x fcgiwrap 2>/dev/null || true
  exit 0
}
trap term TERM INT

ocsp_reloader &
reloader_pid=$!

nginx -c "$NGINX_CONF" -g 'daemon off;' &
nginx_pid=$!

# nginx is the critical, health-checked service — exit when it does. OCSP
# responders are restartable and non-fatal if one dies.
wait "$nginx_pid"
term
