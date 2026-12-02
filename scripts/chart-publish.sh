#!/bin/sh
# The chart job of .github/workflows/ci.yml: packages the chart for the image the run has just
# pushed (scripts/chart-package.sh) and pushes it to oci://ghcr.io/test-government/charts.
#
#   push to main   chart x.y.z-dev.<UTC time of the commit>.g<commit>, below x.y.z by SemVer,
#                  with image sha-<commit>; x.y.z is the version in Chart.yaml without -SNAPSHOT
#   tag vx.y.z     chart x.y.z with image x.y.z; Chart.yaml has to say x.y.z at that commit
#
# From the workflow: GITHUB_REF, GITHUB_SHA, GITHUB_ACTOR, IMAGE_DIGEST (the digest the image
# was pushed under), REGISTRY_TOKEN (packages: write). Anything but main or a v* tag is refused.
set -eu
cd "$(dirname "$0")/.."

fail() {
    printf 'chart-publish: %s\n' "$*" >&2
    exit 1
}

: "${GITHUB_REF:?}" "${GITHUB_SHA:?}" "${GITHUB_ACTOR:?}" "${IMAGE_DIGEST:?the publish job gave no digest}" "${REGISTRY_TOKEN:?}"
charts=oci://ghcr.io/test-government/charts
chart_version=$(sed -n 's/^version: //p' helm/ee-eid-test-pki/Chart.yaml)
short=$(printf '%s' "$GITHUB_SHA" | cut -c 1-7)

case $GITHUB_REF in
    refs/heads/main)
        time=$(TZ=UTC git log -1 --format=%cd --date=format-local:%Y%m%d%H%M%S "$GITHUB_SHA")
        version=${chart_version%-SNAPSHOT}-dev.$time.g$short
        tag=sha-$short
        ;;
    refs/tags/v*)
        version=${GITHUB_REF#refs/tags/v}
        [ "$chart_version" = "$version" ] || fail "the tag says $version and Chart.yaml says $chart_version: set the chart's version in the commit that is tagged"
        tag=$version
        ;;
    *) fail "$GITHUB_REF is neither main nor a v* tag: nothing is published from it" ;;
esac

out=build/chart/publish
rm -rf "$out"
sh scripts/chart-package.sh "$version" "$tag" "$IMAGE_DIGEST" "$out"
printf '%s' "$REGISTRY_TOKEN" | helm registry login ghcr.io --username "$GITHUB_ACTOR" --password-stdin
helm push "$out/ee-eid-test-pki-$version.tgz" "$charts"
