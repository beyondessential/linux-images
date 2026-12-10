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
  /mnt/scan/ssg-ubuntu2404-ds.xml > /mnt/scan/oscap.log 2>&1
rc=$?

# oscap exits 0 when every rule passed and 2 when some failed; anything else
# means the evaluation itself did not complete.
case "$rc" in
  0|2) finish "SCAN_DONE rc=$rc" ;;
  *) tail -20 /mnt/scan/oscap.log; finish "SCAN_FAILED: oscap exited $rc" ;;
esac
