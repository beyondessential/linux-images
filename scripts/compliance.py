#!/usr/bin/env python3
"""Compliance register tooling. See docs/spec/compliance.md.

  compliance.py generate --ds DS [--check]
      Validate compliance/register.toml against the data stream DS, then write
      compliance/tailoring.xml and HARDENING.md (or, with --check, fail if they
      differ from what would be written).

  compliance.py summary --ds DS --results RESULTS [--name NAME]
      Print a Markdown summary of an XCCDF results file from a scan made with
      the tailoring file.
"""

import argparse
import datetime
import sys
import tomllib
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REGISTER = ROOT / "compliance" / "register.toml"
TAILORING = ROOT / "compliance" / "tailoring.xml"
HARDENING = ROOT / "HARDENING.md"

XCCDF = "http://checklists.nist.gov/xccdf/1.2"
NS = {"x": XCCDF}
RULE_PREFIX = "xccdf_org.ssgproject.content_rule_"
VALUE_PREFIX = "xccdf_org.ssgproject.content_value_"
BASE_PROFILE = "xccdf_org.ssgproject.content_profile_cis_level1_server"
TAILORED_PROFILE = "xccdf_au.com.beyondessential_profile_cis_level1_server_bes"
TAILORING_ID = "xccdf_au.com.beyondessential_tailoring_cis_level1_server_bes"
CIS_HREF = "https://www.cisecurity.org/benchmark/ubuntu_linux/"

STATUSES = ("alternative", "deviation", "planned")
LEFT_OUT = ("alternative", "deviation")
REQUIRED = {
    "alternative": ("title", "rules", "reason"),
    "deviation": ("title", "rules", "reason", "compensating", "accepted_by", "review_by"),
    "planned": ("title", "rules", "reason", "tracking"),
}


class Content:
    """What the register needs from the data stream."""

    def __init__(self, ds_path):
        tree = ET.parse(ds_path)
        benchmark = tree.find(".//x:Benchmark", NS)
        if benchmark is None:
            sys.exit(f"{ds_path}: no XCCDF benchmark found")
        self.version = benchmark.findtext("x:version", namespaces=NS)
        self.rules = {}
        for rule in benchmark.iter(f"{{{XCCDF}}}Rule"):
            sections = sorted(
                {r.text for r in rule.findall("x:reference", NS) if r.get("href") == CIS_HREF and r.text},
                key=section_key,
            )
            self.rules[rule.get("id").removeprefix(RULE_PREFIX)] = {
                "title": " ".join((rule.findtext("x:title", namespaces=NS) or "").split()),
                "cis": sections,
            }
        self.values = {v.get("id").removeprefix(VALUE_PREFIX) for v in benchmark.iter(f"{{{XCCDF}}}Value")}
        profile = next((p for p in benchmark.findall("x:Profile", NS) if p.get("id") == BASE_PROFILE), None)
        if profile is None:
            sys.exit(f"{ds_path}: profile {BASE_PROFILE} not found")
        self.profile_title = profile.findtext("x:title", namespaces=NS)
        self.profile_rules = {
            s.get("idref").removeprefix(RULE_PREFIX)
            for s in profile.findall("x:select", NS)
            if s.get("selected") == "true"
        }


def section_key(section):
    return [int(p) if p.isdigit() else p for p in section.split(".")]


def text(value):
    return " ".join(str(value).split())


# r[impl compliance.register]
# r[impl compliance.register.status]
# r[impl compliance.register.values]
# r[impl compliance.register.valid]
def load_register(content, path=REGISTER):
    with open(path, "rb") as f:
        register = tomllib.load(f)
    errors = []
    seen = {}
    entries = register.get("entry", [])
    for i, entry in enumerate(entries):
        where = f"entry {i + 1} ({entry.get('title', 'untitled')})"
        status = entry.get("status")
        if status not in STATUSES:
            errors.append(f"{where}: status must be one of {', '.join(STATUSES)}")
            continue
        for key in REQUIRED[status]:
            if not entry.get(key):
                errors.append(f"{where}: {status} entries need '{key}'")
        if status == "deviation" and not isinstance(entry.get("review_by"), datetime.date):
            errors.append(f"{where}: review_by must be a date (YYYY-MM-DD)")
        for rule in entry.get("rules", []):
            if rule in seen:
                errors.append(f"{where}: rule {rule} is already in {seen[rule]}")
            seen[rule] = where
            if rule not in content.rules:
                errors.append(f"{where}: rule {rule} does not exist in content {content.version}")
            elif rule not in content.profile_rules:
                errors.append(f"{where}: rule {rule} is not part of the baseline profile")
    for value in register.get("value", []):
        for key in ("id", "value", "reason"):
            if key not in value:
                errors.append(f"value {value.get('id', '?')}: needs '{key}'")
        if value.get("id") not in content.values:
            errors.append(f"value {value.get('id')} does not exist in content {content.version}")
    if errors:
        sys.exit(f"{path} is invalid:\n  " + "\n  ".join(errors))
    if not isinstance(register.get("revised"), datetime.date):
        sys.exit(f"{path} is invalid: 'revised' must be a date (YYYY-MM-DD)")
    return register


# r[impl compliance.tailoring]
def render_tailoring(content, register):
    entries, values = register.get("entry", []), register.get("value", [])
    ET.register_namespace("xccdf", XCCDF)
    root = ET.Element(f"{{{XCCDF}}}Tailoring", {"id": TAILORING_ID})
    ET.SubElement(root, f"{{{XCCDF}}}benchmark", {"href": "ssg-ubuntu2604-ds.xml"})
    revised = register["revised"].isoformat()
    ET.SubElement(root, f"{{{XCCDF}}}version", {"time": f"{revised}T00:00:00"}).text = revised
    profile = ET.SubElement(root, f"{{{XCCDF}}}Profile", {"id": TAILORED_PROFILE, "extends": BASE_PROFILE})
    ET.SubElement(profile, f"{{{XCCDF}}}title").text = f"{content.profile_title}, tailored for BES Linux images"
    ET.SubElement(profile, f"{{{XCCDF}}}description").text = (
        "Generated from compliance/register.toml in github.com/beyondessential/linux-images. "
        "Leaves out the rules the register gives as alternative or deviation, with the reason as a remark."
    )
    for entry in entries:
        if entry["status"] not in LEFT_OUT:
            continue
        for rule in entry["rules"]:
            ET.SubElement(profile, f"{{{XCCDF}}}select", {"idref": RULE_PREFIX + rule, "selected": "false"})
    for value in values:
        ET.SubElement(profile, f"{{{XCCDF}}}set-value", {"idref": VALUE_PREFIX + value["id"]}).text = str(
            value["value"]
        )
    for entry in entries:
        if entry["status"] not in LEFT_OUT:
            continue
        for rule in entry["rules"]:
            refine = ET.SubElement(profile, f"{{{XCCDF}}}refine-rule", {"idref": RULE_PREFIX + rule})
            ET.SubElement(refine, f"{{{XCCDF}}}remark").text = f"{entry['status']}: {text(entry['reason'])}"
    ET.indent(root, space="  ")
    return '<?xml version="1.0" encoding="UTF-8"?>\n' + ET.tostring(root, encoding="unicode") + "\n"


def rule_line(content, rule):
    info = content.rules[rule]
    cis = ", ".join(info["cis"]) or "-"
    return f"- CIS {cis}: {info['title']} (`{rule}`)"


# r[impl compliance.hardening-doc]
def render_hardening(content, register):
    entries, values = register.get("entry", []), register.get("value", [])
    by_status = {s: [e for e in entries if e["status"] == s] for s in STATUSES}
    counts = {s: sum(len(e["rules"]) for e in by_status[s]) for s in STATUSES}
    out = [
        "<!-- Generated by scripts/compliance.py from compliance/register.toml. Do not edit. -->",
        "",
        "# Hardening",
        "",
        "The BES Linux images are benchmarked against the",
        f"**{content.profile_title.removeprefix('DRAFT - ')}** profile",
        "([CIS Ubuntu Linux benchmarks](https://www.cisecurity.org/benchmark/ubuntu_linux/)),",
        f"as implemented by [ComplianceAsCode](https://github.com/ComplianceAsCode/content) {content.version}.",
        *(["No ComplianceAsCode release carries this profile yet: the content is built from a",
           "commit of their main branch, where the profile is marked as a draft. The CIS",
           "benchmark itself is published and final."] if content.profile_title.startswith("DRAFT") else []),
        "",
        "CI scans every `cloud` and `metal` image on a booted instance and publishes the",
        "report with the build. This document lists the rules the images do not simply pass,",
        "and why. Every other rule of the profile is expected to pass.",
        "",
        "| Status | Rules | Meaning |",
        "|---|---|---|",
        f"| Alternative | {counts['alternative']} | CIS accepts another way, and the images meet the recommendation that way. |",
        f"| Deviation | {counts['deviation']} | The images knowingly do not meet the rule, for the reason given. |",
        f"| Planned | {counts['planned']} | The images do not meet the rule yet, and are meant to. |",
        "",
        "Alternatives and deviations are left out of the scan by the tailoring file",
        "[`compliance/tailoring.xml`](compliance/tailoring.xml); planned rules stay in, and",
        "fail until they are met. To scan a system yourself with OpenSCAP:",
        "",
        "```",
        "oscap xccdf eval --tailoring-file tailoring.xml \\",
        f"  --profile {TAILORED_PROFILE} \\",
        "  --report report.html ssg-ubuntu2604-ds.xml",
        "```",
        "",
    ]
    headings = {"alternative": "Alternatives", "deviation": "Deviations", "planned": "Planned"}
    for status in STATUSES:
        if not by_status[status]:
            continue
        out += [f"## {headings[status]}", ""]
        ordered = sorted(
            by_status[status],
            key=lambda e: min((section_key(s) for r in e["rules"] for s in content.rules[r]["cis"]), default=[]),
        )
        for entry in ordered:
            out += [f"### {entry['title']}", ""]
            rules = sorted(entry["rules"], key=lambda r: [section_key(s) for s in content.rules[r]["cis"]])
            out += [rule_line(content, r) for r in rules] + [""]
            out += [text(entry["reason"]), ""]
            if status == "deviation":
                out += [
                    f"**Compensating control:** {text(entry['compensating'])}",
                    "",
                    f"**Accepted by:** {entry['accepted_by']}. **Review by:** {entry['review_by'].isoformat()}.",
                    "",
                ]
            if status == "planned":
                out += [f"**Tracking:** {text(entry['tracking'])}", ""]
    if values:
        out += ["## Values", "", "| Variable | Value | Reason |", "|---|---|---|"]
        out += [f"| `{v['id']}` | `{v['value']}` | {text(v['reason'])} |" for v in values]
        out += [""]
    return "\n".join(out).rstrip("\n") + "\n"


# r[impl compliance.derived-current]
def cmd_generate(args):
    content = Content(args.ds)
    register = load_register(content, args.register)
    out = Path(args.out_dir) if args.out_dir else None
    outputs = {
        (out / TAILORING.name if out else TAILORING): render_tailoring(content, register),
        (out / HARDENING.name if out else HARDENING): render_hardening(content, register),
    }
    stale = []
    for path, body in outputs.items():
        current = path.read_text() if path.exists() else None
        if current == body:
            continue
        if args.check:
            stale.append(path)
        else:
            path.write_text(body)
            print(f"wrote {path}")
    if stale:
        sys.exit(f"out of date: {', '.join(map(str, stale))}\nRun: just compliance-docs")
    if args.check:
        print("compliance/tailoring.xml and HARDENING.md are up to date.")


def pct(n, d):
    return f"{100 * n / d:.1f}%" if d else "n/a"


# r[impl compliance.scan.report]
# r[impl compliance.scan.strict-score]
# r[impl compliance.scan.register-drift]
# r[impl compliance.scan.script-checks]
def cmd_summary(args):
    content = Content(args.ds)
    entries = load_register(content, args.register).get("entry", [])
    status_of = {r: e["status"] for e in entries for r in e["rules"]}
    results = ET.parse(args.results)
    test = results.find(".//x:TestResult", NS)
    if test is None:
        sys.exit(f"{args.results}: no TestResult found")
    outcome = {}
    for rr in test.findall("x:rule-result", NS):
        outcome[rr.get("idref").removeprefix(RULE_PREFIX)] = rr.findtext("x:result", namespaces=NS)
    if args.rerun:
        rerun = ET.parse(args.rerun).find(".//x:TestResult", NS)
        if rerun is None:
            sys.exit(f"{args.rerun}: no TestResult found")
        for rr in rerun.findall("x:rule-result", NS):
            rule = rr.get("idref").removeprefix(RULE_PREFIX)
            result = rr.findtext("x:result", namespaces=NS)
            # Only a rule the first pass could not judge takes the rerun's
            # verdict, and only a verdict: an error stays an error.
            if outcome.get(rule) in ("error", "unknown") and result not in ("notselected", "error", "unknown"):
                outcome[rule] = result
    tally = {}
    for result in outcome.values():
        tally[result] = tally.get(result, 0) + 1
    passed, failed = tally.get("pass", 0), tally.get("fail", 0)
    broken = tally.get("error", 0) + tally.get("unknown", 0)
    left_out = {s: sum(1 for r, st in status_of.items() if st == s) for s in LEFT_OUT}
    deviations = left_out["deviation"]

    name = f" ({args.name})" if args.name else ""
    out = [
        f"### CIS Level 1 - Server{name}",
        "",
        "| | Rules |",
        "|---|---|",
        f"| Pass | {passed} |",
        f"| Fail | {failed} |",
        f"| Error or unknown | {broken} |",
        f"| Not applicable | {tally.get('notapplicable', 0)} |",
        f"| Left out: alternative | {left_out['alternative']} |",
        f"| Left out: deviation | {deviations} |",
        "",
        f"**Score: {pct(passed, passed + failed)}** of evaluated rules pass. "
        f"Strict score, counting deviations as failures: {pct(passed, passed + failed + deviations)}.",
        "",
    ]

    def listing(rules):
        return [rule_line(content, r) if r in content.rules else f"- `{r}`" for r in sorted(rules)]

    now_passing = [r for r, st in status_of.items() if st == "planned" and outcome.get(r) == "pass"]
    open_failures = [r for r, res in outcome.items() if res in ("fail", "error", "unknown") and r not in status_of]
    planned_failing = [r for r, st in status_of.items() if st == "planned" and outcome.get(r) in ("fail", "error", "unknown")]
    if now_passing:
        out += ["**Planned rules that now pass** (move them out of the register):", ""] + listing(now_passing) + [""]
    if open_failures:
        out += [
            f"<details><summary>Failing without a register entry ({len(open_failures)})</summary>",
            "",
        ] + listing(open_failures) + ["", "</details>", ""]
    if planned_failing:
        out += [
            f"<details><summary>Planned, still failing ({len(planned_failing)})</summary>",
            "",
        ] + listing(planned_failing) + ["", "</details>", ""]
    print("\n".join(out))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    gen = sub.add_parser("generate")
    gen.add_argument("--ds", required=True)
    gen.add_argument("--check", action="store_true")
    gen.add_argument("--register", default=REGISTER, help=argparse.SUPPRESS)
    gen.add_argument("--out-dir", help=argparse.SUPPRESS)
    gen.set_defaults(func=cmd_generate)
    summ = sub.add_parser("summary")
    summ.add_argument("--ds", required=True)
    summ.add_argument("--results", required=True)
    summ.add_argument("--rerun", help="results of a second pass over the rules the first could not judge")
    summ.add_argument("--name")
    summ.add_argument("--register", default=REGISTER, help=argparse.SUPPRESS)
    summ.set_defaults(func=cmd_summary)
    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
