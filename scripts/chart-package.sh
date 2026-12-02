#!/bin/sh
# Packages helm/ee-eid-test-pki for publishing: under a version of its own choosing and with the
# image it was built with as the default, by tag and digest. The chart in the repository is not
# touched.
#
#   sh scripts/chart-package.sh VERSION TAG DIGEST OUT_DIR
#
#   VERSION   the chart's version: x.y.z for a release, x.y.z-dev.<time>.g<commit> otherwise
#   TAG       the default image tag: sha-<short> for a build of main, x.y.z for a release
#   DIGEST    sha256:… of the image: the default of image.digest, so that the chart runs these
#             bytes whatever the tag points to later
#
# Writes OUT_DIR/ee-eid-test-pki-VERSION.tgz and checks that its defaults render that image.
# scripts/chart.sh runs it with a made-up build; scripts/chart-publish.sh with a real one.
set -eu
cd "$(dirname "$0")/.."

chart=helm/ee-eid-test-pki

fail() {
    printf 'chart-package: %s\n' "$*" >&2
    exit 1
}

[ $# -eq 4 ] || fail "usage: chart-package.sh VERSION TAG DIGEST OUT_DIR"
version=$1
tag=$2
digest=$3
out=$4

printf '%s\n' "$digest" | grep -Eqx 'sha256:[a-f0-9]{64}' || fail "'$digest' is not a digest (sha256: and 64 hexadecimal digits)"
printf '%s\n' "$version" | grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+(-dev\.[0-9]{14}\.g[a-f0-9]{7})?' \
    || fail "'$version' is neither a release version x.y.z nor a build version x.y.z-dev.<time>.g<commit>"
case $version in
    *-dev.*) printf '%s\n' "$tag" | grep -Eqx 'sha-[a-f0-9]{7}' || fail "a build version takes the image tag sha-<short>, not '$tag'" ;;
    *) [ "$tag" = "$version" ] || fail "a release runs the image of its own version: tag '$tag' is not '$version'" ;;
esac

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/charts"
cp -R "$chart" "$work/charts/ee-eid-test-pki"
copy=$work/charts/ee-eid-test-pki

# The defaults of image.tag and image.digest: the first such lines of values.yaml, two spaces
# deep, which are those of the top-level `image`. The render below fails if that ever changes.
awk -v tag="$tag" -v digest="$digest" '
    !tag_done && /^  tag: ""$/ { $0 = "  tag: \"" tag "\""; tag_done = 1 }
    !digest_done && /^  digest: ""$/ { $0 = "  digest: \"" digest "\""; digest_done = 1 }
    { print }
    END { if (!tag_done || !digest_done) exit 1 }
' "$chart/values.yaml" > "$copy/values.yaml" || fail "values.yaml has no empty image.tag and image.digest to fill in"

# Chart.yaml: the version of this build. The README's first line and values table follow it.
sed -e "s/^version: .*/version: $version/" "$chart/Chart.yaml" > "$copy/Chart.yaml"
helm-docs --chart-search-root "$work/charts" --log-level warning

mkdir -p "$out"
helm package "$copy" --destination "$out" > /dev/null
package=$out/ee-eid-test-pki-$version.tgz
[ -f "$package" ] || fail "helm package did not write $package"

expected="ghcr.io/test-government/ee-eid-test-pki:$tag@$digest"
rendered=$(helm template check "$package" --show-only templates/deployment.yaml | sed -n 's/^ *image: //p')
[ "$rendered" = "$expected" ] || fail "the package's defaults run '$rendered', not '$expected'"
printf '%s runs %s\n' "$package" "$rendered"
