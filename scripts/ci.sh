#!/bin/sh
# The gate: `devbox run ci`. One check per line; the first that fails ends the run.
# Nothing here needs Docker, a cluster or a credential. The image itself is built and run by
# .github/workflows/ci.yml (docker/smoke-test.sh and the toolkit's verify scripts).
set -eu
cd "$(dirname "$0")/.."

step() {
    printf '\n== %s\n' "$*"
    "$@"
}

step shellcheck scripts/*.sh
# The image's and the toolkit's scripts are held to shellcheck's errors only: their warnings are
# not cleared yet.
step shellcheck --severity=error docker/*.sh management/api/*.sh pki/lib/*.sh pki/scripts/*.sh
step hadolint --failure-threshold error Dockerfile
step actionlint .github/workflows/*.yml
# The Helm chart: lint, render, validate, unit tests and its agreement with the image, in a
# script of its own because it loops over Kubernetes versions and values files.
step sh scripts/chart.sh

printf '\n== ci: all checks passed\n'
