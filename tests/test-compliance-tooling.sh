#!/bin/bash
# The bash -c checks pass their argument as $1 on purpose.
# shellcheck disable=SC2016
# Tests for the compliance register tooling (scripts/compliance.py) and the
# SCAP content build, against the built data stream.
#
# Usage: tests/test-compliance-tooling.sh DATASTREAM
set -euo pipefail

DS="${1:?usage: $0 DATASTREAM}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TOOL=(python3 "$ROOT/scripts/compliance.py")
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }
check() {
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi
}

HEADER='revised = 2026-01-01'
GOOD_DEVIATION='
[[entry]]
title = "Banner"
rules = ["sshd_enable_warning_banner_net"]
status = "deviation"
reason = "Legal notice only."
compensating = "None."
accepted_by = "Tester"
review_by = 2027-01-01'

# Write a register and try to generate from it; succeeds only if it is valid.
generate() {
  local name="$1" body="$2"
  mkdir -p "$WORK/$name"
  printf '%s\n%s\n' "$HEADER" "$body" > "$WORK/$name/register.toml"
  "${TOOL[@]}" generate --ds "$DS" --register "$WORK/$name/register.toml" --out-dir "$WORK/$name"
}

# r[verify compliance.baseline]
# r[verify compliance.baseline.pinned]
PINNED="$(sed -n 's/^CAC_VERSION="v\(.*\)"$/\1/p' "$ROOT/scripts/build-scap-content.sh")"
check "data stream is the pinned ComplianceAsCode release ($PINNED)" \
  grep -q "<xccdf-1.2:version[^>]*>$PINNED</xccdf-1.2:version>\|<version[^>]*>$PINNED</version>" "$DS"
check "applicability check accepts the image suite" grep -q 'DISTRIB_CODENAME=(noble|resolute)' "$DS"
check "baseline profile is present" grep -q 'xccdf_org.ssgproject.content_profile_cis_level1_server"' "$DS"

# r[verify compliance.register]
# r[verify compliance.register.status]
# r[verify compliance.register.valid]
check "the repository register is valid" "${TOOL[@]}" generate --ds "$DS" --check
check "a deviation with every field is accepted" generate ok "$GOOD_DEVIATION"
check "an unknown status is rejected" bash -c '! "$@"' _ generate badstatus '
[[entry]]
title = "x"
rules = ["sshd_enable_warning_banner_net"]
status = "ignored"
reason = "x"'
check "a rule that does not exist is rejected" bash -c '! "$@"' _ generate norule '
[[entry]]
title = "x"
rules = ["no_such_rule_anywhere"]
status = "alternative"
reason = "x"'
check "a rule outside the profile is rejected" bash -c '! "$@"' _ generate notinprofile '
[[entry]]
title = "x"
rules = ["audit_rules_immutable"]
status = "alternative"
reason = "x"'
check "a rule listed twice is rejected" bash -c '! "$@"' _ generate dup "$GOOD_DEVIATION
[[entry]]
title = \"y\"
rules = [\"sshd_enable_warning_banner_net\"]
status = \"alternative\"
reason = \"y\""
check "a deviation without a review date is rejected" bash -c '! "$@"' _ generate noreview '
[[entry]]
title = "x"
rules = ["sshd_enable_warning_banner_net"]
status = "deviation"
reason = "x"
compensating = "x"
accepted_by = "x"'
check "a planned entry without tracking is rejected" bash -c '! "$@"' _ generate notracking '
[[entry]]
title = "x"
rules = ["sshd_enable_warning_banner_net"]
status = "planned"
reason = "x"'

# r[verify compliance.register.values]
check "a known variable can be set" generate value "$GOOD_DEVIATION
[[value]]
id = \"var_password_pam_minlen\"
value = \"16\"
reason = \"Longer.\""
check "the tailoring sets the variable" \
  grep -q 'content_value_var_password_pam_minlen">16<' "$WORK/value/tailoring.xml"
check "an unknown variable is rejected" bash -c '! "$@"' _ generate badvalue "$GOOD_DEVIATION
[[value]]
id = \"var_no_such_thing\"
value = \"1\"
reason = \"x\""

# r[verify compliance.tailoring]
generate mixed '
[[entry]]
title = "Firewall"
rules = ["package_ufw_removed"]
status = "alternative"
reason = "We use ufw."

[[entry]]
title = "Banner"
rules = ["sshd_enable_warning_banner_net"]
status = "deviation"
reason = "Legal notice only."
compensating = "None."
accepted_by = "Tester"
review_by = 2027-01-01

[[entry]]
title = "Tmout"
rules = ["accounts_tmout"]
status = "planned"
reason = "Idle timeout."
tracking = "Somewhere."' > /dev/null
T="$WORK/mixed/tailoring.xml"
check "tailoring leaves out alternatives" grep -q 'content_rule_package_ufw_removed" selected="false"' "$T"
check "tailoring leaves out deviations" grep -q 'content_rule_sshd_enable_warning_banner_net" selected="false"' "$T"
check "tailoring keeps planned rules in" bash -c '! grep -q "content_rule_accounts_tmout\" selected=\"false\"" "$1"' _ "$T"
check "tailoring extends the baseline profile" grep -q 'extends="xccdf_org.ssgproject.content_profile_cis_level1_server"' "$T"
if command -v oscap >/dev/null; then
  check "oscap accepts the tailoring file" oscap info "$T"
fi

# r[verify compliance.hardening-doc]
H="$WORK/mixed/HARDENING.md"
check "hardening doc names the pinned release" grep -q "ComplianceAsCode.*$PINNED" "$H"
check "hardening doc gives the CIS section and title" grep -q 'CIS 4\.3\.2.*Remove ufw Package' "$H"
check "hardening doc groups by status" bash -c 'grep -n "^## " "$1" | tr "\n" " " | grep -q "Alternatives.*Deviations.*Planned"' _ "$H"
check "hardening doc gives the review date" grep -q 'Review by:\*\* 2027-01-01' "$H"

# r[verify compliance.derived-current]
cp "$WORK/mixed/tailoring.xml" "$WORK/mixed/tailoring.orig"
echo "<!-- edited -->" >> "$WORK/mixed/tailoring.xml"
check "a stale derived file fails the check" bash -c '! "$@"' _ \
  "${TOOL[@]}" generate --ds "$DS" --register "$WORK/mixed/register.toml" --out-dir "$WORK/mixed" --check

# r[verify compliance.scan.report]
# r[verify compliance.scan.strict-score]
# r[verify compliance.scan.register-drift]
cat > "$WORK/results.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<Benchmark xmlns="http://checklists.nist.gov/xccdf/1.2">
  <TestResult id="xccdf_test_testresult_1">
    <rule-result idref="xccdf_org.ssgproject.content_rule_accounts_tmout"><result>pass</result></rule-result>
    <rule-result idref="xccdf_org.ssgproject.content_rule_sshd_set_max_auth_tries"><result>fail</result></rule-result>
    <rule-result idref="xccdf_org.ssgproject.content_rule_sshd_disable_root_login"><result>pass</result></rule-result>
    <rule-result idref="xccdf_org.ssgproject.content_rule_sshd_disable_empty_passwords"><result>pass</result></rule-result>
    <rule-result idref="xccdf_org.ssgproject.content_rule_package_ufw_removed"><result>notselected</result></rule-result>
    <rule-result idref="xccdf_org.ssgproject.content_rule_sshd_enable_warning_banner_net"><result>notselected</result></rule-result>
  </TestResult>
</Benchmark>
EOF
"${TOOL[@]}" summary --ds "$DS" --register "$WORK/mixed/register.toml" --results "$WORK/results.xml" --name test > "$WORK/summary.md"
S="$WORK/summary.md"
check "summary counts passes" grep -q '| Pass | 3 |' "$S"
check "summary counts failures" grep -q '| Fail | 1 |' "$S"
check "summary counts rules left out" grep -q '| Left out: deviation | 1 |' "$S"
check "summary gives the share that pass" grep -q 'Score: 75.0%' "$S"
check "strict share counts deviations as failures" grep -q 'deviations as failures: 60.0%' "$S"
check "summary lists planned rules that now pass" bash -c 'grep -A3 "now pass" "$1" | grep -q accounts_tmout' _ "$S"
check "summary lists failures without an entry" bash -c 'grep -A4 "without a register entry" "$1" | grep -q sshd_set_max_auth_tries' _ "$S"

# r[verify compliance.scan.script-checks]
sed 's|content_rule_sshd_set_max_auth_tries"><result>fail|content_rule_sshd_set_max_auth_tries"><result>error|' "$WORK/results.xml" > "$WORK/results-error.xml"
cat > "$WORK/results-rerun.xml" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<Benchmark xmlns="http://checklists.nist.gov/xccdf/1.2">
  <TestResult id="xccdf_test_testresult_2">
    <rule-result idref="xccdf_org.ssgproject.content_rule_sshd_set_max_auth_tries"><result>pass</result></rule-result>
    <rule-result idref="xccdf_org.ssgproject.content_rule_accounts_tmout"><result>fail</result></rule-result>
  </TestResult>
</Benchmark>
EOF
"${TOOL[@]}" summary --ds "$DS" --register "$WORK/mixed/register.toml" --results "$WORK/results-error.xml" --rerun "$WORK/results-rerun.xml" --name test > "$WORK/summary-rerun.md"
S="$WORK/summary-rerun.md"
check "a rerun's verdict replaces an error" grep -q '| Pass | 4 |' "$S"
check "a rerun does not override a judged rule" bash -c '! grep -q "| Fail | 1 |" "$1" && grep -q "| Error or unknown | 0 |" "$1"' _ "$S"

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
