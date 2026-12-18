#!/bin/sh
# The chart's part of the gate (scripts/ci.sh): helm/ee-eid-test-pki is linted, rendered,
# validated against the Kubernetes API, unit-tested and compared with the image it deploys.
# No cluster. kubeconform downloads the API schemas of the two pinned Kubernetes versions on
# its first run and keeps them under build/chart/.
set -eu
cd "$(dirname "$0")/.."

chart=helm/ee-eid-test-pki
# The oldest Kubernetes the chart claims (kubeVersion in Chart.yaml) and a current one.
kube_versions="1.25.0 1.35.0"
# Where kubeconform finds the schema of the one custom resource the chart can render, the
# Prometheus Operator's ServiceMonitor: the CRDs catalogue of datreeio, at a fixed commit.
crd_schemas='https://raw.githubusercontent.com/datreeio/CRDs-catalog/a156431e79b70bc42c4a280a90abc1d5f1045e69/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
# What the gates render. A file missing from this list, or one too many in ci/, is an error.
variants="default all-on minimal"

# helm-unittest is a Helm plugin, installed by devbox next to the other packages.
HELM_PLUGINS="${DEVBOX_PACKAGES_DIR:?run this through devbox: devbox run ci}"
export HELM_PLUGINS

step() {
    printf '\n== chart: %s\n' "$*"
}

fail() {
    printf 'chart: %s\n' "$*" >&2
    exit 1
}

step "Chart.yaml says what the chart is, how far it is supported and where it comes from"
# What neither helm lint nor ct lint asks for. The description has to say that there is no
# support; the lists have to have an entry.
mkdir -p build/chart
helm show chart "$chart" > build/chart/chart.yaml
tr -s '\n ' '  ' < build/chart/chart.yaml | grep -Eq 'description: .*[Nn]o support promise' \
    || fail "Chart.yaml: the description does not say how far the chart is supported (\"no support promise\")"
grep -Eq '^kubeVersion: .*[0-9]' build/chart/chart.yaml || fail "Chart.yaml names no lowest Kubernetes version (kubeVersion)"
grep -Eq '^home: https://' build/chart/chart.yaml || fail "Chart.yaml has no home address"
for list in keywords sources; do
    entries=$(awk -v list="$list:" '$0 == list { inside = 1; next } inside && /^- ./ { count++; next } { inside = 0 } END { print count + 0 }' build/chart/chart.yaml)
    [ "$entries" -ge 1 ] || fail "Chart.yaml has no entry under $list"
    printf '%s: %s\n' "$list" "$entries"
done
grep -E '^(version|kubeVersion|home): ' build/chart/chart.yaml

step "the default user is the image's"
image_user=$(sed -n 's/^USER \([0-9]*\):\([0-9]*\)$/\1 \2/p' Dockerfile)
values_user=$(sed -n 's/^  runAsUser: \([0-9]*\)$/\1/p' "$chart/values.yaml")
values_group=$(sed -n 's/^  runAsGroup: \([0-9]*\)$/\1/p' "$chart/values.yaml")
values_fsgroup=$(sed -n 's/^  fsGroup: \([0-9]*\)$/\1/p' "$chart/values.yaml")
[ -n "$image_user" ] || fail "the Dockerfile has no numeric USER uid:gid"
[ "$values_user $values_group" = "$image_user" ] \
    || fail "values.yaml runs as '$values_user $values_group', the Dockerfile says USER '$image_user'"
[ "$values_fsgroup" = "${image_user#* }" ] \
    || fail "values.yaml gives the volumes to group '$values_fsgroup', the Dockerfile's group is '${image_user#* }'"
printf '%s\n' "$image_user"

step "the chart's ports and paths are the entry point's"
# The container ports of the Deployment, the Service's default ports, the paths the volumes are
# mounted at and the probes' address, each against the line of the image that decides it.
for port in 8080 8081 8082 8083; do
    grep -q "^    listen $port;" docker/entrypoint.sh || fail "docker/entrypoint.sh does not listen on $port"
    grep -q "containerPort: $port\$" "$chart/templates/deployment.yaml" || fail "the Deployment has no container port $port"
    grep -Eq "^    (http|ocsp|management|metrics): $port\$" "$chart/values.yaml" || fail "values.yaml has no Service port $port"
done
grep -q '^    location = /metrics {$' docker/entrypoint.sh || fail "docker/entrypoint.sh does not serve /metrics"
grep -q '"prometheus.io/port" "8083" "prometheus.io/path" "/metrics"' "$chart/templates/_helpers.tpl" \
    || fail "the pod annotations do not name port 8083 and /metrics"
grep -q '^      path: /metrics$' "$chart/templates/servicemonitor.yaml" || fail "the ServiceMonitor does not scrape /metrics"
grep -q '^RUN_DIR=/run/pki$' docker/entrypoint.sh || fail "docker/entrypoint.sh does not keep its runtime state in /run/pki"
# shellcheck disable=SC2016 # the dollar is the entry point's, nothing is to expand
grep -q '^PKI_OUT="${PKI_OUT:-/pki/out}"$' docker/entrypoint.sh || fail "docker/entrypoint.sh does not keep the PKI in /pki/out"
for path in /pki/out /run/pki /tmp; do
    grep -q "mountPath: $path\$" "$chart/templates/deployment.yaml" || fail "the Deployment mounts nothing at $path"
done
grep -q 'wget -qO- http://127.0.0.1:8082/health' Dockerfile || fail "the Dockerfile's HEALTHCHECK is not /health on 8082"
grep -q '^  path: /health$' "$chart/values.yaml" || fail "values.yaml does not probe /health"
printf '8080 8081 8082 8083, /pki/out /run/pki /tmp, /health, /metrics\n'

step "ci/ holds the gate's overlays and nothing else"
expected=$(for v in $variants; do printf '%s\n' "$chart/ci/$v-values.yaml"; done | sort)
found=$(find "$chart/ci" -type f ! -name ct.yaml | sort)
[ "$found" = "$expected" ] \
    || fail "ci/ must hold exactly ct.yaml and one <name>-values.yaml for each of: $variants. Found: $found"
stray=$(find "$chart" -maxdepth 1 -type f -name 'values*.yaml' ! -name values.yaml)
[ -z "$stray" ] || fail "a values file of a deployment does not belong in the chart: $stray"
printf '%s\n' "$found"

for kube in $kube_versions; do
    for variant in $variants; do
        values="$chart/ci/$variant-values.yaml"
        step "helm lint --strict, $variant, Kubernetes $kube"
        helm lint --strict --quiet --kube-version "$kube" -f "$values" "$chart"
    done
done

step "the defaults alone are refused for want of an image"
if refusal=$(helm template refused "$chart" 2>&1); then
    fail "the chart rendered without image.tag and image.digest"
fi
case "$refusal" in
    *"image.tag or image.digest is required"*) printf 'refused, as it must be\n' ;;
    *) fail "the chart failed without an image, but not with its own message: $refusal" ;;
esac

mkdir -p build/chart/schemas
: > build/chart/kinds.txt
for kube in $kube_versions; do
    for variant in $variants; do
        step "helm template | kubeconform -strict, $variant, Kubernetes $kube"
        helm template gate "$chart" --namespace gate --kube-version "$kube" -f "$chart/ci/$variant-values.yaml" \
            > build/chart/rendered.yaml
        kubeconform -strict -summary -kubernetes-version "$kube" -cache build/chart/schemas \
            -schema-location default -schema-location "$crd_schemas" build/chart/rendered.yaml
        sed -n 's/^kind: //p' build/chart/rendered.yaml >> build/chart/kinds.txt
    done
done

step "the chart renders a Deployment, a Service, a ServiceAccount, the helm test Pod, the CronJob of the CRLs, a ServiceMonitor and no other kind"
# Every variant taken together. A Secret, a ConfigMap, a claim or an object of another custom
# resource type fails here until this line names it, and the chart's README with it.
kinds=$(sort -u build/chart/kinds.txt | tr '\n' ' ')
[ "$kinds" = "CronJob Deployment Pod Service ServiceAccount ServiceMonitor " ] \
    || fail "the variants render the kinds '$kinds', not 'CronJob Deployment Pod Service ServiceAccount ServiceMonitor '"
helm template gate "$chart" --namespace gate -f "$chart/ci/default-values.yaml" | grep -q '^kind: ServiceMonitor$' \
    && fail "the defaults render a ServiceMonitor: a cluster without the Prometheus Operator would refuse the chart"
printf '%s\n' "$kinds"

step "helm unittest"
helm unittest --strict "$chart"

step "every refusal written in a template has a unit test"
# The opening of a fail call's text (to its first colon or placeholder, 40 characters at most)
# has to stand in a test.
grep -rhoE 'fail \(?(printf )?"[^":%]{1,40}' "$chart/templates" | sed 's/^fail (\{0,1\}\(printf \)\{0,1\}"//' | sort -u \
    > build/chart/refusals.txt
[ -s build/chart/refusals.txt ] || fail "no fail call found in the templates: this check reads nothing"
while IFS= read -r message; do
    grep -rqF -- "$message" "$chart/tests" || fail "no unit test expects the refusal: $message"
    printf 'tested: %s\n' "$message"
done < build/chart/refusals.txt

step "ct lint"
ct lint --config "$chart/ci/ct.yaml" --charts "$chart"

step "the variables the chart sets are variables of the image"
# Every variable of the default render has a row in the table of docs/docker.md, "Environment
# variables"; so has every variable the chart refuses in extraEnv.
helm template gate "$chart" -f "$chart/ci/default-values.yaml" --show-only templates/deployment.yaml \
    | awk '$1 == "-" && $2 == "name:" && $3 ~ /^[A-Z_]+$/ { print $3 }' | sort -u > build/chart/env-chart.txt
[ -s build/chart/env-chart.txt ] || fail "the default render sets no variable: this check reads nothing"
# shellcheck disable=SC2016 # the backticks are the document's, nothing is to expand
grep -oE '`[A-Z][A-Z0-9_]+`' docs/docker.md | tr -d '`' | sort -u > build/chart/env-docs.txt
for name in $(cat build/chart/env-chart.txt) PKI_OUT PKI_RUN PKI_DIR; do
    grep -qx "$name" build/chart/env-docs.txt || fail "docs/docker.md does not name the variable $name"
done
cat build/chart/env-chart.txt

step "the package holds the chart and not its tests"
rm -rf build/chart/package
helm package "$chart" --destination build/chart/package > /dev/null
tar -tzf build/chart/package/ee-eid-test-pki-*.tgz | sort > build/chart/package/files.txt
if grep -E '^ee-eid-test-pki/(ci|tests)/|gotmpl' build/chart/package/files.txt; then
    fail "the package contains files .helmignore should keep out"
fi
for file in Chart.yaml values.yaml values.schema.json README.md templates/deployment.yaml templates/service.yaml templates/servicemonitor.yaml templates/tests/test-connection.yaml; do
    grep -qx "ee-eid-test-pki/$file" build/chart/package/files.txt || fail "the package lacks $file"
done
cat build/chart/package/files.txt

step "a published chart runs the image it was built with"
# scripts/chart-package.sh with a made-up build and a made-up release: the package's defaults
# render the image by tag and digest, and its README carries the version. Then what it refuses.
made_up=sha256:$(printf '%064d' 0)
rm -rf build/chart/published
chart_sum() { find "$chart" -type f -exec cksum {} + | sort -k 3 | cksum; }
before=$(chart_sum)
sh scripts/chart-package.sh 9.9.9-dev.20260102030405.g0a1b2c3 sha-0a1b2c3 "$made_up" build/chart/published
sh scripts/chart-package.sh 9.9.9 9.9.9 "$made_up" build/chart/published
tar -xzOf build/chart/published/ee-eid-test-pki-9.9.9.tgz ee-eid-test-pki/README.md | grep -q '^Chart version 9\.9\.9\. ' \
    || fail "the packaged README does not name the package's version"
for refused in "9.9.9-SNAPSHOT sha-0a1b2c3 $made_up" "9.9.9 sha-0a1b2c3 $made_up" "9.9.9-dev.20260102030405.g0a1b2c3 latest $made_up" "9.9.9 9.9.9 sha256:00"; do
    # shellcheck disable=SC2086 # three arguments on purpose
    if sh scripts/chart-package.sh $refused build/chart/published 2> /dev/null; then
        fail "chart-package.sh accepted: $refused"
    fi
done
[ "$(chart_sum)" = "$before" ] || fail "chart-package.sh changed the chart in the repository"

step "README.md is what helm-docs writes"
helm-docs --chart-search-root helm --log-level warning
git diff --exit-code -- "$chart/README.md" \
    || fail "$chart/README.md is stale: commit what helm-docs wrote"
# A row of the values table (the section "Values") that ends in an empty cell.
if awk '/^## /{ values = ($0 == "## Values") } values && /^\| .* \| *\|$/' "$chart/README.md" | grep .; then
    fail "a value has no description: every key in values.yaml carries a '# --' comment"
fi
git ls-files --error-unmatch "$chart/README.md" > /dev/null || fail "$chart/README.md is not in git"

printf '\n== chart: all checks passed\n'
