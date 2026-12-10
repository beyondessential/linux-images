# Compliance benchmarking

The images are measured against a published hardening baseline, and every
place where they knowingly depart from it is recorded with its reason. The
point is to be able to say, with evidence, how the images compare to the
baseline and why they differ where they do.

## Baseline

r[compliance.baseline]
The baseline is the CIS Ubuntu Linux 24.04 LTS Benchmark, Level 1 - Server
profile, as implemented by a pinned release of the ComplianceAsCode content.
The images are built on a later Ubuntu release than the benchmark targets,
so the content must be made to accept the release the images are built on,
and otherwise evaluate every rule of the profile unchanged.

r[compliance.baseline.pinned]
The release of the ComplianceAsCode content must be pinned in the
repository, so that a scan result can only change because the images
changed or the pin was moved on purpose.

## Register

r[compliance.register]
The repository must carry a register of the baseline's rules that the images
do not simply pass, as a TOML file at `compliance/register.toml`. Each entry
names one or more rules of the baseline by their ComplianceAsCode rule
identifiers and gives them one of the statuses below, with the reason for
that status. A rule must appear in at most one entry.

r[compliance.register.status]
A register entry's status must be one of:

- `alternative`: the benchmark accepts several ways to meet the
  recommendation and the images meet it a different way than this rule
  checks (for example, a different firewall front end).
- `deviation`: the images knowingly do not meet the rule. The entry must
  also give the compensating control, if any, who accepted the deviation,
  and the date by which it must be reviewed again.
- `planned`: the images do not meet the rule yet and are meant to. The entry
  must name where the work is tracked.

r[compliance.register.values]
The register may set the value of a variable of the baseline (for example a
minimum password length), with the reason for the value.

r[compliance.register.valid]
Every rule and variable the register names must exist in the pinned content,
and every rule it names must be part of the baseline profile. A register that
names anything else must be rejected.

## Derived files

r[compliance.tailoring]
An XCCDF tailoring file must be generated from the register, at
`compliance/tailoring.xml`. It must extend the baseline profile, leave out
the rules with status `alternative` or `deviation`, and set the variables
the register sets. Rules with status `planned` must stay in, so that they
fail until they are met.

r[compliance.hardening-doc]
A human-readable document must be generated from the register, at
`HARDENING.md`. It must state the baseline and the pinned content release,
and list every register entry with the benchmark's section number and title
for its rule, its status and its reason, grouped by status.

r[compliance.derived-current]
CI must fail when the tailoring file or the hardening document differs from
what the register generates.

## Scan

r[compliance.scan]
CI must evaluate the `cloud` and `metal` images against the baseline as
tailored by the register, on a booted instance of each image, so that rules
about the running system are judged against the image's own kernel and
services.

r[compliance.scan.footprint]
The scan may install the scanner on the instance it evaluates, and must
change nothing else on it before the evaluation.

r[compliance.scan.script-checks]
A rule whose check is a script must be judged, even though the instance's
temporary directory does not allow programs to run from it. The scan may let
the scanner's own process run programs from that directory, and must not let
anything else on the instance do so. A rule's result from that evaluation
replaces an error the scan gave it otherwise.

r[compliance.scan.report]
Each scan must publish the full report and the machine-readable results as
CI artifacts, and a summary with the number of rules that pass, the number
that fail, the number left out by the register, and the share of evaluated
rules that pass.

r[compliance.scan.strict-score]
The summary must also give a strict share, which counts every `deviation`
as a failure, so that departures from the baseline cannot raise the score.

r[compliance.scan.register-drift]
The summary must list every `planned` rule that now passes, and every rule
that fails without a register entry.
