#!/bin/bash
# In-guest compliance scan, run once by cloud-init after first boot.
#
# Shipped into the guest by the justfile's `test-compliance` recipe, which
# also attaches a small FAT disk labelled BESSCAN holding the data stream and
# tailoring file. The scan's results and report are written back to that disk
# for the host to read after the guest powers off. A one-line verdict goes
# over the same virtio-serial result port that boot-smoke-test.sh uses.
#
# r[impl compliance.scan]
# r[impl compliance.scan.footprint]
# r[verify compliance.scan]
# r[verify compliance.scan.footprint]

RESULTS_DEV=/dev/virtio-ports/bes.test-results
for _ in $(seq 1 20); do
  [ -e "$RESULTS_DEV" ] && break
  sleep 0.25
done
if [ -e "$RESULTS_DEV" ]; then
  exec > >(tee "$RESULTS_DEV") 2>&1
  TEE_PID=$!
fi

finish() {
  echo "$1"
  sync
  umount /mnt/scan 2>/dev/null || true
  if [ -n "${TEE_PID:-}" ]; then
    exec >&- 2>&-
    wait "$TEE_PID" 2>/dev/null || true
  fi
  systemctl poweroff
  exit 0
}

PROFILE="xccdf_au.com.beyondessential_profile_cis_level1_server_bes"

mkdir -p /mnt/scan
for _ in $(seq 1 30); do
  [ -e /dev/disk/by-label/BESSCAN ] && break
  sleep 1
done
mount /dev/disk/by-label/BESSCAN /mnt/scan || finish "SCAN_FAILED: could not mount the BESSCAN disk"

# The scanner is the only thing installed; nothing else is changed before the
# evaluation. Network can lag cloud-init's final stage slightly, so retry.
installed=false
for _ in $(seq 1 10); do
  if DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends openscap-scanner \
    || { apt-get update -q && DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends openscap-scanner; }; then
    installed=true
    break
  fi
  sleep 10
done
$installed || finish "SCAN_FAILED: could not install openscap-scanner"

echo "Scanning with $(oscap --version | head -1)"
oscap xccdf eval \
  --tailoring-file /mnt/scan/tailoring.xml \
  --profile "$PROFILE" \
  --results /mnt/scan/results.xml \
  --report /mnt/scan/report.html \
  /mnt/scan/ssg-ubuntu2604-ds.xml > /mnt/scan/oscap.log 2>&1
rc=$?

# r[impl compliance.scan.script-checks]
# The scanner runs script checks from a directory it makes under /tmp, which
# the image mounts noexec, so those rules come back as errors. Judge them again
# in a mount namespace of the scanner's own, where /tmp allows programs to run;
# the instance's own /tmp, and every mount rule above, keep noexec.
errored=$(python3 - /mnt/scan/results.xml << 'PY'
import sys, xml.etree.ElementTree as ET
ns = {"x": "http://checklists.nist.gov/xccdf/1.2"}
for rr in ET.parse(sys.argv[1]).iter("{http://checklists.nist.gov/xccdf/1.2}rule-result"):
    if rr.findtext("x:result", namespaces=ns) in ("error", "unknown"):
        print(rr.get("idref"))
PY
)
if [ -n "$errored" ]; then
  rule_args=()
  for rule in $errored; do rule_args+=(--rule "$rule"); done
  unshare --mount --propagation unchanged sh -c 'mount --make-private /tmp && mount -o remount,bind,exec /tmp && exec "$@"' sh \
    oscap xccdf eval \
      --tailoring-file /mnt/scan/tailoring.xml \
      --profile "$PROFILE" \
      "${rule_args[@]}" \
      --results /mnt/scan/results-rerun.xml \
      /mnt/scan/ssg-ubuntu2604-ds.xml > /mnt/scan/oscap-rerun.log 2>&1 || true
  echo "Judged again with /tmp allowing programs: $(echo "$errored" | wc -l) rules"
fi

# What sits behind the rules that judge the running system rather than the
# image's files, so a reader of the CI log can tell a real finding from an
# artefact of the scan.
{
  prune='( -path /proc -o -path /sys -o -path /mnt/scan -o -path /run/user ) -prune -o'
  echo "## Files without a known owner or group"
  # shellcheck disable=SC2086
  find / $prune \( -nouser -o -nogroup \) -print 2>/dev/null | head -50
  echo "## World-writable files"
  # shellcheck disable=SC2086
  find / $prune -type f -perm -0002 -print 2>/dev/null | head -50
  echo "## Log files readable by others or writable by the group"
  find /var/log -type f -perm /0137 -printf '%m %u:%g %p\n' 2>/dev/null | head -50
  echo "## User start-up files more open than 0740"
  find /root /home -maxdepth 2 -name '.*' -type f -perm /0037 -printf '%m %p\n' 2>/dev/null | head -50
  echo "## AppArmor"
  aa-status 2>&1 | head -20
  echo "## Firewall"
  ufw status verbose 2>&1 | head -30
  echo "## Listening sockets"
  ss -Htulpn 2>&1 | head -30
  echo "## Time sources"
  grep -rhE '^(pool|server|sourcedir)' /etc/chrony 2>&1 | head
} > /mnt/scan/findings.txt 2>&1

# oscap exits 0 when every rule passed and 2 when some failed; anything else
# means the evaluation itself did not complete.
case "$rc" in
  0|2) finish "SCAN_DONE rc=$rc" ;;
  *) tail -20 /mnt/scan/oscap.log; finish "SCAN_FAILED: oscap exited $rc" ;;
esac
