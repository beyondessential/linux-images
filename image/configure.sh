#!/bin/bash
# This script is copied into /tmp/ and executed via:
#   chroot "$MNT" /bin/bash /tmp/configure.sh "$ARCH" "$VARIANT" "$GRUB_TARGET"
#
# It expects the following to be available under /tmp/:
#   /tmp/packages.sh        — package list (sourced as bash)
#   /tmp/scripts/           — setup scripts (firewall, tailscale, etc.)
#   /tmp/files/             — static files to install
set -euo pipefail

ARCH="$1"
VARIANT="$2"
GRUB_TARGET="$3"

export DEBIAN_FRONTEND=noninteractive
# minbase doesn't include /usr/sbin in PATH, but that's where locale-gen,
# update-locale, and other admin tools live.
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
# Prevent the host's locale from leaking in and confusing perl/dbus/etc.
export LANG=C.UTF-8
export LC_ALL=C.UTF-8
export LANGUAGE=

echo "--- configure.sh: arch=$ARCH variant=$VARIANT grub_target=$GRUB_TARGET ---"

# ============================================================
# Apt sources
# ============================================================
# Modern Ubuntu (>=24.04) uses DEB822 format.
UBUNTU_SUITE="${UBUNTU_SUITE:-resolute}"

# r[impl image.packages.sources]: over HTTPS, from Ubuntu's own archive. From
# 26.04, arm64 is in the main archive too rather than on ports.ubuntu.com.
MIRROR="https://archive.ubuntu.com/ubuntu"
SECURITY_MIRROR="https://security.ubuntu.com/ubuntu"

cat > /etc/apt/sources.list.d/ubuntu.sources << EOF
Types: deb
URIs: $MIRROR
Suites: $UBUNTU_SUITE $UBUNTU_SUITE-updates $UBUNTU_SUITE-backports
Components: main restricted universe
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: $SECURITY_MIRROR
Suites: $UBUNTU_SUITE-security
Components: main restricted universe
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
EOF

# Remove the debootstrap-generated sources.list if present
rm -f /etc/apt/sources.list

apt-get update -q

# r[impl image.base.current-packages]
# debootstrap installs from the release pocket alone, so what it put down stays
# at release versions unless upgraded from the updates and security pockets.
apt-get dist-upgrade -y -q --no-install-recommends

# ============================================================
# Bootstrap essential packages
# ============================================================
# minbase is very minimal — we need systemd, a kernel, and dbus before
# we can install the rest of the package list. The kernel package is
# variant-specific: pi uses linux-raspi.
case "$VARIANT" in
    pi)         BOOTSTRAP_KERNEL="linux-raspi" ;;
    metal|cloud) BOOTSTRAP_KERNEL="linux-generic" ;;
esac
apt-get install -y -q --no-install-recommends \
    systemd \
    systemd-sysv \
    dbus \
    sudo \
    locales \
    "$BOOTSTRAP_KERNEL"

# Generate all English locales
sed -i '/^# *en_.*UTF-8/s/^# *//' /etc/locale.gen
locale-gen
update-locale LANG=en_US.UTF-8

# Set timezone
ln -sf /usr/share/zoneinfo/Etc/UTC /etc/localtime
echo "Etc/UTC" > /etc/timezone

# ============================================================
# Install packages from list
# ============================================================
source /tmp/packages.sh
if [ "${#PACKAGES[@]}" -gt 0 ]; then
    echo "Installing ${#PACKAGES[@]} packages..."
    apt-get install -y -q --no-install-recommends "${PACKAGES[@]}"
fi

# r[impl image.packages.chrony]
# chrony enables itself via its postinst; defensively disable
# systemd-timesyncd in case it was pulled in as a dependency. chrony.service
# has a runtime Conflicts=
# directive against systemd-timesyncd, but leaving both enabled means one
# fails to start at boot — better to disable it deterministically here.
if [ -x /usr/lib/systemd/systemd-timesyncd ] || [ -f /usr/lib/systemd/system/systemd-timesyncd.service ]; then
    systemctl disable systemd-timesyncd.service 2>/dev/null || true
    systemctl mask systemd-timesyncd.service
fi

# r[impl image.packages.service-restart+2]
# needrestart prompts by default; force non-interactive auto-restart so apt
# operations on the running image bounce affected services unattended.
mkdir -p /etc/needrestart/conf.d
install -m 644 /tmp/files/needrestart/50-bes-autorestart.conf \
    /etc/needrestart/conf.d/50-bes-autorestart.conf

# r[impl image.packages.sources]
install -m 644 /tmp/files/hardening/60-bes-apt-strict /etc/apt/apt.conf.d/60-bes-apt-strict

# r[impl image.packages.security-updates]
install -m 644 /tmp/files/20auto-upgrades /etc/apt/apt.conf.d/20auto-upgrades
install -m 644 /tmp/files/52-bes-unattended-upgrades /etc/apt/apt.conf.d/52-bes-unattended-upgrades

# ============================================================
# Third-party APT repositories
# ============================================================
bash /tmp/scripts/setup-bes-tools.sh

# r[impl image.backups.system-logs]: the same definition infra installs, so the
# logs are backed up as soon as the server is enrolled with Canopy.
install -d -m 755 /etc/bestool/backups
install -m 644 /tmp/files/bestool/system-logs.toml /etc/bestool/backups/system-logs.toml

# ============================================================
# Dracut (replaces initramfs-tools)
# ============================================================
# r[image.boot.dracut]
apt-get install -y -q dracut  # this removes initramfs-tools

# Dracut's default is hostonly=yes (per the dracut.conf manpage), which
# produces an initramfs bound to the build host. The shipped image needs to be
# portable across hardware, so the portable-image drop-in turns hostonly off.
#
# Generic mode is necessary but not sufficient: dracut still installs only the
# modules it decides the image needs, which leaves out the NICs and RAID
# controllers the image may boot on later. Those have to be force-included on
# top of generic mode.
#
# The installer strips the portable-image override post-install so the target
# machine's initramfs is hostonly=yes (the default), specialised to its actual
# hardware (see r[installer.write.rebuild-boot-config+9]).
install -m 644 /tmp/files/dracut/01-portable-image.conf \
    /etc/dracut.conf.d/01-portable-image.conf

# The driver list is x86-server-leaning and many of those modules do not exist
# in linux-raspi, which is why the requirement exempts the pi variant.
if [ "$VARIANT" != "pi" ]; then
    # r[impl image.boot.hardware-drivers+5]
    install -m 644 /tmp/files/dracut/03-hardware-drivers.conf \
        /etc/dracut.conf.d/03-hardware-drivers.conf
fi

if [ "$VARIANT" = "cloud" ]; then
    # r[impl image.boot.cloud-drivers+6]
    install -m 644 /tmp/files/dracut/04-cloud-drivers.conf \
        /etc/dracut.conf.d/04-cloud-drivers.conf
fi

if [ "$VARIANT" = "metal" ]; then
    apt-get install -y -q --no-install-recommends linux-firmware
fi

# r[image.identity.rotate] r[image.identity.luks-rekey] r[image.identity.grub-repair]
# The rotation module lives in the rootfs's own dracut module tree, not just
# in the initramfs built below, so on-device rebuilds keep it. It carries
# /etc/bes/build-identity (written by build.sh before this script ran) into
# the initramfs.
install -d /usr/lib/dracut/modules.d/90bes-identity
install -m 755 /tmp/files/dracut/modules.d/90bes-identity/module-setup.sh \
    /tmp/files/dracut/modules.d/90bes-identity/bes-identity.sh \
    /usr/lib/dracut/modules.d/90bes-identity/
install -m 644 /tmp/files/dracut/modules.d/90bes-identity/bes-identity-lib.sh \
    /tmp/files/dracut/modules.d/90bes-identity/bes-identity-pre.service \
    /tmp/files/dracut/modules.d/90bes-identity/bes-identity-post.service \
    /tmp/files/dracut/modules.d/90bes-identity/systemd-cryptsetup-root.conf \
    /usr/lib/dracut/modules.d/90bes-identity/
install -m 644 /tmp/files/dracut/05-bes-identity.conf \
    /etc/dracut.conf.d/05-bes-identity.conf

# ============================================================
# Kernel hardening
# ============================================================
# Installed before the initramfs is generated below, so the module block list
# is carried into it.
# r[impl image.hardening.kernel-parameters]
install -m 644 /tmp/files/hardening/99-bes-hardening.conf /etc/sysctl.d/99-bes-hardening.conf
# r[impl image.hardening.kernel-modules]
install -m 644 /tmp/files/hardening/bes-kernel-modules.conf /etc/modprobe.d/bes-kernel-modules.conf
install -m 644 /tmp/files/dracut/06-bes-hardening.conf /etc/dracut.conf.d/06-bes-hardening.conf
# r[impl image.hardening.apparmor]
systemctl enable apparmor.service

# r[impl image.hardening.session-defaults]
install -m 644 /tmp/files/hardening/bes-session.sh /etc/profile.d/bes-session.sh
# Non-login interactive shells skip /etc/profile.d, and login.defs covers every
# PAM session (pam_umask), including non-interactive ones.
echo 'umask 027' >> /etc/bash.bashrc
if grep -q '^UMASK[[:space:]]' /etc/login.defs; then
    sed -i 's/^UMASK[[:space:]].*/UMASK\t\t027/' /etc/login.defs
else
    printf 'UMASK\t\t027\n' >> /etc/login.defs
fi

# r[impl image.hardening.sudo]
install -m 440 /tmp/files/hardening/50-bes-sudo /etc/sudoers.d/50-bes-sudo
visudo -c

# r[impl image.hardening.rsync-daemon]
systemctl mask rsync.service

# r[impl image.hardening.temp-mounts]
# /tmp is systemd's own tmpfs (tmp.mount); the drop-in restates its options
# with noexec added. /var/tmp and /dev/shm are in /etc/fstab below.
mkdir -p /etc/systemd/system/tmp.mount.d
install -m 644 /tmp/files/hardening/tmp-mount-noexec.conf /etc/systemd/system/tmp.mount.d/50-bes-noexec.conf

# ============================================================
# Console font
# ============================================================
# r[image.base.console-font]
cat > /etc/default/console-setup << 'EOF'
ACTIVE_CONSOLES="/dev/tty[1-6]"
CHARMAP="UTF-8"
CODESET="guess"
FONTFACE="Fixed"
FONTSIZE="8x16"
VIDEOMODE=
EOF

# ============================================================
# Login banner
# ============================================================
# r[image.base.login-banner]
# agetty resolves \4 / \6 against the live network stack each time the
# login prompt is rendered, so this needs no script or systemd unit to
# stay current — the banner reflects whatever addresses are configured
# at the moment of display.
#
# r[impl image.hardening.banners]: the notice first, and no \S, which would
# name the operating system and its version.
cat > /etc/issue << 'EOF'
Authorised users only. All activity may be monitored and reported.

\n \l

IPv4: \4
IPv6: \6

EOF

# ============================================================
# Variant identification
# ============================================================
# r[image.variant.types+4]
mkdir -p /etc/bes
echo "$VARIANT" > /etc/bes/image-variant

# ============================================================
# Bootloader configuration (GRUB for metal/cloud, Pi firmware for pi)
# ============================================================
if [ "$VARIANT" = "pi" ]; then
    # r[image.boot.pi-firmware] r[image.boot.pi-cmdline] r[image.boot.pi-uart] r[image.boot.pi-pcie-gen3]
    # The Pi 5 EEPROM reads config.txt from /boot/firmware; kernel/initrd/DTB
    # for the active slot live under /boot/firmware/current/ (per the A/B
    # tryboot layout — see r[image.boot.pi-tryboot-rollback]). The shipped
    # config.txt is already in its post-migration form (os_prefix=current/
    # under [all], os_prefix=new/ under [tryboot]); we populate current/
    # ourselves below, after dracut has produced the final initramfs.
    # serial0,115200 is the Pi 5 PL011 UART (mapped via enable_uart=1 in
    # config.txt). It comes last so systemd's serial-getty starts there for
    # login, while kernel boot messages still mirror to tty1 (HDMI) for the
    # rare case a screen is attached.
    mkdir -p /boot/firmware
    install -m 644 /tmp/files/pi/config.txt /boot/firmware/config.txt
    cat > /boot/firmware/cmdline.txt << 'EOF'
console=tty1 console=serial0,115200 root=/dev/mapper/root rootflags=subvol=@,compress=zstd:1 rootfstype=btrfs ro noresume rootwait slab_nomerge page_alloc.shuffle=1 randomize_kstack_offset=on init_on_alloc=1 vsyscall=none debugfs=off lockdown=integrity apparmor=1 security=apparmor
EOF

    # r[image.boot.pi-firmware-update] r[image.boot.pi-tryboot-rollback]
    # flash-kernel-piboot (transitional) pulls in piboot-try, which provides
    # /usr/sbin/flash-kernel with Method: pi-try for the Pi 5B, the
    # piboot-try-reboot / piboot-try-validate services, and the kernel
    # postinst hook /etc/kernel/postinst.d/zz-flash-kernel that stages
    # future kernel upgrades into /boot/firmware/new/ on the running device.
    # We do NOT invoke flash-kernel during the build: its main() bails out
    # inside a chroot (systemd-detect-virt --chroot), and its migrate() copies
    # whatever sits at /boot/firmware/ root into current/ — useless for a
    # fresh image. Instead we lay out the A/B directories ourselves further
    # down, after dracut has produced the final initramfs.
    apt-get install -y -q --no-install-recommends flash-kernel-piboot

    # r[image.boot.pi-power-key]
    # Pin the power-button behaviour to a clean shutdown. Default systemd
    # behaviour matches, but shipping it explicitly makes the contract
    # discoverable for whoever wants to flip it (e.g. to `reboot` or
    # `ignore`).
    mkdir -p /etc/systemd/logind.conf.d
    install -m 644 /tmp/files/pi/50-bes-power.conf /etc/systemd/logind.conf.d/50-bes-power.conf

    # r[image.wireless.pi-bluetooth]
    # bluez enables this itself, but state it anyway: the requirement is that
    # the controller comes up with no operator action, and an inherited
    # package default is not a contract we would notice losing. The unit is
    # wanted by bluetooth.target, which udev activates only once a controller
    # appears, so this costs nothing on a board that has no radio.
    systemctl enable bluetooth.service
else
    # Ensure /etc/default/grub exists (grub package should create it)
    if [ ! -f /etc/default/grub ]; then
        mkdir -p /etc/default
        cat > /etc/default/grub << 'GRUBEOF'
GRUB_DEFAULT=0
GRUB_TIMEOUT=5
GRUB_TIMEOUT_STYLE=menu
GRUB_DISTRIBUTOR="Ubuntu"
GRUB_CMDLINE_LINUX_DEFAULT="noresume"
GRUB_CMDLINE_LINUX=""
GRUB_RECORDFAIL_TIMEOUT=5
GRUBEOF
    fi

    # r[image.boot.cloud-console]
    if [ "$VARIANT" = "cloud" ]; then
        GRUB_CMDLINE="noresume console=ttyS0,115200n8"
    else
        GRUB_CMDLINE="noresume"
    fi

    # r[image.boot.grub-timeout]
    sed -i 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=5/' /etc/default/grub
    sed -i 's/^GRUB_TIMEOUT_STYLE=.*/GRUB_TIMEOUT_STYLE=menu/' /etc/default/grub

    # r[image.boot.grub-cmdline] r[image.boot.cloud-console]
    sed -i "s/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT=\"${GRUB_CMDLINE}\"/" /etc/default/grub

    # r[impl image.hardening.boot-parameters]
    mkdir -p /etc/default/grub.d
    install -m 644 /tmp/files/hardening/99-bes-hardening.cfg /etc/default/grub.d/99-bes-hardening.cfg

    # r[image.boot.grub-timeout] (recordfail)
    if ! grep -q '^GRUB_RECORDFAIL_TIMEOUT=' /etc/default/grub; then
        echo 'GRUB_RECORDFAIL_TIMEOUT=5' >> /etc/default/grub
    else
        sed -i 's/^GRUB_RECORDFAIL_TIMEOUT=.*/GRUB_RECORDFAIL_TIMEOUT=5/' /etc/default/grub
    fi
fi

# ============================================================
# fstab and crypttab
# ============================================================
case "$VARIANT" in
    metal|pi)
        # r[image.luks.keyfile]
        mkdir -p /etc/luks
        touch /etc/luks/empty-keyfile
        chmod 000 /etc/luks/empty-keyfile

        install -m 644 /tmp/files/dracut/02-luks-keyfile.conf \
            /etc/dracut.conf.d/02-luks-keyfile.conf

        # r[image.luks.crypttab]
        cat > /etc/crypttab << 'EOF'
# <name> <device>                    <keyfile>                 <options>
root     /dev/disk/by-partlabel/root /etc/luks/empty-keyfile  force,luks,discard,headless=true,try-empty-password=true
EOF
        ;;
esac

# Boot1 fstab line varies: efi (UEFI) → /boot/efi, firmware (Pi) → /boot/firmware.
if [ "$VARIANT" = "pi" ]; then
    BOOT1_FSTAB_LINE="/dev/disk/by-partlabel/firmware /boot/firmware       vfat  umask=0077                               0 1"
else
    BOOT1_FSTAB_LINE="/dev/disk/by-partlabel/efi      /boot/efi            vfat  umask=0077                               0 1"
fi

case "$VARIANT" in
    metal|pi)
        cat > /etc/fstab << EOF
# <device>                   <mountpoint>         <fs>  <options>                           <dump> <pass>
/dev/mapper/root             /                    btrfs subvol=@,compress=zstd:1                 0 1
/dev/mapper/root             /var/lib/postgresql   btrfs subvol=@postgres,compress=zstd:1         0 2
/dev/mapper/root             /var/tmp             btrfs subvol=@var_tmp,compress=zstd:1,nodev,nosuid,noexec 0 2
tmpfs                        /dev/shm             tmpfs defaults,nodev,nosuid,noexec          0 0
/dev/disk/by-partlabel/xboot /boot                ext4  defaults                                 0 2
$BOOT1_FSTAB_LINE
EOF
        ;;
    cloud)
        cat > /etc/fstab << EOF
# <device>                   <mountpoint>         <fs>  <options>                           <dump> <pass>
/dev/disk/by-partlabel/root  /                    btrfs subvol=@,compress=zstd:1                 0 1
/dev/disk/by-partlabel/root  /var/lib/postgresql   btrfs subvol=@postgres,compress=zstd:1         0 2
/dev/disk/by-partlabel/root  /var/tmp             btrfs subvol=@var_tmp,compress=zstd:1,nodev,nosuid,noexec 0 2
tmpfs                        /dev/shm             tmpfs defaults,nodev,nosuid,noexec          0 0
/dev/disk/by-partlabel/xboot /boot                ext4  defaults                                 0 2
$BOOT1_FSTAB_LINE
EOF
        rm -f /etc/crypttab
        ;;
esac

# ============================================================
# Firewall
# ============================================================
# r[image.firewall.policy] r[image.firewall.ssh] r[image.firewall.http] r[image.firewall.enabled]
bash /tmp/scripts/setup-firewall.sh

# ============================================================
# Tailscale
# ============================================================
# r[image.tailscale.service-enabled] r[image.tailscale.ts-up]
bash /tmp/scripts/setup-tailscale.sh

# r[image.tailscale.ts-up]
install -m 755 /tmp/files/ts-up /usr/local/bin/ts-up

# r[image.tailscale.firstboot-auth]
install -m 755 /tmp/files/bes-tailscale-firstboot-auth /usr/local/bin/bes-tailscale-firstboot-auth
install -m 644 /tmp/files/systemd/bes-tailscale-firstboot-auth.service /etc/systemd/system/bes-tailscale-firstboot-auth.service
systemctl enable bes-tailscale-firstboot-auth.service

# r[image.firstboot.script]
install -m 755 /tmp/files/bes-firstboot-script /usr/local/bin/bes-firstboot-script
install -m 644 /tmp/files/systemd/bes-firstboot-script.service /etc/systemd/system/bes-firstboot-script.service
systemctl enable bes-firstboot-script.service

# Ship empty default manifests at both supported locations. With the marker-
# file gate on the service, this prevents anyone with post-boot write access
# to the unencrypted firmware partition from introducing a first-boot script
# on an image that didn't ship with one.
install -m 600 /dev/null /etc/bes/firstboot-script
if [ "$VARIANT" = "pi" ]; then
    install -m 600 /dev/null /boot/firmware/firstboot-script
fi

# ============================================================
# Network
# ============================================================
# r[image.base.network+2]
mkdir -p /etc/netplan
install -m 600 /tmp/files/netplan/01-all-en-dhcp.yaml /etc/netplan/01-all-en-dhcp.yaml

# ============================================================
# SSH
# ============================================================
# r[impl image.credentials.no-root-ssh]
mkdir -p /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/50-bes-no-root.conf << 'EOF'
PermitRootLogin no
EOF

# r[impl image.hardening.ssh]
install -m 600 /tmp/files/hardening/10-bes-sshd.conf /etc/ssh/sshd_config.d/10-bes-hardening.conf

# r[impl image.credentials.ssh-password-auth]
if [ "$VARIANT" = "cloud" ]; then
    cat > /etc/ssh/sshd_config.d/50-bes-password-auth.conf << 'EOF'
PasswordAuthentication no
EOF
else
    cat > /etc/ssh/sshd_config.d/50-bes-password-auth.conf << 'EOF'
PasswordAuthentication yes
EOF
fi
systemctl enable ssh
# r[impl image.hardening.ssh]: the server's configuration is readable by root only.
chmod 600 /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf
chmod 700 /etc/ssh/sshd_config.d

# r[impl image.credentials.host-key-regen]
install -m 644 /tmp/files/systemd/bes-ssh-keygen.service /etc/systemd/system/bes-ssh-keygen.service
systemctl enable bes-ssh-keygen.service

# ============================================================
# Scheduled jobs, logs, core dumps, su
# ============================================================
# r[impl image.hardening.cron]: only root schedules jobs, and only root can
# read the system's job definitions.
chmod 600 /etc/crontab
chmod 700 /etc/cron.d /etc/cron.hourly /etc/cron.daily /etc/cron.weekly /etc/cron.monthly /etc/cron.yearly
for f in /etc/cron.allow /etc/at.allow; do
    echo root > "$f"
    chmod 640 "$f"
done
chgrp crontab /etc/cron.allow
rm -f /etc/cron.deny /etc/at.deny

# r[impl image.hardening.journal]
mkdir -p /etc/systemd/journald.conf.d
install -m 644 /tmp/files/hardening/50-bes-journald.conf /etc/systemd/journald.conf.d/50-bes.conf
# r[impl image.journal-size]
install -m 755 /tmp/files/journal/bes-journal-size /usr/local/bin/bes-journal-size
install -m 644 /tmp/files/journal/bes-journal-size.service /etc/systemd/system/bes-journal-size.service
systemctl enable bes-journal-size.service

# r[impl image.hardening.optical-drives]: cloud instances may receive their
# cloud-init data on a virtual CD, so only metal and Pi images turn it off.
if [ "$VARIANT" != cloud ]; then
    install -m 644 /tmp/files/hardening/bes-no-optical.conf /etc/modprobe.d/bes-no-optical.conf
fi

# r[impl image.hardening.core-dumps]
install -m 644 /tmp/files/hardening/50-bes-coredumps.conf /etc/security/limits.d/50-bes-coredumps.conf
grep -qE '^\*[[:space:]]+hard[[:space:]]+core[[:space:]]+0' /etc/security/limits.conf \
    || printf '*\thard\tcore\t0\n' >> /etc/security/limits.conf
# systemd's own limits file sorts first and allows unlimited core dumps.
sed -i -E 's/^(\*|root)([[:space:]]+hard[[:space:]]+core[[:space:]]+)infinity$/\1\20/' /etc/security/limits.d/10-coredump-debian.conf
! grep -qE '^[^#].*hard[[:space:]]+core[[:space:]]+infinity' /etc/security/limits.d/10-coredump-debian.conf || {
    echo "10-coredump-debian.conf still allows unlimited core dumps" >&2
    exit 1
}
mkdir -p /etc/systemd/coredump.conf.d
install -m 644 /tmp/files/hardening/50-bes-coredump.conf /etc/systemd/coredump.conf.d/50-bes.conf

# r[impl image.hardening.su]: su is refused to everyone (sudo is the way to
# change user), through a group that has no members.
groupadd --system sugroup
sed -i '0,/^auth[[:space:]]\+sufficient[[:space:]]\+pam_rootok.so/s//&\nauth       required   pam_wheel.so use_uid group=sugroup/' /etc/pam.d/su
grep -q '^auth[[:space:]]*required[[:space:]]*pam_wheel.so use_uid group=sugroup' /etc/pam.d/su || { echo "pam_wheel was not added to /etc/pam.d/su" >&2; exit 1; }

# r[impl image.hardening.empty-passwords]: no account can log in with an empty
# password. The profile is edited as well as the generated file, so that a
# later pam-auth-update keeps the change.
sed -i 's/[[:space:]]nullok\b//' /usr/share/pam-configs/unix /etc/pam.d/common-auth /etc/pam.d/common-password
! grep -q nullok /etc/pam.d/common-auth || { echo "nullok is still in common-auth" >&2; exit 1; }

# r[impl image.hardening.banners]: the login banners name no operating system
# or version, and the message of the day comes from named files only.
# /etc/issue is written with the network addresses (r[image.base.login-banner]).
install -m 644 /tmp/files/hardening/issue /etc/issue.net
# No dynamic message of the day: it names the release. The static one points
# at this repository's guide and hardening notes.
install -m 644 -o root -g root /tmp/files/hardening/motd /etc/motd
for f in $(grep -l pam_motd /etc/pam.d/*); do
    sed -i -E '/^session[[:space:]]+optional[[:space:]]+pam_motd\.so[[:space:]]+motd=\/run\/motd\.dynamic/d' "$f"
    sed -i -E 's|^(session[[:space:]]+optional[[:space:]]+pam_motd\.so)[[:space:]]+noupdate$|\1 motd=/etc/motd noupdate|' "$f"
done
! grep -hE '^session[[:space:]]+(optional|required)[[:space:]]+pam_motd\.so' /etc/pam.d/* | grep -qv ' motd=/etc/motd ' || {
    echo "a pam_motd line shows something other than /etc/motd" >&2
    exit 1
}

# r[impl image.hardening.user-files]: start-up files of new and existing users
# are not readable by others.
for d in /etc/skel /root /home/*; do
    for f in "$d"/.bashrc "$d"/.profile "$d"/.bash_logout; do
        [ -f "$f" ] && chmod 640 "$f"
    done
done

# ============================================================
# Disk growth service
# ============================================================
# r[impl image.growth.service+4]
install -m 755 /tmp/files/grow-root-filesystem /usr/local/bin/grow-root-filesystem
install -m 644 /tmp/files/systemd/grow-root-filesystem.service /etc/systemd/system/grow-root-filesystem.service
systemctl enable grow-root-filesystem.service

# ============================================================
# Credentials
# ============================================================
# r[image.credentials.ubuntu-user]
if ! id -u ubuntu &>/dev/null; then
    useradd -m -s /bin/bash -G sudo ubuntu
fi
# r[impl image.hardening.ssh]: the accounts that may log in over SSH.
groupadd --system ssh-users
usermod -aG ssh-users ubuntu
if [ "$VARIANT" = "cloud" ]; then
    # An expired password makes PAM demand a change on every session, even ones
    # that never used a password (key-based SSH, Tailscale SSH), which locks the
    # instance out if the change cannot complete. Cloud instances get their
    # credentials from cloud-init, so ship no password at all.
    usermod --password '!' ubuntu
else
    echo "ubuntu:bes" | chpasswd
    passwd --expire ubuntu
fi

# r[image.credentials.root-disabled]
usermod -s /sbin/nologin root

# ============================================================
# Password quality and lockout
# ============================================================
# After the credentials above: the initial metal password is set through PAM,
# and these rules (which also apply to root) would refuse it.
# r[impl image.hardening.password-quality]
# Fail the build rather than ship rules that a broken checker (no dictionary,
# no module) would turn into a refusal of every password change.
if ! echo 'orca-passage-story-8199' | pwscore > /dev/null; then
    echo "ERROR: the password checker does not work; not installing password rules" >&2
    exit 1
fi
for module in pam_pwquality pam_faillock pam_pwhistory; do
    compgen -G "/usr/lib/*/security/$module.so" > /dev/null || {
        echo "ERROR: $module.so is missing; not installing password rules" >&2
        exit 1
    }
done
# The main file rather than pwquality.conf.d: compliance scanners read only the
# main file. Ubuntu ships it as comments only.
install -m 644 /tmp/files/hardening/pwquality.conf /etc/security/pwquality.conf
# r[impl image.hardening.lockout]
# faillock.conf has no include directory, so the settings are appended.
cat /tmp/files/hardening/50-bes-faillock.conf >> /etc/security/faillock.conf
install -m 644 /tmp/files/hardening/pam-configs/bes-faillock \
    /tmp/files/hardening/pam-configs/bes-faillock-notify \
    /tmp/files/hardening/pam-configs/bes-pwhistory \
    /usr/share/pam-configs/
pam-auth-update --package --enable bes-faillock bes-faillock-notify bes-pwhistory

# ============================================================
# Cloud-init
# ============================================================
# r[image.cloud-init.enabled]
# cloud-init is in packages.sh, just configure it.

# r[image.cloud-init.no-hostname-file]
mkdir -p /etc/cloud/cloud.cfg.d
if [ "$VARIANT" = "cloud" ]; then
    cat > /etc/cloud/cloud.cfg.d/99-bes.cfg << 'EOF'
create_hostname_file: false
ssh_pwauth: false
EOF
else
    cat > /etc/cloud/cloud.cfg.d/99-bes.cfg << 'EOF'
create_hostname_file: false
EOF
fi

# r[impl image.credentials.host-key-regen]: cloud-init deletes the host keys on
# an instance's first boot but makes none, so bes-ssh-keygen (ordered after it)
# makes them with the key types the image requires.
cat > /etc/cloud/cloud.cfg.d/90-bes-ssh-keys.cfg << 'EOF'
ssh_genkeytypes: []
EOF

# r[impl image.packages.sources]: cloud-init rewrites the sources at first boot,
# from HTTPS mirrors only: the EC2 regional mirror on EC2, Ubuntu's own archive
# everywhere else.
install -m 644 /tmp/files/cloud-init/90-bes-apt-sources.cfg /etc/cloud/cloud.cfg.d/90-bes-apt-sources.cfg

# Allow the default user to sudo without password (cloud-init default)
cat > /etc/sudoers.d/90-cloud-init-users << 'EOF'
# Created by BES image builder
ubuntu ALL=(ALL) NOPASSWD:ALL
EOF
chmod 440 /etc/sudoers.d/90-cloud-init-users

# Ensure there's no unminimize message in the MOTD
rm -rvf /etc/update-motd.d/60-unminimize

# r[image.cloud-init.no-network]
rm -rvf /etc/cloud/cloud.cfg.d/90-installer-network.cfg

# r[image.cloud-init.no-machineid]
: > /etc/machine-id

# ============================================================
# Hostname
# ============================================================
# Set hostname before initramfs generation so dracut does not embed a
# stale build-host hostname into the initramfs.
case "$VARIANT" in
    metal|pi)
        # r[image.hostname.metal-dhcp+2]
        : > /etc/hostname
        echo "127.0.0.1 localhost" > /etc/hosts
        echo "::1       localhost ip6-localhost ip6-loopback" >> /etc/hosts
        ;;
    cloud)
        # r[image.hostname.cloud-default+2]
        echo "ubuntu" > /etc/hostname
        echo "127.0.0.1 localhost" > /etc/hosts
        echo "127.0.1.1 ubuntu" >> /etc/hosts
        echo "::1       localhost ip6-localhost ip6-loopback" >> /etc/hosts
        ;;
esac

# ============================================================
# Generate initramfs and install bootloader
# ============================================================
# Determine kernel version (there should be exactly one)
KVER="$(find /lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V | tail -n1)"
if [ -z "$KVER" ]; then
    echo "ERROR: no kernel modules found in /lib/modules"
    exit 1
fi
echo "Kernel version: $KVER"

# r[image.base.machine-id+2]
# dracut's 10systemd module copies /etc/machine-id verbatim into the
# initramfs. Truncating it earlier in this script is not enough: something
# between that truncate and this dracut invocation has been observed to
# repopulate the file (so every flashed install inherited the same UUID via
# systemd-machine-id-commit at switch-root). Force systemd's all-zeros
# "uninitialized" marker right here so the value baked into the initramfs is
# one systemd will regenerate per install at first boot. The post-chroot
# cleanup in build.sh truncates the rootfs copy back to zero bytes.
printf '%s\n' '00000000000000000000000000000000' > /etc/machine-id

# r[image.boot.dracut]
echo "Generating initramfs with dracut..."
dracut --force --kver "$KVER"

if [ "$VARIANT" = "pi" ]; then
    # r[image.boot.pi-firmware-update] r[image.boot.pi-tryboot-rollback]
    # Lay out /boot/firmware/current/ with the dracut-generated initramfs,
    # the kernel, the Pi 5 DTB, overlays, and the GPU firmware blobs.
    # current/state=good tells piboot-try-reboot.service at next boot that
    # no tryboot is pending. autoboot.txt enables the tryboot A/B chain
    # for future kernel upgrades, which flash-kernel will then stage into
    # /boot/firmware/new/ via the zz-flash-kernel kernel postinst hook.
    echo "Laying out /boot/firmware/current/ for A/B tryboot..."

    mkdir -p /boot/firmware/current/overlays

    install -m 644 "/boot/vmlinuz-$KVER" /boot/firmware/current/vmlinuz
    install -m 644 "/boot/initrd.img-$KVER" /boot/firmware/current/initrd.img
    install -m 644 /boot/firmware/cmdline.txt /boot/firmware/current/cmdline.txt

    DTB_NAME="bcm2712-rpi-5-b.dtb"
    DTB_DIR=""
    for candidate in \
        "/usr/lib/firmware/${KVER}/device-tree/broadcom" \
        "/lib/firmware/${KVER}/device-tree/broadcom"; do
        if [ -f "${candidate}/${DTB_NAME}" ]; then
            DTB_DIR="$candidate"
            break
        fi
    done
    if [ -z "$DTB_DIR" ]; then
        echo "ERROR: could not locate ${DTB_NAME} for kernel ${KVER}" >&2
        exit 1
    fi
    install -m 644 "${DTB_DIR}/${DTB_NAME}" /boot/firmware/current/

    OVERLAYS_SRC="$(dirname "$DTB_DIR")/overlays"
    if [ -d "$OVERLAYS_SRC" ]; then
        # Copy the directory wholesale, not just *.dtbo. It also holds
        # README, which the firmware uses as a sentinel: overlays are read
        # from the slot's own overlays/ only when that file is there,
        # otherwise os_prefix is ignored for overlays and they are looked
        # for in a shared directory at the partition root (which this
        # layout does not have). Without it no overlay is applied at all,
        # silently. That is fatal on D0-stepping boards (Pi 5 Rev 1.1),
        # where the firmware's automatic bcm2712d0.dtbo is what rewrites
        # the pinctrl nodes to the register layout D0 actually has.
        # overlay_map.dtb and hat_map.dtb are dropped by the same glob.
        cp -a "$OVERLAYS_SRC"/. /boot/firmware/current/overlays/
    fi

    # GPU firmware blobs (bootcode.bin, start*.elf, fixup*.dat) live in
    # linux-firmware-raspi. They are needed both at /boot/firmware/ root
    # (read before os_prefix takes effect) and inside current/ so the slot
    # is self-contained — flash-kernel does the same at apt-upgrade time.
    BLOB_SRC=/usr/lib/linux-firmware-raspi
    for blob in "$BLOB_SRC"/bootcode.bin "$BLOB_SRC"/start*.elf "$BLOB_SRC"/fixup*.dat; do
        [ -f "$blob" ] || continue
        install -m 644 "$blob" /boot/firmware/
        install -m 644 "$blob" /boot/firmware/current/
    done

    echo good > /boot/firmware/current/state

    cat > /boot/firmware/autoboot.txt << 'EOF'
[all]
tryboot_a_b=1
EOF
else
    # r[image.boot.grub-install] r[image.boot.grub-uuids]
    echo "Installing GRUB (target=$GRUB_TARGET)..."
    rm -rf /boot/grub
    mkdir -p /boot/grub
    update-grub
    grub-install \
        --target="$GRUB_TARGET" \
        --efi-directory=/boot/efi \
        --bootloader-id=ubuntu \
        --no-nvram \
        --removable
fi

# ============================================================
# Final package cleanup
# ============================================================
apt-get autoremove -y -q
apt-get clean

echo "--- configure.sh complete ---"
