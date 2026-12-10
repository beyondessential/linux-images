#!/bin/bash
# Build the ComplianceAsCode data stream that the compliance scan evaluates.
#
# Usage: scripts/build-scap-content.sh OUTPUT_DIR
#
# Writes OUTPUT_DIR/ssg-ubuntu2604-ds.xml, and the script checks (SCE) that
# some rules use under OUTPUT_DIR/ubuntu2604/checks/sce, where the scanner
# looks for them next to the data stream. Needs git, cmake, python3 with
# jinja2 and PyYAML, xsltproc and xmllint.
#
# r[impl compliance.baseline]
# r[impl compliance.baseline.pinned]
set -euo pipefail

# The CIS Ubuntu Linux 26.04 LTS Benchmark v1.0.0 is published, but no
# ComplianceAsCode release carries its profile yet, so the content is pinned to
# a commit of their main branch that does; CAC_VERSION is the version that
# commit reports. Move to a release once one carries the profile.
CAC_VERSION="v0.1.84"
CAC_COMMIT="2c68a7d75c46ff7a2fbd3f1acdd665bb0c38ce04"
CAC_REPO="https://github.com/ComplianceAsCode/content"
PRODUCT="ubuntu2604"

OUT="${1:?usage: $0 OUTPUT_DIR}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

STAMP="$OUT/.cac-version"
# Bump the suffix when the shape of what is built here changes.
BUILD_ID="$PRODUCT@$CAC_COMMIT+sce"
if [ -f "$OUT/ssg-$PRODUCT-ds.xml" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$BUILD_ID" ]; then
    echo "SCAP content $CAC_VERSION already built in $OUT"
    exit 0
fi

SRC="$(mktemp -d)"
trap 'rm -rf "$SRC"' EXIT

mkdir -p "$SRC/content"
git -C "$SRC/content" init --quiet
git -C "$SRC/content" fetch --quiet --depth 1 "$CAC_REPO" "$CAC_COMMIT"
git -C "$SRC/content" -c advice.detachedHead=false checkout --quiet FETCH_HEAD

(cd "$SRC/content" && ./build_product "$PRODUCT" --datastream-only >"$SRC/build.log" 2>&1) || {
    tail -40 "$SRC/build.log" >&2
    exit 1
}

cp "$SRC/content/build/ssg-$PRODUCT-ds.xml" "$OUT/"
SCE="$SRC/content/build/$PRODUCT/checks/sce"
[ -n "$(ls -A "$SCE" 2>/dev/null)" ] || {
    echo "ERROR: the build produced no script checks in $SCE" >&2
    exit 1
}
rm -rf "$OUT/$PRODUCT"
mkdir -p "$OUT/$PRODUCT/checks"
cp -r "$SCE" "$OUT/$PRODUCT/checks/sce"
echo "$BUILD_ID" > "$STAMP"
echo "Built SCAP content $CAC_VERSION ($CAC_COMMIT) into $OUT"
