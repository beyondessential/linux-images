#!/bin/bash
# Build the ComplianceAsCode data stream that the compliance scan evaluates.
#
# Usage: scripts/build-scap-content.sh OUTPUT_DIR
#
# Writes OUTPUT_DIR/ssg-ubuntu2404-ds.xml. Needs git, cmake, python3 with
# jinja2 and PyYAML, xsltproc and xmllint.
#
# r[impl compliance.baseline]
# r[impl compliance.baseline.pinned]
set -euo pipefail

CAC_VERSION="v0.1.83"
CAC_REPO="https://github.com/ComplianceAsCode/content"
# The images are built on a later suite than the benchmark targets. The CIS
# profiles only exist for the ubuntu2404 product, whose applicability check
# matches the noble codename alone; it is widened to the suites the images
# are built on, and nothing else in the content is touched.
EXTRA_CODENAMES="resolute"

OUT="${1:?usage: $0 OUTPUT_DIR}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

STAMP="$OUT/.cac-version"
if [ -f "$OUT/ssg-ubuntu2404-ds.xml" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$CAC_VERSION+$EXTRA_CODENAMES" ]; then
    echo "SCAP content $CAC_VERSION already built in $OUT"
    exit 0
fi

SRC="$(mktemp -d)"
trap 'rm -rf "$SRC"' EXIT

git clone --quiet --depth 1 --branch "$CAC_VERSION" "$CAC_REPO" "$SRC/content"

CHECK="$SRC/content/shared/checks/oval/installed_OS_is_ubuntu2404.xml"
grep -q '\^DISTRIB_CODENAME=noble\$' "$CHECK" || {
    echo "ERROR: Ubuntu 24.04 applicability check has changed shape in $CAC_VERSION; update this script" >&2
    exit 1
}
sed -i "s/\\^DISTRIB_CODENAME=noble\\\$/^DISTRIB_CODENAME=(noble|${EXTRA_CODENAMES// /|})\$/" "$CHECK"

(cd "$SRC/content" && ./build_product ubuntu2404 --datastream-only >"$SRC/build.log" 2>&1) || {
    tail -40 "$SRC/build.log" >&2
    exit 1
}

cp "$SRC/content/build/ssg-ubuntu2404-ds.xml" "$OUT/"
echo "$CAC_VERSION+$EXTRA_CODENAMES" > "$STAMP"
echo "Built SCAP content $CAC_VERSION into $OUT"
