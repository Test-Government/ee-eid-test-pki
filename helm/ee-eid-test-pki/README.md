# ee-eid-test-pki

Chart version 0.1.0-SNAPSHOT. Kubernetes >=1.25.0-0.

[ee-eid-test-pki](https://github.com/Test-Government/ee-eid-test-pki), a test PKI that
reproduces the Estonian eID certificate hierarchies, on Kubernetes: one Deployment with one
pod, one Service with four ports, a ServiceAccount, and a CronJob that keeps the CRLs current. A test tool: maintained on a best-effort
basis, no support promise, never for production. Its CA keys are public.

Licence: MIT, the licence of the repository this chart is part of.

## Before you install

- **An image that does not run as root.** The chart runs the PKI as uid 101 with a read-only
  root file system and no capability. An image of the PKI built before it had `USER 101:101`
  in its Dockerfile does not start this way.
- **An image.** A chart pulled from the registry runs the image it was published with, by tag
  and digest. A chart from a checkout has no default, because the image has no tag that
  follows the checkout: set `image.tag` (`sha-<short commit>`) and, better, `image.digest`.
  The chart refuses to render without one of them.
- **Decide the name of the Service.** It is part of the addresses written into every
  certificate the PKI issues (see [Addresses](#addresses-in-certificates)). Set
  `fullnameOverride` when other configuration has to name it.

## Install

From the registry, with the image the chart was published with:

```sh
helm install pki oci://ghcr.io/test-government/charts/ee-eid-test-pki --version <version> \
  --set fullnameOverride=eid-test-pki
```

From a checkout, naming the image:

```sh
helm install pki ./helm/ee-eid-test-pki \
  --set fullnameOverride=eid-test-pki \
  --set image.tag=sha-<short> --set image.digest=sha256:<digest>
```

| Service port | Name | What |
|---|---|---|
| 8080 | `http` | CA certificates (`/certs/<ca>.crt`), CRLs (`/crl/<ca>.crl`), trust bundles (`/trust/`) |
| 8081 | `ocsp` | one OCSP responder per CA (`/<ca>`) |
| 8082 | `management` | the management API: issue, fetch and revoke identities, switch OCSP and CRLs off and on; Swagger UI at `/docs` |
| 8083 | `metrics` | `GET /metrics`, Prometheus text format: see [Metrics](#metrics) |

The install notes print the addresses, and `helm test pki` fetches the root trust bundle and
calls the management API. What the image serves and accepts is described in
[docs/docker.md](https://github.com/Test-Government/ee-eid-test-pki/blob/main/docs/docker.md).

## Configuration

The image is configured by environment variables, and so is the chart:

| Values | Variables | |
|---|---|---|
| `urls.httpBase`, `urls.ocspBase` | `PKI_HTTP_BASE`, `PKI_OCSP_BASE` | the addresses written into issued certificates; by default the Service's own |
| `config.OCSP_SIGNER` | `OCSP_SIGNER` | `ca` or `delegated`, typed by the schema |
| `extraEnv` | any other | Kubernetes `env` entries, as written: `FRESH_CA`, `REGENERATE`, `SMARTID_SAMPLE`, … |
| none | `PKI_OUT`, `PKI_RUN`, `PKI_DIR` | fixed: the chart mounts its volumes at the image's own paths |

- A key under `config` that is not listed is refused when the chart is rendered. A key set to
  `null` is left out and the image uses its own default.
- An `extraEnv` entry that names a variable from the table is refused: it would stand twice in
  the pod.
- A change of any of these is a change of the pod template: `helm upgrade` replaces the pod,
  and with it the PKI unless `/pki/out` is on a claim (see [One pod](#one-pod-and-what-it-forgets)).

## Metrics

The image serves its own metrics on port 8083, `GET /metrics`, in the Prometheus text format,
whatever the values say. Two switches tell a Prometheus where they are; both are off by
default and both may be on:

```yaml
metrics:
  serviceMonitor:
    enabled: true        # with the Prometheus Operator: a ServiceMonitor for the Service
    labels:
      release: <name>    # if that Prometheus selects its monitors by label
  podAnnotations:
    enabled: true        # without it: prometheus.io/scrape, /port and /path on the pod
```

A cluster without the Operator's CRDs refuses a ServiceMonitor: switch on only what the
cluster has. `metrics.serviceMonitor.interval` and `scrapeTimeout` are empty by default, which
leaves them to the Prometheus.

| Metric | Labels | |
|---|---|---|
| `http_server_requests_seconds` (histogram) | `listener`, `method`, `uri`, `status` | every request on the three other ports: the rate is `_count`, the latency `_bucket`. `listener` is `http`, `ocsp` or `management`; `uri` is a template (`/crl/{ca}.crl`, `/cas/{ca}/leaves`), for OCSP the CA's own path (`/community-esteid2025`), `NOT_FOUND` for anything else |
| `pki_ocsp_responder_seconds` (histogram) | `ca` | the part of an OCSP request spent at that CA's responder, waiting for it included. Each CA has one `openssl ocsp` process that answers one request at a time: when this grows and nginx's own share does not, that responder is the limit |
| `pki_ocsp_responder_up`, `pki_ocsp_responder_starts_total` | `ca` | whether the responder runs, and how often it was started: a responder is restarted whenever its CA issues or revokes a certificate |
| `pki_identities_issued` (gauge) | `ca` | identities the PKI holds, the baked samples included |
| `pki_crl_this_update_timestamp_seconds`, `pki_crl_next_update_timestamp_seconds` (gauges) | `ca` | when the CA's current CRL was issued and when it runs out, as seconds since the epoch: `time() - pki_crl_this_update_timestamp_seconds` is the age a relying party sees |
| `process_cpu_seconds_total`, `process_resident_memory_bytes` | | all processes of the container together |
| `pki_process_cpu_seconds_total`, `pki_process_resident_memory_bytes` | `process`, `ca` | the same by kind of process: `nginx`, `ocsp-responder` (per CA), `fcgiwrap`, `entrypoint`. A responder at one full CPU is a responder that cannot answer faster |

The names, labels and buckets of `http_server_requests_seconds` and the two `process_`
metrics are the same in every Test-Government mock. An outage switched on through the
management API shows as `status="503"`, a responder that is down as `502`. The metrics port
has no authentication and tells what the PKI was asked; it issues nothing.
docs/docker.md, "Metrics", has the cost of the counting.

## Current CRLs

The PKI issues every CA's CRL when its pod starts and when a certificate's status changes, with
a `nextUpdate` seven days later. In between it does not: so the chart has a CronJob,
`<fullname>-crl`, that calls `POST /crl` of the management API through the Service, by default
every twelve hours. A relying party that takes revocation data at most 24 hours old stays
inside that.

```yaml
crlReissue:
  enabled: true              # the default
  schedule: "17 */12 * * *"  # cron syntax, the cluster's time zone
```

- Each run is a Job: `kubectl get jobs -l app.kubernetes.io/component=crl-reissue` lists the
  last ones with their status, and a run fails when the PKI could not issue a CA's CRL.
- `kubectl create job --from=cronjob/<fullname>-crl crl-now` runs it at once.
- The pod is the PKI's own image, for its `wget`: no second image to mirror. It has the PKI's
  security context and no token.
- A namespace with a quota on compute resources needs `crlReissue.resources` set, or the runs
  are refused. `podLabels`, `nodeSelector`, `tolerations` and `image.pullSecrets` apply to this
  pod as well.
- A namespace with a default-deny NetworkPolicy needs a rule that lets this pod reach the
  management port.
- For a test that needs an old or expired CRL, switch it off, and set `CRL_REISSUE_ON_START=0`
  in `extraEnv` if the pod may restart.
- `pki_crl_this_update_timestamp_seconds` (see Metrics) says how old each CRL is, whether or
  not the CronJob runs.

## Addresses in certificates

Every certificate the PKI issues names where its issuer's certificate and CRL
(`urls.httpBase`) and its OCSP responder (`urls.ocspBase`) are. By default these are the
Service's own addresses, `http://<Service>.<namespace>.svc:<port>`, which resolve anywhere in
the cluster. Whoever validates a certificate has to reach them: set both to addresses that
resolve there when the relying party is outside the cluster.

- On an empty `/pki/out` (the default `emptyDir`) the PKI is generated when the pod starts, so
  the sample identities carry these addresses too.
- The pinned CA certificates keep the addresses they were pinned with
  (docs/docker.md, "Scope: leaves vs. pinned CA certs").

## One pod, and what it forgets

- **`replicaCount` is 1** (or 0 to stop the PKI). The schema refuses more: two pods would be
  two PKIs that issue different certificates behind one Service.
- **An upgrade stops the old pod before it starts the next** (`strategy: Recreate`). Until the
  next pod is ready the Service answers nobody: no certificate is served, no OCSP request
  answered.
- **By default the PKI lives in an `emptyDir`.** It survives a restart of the container. A new
  pod (an upgrade, a rollout, the loss of the node) generates the PKI again from the pinned CA
  set: the same CA certificates, so truststores keep working, and none of the identities
  issued before. An application that keeps a certificate of this PKI then holds one that the
  OCSP responder answers `unknown` for. **Restart such an application after the PKI's pod was
  replaced.** The Mobile-ID mock is one: `kubectl rollout restart deployment/<mock>`.
- **`volumes.out.existingClaim` keeps the PKI** on a PersistentVolumeClaim you create (a few
  megabytes, `ReadWriteOnce`). A new pod then serves what the old one issued. A claim written
  by one image is not regenerated by a later one: docs/docker.md, "Upgrading", says what that
  means when a newer image adds a CA.
- Outage switches of the management API (OCSP or CRLs off) are cleared whenever the container
  starts.

## Security

- **The management API has no authentication.** Whoever reaches port 8082 issues and revokes
  certificates and downloads their private keys. The chart has no Ingress and no
  NetworkPolicy: keep the Service inside the test environment, and put a NetworkPolicy of your
  own in front of the `management` port where the namespace is shared.
- The pods meet the Pod Security "restricted" profile, and no value weakens it: not root (the
  image's own user 101; `security.runAsUser: null` leaves the id to the cluster, which then
  has to give one that can write the volumes), no privilege escalation, all capabilities
  dropped, the runtime's default seccomp profile, a read-only root file system with `/pki/out`,
  `/run/pki` and `/tmp` as volumes.
- The ServiceAccount has no role, its token is not mounted, and the namespace's Services are
  not injected as environment variables.
- The chart renders no Secret. The CA keys are in the image and in the repository: this is a
  test PKI, and nothing that trusts it may be reachable by anything that matters.
- The pod speaks plain HTTP on all four ports.

## Behind a registry mirror

Only the image's repository changes, and the `helm test` pod follows it:

```yaml
image:
  repository: <mirror>/test-government/ee-eid-test-pki
  tag: sha-<short>
  digest: sha256:<digest>
  pullSecrets:
    - name: <secret>
```

## Versions

- The version in the repository ends in `-SNAPSHOT` between releases and is never published
  under that name.
- A build of `main` is published as chart `x.y.z-dev.<UTC time of the commit>.g<commit>`,
  below `x.y.z` by SemVer, with image `sha-<commit>` and its digest as the defaults. `helm`
  shows such versions with `--devel` or an exact `--version`.
- A git tag `vx.y.z` publishes chart `x.y.z` with image `x.y.z` and its digest. The
  repository has no such tag.
- The values are a contract. A key that is renamed or removed is named in the notes of the
  release that does it.

## Not in this chart

No PersistentVolumeClaim (bring one), no Ingress, no NetworkPolicy, no alerting rules or
dashboards, no autoscaling, no PodDisruptionBudget: one pod of a test tool.

## Values

| Key | Type | Default | Description |
|-----|------|---------|-------------|
| affinity | object | `{}` | Affinity of the PKI's pod. |
| config.OCSP_SIGNER | string | `"ca"` | Who signs OCSP responses: `ca` (the CA's own key, the image's default) or `delegated` (a responder certificate per CA, as the real eID responders do; DigiDoc4j-based relying parties require it). |
| crlReissue.enabled | bool | `true` | Render the CronJob. Switch it off for a test that needs an old or expired CRL, together with `CRL_REISSUE_ON_START=0` in `extraEnv`. Not rendered with `replicaCount: 0`. |
| crlReissue.failedJobsHistoryLimit | int | `3` | Finished runs that failed and are kept. |
| crlReissue.resources | object | `{}` | Requests and limits of the CronJob's container, which runs one `wget`. Empty by default; a namespace with a quota on compute resources needs them set. |
| crlReissue.schedule | string | `"17 */12 * * *"` | When it runs, in cron syntax, in the cluster's time zone. The default is every twelve hours: a relying party that takes revocation data at most 24 hours old stays inside that. |
| crlReissue.successfulJobsHistoryLimit | int | `3` | Finished runs that succeeded and are kept, for their status and log. |
| extraEnv | list | `[]` | Further environment variables of the PKI's container, as Kubernetes `env` entries (`name` with `value` or `valueFrom`): `FRESH_CA`, `REGENERATE`, `SMARTID_SAMPLE`, `SMARTID_KEY_BITS`, `OCSP_SIGNER_DAYS` and the others of docs/docker.md. A name the chart sets itself is refused. |
| extraVolumeMounts | list | `[]` | Extra volume mounts of the PKI's container. |
| extraVolumes | list | `[]` | Extra volumes of the PKI's pod. |
| fullnameOverride | string | `""` | Replaces the whole object name (default: the release name, with the chart name appended unless it already contains it). Set it when other configuration has to name the Service: the name is part of the addresses written into every certificate the PKI issues. |
| image.digest | string | `""` | Image digest (`sha256:` and 64 hexadecimal digits). When set, the reference is `repository:tag@digest` and the digest decides what runs. |
| image.pullPolicy | string | `"IfNotPresent"` | When the kubelet pulls the image. |
| image.pullSecrets | list | `[]` | Names of the pull secrets, as `- name: <secret>`. Used by the PKI's pod, the `helm test` pod and the pods of the CRL CronJob. |
| image.repository | string | `"ghcr.io/test-government/ee-eid-test-pki"` | The PKI's image. Behind a registry mirror only this changes. |
| image.tag | string | `""` | Image tag, `sha-<short commit>`. Required unless `digest` is set: the image has no version tags, and `latest` is refused. The image must run as a user other than root (uid 101). |
| metrics.podAnnotations.enabled | bool | `false` | Put `prometheus.io/scrape`, `prometheus.io/port` and `prometheus.io/path` on the PKI's pod, for a Prometheus that finds its targets by these annotations (no operator needed). |
| metrics.serviceMonitor.enabled | bool | `false` | Render a ServiceMonitor (`monitoring.coreos.com/v1`) for the Service's `metrics` port. For a cluster with the Prometheus Operator: without its CRDs the object is refused. |
| metrics.serviceMonitor.interval | string | `""` | How often Prometheus scrapes, as a Prometheus duration (`15s`). Empty: the default of that Prometheus. |
| metrics.serviceMonitor.labels | object | `{}` | Extra labels of the ServiceMonitor, for a Prometheus that selects its monitors by label (`release: <name>` with kube-prometheus-stack). |
| metrics.serviceMonitor.scrapeTimeout | string | `""` | How long one scrape may take, as a Prometheus duration. Empty: the default of that Prometheus. |
| nameOverride | string | `""` | Replaces the chart name in object names and labels. |
| nodeSelector | object | `{}` | Node selector of the PKI's pod, the `helm test` pod and the pods of the CRL CronJob. |
| podAnnotations | object | `{}` | Annotations of the PKI's pod. |
| podLabels | object | `{}` | Extra labels of the PKI's pod, the `helm test` pod and the pods of the CRL CronJob. |
| priorityClassName | string | `""` | Priority class of the PKI's pod. |
| probes.liveness.enabled | bool | `true` | Restart the container when the PKI stops answering. |
| probes.liveness.failureThreshold | int | `3` | Failed attempts before the container is restarted. |
| probes.liveness.periodSeconds | int | `20` | Seconds between attempts. |
| probes.liveness.timeoutSeconds | int | `2` | Seconds one attempt may take. |
| probes.path | string | `"/health"` | The path all three probes call on the management port, the address of the image's own HEALTHCHECK. It is answered by the management API, behind nginx. |
| probes.readiness.enabled | bool | `true` | Take the pod out of the Service while the PKI does not answer. |
| probes.readiness.failureThreshold | int | `3` | Failed attempts before the pod is not ready. |
| probes.readiness.periodSeconds | int | `5` | Seconds between attempts. |
| probes.readiness.timeoutSeconds | int | `2` | Seconds one attempt may take. |
| probes.startup.enabled | bool | `true` | Hold the other probes back until the PKI answers once. |
| probes.startup.failureThreshold | int | `90` | Attempts before the container is restarted. With `periodSeconds` this is the start-up budget, 180 seconds by default: on an empty `/pki/out` the PKI is generated first. Raise it with `SMARTID_SAMPLE=1`, which generates RSA-6144 keys. |
| probes.startup.periodSeconds | int | `2` | Seconds between attempts. |
| probes.startup.timeoutSeconds | int | `2` | Seconds one attempt may take. |
| replicaCount | int | `1` | Number of pods: 1, or 0 to stop the PKI. More is refused: two pods would be two PKIs that issue different certificates behind one Service. |
| resources | object | `{}` | Requests and limits of the PKI's container. Empty by default: the PKI has not been load-tested, so the chart has no figure to offer. |
| security.fsGroup | int | `101` | Group that owns the volumes, so that the process can write a claim it did not create. `null` leaves volumes as the cluster made them. |
| security.runAsGroup | int | `101` | Group id of the process, as `runAsUser`. |
| security.runAsUser | int | `101` | User id of the process. The default is the image's own user (`USER` in the Dockerfile). `null` leaves the choice to the image or to the cluster. |
| service.annotations | object | `{}` | Annotations of the Service. |
| service.nodePorts.http | string | `nil` | Fixed node port of `http`, used only when `type` is `NodePort`; empty lets the cluster choose. |
| service.nodePorts.management | string | `nil` | Fixed node port of `management`, as `http`. |
| service.nodePorts.metrics | string | `nil` | Fixed node port of `metrics`, as `http`. |
| service.nodePorts.ocsp | string | `nil` | Fixed node port of `ocsp`, as `http`. |
| service.ports.http | int | `8080` | Service port of the CA certificates, CRLs and trust bundles. The container listens on 8080. |
| service.ports.management | int | `8082` | Service port of the management API. The container listens on 8082. The API has no authentication: whoever reaches it issues and revokes certificates and gets their keys. |
| service.ports.metrics | int | `8083` | Service port of the metrics (`GET /metrics`, Prometheus text format). The container listens on 8083. |
| service.ports.ocsp | int | `8081` | Service port of the OCSP responders. The container listens on 8081. |
| service.type | string | `"ClusterIP"` | Service type. |
| serviceAccount.annotations | object | `{}` | Annotations of the created ServiceAccount. |
| serviceAccount.create | bool | `true` | Create a ServiceAccount for the pod. It has no role and its token is not mounted. |
| serviceAccount.name | string | `""` | Name of the ServiceAccount. Empty: the chart's full name when `create` is true, else `default`. |
| terminationGracePeriodSeconds | int | `30` | Seconds between the stop signal and the kill. |
| tests.enabled | bool | `true` | Render the `helm test` pod: it fetches the root trust bundle and calls the management API's `/health` through the Service. It exists only while `helm test` runs. |
| tolerations | list | `[]` | Tolerations of the PKI's pod, the `helm test` pod and the pods of the CRL CronJob. |
| urls.httpBase | string | `http://<Service>.<namespace>.svc:<service.ports.http>` | Base of the CA-certificate and CRL addresses written into issued certificates (`PKI_HTTP_BASE`). Whoever validates a certificate must be able to reach it. |
| urls.ocspBase | string | `http://<Service>.<namespace>.svc:<service.ports.ocsp>` | Base of the OCSP addresses written into issued certificates (`PKI_OCSP_BASE`). |
| volumes.out.existingClaim | string | `""` | Name of an existing PersistentVolumeClaim for `/pki/out`, where the PKI lives (CA databases, issued certificates and keys, CRLs). Empty: an `emptyDir`, on which the PKI is generated again from the pinned CA set whenever a pod starts, so that every certificate issued before is unknown to the new pod. |
| volumes.out.sizeLimit | string | `"256Mi"` | Size limit of that `emptyDir`. The PKI as generated takes about 1 MiB, and every issued identity a few kilobytes. |
| volumes.run.sizeLimit | string | `"64Mi"` | Size limit of the `emptyDir` at `/run/pki`: outage flags, pid files, the rendered nginx configuration, nginx's temporary files (a request body of up to 8 MiB). |
| volumes.tmp.sizeLimit | string | `"16Mi"` | Size limit of the `emptyDir` at `/tmp`. Nothing is kept there. |
