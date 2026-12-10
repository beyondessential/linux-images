linux_only := if os() == "linux" { "" } else { error("Can only run on Linux") }
ubuntu_suite := "resolute"
# Derived from ubuntu_suite — mapping is 1:1, so callers only need to pass
# `ubuntu_suite=...` when building. Override `ubuntu_version=...` on the
# command line if you need to force a different value (e.g. testing pre-release).
ubuntu_version := if ubuntu_suite == "resolute" { "26.04" } else { error("unknown ubuntu_suite (add a mapping to ubuntu_version): " + ubuntu_suite) }
# Tailscale's apt repo can lag new Ubuntu releases during their RC window;
# override `tailscale_suite=<earlier-suite>` when that's the case.
tailscale_suite := ubuntu_suite
arch := "amd64"
variant := "metal"
# Build-time partition size. Metal needs more headroom than cloud because it
# also installs linux-firmware, which is large; resolute's package set in
# particular does not fit in 5G with metal extras. Pi follows metal-style
# headroom (linux-firmware-raspi + Pi firmware blobs in /boot/firmware).
# Both grow at first boot.
image_size := if variant == "cloud" { "5G" } else { "8G" }
qemu_memory := "4096"
qemu_cores := "2"
container_test_filter := ""
try_disk_size := "10G"
# Bounds the reboot loop in `test-boot` (see its recipe for why a plain
# -no-reboot won't do). Override for a slower host, e.g. CI's emulated
# arm64 runners: `just test_boot_timeout=1800 test-boot`.
test_boot_timeout := "1200"
# When "true", test-boot refuses to start unless /dev/kvm is usable, rather
# than silently falling back to much-slower TCG emulation (QEMU's
# "-accel kvm -accel tcg" tries KVM first and moves on to TCG on its own,
# with no error). CI sets this for its amd64 boot tests, which are meant
# to run KVM-accelerated and aren't continue-on-error; left off by default
# so local and arm64 (never KVM-accelerated in CI) runs are unaffected.
require_kvm := "false"
# sudo resets the environment, and the build/test scripts scratch under
# mktemp, so their TMPDIR must be handed over explicitly (CI points it off
# Ubuntu 26.04's RAM-backed /tmp). --preserve-env=TMPDIR is not honoured by
# the CI runners' sudo policy; a VAR=value argument is, like the other
# variables the recipes pass this way. Unset locally, this names mktemp's
# default anyway.
sudo_tmpdir := 'TMPDIR="${TMPDIR:-/tmp}"'

# Mirror for debootstrap: override via env var or `just ubuntu_mirror=...`

ubuntu_mirror := if arch == "arm64" { env("UBUNTU_PORTS_MIRROR", "http://ports.ubuntu.com/ubuntu-ports") } else { env("UBUNTU_MIRROR", "http://nz.archive.ubuntu.com/ubuntu") }

_default:
    @echo "{{ BOLD }}You probably want to run {{ INVERT }}just build{{ NORMAL }}"
    @echo "{{ linux_only }}"
    @just --list
    @echo ""
    @echo "Variable: arch={{ arch }} (amd64, arm64)"
    @echo "Variable: variant={{ variant }} (metal, cloud, pi)"
    @echo "Variable: ubuntu_version={{ ubuntu_version }}"
    @echo "Variable: ubuntu_suite={{ ubuntu_suite }}"
    @echo "Variable: tailscale_suite={{ tailscale_suite }}"
    @echo "Variable: ubuntu_mirror={{ ubuntu_mirror }}"
    @echo "Variable: qemu_memory={{ qemu_memory }}"
    @echo "Variable: qemu_cores={{ qemu_cores }}"
    @echo "Variable: try_disk_size={{ try_disk_size }}"
    @echo "Variable: test_boot_timeout={{ test_boot_timeout }}"
    @echo "Variable: require_kvm={{ require_kvm }}"

_validate-variant:
    #!/usr/bin/env bash
    case "{{ variant }}" in
      metal|cloud) ;;
      pi)
        if [ "{{ arch }}" != "arm64" ]; then
          echo "ERROR: variant=pi requires arch=arm64 (got: {{ arch }})"; exit 1
        fi
        ;;
      *) echo "ERROR: variant must be one of: metal, cloud, pi (got: {{ variant }})"; exit 1 ;;
    esac

_validate-arch:
    #!/usr/bin/env bash
    case "{{ arch }}" in
      amd64|arm64) ;;
      *) echo "ERROR: arch must be one of: amd64, arm64 (got: {{ arch }})"; exit 1 ;;
    esac

# Build date is parameterised so a CI run with parallel matrix entries gets
# the same timestamp across all jobs (otherwise a build crossing midnight
# would produce different filenames between matrix legs and break artifact
# lookups). CI sets BUILD_DATE in a top-level prep job; locally it defaults
# to today's UTC date.
build_date := env("BUILD_DATE", datetime_utc("%Y%m%d"))
filestem := "ubuntu-" + ubuntu_version + "-bes-" + variant + "-" + arch + "-" + build_date
work_dir := "working" / arch
output_arch_dir := "output" / arch
output_dir := output_arch_dir / variant
output_raw := output_dir / filestem + ".img"
output_vmdk := output_dir / filestem + ".vmdk"
output_qcow := output_dir / filestem + ".qcow2"
output_iso := output_arch_dir / "bes-installer-" + ubuntu_version + "-" + arch + ".iso"
output_iso_vdi := output_arch_dir / "bes-installer-" + ubuntu_version + "-" + arch + ".vdi"
iso_base_tarball := work_dir / "iso-base.tar"
iso_rootfs_dir := work_dir / "iso-rootfs"

# Pi 5 EEPROM-config SD artifact (arch-independent)
pi_eeprom_dir := "output" / "pi-eeprom"
pi_eeprom_img := pi_eeprom_dir / "bes-pi-eeprom-config.img"

# --- Rust installer settings ---

cargo_target := if arch == "amd64" { "x86_64-unknown-linux-gnu" } else if arch == "arm64" { "aarch64-unknown-linux-gnu" } else { error("Unsupported architecture") }
installer_bin := "target" / cargo_target / "release" / "bes-installer"

# --- QEMU settings for boot tests ---

qemu_command := if arch == "amd64" { "qemu-system-x86_64" } else if arch == "arm64" { "qemu-system-aarch64" } else { error("Unsupported architecture") }

# arm64: the `virt` machine's default CPU is a 32-bit cortex-a15, so a
# 64-bit model must be named whenever TCG is in play. Neoverse N1 rather
# than `max`: on QEMU < 10 `max` defaults FEAT_Pauth to the architected
# QARMA5 cipher, and Ubuntu's arm64 kernel and userspace sign every return
# address, so under TCG each function return would run an emulated block
# cipher. N1 (ARMv8.2, no pauth/SVE/MTE) sidesteps that and still has the
# LSE atomics and crypto extensions the guest relies on. With KVM on an
# aarch64 host the choice is made explicitly rather than via
# `-accel kvm -accel tcg`: `-cpu host` is KVM-only, so a silent fallback to
# TCG would only fail later and more confusingly.
qemu_accel := if arch == "amd64" { if arch() == "x86_64" { "-accel kvm -accel tcg" } else { "-accel tcg" } } else if arch == "arm64" { if arch() == "aarch64" { if path_exists("/dev/kvm") == "true" { "-accel kvm -machine virt -cpu host" } else { "-accel tcg -machine virt -cpu neoverse-n1" } } else { "-accel tcg -machine virt -cpu neoverse-n1" } } else { error("Unsupported architecture") }
qemu_firmware := if arch == "amd64" { work_dir / "OVMF_CODE.fd" } else if arch == "arm64" { work_dir / "AAVMF_CODE.fd" } else { error("Unsupported architecture") }
qemu_firmvars := if arch == "amd64" { work_dir / "OVMF_VARS.fd" } else if arch == "arm64" { work_dir / "AAVMF_VARS.fd" } else { error("Unsupported architecture") }

# ============================================================
# Installer (Rust TUI)
# ============================================================

# Build the TUI installer binary
installer-build: _validate-arch
    cargo build -p bes-installer --release --target {{ cargo_target }}

# Run installer unit tests
installer-test:
    cargo test -p bes-installer

# Run clippy and fmt checks on the installer
installer-lint:
    cargo fmt --check && cargo clippy -- -D warnings

# ============================================================
# Live ISO
# ============================================================
# Build the ISO base rootfs (debootstrap + packages + OS config).

# Cached: skips if the tarball already exists. This is the slow step.
iso-base: _validate-arch _ensure-dirs
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -f "{{ iso_base_tarball }}" ]; then
      echo "ISO base tarball already exists: {{ iso_base_tarball }} (skipping build)"
      exit 0
    fi
    sudo {{ sudo_tmpdir }} ARCH="{{ arch }}" \
         OUTPUT="{{ iso_base_tarball }}" \
         UBUNTU_SUITE="{{ ubuntu_suite }}" \
         UBUNTU_MIRROR="{{ ubuntu_mirror }}" \
         TAILSCALE_SUITE="{{ tailscale_suite }}" \
         iso/build-iso-base.sh

# Build the live rootfs (unpack base + inject installer + squashfs + verity).

# Cached: skips if the squashfs already exists. Rebuilds when the installer changes.
iso-rootfs: _validate-arch iso-base installer-build _ensure-dirs
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -f "{{ iso_rootfs_dir }}/live/filesystem.squashfs" ]; then
      echo "ISO rootfs already exists: {{ iso_rootfs_dir }} (skipping build)"
      exit 0
    fi
    rm -rf "{{ iso_rootfs_dir }}"
    sudo {{ sudo_tmpdir }} ARCH="{{ arch }}" \
         OUTPUT_DIR="{{ iso_rootfs_dir }}" \
         BASE_TARBALL="{{ iso_base_tarball }}" \
         INSTALLER_BIN="{{ installer_bin }}" \
         iso/build-iso-rootfs.sh

# Assemble the live installer ISO from the cached rootfs + source image.
iso: _validate-arch iso-rootfs
    #!/usr/bin/env bash
    set -euo pipefail

    SOURCE_IMAGE="$(find "{{ output_arch_dir }}" -path '*/cloud/*' -name '*.img.zst' | head -1)"
    if [ -z "$SOURCE_IMAGE" ]; then
      SOURCE_IMAGE="$(find "{{ output_arch_dir }}" -path '*/cloud/*' -name '*.img' | head -1)"
    fi

    if [ -z "$SOURCE_IMAGE" ]; then
      echo "ERROR: need a cloud .img or .img.zst image under {{ output_arch_dir }}"
      echo "Run 'just arch={{ arch }} variant=cloud raw' first."
      exit 1
    fi

    sudo {{ sudo_tmpdir }} ARCH="{{ arch }}" \
         OUTPUT="{{ output_iso }}" \
         ROOTFS_DIR="{{ iso_rootfs_dir }}" \
         SOURCE_IMAGE="$SOURCE_IMAGE" \
         iso/build-iso.sh

# Convert the hybrid ISO to VDI for VirtualBox USB/hard-disk testing.

# r[impl iso.vdi+2]
iso-vdi: iso
    #!/usr/bin/env bash
    set -euo pipefail
    ISO="{{ output_iso }}"
    VDI="{{ output_iso_vdi }}"
    if [ ! -f "$ISO" ]; then
      echo "ERROR: ISO not found: $ISO"
      echo "Run 'just iso' first."
      exit 1
    fi
    rm -f "$VDI"
    echo "Converting $ISO -> $VDI ..."
    qemu-img convert -f raw -O vdi "$ISO" "$VDI"
    echo "VDI: $VDI ($(du -h "$VDI" | cut -f1))"
    echo ""
    echo "Attach in VirtualBox as a USB/hard-disk device (UEFI mode)."

# Requires: qemu-nbd (qemu-utils), nbd kernel module.

# Mount the BESCONF partition from the VDI for editing (simulates USB workflow).
iso-besconf: _validate-arch
    #!/usr/bin/env bash
    set -euo pipefail
    VDI="{{ output_iso_vdi }}"
    BESCONF_PARTUUID="e2bac42b-03a7-5048-b8f5-3f6d22100e77"
    MNT="{{ work_dir }}/besconf-mnt"

    if [ ! -f "$VDI" ]; then
      echo "ERROR: VDI not found: $VDI"
      echo "Run 'just iso-vdi' first."
      exit 1
    fi

    if ! command -v qemu-nbd &>/dev/null; then
      echo "ERROR: qemu-nbd not found (install qemu-utils)"
      exit 1
    fi

    sudo modprobe nbd max_part=16

    # Find a free /dev/nbdN (size 0 in sysfs means disconnected)
    NBD=""
    for dev in /dev/nbd{0..15}; do
      if [ -b "$dev" ] && [ "$(cat "/sys/block/$(basename "$dev")/size" 2>/dev/null)" = "0" ]; then
        NBD="$dev"
        break
      fi
    done
    if [ -z "$NBD" ]; then
      echo "ERROR: no free /dev/nbdN device found"
      exit 1
    fi

    cleanup() {
      echo ""
      echo "Unmounting and disconnecting..."
      sudo umount "$MNT" 2>/dev/null || true
      sudo qemu-nbd --disconnect "$NBD" 2>/dev/null || true
      rmdir "$MNT" 2>/dev/null || true
    }
    trap cleanup EXIT

    sudo qemu-nbd --connect="$NBD" "$VDI"
    sleep 0.5
    sudo partprobe "$NBD"
    sudo udevadm settle --timeout=5

    # Find the BESCONF partition via the well-known PARTUUID symlink
    PART="/dev/disk/by-partuuid/$BESCONF_PARTUUID"
    if [ ! -b "$PART" ]; then
      echo "ERROR: BESCONF partition not found at $PART"
      sudo fdisk -l "$NBD"
      exit 1
    fi

    mkdir -p "$MNT"
    sudo mount -o "uid=$(id -u),gid=$(id -g)" "$PART" "$MNT"

    echo ""
    echo "BESCONF mounted at: $MNT"
    echo "  VDI:       $VDI"
    echo "  Device:    $PART"
    echo ""
    echo "Contents:"
    ls -la "$MNT"
    echo ""
    echo "Spawning shell in $MNT -- exit the shell to unmount."
    (cd "$MNT" && "${SHELL:-/bin/sh}")

# Force-rebuild the ISO base (removes cached tarball first)
iso-base-rebuild: _validate-arch _ensure-dirs
    #!/usr/bin/env bash
    set -euo pipefail
    sudo rm -f "{{ iso_base_tarball }}"
    sudo rm -rf "{{ iso_rootfs_dir }}"
    sudo {{ sudo_tmpdir }} ARCH="{{ arch }}" \
         OUTPUT="{{ iso_base_tarball }}" \
         UBUNTU_SUITE="{{ ubuntu_suite }}" \
         UBUNTU_MIRROR="{{ ubuntu_mirror }}" \
         TAILSCALE_SUITE="{{ tailscale_suite }}" \
         iso/build-iso-base.sh

# Force-rebuild the ISO rootfs (removes cached rootfs, keeps base tarball)
iso-rootfs-rebuild: _validate-arch iso-base installer-build _ensure-dirs
    #!/usr/bin/env bash
    set -euo pipefail
    sudo rm -rf "{{ iso_rootfs_dir }}"
    sudo {{ sudo_tmpdir }} ARCH="{{ arch }}" \
         OUTPUT_DIR="{{ iso_rootfs_dir }}" \
         BASE_TARBALL="{{ iso_base_tarball }}" \
         INSTALLER_BIN="{{ installer_bin }}" \
         iso/build-iso-rootfs.sh

# ============================================================
# Housekeeping
# ============================================================

# Check for all required and optional dependencies
check-deps:
    #!/usr/bin/env bash
    PASS=0
    FAIL=0
    OPTIONAL_FAIL=0

    req() {
      if command -v "$1" >/dev/null 2>&1; then
        echo "  ✓ $1 $(command -v "$1")"
        ((PASS++))
      else
        echo "  ✗ $1 — $2"
        ((FAIL++))
      fi
    }

    opt() {
      if command -v "$1" >/dev/null 2>&1; then
        echo "  ✓ $1 $(command -v "$1")"
        ((PASS++))
      else
        echo "  ○ $1 — $2"
        ((OPTIONAL_FAIL++))
      fi
    }

    echo "=== Required: image build (just raw) ==="
    req debootstrap    "Arch: pacman -S debootstrap / Debian: apt install debootstrap"
    req sgdisk         "Arch: pacman -S gptfdisk / Debian: apt install gdisk"
    req mkfs.vfat      "Arch: pacman -S dosfstools / Debian: apt install dosfstools"
    req mkfs.ext4      "Arch: pacman -S e2fsprogs / Debian: apt install e2fsprogs"
    req mkfs.btrfs     "Arch: pacman -S btrfs-progs / Debian: apt install btrfs-progs"
    req btrfs          "Arch: pacman -S btrfs-progs / Debian: apt install btrfs-progs"
    req losetup        "Arch: pacman -S util-linux / Debian: apt install util-linux"
    req cryptsetup     "Arch: pacman -S cryptsetup / Debian: apt install cryptsetup"
    req partprobe      "Arch: pacman -S parted / Debian: apt install parted"
    req udevadm        "Arch: pacman -S systemd / Debian: apt install udev"
    req truncate       "Arch: pacman -S coreutils / Debian: apt install coreutils"
    req chroot         "Arch: pacman -S coreutils / Debian: apt install coreutils"
    req rsync          "Arch: pacman -S rsync / Debian: apt install rsync"
    echo ""

    echo "=== Required: output (just build) ==="
    req qemu-img       "Arch: pacman -S qemu-img / Debian: apt install qemu-utils"
    req zstd           "Arch: pacman -S zstd / Debian: apt install zstd"
    req sha256sum      "Arch: pacman -S coreutils / Debian: apt install coreutils"
    req jq             "Arch: pacman -S jq / Debian: apt install jq"
    echo ""

    echo "=== Required: testing (just test) ==="
    req shellcheck     "Arch: pacman -S shellcheck / Debian: apt install shellcheck"
    req blkid          "Arch: pacman -S util-linux / Debian: apt install util-linux"
    echo ""

    echo "=== Optional: Pi EEPROM SD artifact (just pi-eeprom-img) ==="
    opt git            "Arch: pacman -S git / Debian: apt install git"
    opt python3        "Arch: pacman -S python / Debian: apt install python3"
    opt mcopy          "Arch: pacman -S mtools / Debian: apt install mtools"
    opt sfdisk         "Arch: pacman -S util-linux / Debian: apt install util-linux"
    echo ""

    echo "=== Optional: boot smoke tests (just test-boot) ==="
    opt qemu-system-x86_64  "Arch: pacman -S qemu-system-x86 / Debian: apt install qemu-system-x86"
    opt qemu-system-aarch64 "Arch: pacman -S qemu-system-aarch64 / Debian: apt install qemu-system-arm"
    opt genisoimage         "Arch: pacman -S cdrtools / Debian: apt install genisoimage"
    if [ -e /dev/kvm ]; then
      echo "  ✓ /dev/kvm is available"
      ((PASS++))
    else
      echo "  ○ /dev/kvm not available — boot tests will be slow or skipped"
      ((OPTIONAL_FAIL++))
    fi

    FIRMWARE_FOUND=0
    for f in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd \
             /usr/share/edk2/x64/OVMF_CODE.4m.fd /usr/share/edk2/x64/OVMF_CODE.fd \
             /usr/share/edk2-ovmf/x64/OVMF_CODE.4m.fd /usr/share/edk2-ovmf/x64/OVMF_CODE.fd; do
      if [ -f "$f" ]; then FIRMWARE_FOUND=1; break; fi
    done
    if [ $FIRMWARE_FOUND -eq 1 ]; then
      echo "  ✓ UEFI firmware found ($f)"
      ((PASS++))
    else
      echo "  ○ UEFI firmware not found — Arch: pacman -S edk2-ovmf / Debian: apt install ovmf"
      ((OPTIONAL_FAIL++))
    fi
    echo ""

    echo "=== Optional: ISO build (just iso) ==="
    opt mksquashfs     "Arch: pacman -S squashfs-tools / Debian: apt install squashfs-tools"
    opt grub-mkimage   "Arch: pacman -S grub / Debian: apt install grub-common"
    opt xorriso        "Arch: pacman -S xorriso / Debian: apt install xorriso"
    echo ""

    echo "=== Optional: installer build (just installer-build) ==="
    if command -v rustup >/dev/null 2>&1; then
      echo "  ✓ rustup $(command -v rustup)"
      ((PASS++))
      if rustup target list --installed 2>/dev/null | grep -q "$(uname -m | sed 's/x86_64/x86_64-unknown-linux-musl/;s/aarch64/aarch64-unknown-linux-musl/')"; then
        echo "  ✓ musl target installed"
        ((PASS++))
      else
        echo "  ○ musl target not installed — run: rustup target add x86_64-unknown-linux-musl"
        ((OPTIONAL_FAIL++))
      fi
    else
      echo "  ○ rustup — install from https://rustup.rs"
      ((OPTIONAL_FAIL++))
    fi
    if [ -f /usr/lib/musl/lib/libc.a ] || [ -f /lib/ld-musl-x86_64.so.1 ] || [ -f /lib/ld-musl-aarch64.so.1 ]; then
      echo "  ✓ musl libc found"
      ((PASS++))
    else
      echo "  ○ musl libc — Arch: pacman -S musl / Debian: apt install musl-tools"
      ((OPTIONAL_FAIL++))
    fi
    echo ""

    echo "=== Optional: cross-architecture builds ==="
    if [ -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
      echo "  ✓ binfmt qemu-aarch64 registered"
      ((PASS++))
    else
      echo "  ○ binfmt qemu-aarch64 not registered — Arch: pacman -S qemu-user-static-binfmt / Debian: apt install qemu-user-static binfmt-support"
      ((OPTIONAL_FAIL++))
    fi
    echo ""

    echo "=============================="
    echo "$PASS found, $FAIL missing, $OPTIONAL_FAIL optional missing"
    echo "=============================="
    if [ $FAIL -gt 0 ]; then
      echo "Install the missing required tools above before building."
      exit 1
    fi
    if [ $OPTIONAL_FAIL -gt 0 ]; then
      echo "Optional tools are only needed for specific tasks — see labels above."
    fi

tmpfs_size := "75%"

# Mount a tmpfs over the working directory to keep intermediate build artifacts in RAM.

# Default size is 75% of physical RAM; override with: just tmpfs_size=32G setup-workdir
setup-workdir:
    #!/usr/bin/env bash
    set -euo pipefail
    WORKDIR="{{ work_dir }}"
    mkdir -p "$WORKDIR"
    if mountpoint -q "$WORKDIR"; then
      echo "tmpfs is already mounted on $WORKDIR"
      mount | grep " on $(realpath "$WORKDIR") "
      exit 0
    fi
    sudo mount -t tmpfs -o size={{ tmpfs_size }},mode=0755 tmpfs "$WORKDIR"
    echo "Mounted tmpfs (size={{ tmpfs_size }}) on $WORKDIR"
    echo ""
    echo "To also redirect temp files from build scripts, export TMPDIR:"
    echo "  export TMPDIR=\"$(realpath "$WORKDIR")\""
    echo ""
    echo "To unmount later: just teardown-workdir"

# Unmount the tmpfs from the working directory. Warns if builds left mounts inside.
teardown-workdir:
    #!/usr/bin/env bash
    set -euo pipefail
    WORKDIR="{{ work_dir }}"
    if ! mountpoint -q "$WORKDIR"; then
      echo "$WORKDIR is not a mountpoint — nothing to do"
      exit 0
    fi
    # Check for child mounts (e.g. leftover chroot bind-mounts)
    CHILD_MOUNTS="$(findmnt -R -n -o TARGET "$WORKDIR" | tail -n +2 || true)"
    if [ -n "$CHILD_MOUNTS" ]; then
      echo "WARNING: child mounts still exist under $WORKDIR:"
      echo "$CHILD_MOUNTS"
      echo ""
      echo "Clean them up first (e.g. just clean) or force with:"
      echo "  sudo umount -R $WORKDIR"
      exit 1
    fi
    sudo umount "$WORKDIR"
    echo "Unmounted tmpfs from $WORKDIR"

# Remove all build artifacts
clean:
    mkdir -p "{{ work_dir }}" "{{ output_arch_dir }}"
    sudo rm -rf "{{ work_dir }}/iso-rootfs/live" || true
    rm -rf "{{ work_dir }}"/* "{{ output_arch_dir }}"/* || true

# ============================================================
# Image building (Phase 1)
# ============================================================
# Build a raw disk image via debootstrap + chroot

# r[image.output.raw]
raw: _validate-variant _validate-arch _ensure-dirs
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -f "{{ output_raw }}" ]; then
      echo "Raw image already exists: {{ output_raw }} (skipping build)"
      exit 0
    fi
    if [ -f "{{ output_raw }}.zst" ]; then
      echo "Decompressing {{ output_raw }}.zst -> {{ output_raw }}"
      zstd -d --keep "{{ output_raw }}.zst" -o "{{ output_raw }}"
      exit 0
    fi
    echo "Building raw image: {{ output_raw }}"
    sudo {{ sudo_tmpdir }} ARCH="{{ arch }}" \
         VARIANT="{{ variant }}" \
         OUTPUT="{{ output_raw }}" \
         IMAGE_SIZE="{{ image_size }}" \
         UBUNTU_SUITE="{{ ubuntu_suite }}" \
         UBUNTU_MIRROR="{{ ubuntu_mirror }}" \
         TAILSCALE_SUITE="{{ tailscale_suite }}" \
         image/build.sh

# Convert raw image to VMDK (streamOptimized)

# r[image.output.vmdk]
vmdk: raw
    qemu-img convert -f raw -O vmdk -o subformat=streamOptimized "{{ output_raw }}" "{{ output_vmdk }}"

# Convert raw image to qcow2 (zstd compressed)

# r[image.output.qcow2]
qcow: raw
    qemu-img convert -f raw -O qcow2 -o compression_type=zstd "{{ output_raw }}" "{{ output_qcow }}"

# Compress raw image with zstd
compress:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -f "{{ output_raw }}.zst" ] && [ ! -f "{{ output_raw }}" ]; then
      echo "Already compressed: {{ output_raw }}.zst (skipping)"
      exit 0
    fi
    zstd -6 --rm -o '{{ output_raw }}.zst' '{{ output_raw }}'

# Generate SHA256 checksums for all outputs

# r[image.output.checksum]
checksum:
    cd "{{ output_dir }}" && sha256sum ubuntu-*-bes-*.* | tee SHA256SUMS

# Build everything: raw + vmdk + qcow2 + compress + checksum
build: vmdk qcow && compress checksum

# Pi images are flashed to SD/USB/NVMe, so the vmdk/qcow2 conversions don't apply.

# Build pi-only artifacts: raw + compress + checksum
pi-build: raw && compress checksum

# ============================================================
# Pi 5 EEPROM-config SD artifact
# ============================================================
# A standalone SD-card artifact that flashes the Pi 5 EEPROM with a known
# bootloader config and reboots. Independent of the OS image variants.

# r[impl image.pi-eeprom-sd.artifact]
# Build the loose files (recovery.bin, pieeprom.upd, pieeprom.sig).
pi-eeprom:
    @mkdir -p "{{ pi_eeprom_dir }}"
    OUTPUT_DIR="{{ pi_eeprom_dir }}" image/build-pi-eeprom-sd.sh

# Build loose files + flashable .img + zstd-compressed copy.
pi-eeprom-img:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p "{{ pi_eeprom_dir }}"
    OUTPUT_DIR="{{ pi_eeprom_dir }}" \
        IMAGE_OUTPUT="{{ pi_eeprom_img }}" \
        image/build-pi-eeprom-sd.sh
    zstd -6 -f -o "{{ pi_eeprom_img }}.zst" "{{ pi_eeprom_img }}"
    ( cd "{{ pi_eeprom_dir }}" && sha256sum recovery.bin pieeprom.upd pieeprom.sig $(basename "{{ pi_eeprom_img }}") $(basename "{{ pi_eeprom_img }}").zst > SHA256SUMS )
    ls -lh "{{ pi_eeprom_dir }}"

# r[verify image.pi-eeprom-sd.artifact]
test-pi-eeprom:
    tests/test-pi-eeprom-sd.sh "{{ pi_eeprom_dir }}" "{{ pi_eeprom_img }}"

# Build all variants for the current architecture (pi only on arm64)
build-all-variants:
    #!/usr/bin/env bash
    set -euo pipefail
    just arch={{ arch }} variant=metal build
    just arch={{ arch }} variant=cloud build
    if [ "{{ arch }}" = "arm64" ]; then
        just arch=arm64 variant=pi pi-build
    fi

# Build all variants for all architectures
build-all:
    just arch=amd64 variant=metal build
    just arch=amd64 variant=cloud build
    just arch=arm64 variant=metal build
    just arch=arm64 variant=cloud build
    just arch=arm64 variant=pi pi-build
    just pi-eeprom-img

# Verify output formats and checksums

# r[verify image.output.raw] r[verify image.output.vmdk] r[verify image.output.qcow2] r[verify image.output.checksum]
verify-outputs: _validate-variant _validate-arch
    scripts/verify-outputs.sh "{{ output_dir }}" "{{ filestem }}" "{{ variant }}"

# ============================================================
# Testing
# ============================================================

# Run shellcheck on all shell scripts
test-shellcheck:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "Running shellcheck..."
    find image/ tests/ scripts/ iso/ -name '*.sh' -type f -print0 | xargs -0 shellcheck -x --severity=error
    shellcheck -x --severity=error image/files/grow-root-filesystem image/files/ts-up image/files/bes-tailscale-firstboot-auth iso/rootfs-files/usr/local/bin/bes-installer-wrapper
    echo "All scripts passed shellcheck."

# Verify image structure by loopback-mounting (requires sudo)
test-structure: _ensure-raw
    sudo {{ sudo_tmpdir }} tests/test-image-structure.sh "{{ output_raw }}" "{{ variant }}" "{{ arch }}"

# Verify ISO structure without booting (requires sudo)
iso-test-structure: _validate-arch
    #!/usr/bin/env bash
    set -euo pipefail
    ISO="{{ output_iso }}"
    if [ ! -f "$ISO" ]; then
      echo "ERROR: ISO not found: $ISO"
      echo "Run 'just iso' first to build the ISO."
      exit 1
    fi
    sudo {{ sudo_tmpdir }} tests/test-iso-structure.sh "$ISO" "{{ arch }}" "{{ installer_bin }}"

# Prepare QEMU firmware files for boot tests
_prepare-firmware: _ensure-dirs
    #!/usr/bin/env bash
    set -euo pipefail

    if [ "{{ arch }}" == "amd64" ]; then
      OVMF_CODE=""
      OVMF_VARS=""
      # Preference order: today's Ubuntu/Debian `ovmf` package and Arch's
      # edk2-ovmf both rebase on 4M-sized images but spell the suffix
      # differently (OVMF_CODE_4M.fd vs OVMF_CODE.4m.fd); the plain name is
      # kept for distros that still ship the older 2M image. Matching by
      # exact basename (not an `OVMF_CODE*.fd` glob) means this never picks
      # up a Secure Boot, MS, or snakeoil variant, and VARS is always taken
      # from the same directory as the CODE file just picked, so the pair
      # can't end up mismatched.
      code_names=(OVMF_CODE_4M.fd OVMF_CODE.4m.fd OVMF_CODE.fd)
      vars_names=(OVMF_VARS_4M.fd OVMF_VARS.4m.fd OVMF_VARS.fd)
      for i in "${!code_names[@]}"; do
        mapfile -t matches < <(find /usr/share -name "${code_names[$i]}" 2>/dev/null | sort)
        candidate="${matches[0]:-}"
        [ -n "$candidate" ] || continue
        vars_candidate="$(dirname "$candidate")/${vars_names[$i]}"
        if [ -f "$vars_candidate" ]; then
          OVMF_CODE="$candidate"
          OVMF_VARS="$vars_candidate"
          break
        fi
      done
      if [ -z "$OVMF_CODE" ]; then
        echo "ERROR: no matching OVMF_CODE.fd/OVMF_VARS.fd pair found (tried _4M, .4m, and plain names). Install: apt-get install ovmf (Debian/Ubuntu) or pacman -S edk2-ovmf (Arch)"
        exit 1
      fi
      ln -sf "$OVMF_CODE" "{{ qemu_firmware }}"
      cp "$OVMF_VARS" "{{ qemu_firmvars }}"

    elif [ "{{ arch }}" == "arm64" ]; then
      AAVMF_CODE=""
      AAVMF_VARS=""
      # Same pairing hazard as amd64: search exact basenames in preference
      # order and take VARS from the CODE match's own directory, rather than
      # an independent search, so CODE and VARS can't come from different
      # packages or directories.
      code_names=(AAVMF_CODE.fd QEMU_CODE.fd QEMU_EFI.fd)
      vars_names=(AAVMF_VARS.fd QEMU_VARS.fd QEMU_VARS.fd)
      for i in "${!code_names[@]}"; do
        mapfile -t matches < <(find /usr/share -name "${code_names[$i]}" 2>/dev/null | sort)
        candidate="${matches[0]:-}"
        [ -n "$candidate" ] || continue
        vars_candidate="$(dirname "$candidate")/${vars_names[$i]}"
        if [ -f "$vars_candidate" ]; then
          AAVMF_CODE="$candidate"
          AAVMF_VARS="$vars_candidate"
          break
        fi
      done
      if [ -z "$AAVMF_CODE" ]; then
        echo "ERROR: no matching AAVMF/QEMU EFI firmware pair found. Install: apt-get install qemu-efi-aarch64"
        exit 1
      fi
      ln -sf "$AAVMF_CODE" "{{ qemu_firmware }}"
      cp "$AAVMF_VARS" "{{ qemu_firmvars }}"
    fi

# Create a cloud-init NoCloud ISO for boot testing
_make-test-cloud-init: _ensure-dirs
    #!/usr/bin/env bash
    set -euo pipefail

    CI_DIR="{{ work_dir }}/cidata"
    rm -rf "$CI_DIR"
    mkdir -p "$CI_DIR"

    cat > "$CI_DIR/meta-data" << 'EOF'
    instance-id: test-boot
    local-hostname: test-boot
    EOF

    # The in-guest identity-rotation checks need the same blkid/cryptsetup
    # reader functions the build and the initramfs rotation module use
    # (bes-identity-lib.sh), so they aren't re-derived a third time. Dracut
    # only installs that file into the initramfs (inst_simple in
    # module-setup.sh), which is discarded after switch-root, so it isn't
    # on the booted rootfs to source directly — ship the repo's own copy
    # in over cloud-init instead.
    IDENTITY_LIB="{{ justfile_directory() }}/image/files/dracut/modules.d/90bes-identity/bes-identity-lib.sh"

    # The smoke test itself lives at tests/boot-smoke-test.sh rather than
    # inline here: tracey's scan (.config/tracey/config.styx) and
    # `just test-shellcheck` both cover tests/*.sh but not the justfile, so
    # a script embedded in this recipe can carry r[verify ...] annotations
    # that neither tool will ever see.
    SMOKE_TEST="{{ justfile_directory() }}/tests/boot-smoke-test.sh"

    LIB_B64="$(base64 -w0 "$IDENTITY_LIB")"
    SCRIPT_B64="$(base64 -w0 "$SMOKE_TEST")"

    # write_files with base64 encoding sidesteps YAML indentation/escaping
    # entirely for content this size. cloud-init's runcmd module always
    # wraps every runcmd entry into one /bin/sh script, but a list-form
    # entry's argv is executed directly rather than interpreted inline —
    # here that's `bash /root/boot-smoke-test.sh`, which runs the script
    # under bash regardless of the wrapping sh.
    cat > "$CI_DIR/user-data" << CLOUDINIT
    #cloud-config
    write_files:
      - path: /root/bes-identity-lib.sh
        encoding: b64
        content: $LIB_B64
        permissions: '0644'
      - path: /root/boot-smoke-test.sh
        encoding: b64
        content: $SCRIPT_B64
        permissions: '0755'
    runcmd:
      - [bash, /root/boot-smoke-test.sh]
    CLOUDINIT

    # Build the NoCloud ISO
    genisoimage -output "{{ work_dir }}/cidata.iso" \
      -volid cidata -joliet -rock \
      "$CI_DIR/meta-data" "$CI_DIR/user-data"

# Boot the image in QEMU and run cloud-init smoke tests
test-boot: _ensure-raw _prepare-firmware _make-test-cloud-init
    #!/usr/bin/env bash
    set -euo pipefail

    # QEMU's "-accel kvm -accel tcg" falls back to TCG silently on its own
    # if KVM isn't usable — no error, just a much slower run (a real problem
    # for a bounded timeout). When the caller asserts KVM is required (CI's
    # amd64 boot tests), fail fast here instead of finding out from a
    # timeout after copying and growing the test image.
    if [ "{{ require_kvm }}" = "true" ] && { [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; }; then
      echo "ERROR: require_kvm=true but /dev/kvm is not usable (need read+write)" >&2
      exit 1
    fi

    # Make a copy so we don't modify the original. The copy grows to the
    # full resized size as the guest fills it, so it is removed however the
    # run ends; the serial log is kept.
    TEST_IMAGE="{{ work_dir }}/test-boot.img"
    trap 'rm -f "$TEST_IMAGE"' EXIT
    cp "{{ output_raw }}" "$TEST_IMAGE"

    # Grow the test image so grow-root-filesystem has something to do
    qemu-img resize "$TEST_IMAGE" 12G

    SERIAL_LOG="{{ work_dir }}/test-boot-serial.log"
    # serial-getty@ttyS0 starts once the guest reaches a login prompt and
    # hangs up the console device, silently discarding anything the smoke
    # test still had open on it — so the pass/fail verdict travels over its
    # own virtio-serial port instead (see tests/boot-smoke-test.sh) and is
    # graded from this file, never from the serial console. Truncate/remove
    # it before the run so a stale file from a previous run can never be
    # mistaken for this one's result; QEMU's file chardev also truncates on
    # open, but that's not a substitute for starting clean here.
    RESULTS_LOG="{{ work_dir }}/test-boot-results.log"
    rm -f "$RESULTS_LOG"
    # The rotation module reboots once on GRUB variants (metal, cloud) to
    # repair grub.cfg after rotating the identifiers it references — see
    # r[image.identity.grub-repair] — so we can't pass QEMU -no-reboot
    # (it would end the run at that reboot). Instead we let QEMU reboot
    # freely and rely on this timeout to bound a reboot loop, sized for
    # that one reboot plus, on the encrypted variants, the first-boot
    # re-encryption of the image-sized LUKS volume (which runs before the
    # root is grown, so the resize above does not add to it). Fully-emulated
    # hosts (no KVM, e.g. CI's arm64 runners) run this much slower still,
    # so the bound is overridable:
    # `just test_boot_timeout=1800 test-boot`.
    TIMEOUT={{ test_boot_timeout }}

    echo "Booting image in QEMU (timeout: ${TIMEOUT}s)..."
    echo "Serial log: $SERIAL_LOG"
    echo "Results log: $RESULTS_LOG"

    timeout "$TIMEOUT" \
      {{ qemu_command }} {{ qemu_accel }} \
      -m {{ qemu_memory }} \
      -smp {{ qemu_cores }} \
      -nographic \
      -serial mon:stdio \
      -drive if=pflash,format=raw,readonly=on,file="{{ qemu_firmware }}" \
      -drive if=pflash,format=raw,file="{{ qemu_firmvars }}" \
      -drive file="$TEST_IMAGE",format=raw,if=virtio \
      -drive file="{{ work_dir }}/cidata.iso",format=raw,if=virtio \
      -netdev user,id=net0 \
      -device virtio-net-pci,netdev=net0,romfile= \
      -device virtio-serial-pci \
      -chardev file,id=results,path="$RESULTS_LOG" \
      -device virtserialport,chardev=results,name=bes.test-results \
      2>&1 | tee "$SERIAL_LOG" || true

    echo ""
    echo "=== Checking test results ==="

    if grep -q "TEST_SUCCESS" "$RESULTS_LOG" 2>/dev/null; then
      echo "Boot smoke test PASSED"
      exit 0
    elif grep -q "TEST_FAILURE" "$RESULTS_LOG" 2>/dev/null; then
      echo "Boot smoke test FAILED"
      grep "FAIL:" "$RESULTS_LOG" || true
      exit 1
    else
      echo "Boot smoke test TIMED OUT or did not complete"
      echo "Last 30 lines of serial log:"
      tail -30 "$SERIAL_LOG" 2>/dev/null || true
      echo "Last 30 lines of results log:"
      tail -30 "$RESULTS_LOG" 2>/dev/null || true
      exit 1
    fi

# Build the ComplianceAsCode data stream that the compliance scan evaluates
compliance-content:
    scripts/build-scap-content.sh working/scap

# Regenerate compliance/tailoring.xml and HARDENING.md from compliance/register.toml
compliance-docs: compliance-content
    python3 scripts/compliance.py generate --ds working/scap/ssg-ubuntu2404-ds.xml

# Check that compliance/tailoring.xml and HARDENING.md match compliance/register.toml
compliance-docs-check: compliance-content
    python3 scripts/compliance.py generate --ds working/scap/ssg-ubuntu2404-ds.xml --check

# Test the compliance register tooling against the built content
test-compliance-tooling: compliance-content
    tests/test-compliance-tooling.sh working/scap/ssg-ubuntu2404-ds.xml

# Results land in working/<arch>/compliance-<variant>/.
# Boot the image in QEMU and scan it against CIS Level 1 - Server as tailored by the register
test-compliance: _ensure-raw _prepare-firmware compliance-content
    #!/usr/bin/env bash
    set -euo pipefail

    if [ "{{ require_kvm }}" = "true" ] && { [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; }; then
      echo "ERROR: require_kvm=true but /dev/kvm is not usable (need read+write)" >&2
      exit 1
    fi

    SCAN_DIR="{{ work_dir }}/compliance-{{ variant }}"
    rm -rf "$SCAN_DIR"
    mkdir -p "$SCAN_DIR/cidata"

    # cloud-init seed: the scan script, run once on first boot. See
    # _make-test-cloud-init for why the script is shipped base64-encoded.
    cat > "$SCAN_DIR/cidata/meta-data" << 'EOF'
    instance-id: compliance-scan
    local-hostname: compliance-scan
    EOF
    SCRIPT_B64="$(base64 -w0 "{{ justfile_directory() }}/tests/compliance-scan.sh")"
    cat > "$SCAN_DIR/cidata/user-data" << CLOUDINIT
    #cloud-config
    write_files:
      - path: /root/compliance-scan.sh
        encoding: b64
        content: $SCRIPT_B64
        permissions: '0755'
    runcmd:
      - [bash, /root/compliance-scan.sh]
    CLOUDINIT
    genisoimage -quiet -output "$SCAN_DIR/cidata.iso" -volid cidata -joliet -rock \
      "$SCAN_DIR/cidata/meta-data" "$SCAN_DIR/cidata/user-data"

    # A FAT disk carries the content in and the results out, so the host can
    # read them after the guest powers off without mounting anything.
    export MTOOLS_SKIP_CHECK=1
    SCAN_DISK="$SCAN_DIR/scan.img"
    truncate -s 256M "$SCAN_DISK"
    mkfs.vfat -n BESSCAN "$SCAN_DISK" > /dev/null
    mcopy -i "$SCAN_DISK" working/scap/ssg-ubuntu2404-ds.xml compliance/tailoring.xml ::
    # The script checks (SCE) are found next to the data stream; without them
    # the rules that only have a script check come back as errors.
    mcopy -s -i "$SCAN_DISK" working/scap/ubuntu2404 ::

    TEST_IMAGE="{{ work_dir }}/test-compliance.img"
    trap 'rm -f "$TEST_IMAGE"' EXIT
    cp "{{ output_raw }}" "$TEST_IMAGE"
    qemu-img resize "$TEST_IMAGE" 12G

    RESULTS_LOG="$SCAN_DIR/results.log"
    SERIAL_LOG="$SCAN_DIR/serial.log"
    echo "Booting image for the compliance scan (timeout: {{ test_boot_timeout }}s)..."
    timeout "{{ test_boot_timeout }}" \
      {{ qemu_command }} {{ qemu_accel }} \
      -m {{ qemu_memory }} \
      -smp {{ qemu_cores }} \
      -nographic \
      -serial mon:stdio \
      -drive if=pflash,format=raw,readonly=on,file="{{ qemu_firmware }}" \
      -drive if=pflash,format=raw,file="{{ qemu_firmvars }}" \
      -drive file="$TEST_IMAGE",format=raw,if=virtio \
      -drive file="$SCAN_DIR/cidata.iso",format=raw,if=virtio \
      -drive file="$SCAN_DISK",format=raw,if=virtio \
      -netdev user,id=net0 \
      -device virtio-net-pci,netdev=net0,romfile= \
      -device virtio-serial-pci \
      -chardev file,id=results,path="$RESULTS_LOG" \
      -device virtserialport,chardev=results,name=bes.test-results \
      > "$SERIAL_LOG" 2>&1 || true

    if ! grep -q "SCAN_DONE" "$RESULTS_LOG" 2>/dev/null; then
      echo "Compliance scan did not complete"
      tail -30 "$RESULTS_LOG" 2>/dev/null || true
      echo "Last 30 lines of serial log:"
      tail -30 "$SERIAL_LOG" 2>/dev/null || true
      exit 1
    fi

    mcopy -n -o -i "$SCAN_DISK" ::results.xml ::report.html ::oscap.log ::findings.txt "$SCAN_DIR/"
    rm -f "$SCAN_DIR/results-rerun.xml"
    mcopy -n -o -i "$SCAN_DISK" ::results-rerun.xml ::oscap-rerun.log "$SCAN_DIR/" 2>/dev/null || true
    rm -f "$SCAN_DISK"
    RERUN=""
    [ -f "$SCAN_DIR/results-rerun.xml" ] && RERUN="$SCAN_DIR/results-rerun.xml"
    python3 scripts/compliance.py summary \
      --ds working/scap/ssg-ubuntu2404-ds.xml \
      --results "$SCAN_DIR/results.xml" \
      ${RERUN:+--rerun "$RERUN"} \
      --name "{{ variant }}, {{ arch }}" > "$SCAN_DIR/summary.md"
    cat "$SCAN_DIR/summary.md"
    echo "::group::What the system-wide rules found"
    cat "$SCAN_DIR/findings.txt"
    echo "::endgroup::"

# Run E2E install test: boot ISO in QEMU, auto-install to blank disk, verify
test-e2e: _validate-variant _validate-arch
    #!/usr/bin/env bash
    set -euo pipefail
    ISO="{{ output_iso }}"
    if [ ! -f "$ISO" ]; then
      echo "ERROR: ISO not found: $ISO"
      echo "Run 'just iso' first to build the live installer."
      exit 1
    fi
    if [ ! -e /dev/kvm ]; then
      echo "ERROR: KVM required for E2E tests"
      exit 1
    fi
    sudo {{ sudo_tmpdir }} tests/test-e2e-install.sh "$ISO" "{{ variant }}" "{{ arch }}"

# Run container-based installer integration tests.
# Override filter: just container_test_filter=metal-tpm-swtpm test-container-install

# Accepts: "metal", "cloud", a scenario name, or a substring.
test-container-install: _validate-arch
    #!/usr/bin/env bash
    set -euo pipefail
    ISO="{{ output_iso }}"
    if [ ! -f "$ISO" ]; then
      echo "ERROR: ISO not found: $ISO"
      echo "Run 'just iso' first to build the live installer."
      exit 1
    fi
    if ! command -v systemd-nspawn &>/dev/null; then
      echo "ERROR: systemd-nspawn required (install systemd-container)"
      exit 1
    fi
    sudo {{ sudo_tmpdir }} tests/test-container-install-all.sh "$ISO" "{{ arch }}" "{{ container_test_filter }}"

# Run container isolation test: verify that no host block devices are

# visible inside a systemd-nspawn container. Does not run the installer.
test-container-isolation: _validate-arch
    #!/usr/bin/env bash
    set -euo pipefail
    ISO="{{ output_iso }}"
    if [ ! -f "$ISO" ]; then
      echo "ERROR: ISO not found: $ISO"
      echo "Run 'just iso' first to build the live installer."
      exit 1
    fi
    if ! command -v systemd-nspawn &>/dev/null; then
      echo "ERROR: systemd-nspawn required (install systemd-container)"
      exit 1
    fi
    sudo {{ sudo_tmpdir }} tests/test-container-isolation.sh "$ISO"

# Launch the interactive TUI installer inside a systemd-nspawn container
# with a loopback target disk, for manual testing without a VM.
# The installer is always rebuilt first, so local code changes are picked
# up without rebuilding the entire ISO.

# Override disk size: just try_disk_size=20G try-installer
try-installer: _validate-arch installer-build
    #!/usr/bin/env bash
    set -euo pipefail
    ISO="{{ output_iso }}"
    if [ ! -f "$ISO" ]; then
      echo "ERROR: ISO not found: $ISO"
      echo "Run 'just iso' first to build the live installer."
      exit 1
    fi
    if ! command -v systemd-nspawn &>/dev/null; then
      echo "ERROR: systemd-nspawn required (install systemd-container)"
      exit 1
    fi
    sudo {{ sudo_tmpdir }} tests/try-installer-interactive.sh "$ISO" "{{ arch }}" "{{ try_disk_size }}" "{{ installer_bin }}"

# Run all tests (structure + installer + boot if KVM available)
test: test-shellcheck installer-test test-structure
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -e /dev/kvm ]; then
      echo "KVM available — running boot test..."
      just arch={{ arch }} variant={{ variant }} test-boot
    else
      echo "KVM not available — skipping boot test"
    fi

# ============================================================
# Helpers
# ============================================================

_ensure-dirs:
    @mkdir -p "{{ work_dir }}" "{{ output_dir }}"

# Ensure the raw image exists, decompressing from .zst if needed
_ensure-raw: _validate-variant _validate-arch _ensure-dirs
    #!/usr/bin/env bash
    set -euo pipefail
    if [ -f "{{ output_raw }}" ]; then
      exit 0
    fi
    if [ -f "{{ output_raw }}.zst" ]; then
      echo "Decompressing {{ output_raw }}.zst -> {{ output_raw }}"
      zstd -d --keep "{{ output_raw }}.zst" -o "{{ output_raw }}"
      exit 0
    fi
    echo "ERROR: no raw image found (looked for {{ output_raw }} and {{ output_raw }}.zst)"
    echo "Run 'just raw' first to build the image."
    exit 1
