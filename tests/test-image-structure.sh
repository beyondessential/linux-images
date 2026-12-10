#!/bin/bash
# Loopback-mount a built image and verify its structure without booting.
# This runs in CI without KVM.
#
# Usage: test-image-structure.sh <image.img> <variant> <arch>
#   variant: metal | cloud | pi
#   arch:    amd64 | arm64
set -euo pipefail

IMAGE="${1:?Usage: $0 <image.img> <variant> <arch>}"
VARIANT="${2:?Usage: $0 <image.img> <variant> <arch>}"
ARCH="${3:?Usage: $0 <image.img> <variant> <arch>}"

PASS=0
FAIL=0
ERRORS=()

pass() {
    local desc="$1"
    echo "  PASS: $desc"
    PASS=$((PASS + 1))
}

fail() {
    local desc="$1"
    echo "  FAIL: $desc"
    ERRORS+=("$desc")
    FAIL=$((FAIL + 1))
}

check() {
    local desc="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        pass "$desc"
    else
        fail "$desc"
    fi
}

check_not() {
    local desc="$1"
    shift
    if ! "$@" >/dev/null 2>&1; then
        pass "$desc"
    else
        fail "$desc"
    fi
}

matches() {
    [[ "$1" =~ $2 ]]
}

# Assert a driver is available at boot. A driver compiled into the kernel needs
# no initramfs entry and is always loaded, so it satisfies the requirement just
# as an included module does — Ubuntu builds the virtio family that way, and a
# .ko search can never find those. Both failure branches name the cause: either
# dracut left out a module the kernel has, or this kernel has no such driver at
# all (typically an arch that does not build it).
check_initrd_module() {
    local mod="$1"
    if printf '%s\n' "$INITRD_MODULES" | grep -qxF "$mod"; then
        pass "initramfs provides $mod"
    elif printf '%s\n' "$KERNEL_BUILTIN" | grep -qxF "$mod"; then
        pass "initramfs provides $mod (built into the kernel)"
    elif printf '%s\n' "$KERNEL_MODULE_TREE" | grep -qxF "$mod"; then
        fail "initramfs provides $mod (module exists for this kernel but dracut did not include it)"
    else
        fail "initramfs provides $mod (this kernel has no such module or builtin)"
    fi
}

# Compare two dotted version strings: returns 0 (true) if $1 >= $2
version_ge() {
    printf '%s\n%s\n' "$2" "$1" | sort -V -C
}

# Query a package version from the chroot and check it meets a minimum.
# Usage: check_pkg_version <package> <min_version> <tracey_tag>
check_pkg_version() {
    local pkg="$1" min="$2" tag="$3"
    # shellcheck disable=SC2016 # ${Version} is a dpkg format string
    local ver
    ver="$(chroot "$MNT" dpkg-query -W -f='${Version}\n' "$pkg" 2>/dev/null || true)"
    if [ -z "$ver" ]; then
        fail "$tag: $pkg is installed"
        return
    fi
    # Strip epoch (e.g. "2:5.3.1-1" -> "5.3.1-1") and debian revision
    local upstream
    upstream="${ver#*:}"       # remove epoch
    upstream="${upstream%%-*}" # remove debian revision
    if version_ge "$upstream" "$min"; then
        pass "$tag: $pkg version $ver >= $min"
    else
        fail "$tag: $pkg version $ver >= $min"
    fi
}

# --- Pre-flight ---
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: must run as root (need losetup/mount)"
    exit 1
fi

if [ ! -f "$IMAGE" ]; then
    echo "ERROR: image not found: $IMAGE"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PACKAGES_FILE="$REPO_ROOT/image/packages.sh"

# shellcheck source=image/files/dracut/modules.d/90bes-identity/bes-identity-lib.sh
source "$REPO_ROOT/image/files/dracut/modules.d/90bes-identity/bes-identity-lib.sh"

echo "=============================="
echo "Image Structure Verification"
echo "=============================="
echo "Image:   $IMAGE"
echo "Variant: $VARIANT"
echo "Arch:    $ARCH"
echo "=============================="
echo ""

# ============================================================
# State tracking for cleanup
# ============================================================
LOOP_DEVICE=""
MNT="/mnt/test-image-$$"
LUKS_NAME="test-root-$$"
ROOT_MOUNTED=0
PG_MOUNTED=0
BOOT_MOUNTED=0
EFI_MOUNTED=0

# shellcheck disable=SC2329 # invoked via trap
cleanup() {
    set +e
    [ "$EFI_MOUNTED" -eq 1 ]  && umount "$MNT/boot/efi" 2>/dev/null
    [ "$EFI_MOUNTED" -eq 1 ]  && umount "$MNT/boot/firmware" 2>/dev/null
    [ "$BOOT_MOUNTED" -eq 1 ] && umount "$MNT/boot" 2>/dev/null
    [ "$PG_MOUNTED" -eq 1 ]   && umount "$MNT/var/lib/postgresql" 2>/dev/null
    [ "$ROOT_MOUNTED" -eq 1 ] && umount "$MNT" 2>/dev/null
    if [ "$VARIANT" = "metal" ] || [ "$VARIANT" = "pi" ]; then
        cryptsetup close "$LUKS_NAME" 2>/dev/null
    fi
    [ -n "$LOOP_DEVICE" ] && losetup -d "$LOOP_DEVICE" 2>/dev/null
    rmdir "$MNT" 2>/dev/null
}
trap cleanup EXIT

# ============================================================
# 1. Partition table checks
# ============================================================
echo "--- Partition Table ---"

LOOP_DEVICE="$(losetup -f --show -P "$IMAGE")"
partprobe "$LOOP_DEVICE" 2>/dev/null || true
udevadm settle 2>/dev/null || true
sleep 1

# r[verify image.partition.table]
PTTYPE="$(blkid -o value -s PTTYPE "$LOOP_DEVICE" 2>/dev/null || true)"
check "partition table is GPT" [ "$PTTYPE" = "gpt" ]

# r[verify image.partition.count]
PART_COUNT="$(lsblk -ln -o NAME "$LOOP_DEVICE" | grep -c "^$(basename "$LOOP_DEVICE")p")"
if [ "$PART_COUNT" -eq 3 ]; then
    pass "partition count is 3"
else
    fail "partition count is 3 (got $PART_COUNT)"
fi

# Helper to read partition info via sgdisk
get_part_label() { sgdisk -i "$1" "$LOOP_DEVICE" 2>/dev/null | grep "Partition name" | sed "s/.*'\(.*\)'/\1/"; }
get_part_type() { sgdisk -i "$1" "$LOOP_DEVICE" 2>/dev/null | grep "Partition GUID code" | awk '{print $4}'; }

# r[verify image.partition.efi] r[verify image.partition.pi-firmware]
EFI_LABEL="$(get_part_label 1)"
EFI_TYPE="$(get_part_type 1)"
if [ "$VARIANT" = "pi" ]; then
    check "partition 1 label is 'firmware'" [ "$EFI_LABEL" = "firmware" ]
else
    check "partition 1 label is 'efi'" [ "$EFI_LABEL" = "efi" ]
fi
check "partition 1 type is EFI System" [ "$EFI_TYPE" = "C12A7328-F81F-11D2-BA4B-00A0C93EC93B" ]

# r[verify image.partition.xboot]
XBOOT_LABEL="$(get_part_label 2)"
XBOOT_TYPE="$(get_part_type 2)"
check "partition 2 label is 'xboot'" [ "$XBOOT_LABEL" = "xboot" ]
check "partition 2 type is Linux extended boot" [ "$XBOOT_TYPE" = "BC13C2FF-59E6-4262-A352-B275FD6F7172" ]

# r[verify image.partition.root]
ROOT_LABEL="$(get_part_label 3)"
ROOT_TYPE="$(get_part_type 3)"
check "partition 3 label is 'root'" [ "$ROOT_LABEL" = "root" ]

if [ "$ARCH" = "amd64" ]; then
    EXPECTED_ROOT_TYPE="4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709"
else
    EXPECTED_ROOT_TYPE="B921B045-1DF0-41C3-AF44-4C6F280D3FAE"
fi
check "partition 3 type UUID matches $ARCH" [ "$ROOT_TYPE" = "$EXPECTED_ROOT_TYPE" ]

EFI_PART="${LOOP_DEVICE}p1"
BOOT_PART="${LOOP_DEVICE}p2"
ROOT_PART="${LOOP_DEVICE}p3"

# ============================================================
# 2. Filesystem type checks
# ============================================================
echo ""
echo "--- Filesystems ---"

# r[verify image.partition.efi]
EFI_FSTYPE="$(blkid -o value -s TYPE "$EFI_PART" 2>/dev/null || true)"
check "EFI partition is vfat" [ "$EFI_FSTYPE" = "vfat" ]

# r[verify image.partition.xboot]
BOOT_FSTYPE="$(blkid -o value -s TYPE "$BOOT_PART" 2>/dev/null || true)"
check "boot partition is ext4" [ "$BOOT_FSTYPE" = "ext4" ]

BOOT_FSLABEL="$(blkid -o value -s LABEL "$BOOT_PART" 2>/dev/null || true)"
check "boot partition label is 'xboot'" [ "$BOOT_FSLABEL" = "xboot" ]

# r[verify image.identity.rotate]
BOOT_FEATURES="$(dumpe2fs -h "$BOOT_PART" 2>/dev/null | sed -n 's/^Filesystem features:[[:space:]]*//p' || true)"
check "boot partition has metadata_csum_seed" grep -qw metadata_csum_seed <<<"$BOOT_FEATURES"

# r[verify image.luks.format]
if [ "$VARIANT" = "metal" ] || [ "$VARIANT" = "pi" ]; then
    ROOT_FSTYPE="$(blkid -o value -s TYPE "$ROOT_PART" 2>/dev/null || true)"
    check "root partition is crypto_LUKS ($VARIANT)" [ "$ROOT_FSTYPE" = "crypto_LUKS" ]

    LUKS_VERSION="$(cryptsetup luksDump "$ROOT_PART" 2>/dev/null | grep "^Version:" | awk '{print $2}')"
    check "LUKS version is 2" [ "$LUKS_VERSION" = "2" ]

    # Open LUKS with empty passphrase
    KEYFILE="$(mktemp)"
    truncate -s 0 "$KEYFILE"
    if cryptsetup open "$ROOT_PART" "$LUKS_NAME" --key-file "$KEYFILE" 2>/dev/null; then
        pass "LUKS opens with empty passphrase"
    else
        fail "LUKS opens with empty passphrase"
        rm -f "$KEYFILE"
        # Can't continue without root access
        echo ""
        echo "FATAL: Cannot open LUKS volume — skipping remaining checks"
        echo ""
        echo "RESULTS: $PASS passed, $FAIL failed"
        exit 1
    fi
    rm -f "$KEYFILE"
    BTRFS_DEV="/dev/mapper/$LUKS_NAME"
else
    ROOT_FSTYPE="$(blkid -o value -s TYPE "$ROOT_PART" 2>/dev/null || true)"
    check "root partition is btrfs (cloud)" [ "$ROOT_FSTYPE" = "btrfs" ]
    BTRFS_DEV="$ROOT_PART"
fi

# r[verify image.btrfs.format+2]
BTRFS_LABEL="$(blkid -o value -s LABEL "$BTRFS_DEV" 2>/dev/null || true)"
check "BTRFS label is 'ROOT'" [ "$BTRFS_LABEL" = "ROOT" ]

# ============================================================
# 3. BTRFS subvolume checks
# ============================================================
echo ""
echo "--- BTRFS Subvolumes ---"

mkdir -p "$MNT"

# Mount the raw BTRFS (no subvol) to check subvolumes
mount "$BTRFS_DEV" "$MNT" -o compress=zstd:1
ROOT_MOUNTED=1

# r[verify image.btrfs.subvolumes+2]
SUBVOLS="$(btrfs subvolume list "$MNT" 2>/dev/null | awk '{print $NF}')"
if echo "$SUBVOLS" | grep -qx "@"; then pass "subvolume '@' exists"; else fail "subvolume '@' exists"; fi
if echo "$SUBVOLS" | grep -qx "@postgres"; then pass "subvolume '@postgres' exists"; else fail "subvolume '@postgres' exists"; fi
if echo "$SUBVOLS" | grep -qx "@var_tmp"; then pass "subvolume '@var_tmp' exists"; else fail "subvolume '@var_tmp' exists"; fi

# r[verify image.btrfs.quotas]
QUOTA_OUTPUT="$(btrfs qgroup show "$MNT" 2>/dev/null || true)"
if [ -n "$QUOTA_OUTPUT" ]; then
    pass "BTRFS quotas are enabled"
else
    fail "BTRFS quotas are enabled"
fi

# Unmount bare BTRFS
umount "$MNT"
ROOT_MOUNTED=0

# ============================================================
# 4. Mount the full filesystem tree and check contents
# ============================================================
echo ""
echo "--- File Checks ---"

# Mount @ subvolume as root
mount "$BTRFS_DEV" "$MNT" -o subvol=@,compress=zstd:1
ROOT_MOUNTED=1

mkdir -p "$MNT/var/lib/postgresql"
mount "$BTRFS_DEV" "$MNT/var/lib/postgresql" -o subvol=@postgres,compress=zstd:1
PG_MOUNTED=1

mkdir -p "$MNT/boot"
mount "$BOOT_PART" "$MNT/boot"
BOOT_MOUNTED=1

if [ "$VARIANT" = "pi" ]; then
    mkdir -p "$MNT/boot/firmware"
    mount "$EFI_PART" "$MNT/boot/firmware"
else
    mkdir -p "$MNT/boot/efi"
    mount "$EFI_PART" "$MNT/boot/efi"
fi
EFI_MOUNTED=1

# Detect the Ubuntu suite of the built image so suite-specific checks can
# be gated appropriately (e.g. checks that compare against the running suite).
SUITE="$(. "$MNT/etc/os-release" 2>/dev/null; echo "${VERSION_CODENAME:-}")"
echo "Detected suite: ${SUITE:-<unknown>}"

# r[verify image.base.debootstrap]
check "/etc/fstab exists" test -f "$MNT/etc/fstab"

# r[verify image.base.current-packages]
# emSign ECC Root CA - G3 ships in the release-pocket ca-certificates of the
# suites we build and was withdrawn by later updates (Mozilla bug 2083449).
check "withdrawn root emSign ECC Root CA - G3 not installed" \
    test ! -e "$MNT/usr/share/ca-certificates/mozilla/emSign_ECC_Root_CA_-_G3.crt" \
    -a ! -e "$MNT/etc/ssl/certs/emSign_ECC_Root_CA_-_G3.pem"

# r[verify image.variant.types+4]
check "/etc/bes/image-variant exists" test -f "$MNT/etc/bes/image-variant"

# r[verify image.tailscale.ts-up]
check "/usr/local/bin/ts-up exists" test -x "$MNT/usr/local/bin/ts-up"
# r[verify image.tailscale.firstboot-auth]
check "/usr/local/bin/bes-tailscale-firstboot-auth exists" test -x "$MNT/usr/local/bin/bes-tailscale-firstboot-auth"

# r[verify image.firstboot.script]
check "/usr/local/bin/bes-firstboot-script exists" test -x "$MNT/usr/local/bin/bes-firstboot-script"
check "/etc/systemd/system/bes-firstboot-script.service exists" test -f "$MNT/etc/systemd/system/bes-firstboot-script.service"
check "/etc/bes/firstboot-script default manifest is empty" test -f "$MNT/etc/bes/firstboot-script" -a ! -s "$MNT/etc/bes/firstboot-script"
check "/etc/bes/firstboot-script.done marker absent in pristine image" test ! -e "$MNT/etc/bes/firstboot-script.done"
check "bes-firstboot-script.service is gated on marker absence" \
    grep -qx 'ConditionPathExists=!/etc/bes/firstboot-script.done' "$MNT/etc/systemd/system/bes-firstboot-script.service"
if [ "$VARIANT" = "pi" ]; then
    check "/boot/firmware/firstboot-script default manifest is empty (pi)" \
        test -f "$MNT/boot/firmware/firstboot-script" -a ! -s "$MNT/boot/firmware/firstboot-script"
fi

# r[verify image.growth.service+4]
check "/usr/local/bin/grow-root-filesystem exists" test -x "$MNT/usr/local/bin/grow-root-filesystem"

# r[verify image.growth.service+4]
check "/etc/systemd/system/grow-root-filesystem.service exists" test -f "$MNT/etc/systemd/system/grow-root-filesystem.service"

# r[verify image.variant.types+4]
ACTUAL_VARIANT="$(cat "$MNT/etc/bes/image-variant" 2>/dev/null || true)"
check "image-variant contains '$VARIANT'" [ "$ACTUAL_VARIANT" = "$VARIANT" ]

# r[verify image.base.machine-id+2] r[verify image.cloud-init.no-machineid]
MACHINE_ID_SIZE="$(stat -c%s "$MNT/etc/machine-id" 2>/dev/null || echo "missing")"
check "/etc/machine-id is empty (size=0)" [ "$MACHINE_ID_SIZE" = "0" ]

# systemd seeds an empty /etc/machine-id from a regular file here, so a UUID
# baked in at build time is shared by every install.
DBUS_MID="$MNT/var/lib/dbus/machine-id"
if [ ! -e "$DBUS_MID" ] && [ ! -L "$DBUS_MID" ]; then
    pass "/var/lib/dbus/machine-id is absent"
elif [ -L "$DBUS_MID" ] && [ "$(readlink "$DBUS_MID")" = "/etc/machine-id" ]; then
    pass "/var/lib/dbus/machine-id is a symlink to /etc/machine-id"
else
    fail "/var/lib/dbus/machine-id is absent or a symlink to /etc/machine-id"
fi

# A populated machine-id in the initramfs gets committed to the empty rootfs
# /etc/machine-id at switch-root, producing duplicate IDs across every flashed
# install. Empty bytes or systemd's all-zeros UUID both register as
# uninitialized and trigger regeneration on first boot. The pi boots the copy
# staged on the firmware partition, not the one in /boot.
INITRDS=("$MNT"/boot/initrd.img-*)
if [ "$VARIANT" = "pi" ]; then
    INITRDS+=("$MNT/boot/firmware/current/initrd.img")
fi
for initrd in "${INITRDS[@]}"; do
    rel="${initrd#"$MNT"}"
    if ! INITRD_MID="$(chroot "$MNT" lsinitrd -f etc/machine-id "$rel" 2>/dev/null)"; then
        fail "initramfs $rel is readable"
        continue
    fi
    INITRD_MID="$(printf '%s' "$INITRD_MID" | tr -d '[:space:]')"
    case "$INITRD_MID" in
        "" | "00000000000000000000000000000000")
            pass "initramfs $rel /etc/machine-id is uninitialized"
            ;;
        *)
            fail "initramfs $rel /etc/machine-id is uninitialized (got '$INITRD_MID')"
            ;;
    esac
done

# r[verify image.identity.record]
IDENTITY_FILE="$MNT/etc/bes/build-identity"
check "/etc/bes/build-identity exists" test -f "$IDENTITY_FILE"

if [ -f "$IDENTITY_FILE" ]; then
    # shellcheck disable=SC1090 # generated record, shell-sourceable KEY=value lines
    . "$IDENTITY_FILE"

    ACTUAL_DISK_GUID="$(blkid -o value -s PTUUID "$LOOP_DEVICE" 2>/dev/null || true)"
    check "DISK_GUID matches the disk's actual GPT GUID" [ "${DISK_GUID:-}" = "$ACTUAL_DISK_GUID" ]

    ACTUAL_PARTUUID_1="$(blkid -o value -s PARTUUID "$EFI_PART" 2>/dev/null || true)"
    check "PARTUUID_1 matches partition 1's actual GUID" [ "${PARTUUID_1:-}" = "$ACTUAL_PARTUUID_1" ]

    ACTUAL_PARTUUID_2="$(blkid -o value -s PARTUUID "$BOOT_PART" 2>/dev/null || true)"
    check "PARTUUID_2 matches partition 2's actual GUID" [ "${PARTUUID_2:-}" = "$ACTUAL_PARTUUID_2" ]

    ACTUAL_PARTUUID_3="$(blkid -o value -s PARTUUID "$ROOT_PART" 2>/dev/null || true)"
    check "PARTUUID_3 matches partition 3's actual GUID" [ "${PARTUUID_3:-}" = "$ACTUAL_PARTUUID_3" ]

    ACTUAL_BOOT1_SERIAL="$(blkid -o value -s UUID "$EFI_PART" 2>/dev/null || true)"
    check "BOOT1_SERIAL matches boot1's actual FAT volume serial" [ "${BOOT1_SERIAL:-}" = "$ACTUAL_BOOT1_SERIAL" ]

    ACTUAL_XBOOT_UUID="$(blkid -o value -s UUID "$BOOT_PART" 2>/dev/null || true)"
    check "XBOOT_UUID matches xboot's actual ext4 UUID" [ "${XBOOT_UUID:-}" = "$ACTUAL_XBOOT_UUID" ]

    ACTUAL_BTRFS_UUID="$(blkid -o value -s UUID "$BTRFS_DEV" 2>/dev/null || true)"
    check "BTRFS_UUID matches the actual btrfs filesystem ID" [ "${BTRFS_UUID:-}" = "$ACTUAL_BTRFS_UUID" ]

    if [ "$VARIANT" = "metal" ] || [ "$VARIANT" = "pi" ]; then
        # A value the reader failed to extract would match an equally broken
        # read on first boot, so each must also be well-formed.
        ACTUAL_LUKS_UUID="$(cryptsetup luksUUID "$ROOT_PART" 2>/dev/null || true)"
        check "LUKS_UUID matches the actual LUKS header UUID" [ "${LUKS_UUID:-}" = "$ACTUAL_LUKS_UUID" ]
        check "LUKS_UUID is a well-formed UUID" \
            matches "${LUKS_UUID:-}" '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

        ACTUAL_LUKS_DIGEST="$(luks_digest0 "$ROOT_PART")"
        check "LUKS_DIGEST matches the actual LUKS digest 0" [ "${LUKS_DIGEST:-}" = "$ACTUAL_LUKS_DIGEST" ]
        check "LUKS_DIGEST is a 64-digit hex digest" matches "${LUKS_DIGEST:-}" '^[0-9a-f]{64}$'
    else
        check_not "no LUKS_UUID recorded for cloud" grep -q '^LUKS_UUID=' "$IDENTITY_FILE"
        check_not "no LUKS_DIGEST recorded for cloud" grep -q '^LUKS_DIGEST=' "$IDENTITY_FILE"
    fi
fi

# r[verify image.identity.record] r[verify image.identity.rotate]
# The rotation module, and the record it compares against, must be in every
# initramfs the machine can boot: each kernel's under /boot, and on the pi
# also the copy in the firmware slot, which is the one the firmware loads.
IDENTITY_INITRDS=()
for initrd in "${INITRDS[@]}"; do
    [ -f "$initrd" ] && IDENTITY_INITRDS+=("${initrd#"$MNT"}")
done
check "at least one initramfs to inspect for the identity module" test "${#IDENTITY_INITRDS[@]}" -gt 0

for initrd in "${IDENTITY_INITRDS[@]}"; do
    if ! INITRD_LISTING="$(chroot "$MNT" lsinitrd "$initrd" 2>/dev/null)" || [ -z "$INITRD_LISTING" ]; then
        fail "$initrd is readable by lsinitrd"
        continue
    fi
    for path in \
        etc/bes/build-identity \
        usr/bin/bes-identity \
        usr/lib/bes-identity/bes-identity-lib.sh \
        usr/bin/awk \
        usr/lib/systemd/system/bes-identity-pre.service \
        usr/lib/systemd/system/bes-identity-post.service \
        usr/lib/systemd/system/systemd-cryptsetup@root.service.d/50-bes-identity.conf \
        etc/systemd/system/initrd.target.wants/bes-identity-pre.service \
        etc/systemd/system/initrd.target.wants/bes-identity-post.service; do
        if grep -qE "[[:space:]]${path}( -> .*)?$" <<<"$INITRD_LISTING"; then
            pass "$initrd contains /$path"
        else
            fail "$initrd contains /$path"
        fi
    done
    # mlabel, which rotates the FAT serial, cannot open a volume without the
    # converter for its default codepage.
    if grep -qE '[[:space:]]usr/lib/([^/ ]+/)?gconv/IBM850\.so$' <<<"$INITRD_LISTING"; then
        pass "$initrd contains the CP850 converter mlabel needs"
    else
        fail "$initrd contains the CP850 converter mlabel needs"
    fi
    # ...and glibc only loads it if its gconv configuration in the initramfs
    # registers IBM850, which current glibc does in gconv-modules.d/.
    GCONV_REGISTERS_IBM850=no
    while IFS= read -r gconv_conf; do
        if chroot "$MNT" lsinitrd -f "$gconv_conf" "$initrd" </dev/null 2>/dev/null |
            grep -qE '^[[:space:]]*module[[:space:]]+(INTERNAL[[:space:]]+)?IBM850//'; then
            GCONV_REGISTERS_IBM850=yes
            break
        fi
    done < <(grep -oE 'usr/lib/([^/ ]+/)?gconv/gconv-modules(\.d/[^ ]+\.conf)?$' <<<"$INITRD_LISTING" || true)
    check "$initrd has a gconv configuration file registering IBM850" [ "$GCONV_REGISTERS_IBM850" = yes ]
    # Arguments stored in the initramfs outlive the identifiers they name: a
    # stored rd.luks.uuid= keeps dracut waiting for the build-time LUKS UUID
    # after it has been rotated.
    INITRD_STORED_ARGS=""
    while IFS= read -r conf; do
        INITRD_STORED_ARGS+="$(chroot "$MNT" lsinitrd -f "$conf" "$initrd" </dev/null 2>/dev/null || true) "
    done < <(grep -oE 'etc/cmdline\.d/[^ ]+\.conf$' <<<"$INITRD_LISTING" || true)
    if grep -qE '(^|[[:space:]])(root|rd\.luks\.uuid|rd\.luks\.name)=' <<<"$INITRD_STORED_ARGS"; then
        fail "$initrd stores no root or LUKS device arguments (has: $INITRD_STORED_ARGS)"
    else
        pass "$initrd stores no root or LUKS device arguments"
    fi
    INITRD_RECORD="$(chroot "$MNT" lsinitrd -f etc/bes/build-identity "$initrd" 2>/dev/null || true)"
    if [ -n "$INITRD_RECORD" ] && [ "$INITRD_RECORD" = "$(cat "$IDENTITY_FILE" 2>/dev/null)" ]; then
        pass "$initrd carries the same build-identity record as the rootfs"
    else
        fail "$initrd carries the same build-identity record as the rootfs"
    fi
done

# r[verify image.hostname.metal-dhcp+2] r[verify image.hostname.cloud-default+2]
if [ "$VARIANT" = "metal" ] || [ "$VARIANT" = "pi" ]; then
    HOSTNAME_SIZE="$(stat -c%s "$MNT/etc/hostname" 2>/dev/null || echo "missing")"
    check "/etc/hostname is empty for $VARIANT (size=0)" [ "$HOSTNAME_SIZE" = "0" ]
    check_not "/etc/hosts has no 127.0.1.1 line for $VARIANT" grep -q '127\.0\.1\.1' "$MNT/etc/hosts"
else
    HOSTNAME_CONTENT="$(tr -d '[:space:]' < "$MNT/etc/hostname" 2>/dev/null || echo "")"
    check "/etc/hostname contains 'ubuntu' for cloud" [ "$HOSTNAME_CONTENT" = "ubuntu" ]
fi

# r[verify image.base.resolver]
check "/etc/resolv.conf is a symlink" test -L "$MNT/etc/resolv.conf"
RESOLV_TARGET="$(readlink "$MNT/etc/resolv.conf" 2>/dev/null || true)"
check "/etc/resolv.conf points to stub-resolv.conf" [ "$RESOLV_TARGET" = "/run/systemd/resolve/stub-resolv.conf" ]

# r[verify image.base.console-font]
check "console-setup config exists" test -f "$MNT/etc/default/console-setup"
if [ -f "$MNT/etc/default/console-setup" ]; then
    check "console-setup FONTFACE is Fixed" grep -q 'FONTFACE="Fixed"' "$MNT/etc/default/console-setup"
    check "console-setup FONTSIZE is 8x16" grep -q 'FONTSIZE="8x16"' "$MNT/etc/default/console-setup"
fi

# r[verify image.base.login-banner]
check "/etc/issue exists" test -f "$MNT/etc/issue"
if [ -f "$MNT/etc/issue" ]; then
    check "/etc/issue includes IPv4 escape" grep -qF '\4' "$MNT/etc/issue"
    check "/etc/issue includes IPv6 escape" grep -qF '\6' "$MNT/etc/issue"
fi

# r[verify image.base.network+2]
check "netplan config exists" test -f "$MNT/etc/netplan/01-all-en-dhcp.yaml"
NETPLAN_MODE="$(stat -c%a "$MNT/etc/netplan/01-all-en-dhcp.yaml" 2>/dev/null || true)"
check "netplan config has mode 600" [ "$NETPLAN_MODE" = "600" ]
check "netplan config matches en*" grep -q 'name:.*"en\*"' "$MNT/etc/netplan/01-all-en-dhcp.yaml"
check "netplan config enables dhcp4" grep -q 'dhcp4:.*true' "$MNT/etc/netplan/01-all-en-dhcp.yaml"

# r[verify image.boot.dracut]
check "kernel exists in /boot" ls "$MNT"/boot/vmlinuz-* >/dev/null 2>&1
check "initramfs exists in /boot" ls "$MNT"/boot/initrd.img-* >/dev/null 2>&1

if [ "$VARIANT" = "pi" ]; then
    # r[verify image.boot.pi-firmware] r[verify image.boot.pi-cmdline]
    check "Pi config.txt exists" test -f "$MNT/boot/firmware/config.txt"
    check "Pi cmdline.txt exists" test -f "$MNT/boot/firmware/cmdline.txt"
    if [ -f "$MNT/boot/firmware/config.txt" ]; then
        # r[verify image.boot.pi-tryboot-rollback]
        check "config.txt sets os_prefix=current/" grep -q '^os_prefix=current/' "$MNT/boot/firmware/config.txt"
        check "config.txt sets os_prefix=new/ under [tryboot]" grep -q '^os_prefix=new/' "$MNT/boot/firmware/config.txt"
        # r[verify image.boot.pi-uart]
        check "config.txt enables UART" grep -q '^enable_uart=1' "$MNT/boot/firmware/config.txt"
        # r[verify image.boot.pi-peripherals]
        check "config.txt enables I2C" grep -q '^dtparam=i2c_arm=on' "$MNT/boot/firmware/config.txt"
        check "config.txt enables SPI" grep -q '^dtparam=spi=on' "$MNT/boot/firmware/config.txt"
        # r[verify image.boot.pi-tpm-overlay]
        check "config.txt enables tpm-slb9670 overlay" grep -q '^dtoverlay=tpm-slb9670' "$MNT/boot/firmware/config.txt"
        # r[verify image.wireless.pi-bluetooth]
        # disable-bt frees the UART by taking the controller out of the device
        # tree entirely. Nothing here asks for it, but it is the one line that
        # would silently undo the whole feature, so assert its absence.
        check_not "config.txt does not disable Bluetooth" grep -q 'disable-bt' "$MNT/boot/firmware/config.txt"
        # r[verify image.boot.pi-pcie-gen3]
        check "config.txt sets PCIe gen 3" grep -q '^dtparam=pciex1_gen=3' "$MNT/boot/firmware/config.txt"
        check "config.txt disables splash" grep -q '^disable_splash=1' "$MNT/boot/firmware/config.txt"
        # r[verify image.boot.pi-firmware]
        # The EEPROM loads the kernel and initramfs config.txt names, not
        # whatever happens to sit in the slot directory. Resolve the names
        # against the os_prefix in effect for a normal (non-tryboot) boot
        # and confirm they land on real files: a populated current/ and a
        # config.txt that never mentions it is exactly the combination
        # that boots to "No compatible kernel found".
        PI_FW="$MNT/boot/firmware"
        PI_PREFIX="$(awk -F= '/^\[tryboot\]/ { exit } /^os_prefix=/ { p = $2 } END { print p }' "$PI_FW/config.txt")"
        PI_KERNEL="$(sed -n 's/^kernel=//p' "$PI_FW/config.txt" | tail -n1)"
        PI_INITRD="$(sed -n 's/^initramfs[[:space:]]\{1,\}\([^[:space:]]\{1,\}\).*/\1/p' "$PI_FW/config.txt" | tail -n1)"
        check "config.txt names a kernel" test -n "$PI_KERNEL"
        check "config.txt names an initramfs" test -n "$PI_INITRD"
        check "config.txt kernel resolves in the active slot" test -f "$PI_FW/$PI_PREFIX$PI_KERNEL"
        check "config.txt initramfs resolves in the active slot" test -f "$PI_FW/$PI_PREFIX$PI_INITRD"
    fi
    if [ -f "$MNT/boot/firmware/cmdline.txt" ]; then
        check "cmdline.txt references LUKS-mapped root" grep -q 'root=/dev/mapper/root' "$MNT/boot/firmware/cmdline.txt"
        check "cmdline.txt sets btrfs subvol" grep -q 'subvol=@' "$MNT/boot/firmware/cmdline.txt"
        # r[verify image.boot.pi-uart]
        check "cmdline.txt sets serial0 console" grep -q 'console=serial0,115200' "$MNT/boot/firmware/cmdline.txt"
    fi
    # r[verify image.boot.pi-tryboot-rollback]
    check "autoboot.txt enables tryboot_a_b" grep -q '^tryboot_a_b=1' "$MNT/boot/firmware/autoboot.txt"
    check "current/state is good" sh -c "test \"\$(cat '$MNT/boot/firmware/current/state' 2>/dev/null)\" = good"
    # r[verify image.boot.pi-firmware-update]
    check "/boot/firmware/current/ has kernel" test -f "$MNT/boot/firmware/current/vmlinuz"
    check "/boot/firmware/current/ has initramfs" test -f "$MNT/boot/firmware/current/initrd.img"
    check "/boot/firmware/current/ has Pi 5 DTB" test -f "$MNT/boot/firmware/current/bcm2712-rpi-5-b.dtb"
    # r[verify image.boot.pi-firmware]
    # README is the marker that makes the firmware read overlays from this
    # slot at all; without it os_prefix is ignored for overlays and none
    # are applied, silently. The D0 fixup overlay is never named in
    # config.txt -- the firmware reaches for it on its own on Rev 1.1
    # boards -- so neither file is covered by checking what config.txt
    # asks for.
    check "current/overlays/ has the per-slot marker" test -f "$MNT/boot/firmware/current/overlays/README"
    check "current/overlays/ has the overlay name map" test -f "$MNT/boot/firmware/current/overlays/overlay_map.dtb"
    check "current/overlays/ has the D0 fixup overlay" test -f "$MNT/boot/firmware/current/overlays/bcm2712d0.dtbo"
    check "kernel postinst hook installed (zz-flash-kernel)" test -x "$MNT/etc/kernel/postinst.d/zz-flash-kernel"
    # Legacy hand-rolled hook + helper must not be present (replaced by flash-kernel).
    check_not "no legacy bes-pi-firmware-update helper" test -e "$MNT/usr/local/sbin/bes-pi-firmware-update"
    check_not "no legacy zz-bes-pi-firmware hook" test -e "$MNT/etc/kernel/postinst.d/zz-bes-pi-firmware"
    # No GRUB on pi.
    check_not "no /boot/grub on pi" test -d "$MNT/boot/grub"
    check_not "no GRUB EFI binary on pi (BOOTAA64.EFI)" test -f "$MNT/boot/firmware/EFI/BOOT/BOOTAA64.EFI"
    # r[verify image.boot.pi-peripherals]
    check "i2c-tools installed (i2cdetect)" test -x "$MNT/usr/sbin/i2cdetect"

    # r[verify image.packages.pi-utils]
    check "firmware query tool installed (vcgencmd)" test -x "$MNT/usr/bin/vcgencmd"
    check "VideoCore log tool installed (vclog)" test -x "$MNT/usr/bin/vclog"
    check "GPIO state tool installed (pinctrl)" test -x "$MNT/usr/bin/pinctrl"
    check "overlay tool installed (dtoverlay)" test -x "$MNT/usr/bin/dtoverlay"
    check "overlay parameter tool installed (dtparam)" test -x "$MNT/usr/bin/dtparam"
    check "overlay merge tool installed (dtmerge)" test -x "$MNT/usr/bin/dtmerge"
    # r[verify image.wireless.pi-bluetooth]
    check "Bluetooth host stack installed (bluetoothd)" test -x "$MNT/usr/libexec/bluetooth/bluetoothd"
    check "bluetoothctl installed" test -x "$MNT/usr/bin/bluetoothctl"
    check "bluetooth.service enabled" test -L "$MNT/etc/systemd/system/bluetooth.target.wants/bluetooth.service"
    # Ubuntu ships firmware zstd-compressed, so match the stem and let the
    # glob cover both the plain and .zst spellings.
    check "Pi 5 Bluetooth controller firmware present" \
        ls "$MNT"/usr/lib/firmware/brcm/BCM4345C0.raspberrypi,5-model-b.hcd*

    # r[verify image.wireless.pi-wifi]
    check "WPA supplicant installed" test -x "$MNT/usr/sbin/wpa_supplicant"
    check "wireless regulatory database present" \
        ls "$MNT"/usr/lib/firmware/regulatory.db*
    check "Pi 5 Wi-Fi controller firmware present" \
        ls "$MNT"/usr/lib/firmware/brcm/brcmfmac43455-sdio.raspberrypi,5-model-b.bin*
    check "wireless diagnostics installed (iw)" test -x "$MNT/usr/sbin/iw"
    check "wireless diagnostics installed (rfkill)" test -x "$MNT/usr/sbin/rfkill"
    # The image must not carry credentials or join a network on its own; the
    # shipped netplan config is Ethernet-only and declaring any wifis: stanza
    # here would be the first step away from that.
    check_not "no wireless network configured in netplan" \
        grep -qE '^[[:space:]]*wifis:' "$MNT/etc/netplan/01-all-en-dhcp.yaml"

    # r[verify image.boot.pi-power-key]
    check "logind power-key drop-in installed" test -f "$MNT/etc/systemd/logind.conf.d/50-bes-power.conf"
    if [ -f "$MNT/etc/systemd/logind.conf.d/50-bes-power.conf" ]; then
        check "logind power-key set to poweroff" grep -q '^HandlePowerKey=poweroff' "$MNT/etc/systemd/logind.conf.d/50-bes-power.conf"
    fi
else
    # r[verify image.boot.grub-install]
    check "GRUB config exists" test -f "$MNT/boot/grub/grub.cfg"
    if [ "$ARCH" = "amd64" ]; then
        check "EFI bootloader exists (BOOTX64.EFI)" test -f "$MNT/boot/efi/EFI/BOOT/BOOTX64.EFI"
    else
        check "EFI bootloader exists (BOOTAA64.EFI)" test -f "$MNT/boot/efi/EFI/BOOT/BOOTAA64.EFI"
    fi
fi

# r[verify image.boot.grub-uuids]
if [ "$VARIANT" != "pi" ] && [ -f "$MNT/boot/grub/grub.cfg" ]; then
    GRUB_CFG="$MNT/boot/grub/grub.cfg"

    ACTUAL_ROOT_UUID="$(blkid -o value -s UUID "$BTRFS_DEV" 2>/dev/null || true)"
    if [ -n "$ACTUAL_ROOT_UUID" ]; then
        check "grub.cfg references actual root UUID ($ACTUAL_ROOT_UUID)" \
            grep -q "$ACTUAL_ROOT_UUID" "$GRUB_CFG"
    else
        fail "grub.cfg root UUID check (could not read root filesystem UUID)"
    fi

    ACTUAL_BOOT_UUID="$(blkid -o value -s UUID "$BOOT_PART" 2>/dev/null || true)"
    if [ -n "$ACTUAL_BOOT_UUID" ]; then
        check "grub.cfg references actual boot UUID ($ACTUAL_BOOT_UUID)" \
            grep -q "$ACTUAL_BOOT_UUID" "$GRUB_CFG"
    else
        fail "grub.cfg boot UUID check (could not read boot filesystem UUID)"
    fi

    # Verify every search --fs-uuid in grub.cfg points to a real filesystem
    GRUB_SEARCH_UUIDS="$(grep -oP '(?<=search\s--no-floppy\s--fs-uuid\s--set=root\s)\S+' "$GRUB_CFG" 2>/dev/null | sort -u || true)"
    if [ -n "$GRUB_SEARCH_UUIDS" ]; then
        while IFS= read -r search_uuid; do
            if [ "$search_uuid" = "$ACTUAL_ROOT_UUID" ] || [ "$search_uuid" = "$ACTUAL_BOOT_UUID" ]; then
                pass "grub.cfg search UUID $search_uuid matches a real filesystem"
            else
                fail "grub.cfg search UUID $search_uuid matches a real filesystem"
            fi
        done <<< "$GRUB_SEARCH_UUIDS"
    fi

    # Verify every root=UUID= kernel param points to the actual root
    GRUB_ROOT_PARAMS="$(grep -oP '(?<=root=UUID=)\S+' "$GRUB_CFG" 2>/dev/null | sort -u || true)"
    if [ -n "$GRUB_ROOT_PARAMS" ]; then
        while IFS= read -r root_param_uuid; do
            check "grub.cfg root=UUID=$root_param_uuid matches root filesystem" \
                [ "$root_param_uuid" = "$ACTUAL_ROOT_UUID" ]
        done <<< "$GRUB_ROOT_PARAMS"
    fi
fi

# r[verify image.hardening.kernel-parameters]
SYSCTL_CONF="$MNT/etc/sysctl.d/99-bes-hardening.conf"
check "kernel hardening sysctl file exists" test -f "$SYSCTL_CONF"
for setting in \
    "kernel.kptr_restrict = 2" \
    "kernel.yama.ptrace_scope = 2" \
    "kernel.randomize_va_space = 2" \
    "kernel.io_uring_disabled = 1" \
    "fs.suid_dumpable = 0" \
    "net.ipv4.conf.*.accept_source_route = 0" \
    "net.ipv4.conf.all.accept_source_route = 0" \
    "net.ipv6.conf.default.accept_source_route = 0" \
    "net.ipv4.conf.default.send_redirects = 0" \
    "net.ipv4.conf.all.secure_redirects = 0" \
    "net.ipv4.conf.*.send_redirects = 0" \
    "net.ipv4.conf.*.rp_filter = 2" \
    "net.ipv4.tcp_syncookies = 1"; do
    check "sysctl sets $setting" grep -qxF "$setting" "$SYSCTL_CONF"
done

# r[verify image.hardening.kernel-modules]
MODPROBE_CONF="$MNT/etc/modprobe.d/bes-kernel-modules.conf"
for mod in esp4 rxrpc dccp sctp cramfs freevxfs jffs2 hfs hfsplus udf firewire-core vivid; do
    check "module $mod is blocked" grep -qxF "install $mod /bin/false" "$MODPROBE_CONF"
done
check "squashfs stays loadable" bash -c '! grep -q "squashfs" "$1"' _ "$MODPROBE_CONF"
INITRD_BLOCKLIST="$(chroot "$MNT" bash -c 'lsinitrd -f etc/modprobe.d/bes-kernel-modules.conf /boot/initrd.img-* 2>/dev/null' || true)"
check "initramfs carries the module block list" grep -qxF "install cramfs /bin/false" <<< "$INITRD_BLOCKLIST"

# r[verify image.hardening.boot-parameters]
HARDENING_PARAMS=(slab_nomerge page_alloc.shuffle=1 randomize_kstack_offset=on init_on_alloc=1 vsyscall=none debugfs=off lockdown=integrity apparmor=1 security=apparmor)
if [ "$VARIANT" = "pi" ]; then
    CMDLINE_FILE="$MNT/boot/firmware/current/cmdline.txt"
else
    check "GRUB hardening drop-in exists" test -f "$MNT/etc/default/grub.d/99-bes-hardening.cfg"
    CMDLINE_FILE="$MNT/boot/grub/grub.cfg"
fi
for param in "${HARDENING_PARAMS[@]}"; do
    check "kernel command line has $param" grep -qE "(^|[[:space:]])${param//./\\.}([[:space:]]|$)" "$CMDLINE_FILE"
done

# r[verify image.hardening.apparmor]
for pkg in apparmor apparmor-utils; do
    check "$pkg is installed" bash -c 'chroot "$1" dpkg-query -W -f="\${Status}" "$2" | grep -qx "install ok installed"' _ "$MNT" "$pkg"
done
check "apparmor.service is enabled" test -L "$MNT/etc/systemd/system/sysinit.target.wants/apparmor.service"

# r[verify image.hardening.session-defaults]
check "session defaults set an idle timeout" grep -qxF "TMOUT=900" "$MNT/etc/profile.d/bes-session.sh"
check "the idle timeout cannot be changed" grep -qxF "readonly TMOUT" "$MNT/etc/profile.d/bes-session.sh"
check "login shells get umask 027" grep -qxF "umask 027" "$MNT/etc/profile.d/bes-session.sh"
check "interactive shells get umask 027" grep -qxF "umask 027" "$MNT/etc/bash.bashrc"
check "PAM sessions get umask 027" grep -qE "^UMASK[[:space:]]+027$" "$MNT/etc/login.defs"

# r[verify image.hardening.sudo]
check "sudo uses a pseudo-terminal" grep -qxF "Defaults use_pty" "$MNT/etc/sudoers.d/50-bes-sudo"
check "sudo logs to /var/log/sudo.log" grep -qxF "Defaults logfile=/var/log/sudo.log" "$MNT/etc/sudoers.d/50-bes-sudo"
check "sudo keeps umask 022" grep -qxF "Defaults umask=0022" "$MNT/etc/sudoers.d/50-bes-sudo"
check "sudo's umask overrides the session's" grep -qxF "Defaults umask_override" "$MNT/etc/sudoers.d/50-bes-sudo"
check "sudoers drop-in is mode 0440" test "$(stat -c %a "$MNT/etc/sudoers.d/50-bes-sudo")" = 440
check "sudo configuration is valid" chroot "$MNT" visudo -c -q

# r[verify image.hardening.rsync-daemon]
check "rsync daemon is masked" test "$(readlink "$MNT/etc/systemd/system/rsync.service")" = /dev/null
check "rsync client is installed" test -x "$MNT/usr/bin/rsync"

# r[verify image.hardening.temp-mounts]
check "fstab mounts /var/tmp from @var_tmp, nodev,nosuid,noexec" \
    grep -qE '^\S+\s+/var/tmp\s+btrfs\s+subvol=@var_tmp,compress=zstd:1,nodev,nosuid,noexec\s' "$MNT/etc/fstab"
check "fstab mounts /dev/shm nodev,nosuid,noexec" \
    grep -qE '^tmpfs\s+/dev/shm\s+tmpfs\s+\S*nodev,nosuid,noexec\s' "$MNT/etc/fstab"
check "tmp.mount adds noexec" \
    grep -qE '^Options=.*\bnosuid\b.*\bnodev\b.*\bnoexec\b' "$MNT/etc/systemd/system/tmp.mount.d/50-bes-noexec.conf"
check "tmp.mount is not masked" test ! -L "$MNT/etc/systemd/system/tmp.mount"

# r[verify image.hardening.password-quality]
PWQ="$MNT/etc/security/pwquality.conf"
for setting in "minlen = 14" "dictcheck = 1" "maxrepeat = 3" "difok = 2" "enforce_for_root"; do
    check "pwquality sets $setting" grep -qxF "$setting" "$PWQ"
done
check "pwquality sets no character class rule" bash -c '! grep -qE "^[[:space:]]*(minclass|[dulo]credit)[[:space:]]*=" "$1"' _ "$PWQ"
check "cracklib dictionary exists" test -s "$MNT/var/cache/cracklib/cracklib_dict.pwd"
check "pwquality is in the password stack" grep -qE '^password\s+requisite\s+pam_pwquality\.so' "$MNT/etc/pam.d/common-password"
check "password history is in the password stack" grep -qE '^password\s+requisite\s+pam_pwhistory\.so .*remember=24' "$MNT/etc/pam.d/common-password"

# r[verify image.hardening.lockout]
check "faillock denies after 4 failures" grep -qxF "deny = 4" "$MNT/etc/security/faillock.conf"
check "faillock unlocks after 900 seconds" grep -qxF "unlock_time = 900" "$MNT/etc/security/faillock.conf"
check "faillock checks before authentication" grep -qE '^auth\s+requisite\s+pam_faillock\.so preauth' "$MNT/etc/pam.d/common-auth"
check "faillock records failures" grep -qE '^auth\s+\[default=die\]\s+pam_faillock\.so authfail' "$MNT/etc/pam.d/common-auth"
check "faillock is in the account stack" grep -qE '^account\s+required\s+pam_faillock\.so' "$MNT/etc/pam.d/common-account"

# r[verify image.hardening.ssh]
check "SSH hardening drop-in is read first" test -f "$MNT/etc/ssh/sshd_config.d/10-bes-hardening.conf"
check "SSH allows 4 authentication attempts" grep -qx "MaxAuthTries 4" "$MNT/etc/ssh/sshd_config.d/10-bes-hardening.conf"
check "SSH offers only SHA-2 MACs" bash -c '! grep "^MACs" "$1" | grep -qiE "sha1|md5|umac"' _ "$MNT/etc/ssh/sshd_config.d/10-bes-hardening.conf"
check "SSH configuration is root-only" bash -c '[ "$(stat -c %a "$1/etc/ssh/sshd_config")" = 600 ] && ! find "$1/etc/ssh/sshd_config.d" -name "*.conf" ! -perm 600 | grep -q .' _ "$MNT"
check "SSH configuration parses with the hardening settings" bash -c 'chroot "$1" /usr/sbin/sshd -G -f /etc/ssh/sshd_config 2>/dev/null | grep -qx "maxauthtries 4"' _ "$MNT"
check "SSH logins are limited to ssh-users" bash -c 'grep -qx "AllowGroups ssh-users" "$1/etc/ssh/sshd_config.d/10-bes-hardening.conf" && chroot "$1" id -nG ubuntu | grep -qw ssh-users' _ "$MNT"
check "SSH shows the remote banner" grep -qx "Banner /etc/issue.net" "$MNT/etc/ssh/sshd_config.d/10-bes-hardening.conf"
check "SSH refuses GSSAPI" grep -qx "GSSAPIAuthentication no" "$MNT/etc/ssh/sshd_config.d/10-bes-hardening.conf"
check "SSH forwards nothing" grep -qx "DisableForwarding yes" "$MNT/etc/ssh/sshd_config.d/10-bes-hardening.conf"
check "SSH refuses short RSA keys" grep -qx "RequiredRSASize 3072" "$MNT/etc/ssh/sshd_config.d/10-bes-hardening.conf"
check "SSH refuses P-256 and P-521 keys" bash -c 'chroot "$1" /usr/sbin/sshd -G -f /etc/ssh/sshd_config 2>/dev/null | grep -E "^(pubkeyacceptedalgorithms|hostkeyalgorithms) " > "$2" && [ "$(wc -l < "$2")" = 2 ] && ! grep -qE "nistp256|nistp521" "$2"' _ "$MNT" "$(mktemp)"
check "cloud-init makes no host keys" grep -qx "ssh_genkeytypes: \[\]" "$MNT/etc/cloud/cloud.cfg.d/90-bes-ssh-keys.cfg"
check "host keys are made after cloud-init" grep -qx "After=cloud-init.service" "$MNT/etc/systemd/system/bes-ssh-keygen.service"
check "host keys are made as P-384 and RSA 3072" bash -c 'grep -q -- "-t ecdsa -b 384" "$1" && grep -q -- "-t rsa -b 3072" "$1" && ! grep -q "^ExecStart=.*ssh-keygen -A" "$1"' _ "$MNT/etc/systemd/system/bes-ssh-keygen.service"
# r[verify image.hardening.optical-drives]
if [ "$VARIANT" = cloud ]; then
    check "cloud images keep optical drives" test ! -e "$MNT/etc/modprobe.d/bes-no-optical.conf"
else
    check "optical drive drivers are off" grep -qx "install sr_mod /bin/false" "$MNT/etc/modprobe.d/bes-no-optical.conf"
fi
# r[verify image.hardening.cron]
check "only root may use cron and at" bash -c '[ "$(cat "$1/etc/cron.allow")" = root ] && [ "$(cat "$1/etc/at.allow")" = root ]' _ "$MNT"
check "crontab is root-only" bash -c '[ "$(stat -c %a "$1/etc/crontab")" = 600 ] && [ "$(stat -c %a "$1/etc/cron.daily")" = 700 ]' _ "$MNT"
check "cron.allow belongs to the crontab group" bash -c '[ "$(chroot "$1" stat -c %G /etc/cron.allow)" = crontab ]' _ "$MNT"
# r[verify image.hardening.journal]
check "journal is persistent and compressed" bash -c 'grep -qx "Storage=persistent" "$1" && grep -qx "Compress=yes" "$1" && grep -qx "ForwardToSyslog=no" "$1"' _ "$MNT/etc/systemd/journald.conf.d/50-bes.conf"
# r[verify image.journal-size]
check "journal sizing runs at boot" test -L "$MNT/etc/systemd/system/multi-user.target.wants/bes-journal-size.service"
check "journal sizing script is installed" test -x "$MNT/usr/local/bin/bes-journal-size"
check "no fixed journal size ships with the image" bash -c '! grep -rqs "^SystemMaxUse=" "$1/etc/systemd/journald.conf" "$1"/etc/systemd/journald.conf.d/' _ "$MNT"
# r[verify image.hardening.core-dumps]
check "core dumps are off" grep -qE '^\*[[:space:]]+hard[[:space:]]+core[[:space:]]+0' "$MNT/etc/security/limits.d/50-bes-coredumps.conf"
check "core dumps are off in limits.conf too" grep -qE '^\*[[:space:]]+hard[[:space:]]+core[[:space:]]+0' "$MNT/etc/security/limits.conf"
# r[verify image.firewall.loopback]
check "ufw accepts loopback traffic" bash -c 'grep -q "^### tuple ### allow any any 0.0.0.0/0 any 0.0.0.0/0 in_lo$" "$1/etc/ufw/user.rules" && grep -q "^### tuple ### allow any any ::/0 any ::/0 out_lo$" "$1/etc/ufw/user6.rules"' _ "$MNT"
check "ufw drops spoofed loopback sources" bash -c 'grep -q -- "-s 127.0.0.0/8 -j DROP" "$1/etc/ufw/user.rules" && grep -q -- "-s ::1 -j DROP" "$1/etc/ufw/user6.rules"' _ "$MNT"
# r[verify image.firewall.kernel-settings]
check "ufw keeps martian logging on" grep -qx "net/ipv4/conf/all/log_martians=1" "$MNT/etc/ufw/sysctl.conf"
check "no limits file allows unlimited core dumps" bash -c '! grep -rqE "^[^#].*hard[[:space:]]+core[[:space:]]+infinity" "$1/etc/security/limits.d"' _ "$MNT"
check "systemd stores no core dumps" grep -qx "Storage=none" "$MNT/etc/systemd/coredump.conf.d/50-bes.conf"
# r[verify image.hardening.banners]
check "the local banner carries the notice" grep -q "^Authorised users only" "$MNT/etc/issue"
check "login banners name no operating system" bash -c '! grep -qiE "ubuntu|\\[rsv]" "$1/etc/issue" "$1/etc/issue.net"' _ "$MNT"
check "PAM shows only /etc/motd" bash -c '! grep -hE "^session.*pam_motd\.so" "$1"/etc/pam.d/* | grep -qv " motd=/etc/motd "' _ "$MNT"
check "/etc/motd links to the image guide" grep -q "docs/GUIDE-IMAGES.md" "$MNT/etc/motd"
check "/etc/motd is root's, mode 644" bash -c '[ "$(stat -c "%U:%G %a" "$1/etc/motd")" = "root:root 644" ]' _ "$MNT"
# r[verify image.hardening.su]
check "su requires the empty sugroup" bash -c 'grep -q "^auth[[:space:]]*required[[:space:]]*pam_wheel.so use_uid group=sugroup" "$1/etc/pam.d/su" && [ -z "$(chroot "$1" getent group sugroup | cut -d: -f4)" ]' _ "$MNT"
# r[verify image.hardening.empty-passwords]
check "no empty passwords, even after pam-auth-update" bash -c '! grep -q nullok "$1/etc/pam.d/common-auth" "$1/usr/share/pam-configs/unix"' _ "$MNT"
# r[verify image.hardening.user-files]
check "user start-up files are not readable by others" bash -c '! find "$1/etc/skel" "$1/home" "$1/root" -maxdepth 2 -name ".*" -type f -perm /0004 | grep -q .' _ "$MNT"
# r[verify image.hardening.kernel-parameters]
check "martian packets are logged" grep -qx "net.ipv4.conf.all.log_martians = 1" "$MNT/etc/sysctl.d/99-bes-hardening.conf"

# r[verify image.packages.sources]
check "Ubuntu sources use HTTPS" bash -c '! grep -E "^URIs:" "$1" | grep -qv "https://"' _ "$MNT/etc/apt/sources.list.d/ubuntu.sources"
check "cloud-init picks only HTTPS mirrors" bash -c 'grep -qE "^[[:space:]]+(primary|security|-)[: ]+https://" "$1" && ! grep -q "http://" "$1"' _ "$MNT/etc/cloud/cloud.cfg.d/90-bes-apt-sources.cfg"
check "cloud-init falls back to Ubuntu's HTTPS archive" grep -q "primary: https://archive.ubuntu.com/ubuntu" "$MNT/etc/cloud/cloud.cfg.d/90-bes-apt-sources.cfg"
check "APT refuses insecure repositories" bash -c 'chroot "$1" apt-config dump Acquire::AllowInsecureRepositories | grep -q "\"0\""' _ "$MNT"
check "APT checks Release dates" grep -qx 'Acquire::Check-Date "true";' "$MNT/etc/apt/apt.conf.d/60-bes-apt-strict"
# r[verify image.packages.security-updates]
check "unattended-upgrades is installed" bash -c 'chroot "$1" dpkg-query -W -f="\${Status}" unattended-upgrades | grep -qx "install ok installed"' _ "$MNT"
check "security updates are enabled" grep -qF 'APT::Periodic::Unattended-Upgrade "1";' "$MNT/etc/apt/apt.conf.d/20auto-upgrades"
check "updates never reboot" grep -qF 'Unattended-Upgrade::Automatic-Reboot "false";' "$MNT/etc/apt/apt.conf.d/52-bes-unattended-upgrades"
check "automatic upgrades take nothing from -updates, -proposed or -backports" \
    bash -c '! chroot "$1" apt-config dump Unattended-Upgrade::Allowed-Origins | grep -qE -- "-(updates|proposed|backports)\";"' _ "$MNT"
check "no restart exemptions ship with the image" bash -c '! grep -rlE "override_rc|blacklist_rc" "$1"/etc/needrestart/conf.d/50-bes-* 2>/dev/null' _ "$MNT"

# r[verify image.credentials.no-root-ssh]
check "SSH no-root config exists" test -f "$MNT/etc/ssh/sshd_config.d/50-bes-no-root.conf"
check "SSH no-root config correct" grep -q "PermitRootLogin no" "$MNT/etc/ssh/sshd_config.d/50-bes-no-root.conf"

# r[verify image.credentials.ssh-password-auth]
check "SSH password-auth config exists" test -f "$MNT/etc/ssh/sshd_config.d/50-bes-password-auth.conf"
if [ "$VARIANT" = "cloud" ]; then
    check "SSH password auth disabled for cloud" grep -q "PasswordAuthentication no" "$MNT/etc/ssh/sshd_config.d/50-bes-password-auth.conf"
else
    check "SSH password auth enabled for $VARIANT" grep -q "PasswordAuthentication yes" "$MNT/etc/ssh/sshd_config.d/50-bes-password-auth.conf"
fi

# r[verify image.credentials.no-host-keys+2]
HOST_KEY_COUNT="$(find "$MNT/etc/ssh" -name 'ssh_host_*' 2>/dev/null | wc -l)"
check "no SSH host keys in image" test "$HOST_KEY_COUNT" -eq 0

# r[verify image.credentials.host-key-regen]
check "bes-ssh-keygen.service exists" test -f "$MNT/etc/systemd/system/bes-ssh-keygen.service"
check "bes-ssh-keygen.service is enabled" test -L "$MNT/etc/systemd/system/multi-user.target.wants/bes-ssh-keygen.service"

# r[verify image.cloud-init.no-hostname-file]
check "cloud-init BES config exists" test -f "$MNT/etc/cloud/cloud.cfg.d/99-bes.cfg"
check "cloud-init has no hostname_file setting" grep -q "create_hostname_file: false" "$MNT/etc/cloud/cloud.cfg.d/99-bes.cfg"

# r[verify image.cloud-init.apt-codename]
check "lsb_release is executable (cloud-init codename lookup)" test -x "$MNT/usr/bin/lsb_release"
if [ -x "$MNT/usr/bin/lsb_release" ]; then
    CODENAME="$(chroot "$MNT" lsb_release -cs 2>/dev/null || true)"
    if [ -n "$CODENAME" ] && [ "$CODENAME" = "$SUITE" ]; then
        pass "lsb_release reports the suite codename ($CODENAME)"
    else
        fail "lsb_release reports the suite codename (got '$CODENAME', expected '$SUITE')"
    fi
fi

# r[verify image.cloud-init.no-network]
check_not "installer network config absent" test -f "$MNT/etc/cloud/cloud.cfg.d/90-installer-network.cfg"

check_not "unminimize prompt absent" test -f "$MNT/etc/update-motd.d/60-unminimize"

# ============================================================
# UFW firewall rules
# ============================================================
echo ""
echo "--- Firewall Rules ---"

UFW_RULES_DIR="$MNT/etc/ufw"
UFW_USER_RULES="$UFW_RULES_DIR/user.rules"
UFW_USER6_RULES="$UFW_RULES_DIR/user6.rules"

# r[verify image.firewall.policy]
UFW_DEFAULT="$UFW_RULES_DIR/ufw.conf"
if [ -f "$UFW_DEFAULT" ]; then
    check "ufw is enabled in config" grep -q '^ENABLED=yes' "$UFW_DEFAULT"
fi
UFW_DEFAULTS="$UFW_RULES_DIR/default"
if [ -f "$UFW_DEFAULTS" ] || [ -f "$MNT/etc/default/ufw" ]; then
    DEFAULTS_FILE="$UFW_DEFAULTS"
    [ -f "$DEFAULTS_FILE" ] || DEFAULTS_FILE="$MNT/etc/default/ufw"
    check "ufw default incoming=deny" grep -q 'DEFAULT_INPUT_POLICY="DROP"' "$DEFAULTS_FILE"
    check "ufw default outgoing=allow" grep -q 'DEFAULT_OUTPUT_POLICY="ACCEPT"' "$DEFAULTS_FILE"
    check "ufw default forward=allow" grep -q 'DEFAULT_FORWARD_POLICY="ACCEPT"' "$DEFAULTS_FILE"
fi

# r[verify image.firewall.ssh]
if [ -f "$UFW_USER_RULES" ]; then
    check "ufw allows 22/tcp" grep -q '\-p tcp --dport 22' "$UFW_USER_RULES"
fi

# r[verify image.firewall.http]
if [ -f "$UFW_USER_RULES" ]; then
    check "ufw allows 80/tcp" grep -q '\-p tcp --dport 80' "$UFW_USER_RULES"
    check "ufw allows 443/tcp" grep -q '\-p tcp --dport 443' "$UFW_USER_RULES"
    check "ufw allows 443/udp" grep -q '\-p udp --dport 443' "$UFW_USER_RULES"
fi

# r[verify image.firewall.manageable]
# Decode every tuple comment with the image's own ufw, as `ufw status` does.
for rules in "$UFW_USER_RULES" "$UFW_USER6_RULES"; do
    [ -f "$rules" ] || continue
    check "ufw can decode rule comments in ${rules#"$MNT"}" \
        chroot "$MNT" python3 -c '
import sys, ufw.util
for line in sys.stdin:
    if line.startswith("### tuple ###") and " comment=" in line:
        ufw.util.hex_decode(line.split(" comment=")[1].strip())
' < "$rules"
done

# r[verify image.backups.system-logs]
check "system-logs backup definition installed" grep -qx 'type = "system-logs"' "$MNT/etc/bestool/backups/system-logs.toml"
check "system-logs backs up /var/log" grep -qx 'path = "/var/log"' "$MNT/etc/bestool/backups/system-logs.toml"

# r[verify image.packages.bes-tools]
check "bes-tools signing key installed" test -f "$MNT/etc/apt/keyrings/bes-tools.gpg"
check "bes-tools apt repo configured" test -f "$MNT/etc/apt/sources.list.d/bes-tools.list"
check "bes-tools apt pin configured" test -f "$MNT/etc/apt/preferences.d/99-bes-tools"

# r[verify image.packages.kopia+2]
check "Kopia is preferred from bes-tools" grep -qx "Package: bestool upki kopia" "$MNT/etc/apt/preferences.d/99-bes-tools"
check_not "no upstream Kopia apt repo" test -e "$MNT/etc/apt/sources.list.d/kopia.list"

# r[verify image.packages.tailscale]
check "Tailscale signing key installed" test -f "$MNT/usr/share/keyrings/tailscale-archive-keyring.gpg"
check "Tailscale apt repo configured" test -f "$MNT/etc/apt/sources.list.d/tailscale.list"

# r[verify image.packages.tailscale]
check "Tailscale apt prefer configured" test -f "$MNT/etc/apt/preferences.d/99-tailscale"

# r[verify image.tailscale.auto-update]
check "Tailscale weekly cron exists" test -x "$MNT/etc/cron.weekly/apt-upgrade-tailscale"

# r[verify image.boot.dracut]
# The shipped image's initramfs must be portable across hardware, which the
# portable-image drop-in achieves by turning hostonly off.
check "dracut portable-image config exists" test -f "$MNT/etc/dracut.conf.d/01-portable-image.conf"
check "dracut portable-image config sets hostonly=no" grep -q 'hostonly="no"' "$MNT/etc/dracut.conf.d/01-portable-image.conf"

# hostonly=no is only the means; what the spec requires is that the modules are
# actually there. Read the module list out of the built initramfs rather than
# inferring it from the dracut config. Module file names use dashes where the
# module name uses underscores (nvme_core ships as nvme-core.ko), and the
# extension varies with the compression dracut used, so normalise both away.
INITRD_MODULES="$(chroot "$MNT" bash -c 'lsinitrd /boot/initrd.img-* 2>/dev/null' \
    | awk '{print $NF}' \
    | grep -oE '[^/]+\.ko(\.[a-z]+)?$' \
    | sed 's/\.ko.*$//' \
    | tr '-' '_' \
    | sort -u || true)"
check "initramfs module list is readable" test -n "$INITRD_MODULES"

# Drivers compiled into the kernel, and every module this kernel ships at all.
# The first set satisfies the requirement; the second only tells a failure
# apart from an arch that does not build the driver.
KERNEL_BUILTIN="$(chroot "$MNT" bash -c 'cat /lib/modules/*/modules.builtin 2>/dev/null' \
    | grep -oE '[^/]+\.ko(\.[a-z]+)?$' \
    | sed 's/\.ko.*$//' \
    | tr '-' '_' \
    | sort -u || true)"
KERNEL_MODULE_TREE="$(chroot "$MNT" bash -c 'find /lib/modules -name "*.ko*" -printf "%f\n" 2>/dev/null' \
    | sed 's/\.ko.*$//' \
    | tr '-' '_' \
    | sort -u || true)"
echo "  initramfs carries $(printf '%s\n' "$INITRD_MODULES" | grep -c .) modules; kernel has $(printf '%s\n' "$KERNEL_BUILTIN" | grep -c .) builtins, $(printf '%s\n' "$KERNEL_MODULE_TREE" | grep -c .) modules on disk"

# r[verify image.boot.hardware-drivers+5]
# The requirement exempts the pi variant: linux-raspi does not ship these
# x86-server storage and networking modules.
if [ "$VARIANT" != "pi" ]; then
    for mod in nvme nvme_core ahci megaraid_sas mpt3sas \
               virtio_blk virtio_scsi virtio_net virtio_pci \
               e1000e igb ixgbe i40e ice bnxt_en tg3 mlx5_core \
               usb_storage uas hv_storvsc hv_netvsc hv_vmbus; do
        check_initrd_module "$mod"
    done
fi

# r[verify image.boot.cloud-drivers+6]
if [ "$VARIANT" = "cloud" ]; then
    for mod in ena xen_blkfront gve; do
        check_initrd_module "$mod"
    done
fi

# GRUB doesn't apply to the pi variant (it boots via the Pi 5 firmware).
if [ "$VARIANT" != "pi" ]; then
    # r[verify image.boot.grub-timeout]
    check "GRUB timeout is 5" grep -q '^GRUB_TIMEOUT=5' "$MNT/etc/default/grub"
    check "GRUB timeout style is menu" grep -q '^GRUB_TIMEOUT_STYLE=menu' "$MNT/etc/default/grub"
    check "GRUB recordfail timeout is 5" grep -q '^GRUB_RECORDFAIL_TIMEOUT=5' "$MNT/etc/default/grub"

    # r[verify image.boot.grub-cmdline]
    check "GRUB cmdline has noresume" grep -q 'noresume' "$MNT/etc/default/grub"

    # r[verify image.boot.cloud-console]
    if [ "$VARIANT" = "cloud" ]; then
        check "GRUB cmdline has serial console for cloud" grep -q 'console=ttyS0,115200n8' "$MNT/etc/default/grub"
    else
        check_not "GRUB cmdline has no serial console for metal" grep -q 'console=ttyS0' "$MNT/etc/default/grub"
    fi
fi

# r[verify image.credentials.ubuntu-user]
check "ubuntu user exists in passwd" grep -q '^ubuntu:' "$MNT/etc/passwd"
if grep '^ubuntu:' "$MNT/etc/passwd" | grep -q '/bin/bash$'; then
    pass "ubuntu user has /bin/bash shell"
else
    fail "ubuntu user has /bin/bash shell"
fi

UBUNTU_SHADOW="$(grep '^ubuntu:' "$MNT/etc/shadow" || true)"
UBUNTU_PWHASH="$(printf '%s' "$UBUNTU_SHADOW" | cut -d: -f2)"
UBUNTU_LASTCHG="$(printf '%s' "$UBUNTU_SHADOW" | cut -d: -f3)"
if [ "$VARIANT" = "cloud" ]; then
    case "$UBUNTU_PWHASH" in
        '!'* | '*'*) pass "ubuntu password is unusable for cloud" ;;
        *) fail "ubuntu password is unusable for cloud (shadow password field: '$UBUNTU_PWHASH')" ;;
    esac
    if [ "$UBUNTU_LASTCHG" != "0" ]; then
        pass "ubuntu password is not marked expired for cloud"
    else
        fail "ubuntu password is not marked expired for cloud"
    fi
else
    case "$UBUNTU_PWHASH" in
        '$'*) pass "ubuntu has a password hash for $VARIANT" ;;
        *) fail "ubuntu has a password hash for $VARIANT (shadow password field: '$UBUNTU_PWHASH')" ;;
    esac
    if [ "$UBUNTU_LASTCHG" = "0" ]; then
        pass "ubuntu password is marked expired for $VARIANT"
    else
        fail "ubuntu password is marked expired for $VARIANT (last-change field: '$UBUNTU_LASTCHG')"
    fi
fi

# r[verify image.credentials.root-disabled]
if grep '^root:' "$MNT/etc/passwd" | grep -q '/sbin/nologin$'; then
    pass "root user has /sbin/nologin shell"
else
    fail "root user has /sbin/nologin shell"
fi

# ============================================================
# 5. systemd service checks
# ============================================================
echo ""
echo "--- Services ---"

# Check enabled services by looking for symlinks in .wants directories
check_service_enabled() {
    local svc="$1"
    local desc="$2"
    if find "$MNT/etc/systemd/system" -name "$svc" -type l 2>/dev/null | grep -q .; then
        pass "$desc"
    else
        fail "$desc"
    fi
}

check_service_enabled "ssh.service"                   "ssh is enabled"

# r[verify image.firewall.enabled]
check_service_enabled "ufw.service"                   "ufw is enabled"

# r[verify image.tailscale.service-enabled]
check_service_enabled "tailscaled.service"            "tailscaled is enabled"
# r[verify image.tailscale.firstboot-auth]
check_service_enabled "bes-tailscale-firstboot-auth.service" "bes-tailscale-firstboot-auth is enabled"

# r[verify image.firstboot.script]
check_service_enabled "bes-firstboot-script.service"  "bes-firstboot-script is enabled"

# r[verify image.growth.service+4]
check_service_enabled "grow-root-filesystem.service"  "grow-root-filesystem is enabled"

# r[verify image.cloud-init.enabled]
# There is no unified cloud-init.service to check for: cloud-init.target is
# wired in dynamically by cloud-init-generator at boot.
check "cloud-init-generator exists" test -x "$MNT/usr/lib/systemd/system-generators/cloud-init-generator"
check "cloud-init.target.wants populated" test -d "$MNT/etc/systemd/system/cloud-init.target.wants"

# r[verify image.packages.upki]
check "upki binary exists" test -x "$MNT/usr/bin/upki"
check_service_enabled "upki-fetch.timer"              "upki-fetch.timer is enabled"

# r[verify image.packages.chrony]
check_service_enabled "chrony.service"                "chrony is enabled"
check "chrony binary exists" test -x "$MNT/usr/sbin/chronyd"
# systemd-timesyncd must not be enabled — chrony is the time daemon.
if [ -L "$MNT/etc/systemd/system/multi-user.target.wants/systemd-timesyncd.service" ] \
        || [ -L "$MNT/etc/systemd/system/sysinit.target.wants/systemd-timesyncd.service" ] \
        || [ -L "$MNT/etc/systemd/system/dbus-org.freedesktop.timesync1.service" ]; then
    fail "systemd-timesyncd is not enabled"
else
    pass "systemd-timesyncd is not enabled"
fi

# r[verify image.packages.service-restart+2]
check "needrestart binary exists" test -x "$MNT/usr/sbin/needrestart"
check "needrestart auto-restart drop-in installed" \
    test -f "$MNT/etc/needrestart/conf.d/50-bes-autorestart.conf"
check "needrestart set to auto-restart" \
    grep -q "restart} = 'a'" "$MNT/etc/needrestart/conf.d/50-bes-autorestart.conf"

case "$VARIANT" in
    metal|pi)
        # r[verify image.luks.keyfile]
        check "LUKS empty keyfile exists" test -f "$MNT/etc/luks/empty-keyfile"
        KEYFILE_MODE="$(stat -c%a "$MNT/etc/luks/empty-keyfile" 2>/dev/null || true)"
        check "LUKS empty keyfile has mode 000" [ "$KEYFILE_MODE" = "0" ]

        # r[verify image.luks.crypttab]
        check "crypttab exists" test -f "$MNT/etc/crypttab"
        check "crypttab references by-partlabel/root" grep -q "by-partlabel/root" "$MNT/etc/crypttab"
        check "crypttab has force option" grep -q "force" "$MNT/etc/crypttab"

        # r[verify image.luks.keyfile]
        check "dracut LUKS keyfile config exists" test -f "$MNT/etc/dracut.conf.d/02-luks-keyfile.conf"
        ;;
    cloud)
        check_not "no crypttab for cloud variant" test -f "$MNT/etc/crypttab"
        ;;
esac

# ============================================================
# 6. fstab validation
# ============================================================
echo ""
echo "--- fstab ---"

FSTAB="$MNT/etc/fstab"
if [ -f "$FSTAB" ]; then
    check "fstab has / mount" grep -qE '^\S+\s+/\s+btrfs\s+.*subvol=@' "$FSTAB"
    check "fstab has /var/lib/postgresql mount" grep -qE '^\S+\s+/var/lib/postgresql\s+btrfs\s+.*subvol=@postgres' "$FSTAB"
    check "fstab has /boot mount" grep -qE '^\S+\s+/boot\s+ext4' "$FSTAB"
    if [ "$VARIANT" = "pi" ]; then
        check "fstab has /boot/firmware mount" grep -qE '^\S+\s+/boot/firmware\s+vfat' "$FSTAB"
    else
        check "fstab has /boot/efi mount" grep -qE '^\S+\s+/boot/efi\s+vfat' "$FSTAB"
    fi

    # r[verify image.btrfs.compression]
    if grep -E '^\S+\s+/\s' "$FSTAB" | grep -q 'compress=zstd:1'; then
        pass "fstab has compress=zstd:1 on root"
    else
        fail "fstab has compress=zstd:1 on root"
    fi

    # r[verify image.partition.count]
    if grep -qE '^\S+\s+\S+\s+swap\s' "$FSTAB"; then
        fail "fstab has no swap entries"
    else
        pass "fstab has no swap entries"
    fi

    case "$VARIANT" in
        metal|pi)
            if grep -E '^\S+\s+/\s' "$FSTAB" | grep -q '/dev/mapper/root'; then
                pass "fstab uses /dev/mapper/root for / ($VARIANT)"
            else
                fail "fstab uses /dev/mapper/root for / ($VARIANT)"
            fi
            if grep -E '^\S+\s+/var/lib/postgresql\s' "$FSTAB" | grep -q '/dev/mapper/root'; then
                pass "fstab uses /dev/mapper/root for pg ($VARIANT)"
            else
                fail "fstab uses /dev/mapper/root for pg ($VARIANT)"
            fi
            ;;
        cloud)
            if grep -E '^\S+\s+/\s' "$FSTAB" | grep -q 'by-partlabel/root'; then
                pass "fstab uses by-partlabel/root for / (cloud)"
            else
                fail "fstab uses by-partlabel/root for / (cloud)"
            fi
            if grep -E '^\S+\s+/var/lib/postgresql\s' "$FSTAB" | grep -q 'by-partlabel/root'; then
                pass "fstab uses by-partlabel/root for pg (cloud)"
            else
                fail "fstab uses by-partlabel/root for pg (cloud)"
            fi
            ;;
    esac
    if grep -E '^\S+\s+/boot\s' "$FSTAB" | grep -q 'by-partlabel/xboot'; then
        pass "fstab uses by-partlabel/xboot for /boot"
    else
        fail "fstab uses by-partlabel/xboot for /boot"
    fi
    if [ "$VARIANT" = "pi" ]; then
        if grep -E '^\S+\s+/boot/firmware\s' "$FSTAB" | grep -q 'by-partlabel/firmware'; then
            pass "fstab uses by-partlabel/firmware for /boot/firmware"
        else
            fail "fstab uses by-partlabel/firmware for /boot/firmware"
        fi
    else
        if grep -E '^\S+\s+/boot/efi\s' "$FSTAB" | grep -q 'by-partlabel/efi'; then
            pass "fstab uses by-partlabel/efi for /boot/efi"
        else
            fail "fstab uses by-partlabel/efi for /boot/efi"
        fi
    fi
else
    fail "fstab exists"
fi

# ============================================================
# 7. Package checks
# ============================================================
echo ""
echo "--- Packages ---"

# Use the image's own dpkg-query via chroot so we don't depend on host tools
# or regex parsing of the status file.
if [ -x "$MNT/usr/bin/dpkg-query" ]; then
    # Bind-mount /proc so dpkg-query doesn't complain
    mount -t proc proc "$MNT/proc" 2>/dev/null || true

    source "$PACKAGES_FILE"
    for pkg in "${PACKAGES[@]}"; do
        # shellcheck disable=SC2016 # ${Status} is a dpkg format string, not a bash variable
        if chroot "$MNT" dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null | grep -q "install ok installed"; then
            pass "package '$pkg' is installed"
        else
            fail "package '$pkg' is installed"
        fi
    done

    # netavark and aardvark-dns are expected as dependencies of podman from the bes-tools repo
    for dep_pkg in netavark aardvark-dns; do
        # shellcheck disable=SC2016 # ${Status} is a dpkg format string, not a bash variable
        if chroot "$MNT" dpkg-query -W -f='${Status}\n' "$dep_pkg" 2>/dev/null | grep -q "install ok installed"; then
            pass "podman dependency '$dep_pkg' is installed"
        else
            fail "podman dependency '$dep_pkg' is installed"
        fi
    done

    # caddy is never pre-installed: consumers install it themselves from the
    # OS archive when they need it.
    # shellcheck disable=SC2016 # ${Status} is a dpkg format string, not a bash variable
    if chroot "$MNT" dpkg-query -W -f='${Status}\n' caddy 2>/dev/null | grep -q "install ok installed"; then
        fail "caddy must not be pre-installed"
    else
        pass "caddy is not pre-installed"
    fi
    # r[verify image.packages.podman]
    check_pkg_version podman   5.0.0  "image.packages.podman"
    # r[verify image.packages.kopia+2]
    check_pkg_version kopia    0.22.0 "image.packages.kopia+2"
    # r[verify image.packages.tailscale]
    check_pkg_version tailscale 1.92.0 "image.packages.tailscale"
    # r[verify image.packages.bestool+2]
    check_pkg_version bestool  1.4.0  "image.packages.bestool"

    # r[verify image.boot.dracut]
    # shellcheck disable=SC2016
    if chroot "$MNT" dpkg-query -W -f='${Status}\n' initramfs-tools 2>/dev/null | grep -q "install ok installed"; then
        fail "initramfs-tools is NOT installed (dracut should replace it)"
    else
        pass "initramfs-tools is NOT installed (dracut should replace it)"
    fi
    # shellcheck disable=SC2016
    if chroot "$MNT" dpkg-query -W -f='${Status}\n' dracut 2>/dev/null | grep -q "install ok installed"; then
        pass "dracut is installed"
    else
        fail "dracut is installed"
    fi

    umount "$MNT/proc" 2>/dev/null || true
else
    fail "dpkg-query not found in image — cannot verify packages"
fi

# ============================================================
# Results
# ============================================================
echo ""
echo "=============================="
echo "RESULTS: $PASS passed, $FAIL failed"
echo "=============================="

if [ $FAIL -gt 0 ]; then
    echo ""
    echo "Failures:"
    for e in "${ERRORS[@]}"; do
        echo "  - $e"
    done
    echo ""
    exit 1
fi

exit 0
