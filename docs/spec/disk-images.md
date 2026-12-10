# Disk Images

## Partition Layout

r[image.partition.table]
The disk image must use a GPT partition table.

r[image.partition.count]
The disk image must contain exactly three partitions: EFI, extended boot, and
root. There is no swap partition.

r[image.partition.efi]
For the `metal` and `cloud` variants, the first partition must be an EFI
System Partition (type UUID `C12A7328-F81F-11D2-BA4B-00A0C93EC93B`),
formatted as FAT32, labeled `efi`, and sized 512 MiB.

r[image.partition.pi-firmware]
For the `pi` variant, the first partition occupies the same role as the EFI
partition above but holds the Raspberry Pi firmware files, kernel, initramfs,
DTBs and overlays read by the Pi 5 EEPROM bootloader. It must be a FAT32
partition (type UUID `C12A7328-F81F-11D2-BA4B-00A0C93EC93B`), labeled
`firmware`, and sized at least 1 GiB. It is mounted at `/boot/firmware`.

r[image.partition.xboot]
The second partition must be a Linux extended boot partition (type UUID
`BC13C2FF-59E6-4262-A352-B275FD6F7172`), formatted as ext4, labeled `xboot`,
and sized 1 GiB.

> r[image.partition.root]
> The third partition must be a Linux root partition, labeled `root`, using all
> remaining disk space. The type UUID must be architecture-specific:
>
> - amd64: `4F68BCE3-E8CD-4DB1-96E7-FBCAF984B709`
> - arm64: `B921B045-1DF0-41C3-AF44-4C6F280D3FAE`

## BTRFS Configuration

r[image.btrfs.format+2]
The root partition (or the LUKS volume on top of it, for the encrypted
variant) must be formatted as BTRFS with the label `ROOT`, the xxhash
checksum algorithm, and the `block-group-tree` and `squota` features enabled.

r[image.btrfs.subvolumes+2]
The BTRFS filesystem must contain three subvolumes: `@` mounted at `/`,
`@postgres` mounted at `/var/lib/postgresql`, and `@var_tmp` mounted at
`/var/tmp`.

r[image.btrfs.compression]
All BTRFS mounts must use transparent zstd compression at level 1 via the
`compress=zstd:1` mount option.

r[image.btrfs.quotas]
BTRFS simple quotas must be enabled on the filesystem.

## Variants

> r[image.variant.types+4]
> Three build-time image variants must be supported: `metal`, `cloud`, and
> `pi`.
>
> The `metal` variant encrypts the root partition with LUKS2. It is intended
> for bare-metal and on-premise virtualisation. The image ships with a
> placeholder empty passphrase; a directly-booted image rotates its own
> master key on first boot (see r[image.identity.luks-rekey]), while the
> installer additionally rotates the master key and enrolls the real unlock
> mechanism (TPM, keyfile, or recovery passphrase) for installed systems.
>
> The `cloud` variant does not encrypt the root partition. It is intended for
> cloud environments where encryption at rest is provided by the
> infrastructure. The ISO installer is built from the cloud image.
>
> The `pi` variant targets Raspberry Pi 5 and is always arm64. It encrypts
> the root partition with LUKS2 (same scheme as `metal`, with an empty
> placeholder passphrase) but boots via the Pi firmware path rather than
> UEFI/GRUB — see r[image.boot.pi-firmware]. There is no installer for the
> `pi` variant; deployment is image-flash to SD/USB/NVMe, and the flashed
> image rotates its own master key on first boot (see
> r[image.identity.luks-rekey]).
>
> The file `/etc/bes/image-variant` records the disk-encryption mode of the
> running system. Build-time images write the build variant (`metal`,
> `cloud`, or `pi`). For non-Pi images the installer overwrites this with
> the user's chosen encryption mode: `luks-tpm`, `luks-keyfile`, or `plain`.
> Runtime scripts must not assume the file contains only one of those
> values; they should detect the actual situation (e.g. whether LUKS is
> active) instead.

## Base System

r[image.base.debootstrap]
The base system must be debootstrapped into the `@` subvolume.
The debootstrap must create the minimal viable bootable system.

r[image.base.current-packages]
Every package installed in the image must be at the newest version its
configured archives offer at build time, including the suite's updates and
security pockets, not only the version the suite was released with. In
particular, the image must not trust a root certificate authority that those
archives have already withdrawn.

r[image.base.machine-id+2]
`/etc/machine-id` must be truncated to zero bytes so that systemd generates a
unique machine ID on each first boot. The image's initramfs must also carry an
uninitialized `/etc/machine-id` (zero bytes, or a string systemd recognises as
uninitialized such as the all-zeros UUID): if the initramfs ships a populated
value, systemd commits it to the root filesystem at switch-root, and every
install ends up with the same machine ID.
The image must not carry any other stored machine ID that systemd adopts at
first boot in place of generating a fresh one.
In particular, the D-Bus machine ID at `/var/lib/dbus/machine-id` must be
either absent or a symlink to `/etc/machine-id`: systemd seeds an empty
`/etc/machine-id` from a regular file there.

r[image.base.resolver]
systemd-resolved must be enabled and configured as the system DNS resolver.

r[image.base.network+2]
A netplan configuration must be installed at
`/etc/netplan/01-all-en-dhcp.yaml` that matches all Ethernet interfaces
(`en*`) and enables DHCPv4. This ensures that all images obtain an IP
address on first boot regardless of whether cloud-init or any other
datasource is present.

r[image.base.console-font]
The `console-setup` and `kbd` packages must be installed so that
`systemd-vconsole-setup.service` configures the Linux console with a
readable font at boot. `/etc/default/console-setup` must be present with
`FONTFACE="Fixed"` and `FONTSIZE="8x16"`.

r[image.base.login-banner]
The pre-login banner displayed on every TTY, including the serial
console, must include the host's current IPv4 and IPv6 network
addresses. An operator with serial-only access (no HDMI, no prior
network knowledge) must be able to read the addresses straight off the
banner without logging in first.

## Packages

r[image.packages.bes-tools]
The bes-tools APT repo must be configured. The `bestool` package must be
installed from this repo (it is exclusively published there). When the OS
archive of a given suite ships an outdated version of any other required
package, the bes-tools repo must be the source for that package; otherwise
the OS archive is preferred.

r[image.packages.podman]
Podman version >=5.0.0 must be pre-installed.

r[image.packages.kopia+2]
Kopia version >=0.22.0 must be pre-installed, from the bes-tools APT repo,
which must be preferred for it.

r[image.packages.tailscale]
Tailscale version >=1.92.0 must be pre-installed.
The official Tailscale apt repository must be configured and preferred.

r[image.packages.bestool+2]
bestool version >=1.4.0 must be pre-installed.

r[image.backups.system-logs]
The image must carry the bestool backup definition of type `system-logs`,
which backs up `/var/log` through Canopy once the server is enrolled.

r[image.packages.upki]
upki must be pre-installed from the bes-tools repo, with its periodic refresh
of certificate revocation data enabled.

r[image.packages.sources]
The image must fetch Ubuntu packages over HTTPS only. On EC2 it must use the
region's Ubuntu mirror, and elsewhere Ubuntu's own archive. Security updates
must come from Ubuntu's security archive. APT
must refuse a repository that is unsigned or weakly signed, or that loses its
signature, and must check the dates of its Release files.

r[image.packages.security-updates]
The image must install updates from the distribution's security pocket
automatically, once a day, and nothing else automatically. It must never
reboot on its own to complete an update; a service is restarted after an
update as `r[image.packages.service-restart+2]` requires. Packages that are
held stay at their version.

> The image carries no exemption from the restart: exemptions belong to the
> workloads, which are installed after the image (by the infrastructure
> playbooks, or by a package that ships its own exemption).

r[image.packages.chrony]
Chrony must be installed and enabled as the system time synchronization
daemon. No other time synchronization daemon (in particular,
systemd-timesyncd) may be active on the running image.

r[image.packages.service-restart+2]
After an APT operation on the running system, any service whose executable or
a shared library it had mapped was replaced by that operation must be
restarted automatically so it runs the upgraded code. This must happen without
interactive prompting.

> r[image.packages.pi-utils]
> For the `pi` variant, the Raspberry Pi firmware and device-tree utilities
> must be installed. An operator on a deployed board must be able to ask the
> firmware for the SoC temperature, the throttling and under-voltage flags,
> the clock and voltage rails, and the running firmware version; read the
> VideoCore log; inspect and drive the state of individual GPIO pins; and
> inspect, merge and apply device-tree overlays and parameters against a
> running system.
>
> The device-tree half is required alongside the diagnostics because
> r[image.boot.pi-peripherals] and r[image.boot.pi-tpm-overlay] put the
> board's peripherals behind overlays and parameters that `config.txt` sets
> at boot and nothing on the running system can revisit. Without them, the
> only way to learn whether a HAT is wired to the pins its overlay claims is
> one reboot per guess, on a headless board in a place we cannot visit.

## Bootloader

r[image.boot.dracut]
The shipped image's initramfs must be portable across hardware — it is not
yet bound to a specific machine, so it must contain the kernel modules for
the hardware classes the image is intended to run on (see
`image.boot.hardware-drivers` and `image.boot.cloud-drivers`). The installer
specialises the initramfs to the target machine after install (see
`installer.write.rebuild-boot-config`).

> r[image.boot.hardware-drivers+5]
> The image must be able to boot on hardware not present at image-build time.
> For the `metal` and `cloud` variants, drivers for the following categories
> must be available at boot, either built into the kernel or included in the
> initramfs:
>
> - **NVMe:** `nvme`, `nvme_core`
> - **SATA/AHCI:** `ahci`
> - **RAID controllers:** `megaraid_sas`, `mpt3sas`
> - **Virtio (KVM/Proxmox/GCP/OpenStack):** `virtio_blk`, `virtio_scsi`,
>   `virtio_net`, `virtio_pci`
> - **Intel Ethernet:** `e1000e`, `igb`, `ixgbe`, `i40e`, `ice`
> - **Broadcom Ethernet:** `bnxt_en`, `tg3`
> - **Mellanox/NVIDIA Ethernet:** `mlx5_core`
> - **USB storage:** `usb_storage`, `uas`
> - **Hyper-V:** `hv_storvsc`, `hv_netvsc`, `hv_vmbus`
>
> This does not apply to the `pi` variant, whose target hardware is fixed and
> whose kernel does not provide these modules.

> r[image.boot.cloud-drivers+6]
> The cloud variant must additionally have drivers for cloud-specific hardware
> available at boot, on the same terms:
>
> - **AWS:** `ena`, `xen_blkfront`
> - **GCP:** `gve`

r[image.boot.grub-install]
For the `metal` and `cloud` variants, GRUB must be installed as the EFI
bootloader with `--bootloader-id=ubuntu`.

r[image.boot.grub-timeout]
GRUB must be configured with `GRUB_TIMEOUT=5`,
`GRUB_TIMEOUT_STYLE=menu`, and `GRUB_RECORDFAIL_TIMEOUT=5`.

r[image.boot.grub-cmdline]
The GRUB kernel command line must include `noresume`.

r[image.boot.cloud-console]
The cloud variant must append `console=ttyS0,115200n8` to the GRUB kernel
command line so that boot output is visible on the EC2 serial console (and
equivalent serial consoles on other cloud providers).

r[image.boot.grub-uuids]
The generated `grub.cfg` must reference filesystem UUIDs that match the
actual on-disk filesystems. Specifically, every `search --no-floppy --fs-uuid
--set=root` directive and every `root=UUID=` kernel parameter in `grub.cfg`
must correspond to a UUID present on one of the image's partitions or
volumes. A mismatch means the system will fail to boot.

> r[image.boot.pi-firmware]
> For the `pi` variant, the bootloader is the Raspberry Pi 5 EEPROM
> firmware. No GRUB is installed. The firmware partition (mounted at
> `/boot/firmware`) must contain `config.txt`, the Pi-specific DTB
> (`bcm2712-rpi-5-b.dtb`) and its overlays, and a kernel + initramfs
> pair selected by `config.txt`. The EEPROM does not discover the kernel
> and initramfs by scanning the partition: `config.txt` must name both
> explicitly, and the names it gives must resolve to files present in
> the boot slot it selects — see r[image.boot.pi-tryboot-rollback].
>
> The overlay set must be complete as the kernel packages it, including
> the files in it that are not themselves overlays. The firmware reads
> overlays from the active boot slot only when the slot's overlay
> directory carries the marker file (`overlays/README`) that says it is
> a real overlay directory; without it the firmware disregards the slot
> and looks for a shared overlay directory at the root of the partition
> instead, which this layout does not have, and applies no overlays at
> all without reporting an error. Overlays are not only the ones
> `config.txt` names: the firmware applies a fixup overlay of its own on
> board revisions that need one, so a slot missing the marker can leave
> the kernel with a device tree that does not describe the silicon it is
> running on.

r[image.boot.pi-cmdline]
For the `pi` variant, kernel command-line arguments are read from
`/boot/firmware/cmdline.txt`. The cmdline must reference the LUKS-mapped
root device (`root=/dev/mapper/root`) and the BTRFS subvolume
(`subvol=@,compress=zstd:1`).

r[image.boot.pi-firmware-update]
For the `pi` variant, kernel, initramfs, DTB and overlay updates must be
propagated to the firmware partition on every kernel package upgrade,
without operator action. The propagation must not overwrite the running
known-good boot assets — see r[image.boot.pi-tryboot-rollback].

> r[image.boot.pi-tryboot-rollback]
> For the `pi` variant, the firmware partition must implement an A/B
> boot layout: new kernel/initramfs/DTB assets are staged separately
> from the running known-good set, and a single failed boot of the new
> assets must automatically roll back to the previous known-good set on
> the next boot, with no operator intervention. A subsequent successful
> boot of the new assets must promote them to known-good.
>
> The EEPROM firmware must be recent enough to support the trial-boot
> mechanism. On Pi 5 / 500 / CM5 the floor is firmware dated
> `2025-02-11` or later.

r[image.boot.pi-uart]
For the `pi` variant, the kernel console must be available on the Pi 5
dedicated debug UART connector at 115200 baud, so a USB-TTL adapter on
that connector is the supported headless console. Pi 5 deployments are
unlikely to have HDMI attached.

r[image.boot.pi-peripherals]
For the `pi` variant, I2C and SPI must be enabled at the device-tree level
(`dtparam=i2c_arm=on` and `dtparam=spi=on` in `config.txt`), and the
`i2c-tools` package must be installed for userspace access.

r[image.boot.pi-tpm-overlay]
For the `pi` variant, the `tpm-slb9670` device-tree overlay must be enabled
in `config.txt` so that an Infineon SLB9670 SPI TPM 2.0 module on a HAT is
picked up automatically when present. With no TPM attached, the kernel
probes SPI, sees no response, and skips, leaving boot unaffected.

r[image.boot.pi-pcie-gen3]
For the `pi` variant, the Pi 5's onboard PCIe x1 lane must be set to gen 3
(`dtparam=pciex1_gen=3` in `config.txt`) for full NVMe HAT throughput, and
the boot splash must be disabled (`disable_splash=1`) so the console stays
clean for headless deployments.

> r[image.boot.pi-power-key]
> For the `pi` variant, a systemd-logind drop-in must be installed at
> `/etc/systemd/logind.conf.d/50-bes-power.conf` setting
> `HandlePowerKey=poweroff` — a short press on the Pi 5 power button
> performs a graceful shutdown.
>
> Operators may re-task the button by editing the drop-in (e.g. `reboot`,
> `suspend`, or `ignore` to release the event to a userspace listener on
> `/dev/input/event*`). Holding the button for more than five seconds
> triggers a firmware-level hard cut that the OS cannot intercept.

## Wireless

> r[image.wireless.pi-bluetooth]
> For the `pi` variant, the onboard Bluetooth controller must be usable
> from userspace: its firmware must be present in the image, a Bluetooth
> host stack must be installed, and the controller must be brought up
> automatically once the system has booted, with no operator action.
> Bluetooth must not be disabled at the device-tree level.
>
> The adapter must not be discoverable and must not accept unsolicited
> pairing by default; pairing a device is a deliberate operator action.
> These images are deployed as headless appliances on networks we do not
> control, and an adapter that advertises itself is an inbound surface
> that r[image.firewall.policy] does not cover.
>
> This governs the state the image ships in, not what software on the
> running system may do. An application that manages its own connections
> or its own Bluetooth Low Energy advertising is configuring the adapter
> deliberately, which is the action the default exists to require.

> r[image.wireless.pi-wifi]
> For the `pi` variant, the onboard Wi-Fi controller must be usable from
> userspace: its firmware must be present in the image, and a supplicant
> capable of WPA2 and WPA3 authentication must be installed, so that an
> operator can attach the system to a wireless network after boot. The
> wireless regulatory database must be installed so the kernel can apply
> per-country channel and transmit-power limits when a domain is set.
>
> No wireless network is configured in the image, and the system must not
> attempt to join one unprompted — r[image.base.network] covers Ethernet
> only. The regulatory domain is left at the conservative world-roaming
> default rather than pinned to a country: deployments span
> jurisdictions, so no single country code is correct, and world-roaming
> is the one setting permitted everywhere. An operator who needs the full
> channel set for their location sets the domain when they configure the
> network.

## Hardening

The managed-server baseline of the infrastructure playbooks applies the same
settings to servers that were not built from an image, and to servers built
from older images.

r[image.hardening.kernel-parameters]
The image must set the kernel parameters in the following table to the value
given for each, overriding the distribution's value, at every boot. They must
be set in `/etc/sysctl.d/99-bes-hardening.conf`, the file that the
managed-server baseline writes, so that the two converge.

| parameter | value |
|---|---|
| `kernel.kptr_restrict` | `2` |
| `kernel.dmesg_restrict` | `1` |
| `kernel.yama.ptrace_scope` | `2` |
| `kernel.unprivileged_bpf_disabled` | `1` |
| `net.core.bpf_jit_harden` | `2` |
| `kernel.kexec_load_disabled` | `1` |
| `kernel.perf_event_paranoid` | `3` |
| `kernel.randomize_va_space` | `2` |
| `kernel.sysrq` | `176` |
| `kernel.apparmor_restrict_unprivileged_userns` | `1` |
| `kernel.io_uring_disabled` | `1` |
| `dev.tty.ldisc_autoload` | `0` |
| `vm.unprivileged_userfaultfd` | `0` |
| `fs.protected_fifos` | `2` |
| `fs.protected_regular` | `2` |
| `fs.protected_symlinks` | `1` |
| `fs.protected_hardlinks` | `1` |
| `fs.suid_dumpable` | `0` |
| `accept_redirects`, IPv4 and IPv6, every interface | `0` |
| `secure_redirects`, IPv4, every interface | `0` |
| `send_redirects`, IPv4, every interface | `0` |
| `accept_source_route`, IPv4 and IPv6, every interface | `0` |
| `rp_filter`, IPv4, every interface | `2` |
| `net.ipv4.tcp_syncookies` | `1` |
| `net.ipv4.icmp_echo_ignore_broadcasts` | `1` |
| `net.ipv4.icmp_ignore_bogus_error_responses` | `1` |

"Every interface" includes interfaces that appear after boot.

> Reverse path filtering is loose because strict filtering drops the
> asymmetric traffic of Tailscale. io_uring is limited to root; the
> managed-server baseline opens it to PostgreSQL where it installs it.

r[image.hardening.kernel-modules]
The image must prevent the kernel modules in the following table from
loading, from the root filesystem and from the initramfs alike, by
`/etc/modprobe.d/bes-kernel-modules.conf`, the file that the managed-server
baseline writes.

| group | modules |
|---|---|
| known vulnerable | `esp4`, `esp6`, `rxrpc`, `rds`, `rds_tcp` |
| unused protocol | `dccp`, `sctp`, `tipc`, `n_hdlc`, `ax25`, `netrom`, `rose`, `x25`, `appletalk`, `can`, `atm` |
| unused filesystem | `cramfs`, `freevxfs`, `jffs2`, `hfs`, `hfsplus`, `udf` |
| unused hardware | `firewire-core`, `vivid` |

> squashfs stays loadable: the AWS SSM Agent is installed as a snap on
> managed instances, and snaps mount squashfs images.

r[image.hardening.boot-parameters]
The image must boot with the kernel command-line parameters `slab_nomerge`,
`page_alloc.shuffle=1`, `randomize_kstack_offset=on`, `init_on_alloc=1`,
`vsyscall=none`, `debugfs=off`, `lockdown=integrity`, `apparmor=1` and
`security=apparmor`, in addition to the parameters the variant needs. On GRUB
variants they must be added by `/etc/default/grub.d/99-bes-hardening.cfg`,
the file that the managed-server baseline writes, so that a regenerated GRUB
configuration keeps them.

r[image.hardening.apparmor]
AppArmor and its utilities must be installed, and the profiles that installed
packages ship must be loaded at boot.

r[image.hardening.session-defaults]
Interactive shells must be logged out after 900 seconds idle at the prompt,
and a session must not be able to lengthen or remove that timeout. Login
sessions and interactive shells must start with a umask of `027`, so that new
files are not readable by other users.

r[image.hardening.sudo]
sudo must run commands in a pseudo-terminal and must log every use to
`/var/log/sudo.log`. Commands run through sudo must start with a umask of
`022`, whatever the umask of the session that runs sudo, so that files created
as root stay readable by services that run as other users. The image's sudo
configuration must be valid.

r[image.hardening.rsync-daemon]
The rsync daemon must be masked, so that it cannot be started even if a
configuration for it is added. The rsync client stays installed.

r[image.hardening.temp-mounts]
`/tmp`, `/var/tmp` and `/dev/shm` must each be a separate mount, mounted
`nodev`, `nosuid` and `noexec`. `/tmp` and `/dev/shm` are memory-backed and
emptied at boot; `/var/tmp` is on disk and keeps its contents across reboots.
Each must be writable by every user, with the sticky bit set.

r[image.hardening.password-quality]
A password set for any account, root included, must be rejected unless it
has at least 14 characters, is not based on a dictionary word, repeats no
character more than 3 times in a row, and, when it replaces a password,
differs from it in at least 2 characters and from each of the previous 24.
The rules must not require particular classes of character. The rules must
be in `/etc/security/pwquality.conf`, the file that the
installer checks against and that the managed-server baseline writes.

> Character class requirements are left out on NIST SP 800-63B's advice:
> they push people towards predictable passwords and add little strength.

r[image.hardening.lockout]
After 4 consecutive failed password authentications, an account must be
refused for 900 seconds. Authentication that does not use the account's
password, such as SSH keys, must not count towards the limit.

r[image.hardening.ssh]
The SSH server must refuse host-based and `.rhosts` authentication, empty
passwords and environment variables passed by the client, and must forward
nothing: no TCP ports, agent, X11 or sockets. It must log at the
INFO level; give a client 60 seconds to authenticate; allow 4 authentication
attempts per connection, 10 sessions per connection and at most 10
unauthenticated connections before it starts refusing them (refusing them all
at 60); and drop a client that has not answered for 15 minutes. It must offer
only authenticated ciphers or counter mode ciphers, and only SHA-2 MACs, and
must refuse GSSAPI authentication. It
must accept only these key types, for users and for its own host keys: ECDSA
P-384, RSA of 3072 bits or more, and Ed25519 (for users, also Ed25519 FIDO
security keys). Ed25519 is accepted as a transition measure, until the
server's SSH supports hybrid post-quantum keys; ECDSA P-256 and P-521 are
refused. Only members of the `ssh-users`
group may log in, and the `ubuntu` account must be a member. Its
configuration must be readable by root only, and must take precedence over
any later drop-in that sets the same options.

r[image.hardening.cron]
Only root may schedule jobs with cron or at, and only root may read the
system's job definitions.

r[image.hardening.journal]
The journal must be kept across reboots and compressed, and must not be
copied to a syslog daemon.

r[image.hardening.optical-drives]
Metal and Pi images must not load drivers for optical drives. Cloud images
keep them, since a platform may deliver instance data on a virtual CD.

r[image.journal-size]
The journal must be allowed to use up to a tenth of the file system that holds
it, with no fixed upper limit. The limit must follow the file system's size:
it is set once the disk has grown on first boot, and again at a later boot if
the file system has grown since. journald's own free-space reserve stays in
place.

r[image.hardening.core-dumps]
Processes must not write core dumps, and systemd must neither store core
dumps nor process them into backtraces. No limits file may allow unlimited
core dumps.

r[image.hardening.banners]
The local and remote login banners must say that use is for authorised users
and may be monitored, and must not name the operating system or its version.
SSH must show the remote banner before authentication.
PAM must show no dynamic message of the day, only a static one named
explicitly, which links to the image guide and the hardening register.

r[image.hardening.su]
No user may use `su` to become another user; root may. Changing user is done
with sudo, which is logged.

r[image.hardening.empty-passwords]
No account may log in with an empty password, including after the PAM
configuration is regenerated.

r[image.hardening.user-files]
The shell start-up files of every user, and those copied to new users, must
not be readable by others.

## Firewall

r[image.firewall.policy]
UFW must be configured with default deny incoming, allow outgoing, and allow
forwarding policies.

r[image.firewall.ssh]
SSH (port 22/tcp) must be allowed from all sources by default. This rule is
removed when Tailscale connects successfully.

r[image.firewall.http]
HTTP (port 80/tcp), HTTPS (port 443/tcp), and HTTP/3 (port 443/udp) must be
allowed.

r[image.firewall.enabled]
UFW must be force-enabled during image configuration.

r[image.firewall.loopback]
UFW must accept all traffic on the loopback interface, in both directions, and
must drop incoming traffic from a loopback address (`127.0.0.0/8`, `::1`) that
arrives on any other interface. These rules must be stored as UFW rules, so
that `ufw status` lists them.

r[image.firewall.kernel-settings]
Starting UFW must not undo a kernel setting that
r[image.hardening.kernel-parameters] requires: in particular, martian packets
must stay logged.

r[image.firewall.manageable]
The firewall rules shipped in the image must be stored in the form UFW itself
writes, so that UFW's own commands can list and modify them on a booted
system. In particular, each rule's comment must be stored in UFW's encoded
form rather than as plain text.

## Tailscale

r[image.tailscale.service-enabled]
The `tailscaled` systemd service must be enabled but Tailscale must not be
joined to any tailnet — that happens either via `ts-up` or via the installer's
first-boot configuration.

r[image.tailscale.ts-up]
A helper script must be installed at `/usr/local/bin/ts-up` that interactively
prompts for a Tailscale auth key, connects to the tailnet with `--ssh`, and on
success restricts the SSH UFW rule to LAN ranges (RFC 1918, ULA) and the
`tailscale0` interface.

> r[image.tailscale.firstboot-auth]
> A systemd service must be installed and enabled with run conditions that
> trigger when either of the following non-empty files exists:
>
> - `/etc/bes/tailscale-authkey` — written by the installer onto the root
>   filesystem.
> - `/boot/firmware/tailscale-authkey` — operator drop-in on the `pi` variant's
>   firmware FAT partition. An operator can write this file from a workstation
>   (mounting the SD card or USB drive before first boot) so the Pi joins the
>   tailnet on first boot without needing console or LAN access.
>
> When triggered, the service must authenticate to tailscale using the auth key
> read from the first of those files that exists, and enable `--ssh`.
>
> If tailscale is already authenticated when the service runs, it must exit
> cleanly without consuming or modifying any auth-key file.
>
> On success the service must delete the key file it consumed and restrict the
> SSH UFW rule to LAN ranges and the `tailscale0` interface (the same firewall
> tightening that `ts-up` performs).
> The service must remain enabled: with neither key file present the service
> is effectively a no-op, and it leaves open the possibility to re-enable
> first-boot auth by adding either file.
>
> On failure the service must log the error but not prevent boot. The service
> must be ordered after `tailscaled.service` and `network-online.target`.

r[image.tailscale.auto-update]
A weekly cron job must be present to run `apt install -y tailscale`.

## First-boot script

> r[image.firstboot.script]
> A systemd service must be installed and enabled that runs at boot when the
> following two conditions both hold:
>
> 1. The marker file `/etc/bes/firstboot-script.done` does not exist.
> 2. At least one of the manifest paths exists:
>    - `/etc/bes/firstboot-script` — installer-staged, on the root filesystem.
>    - `/boot/firmware/firstboot-script` — operator drop-in on the `pi`
>      variant's firmware FAT partition.
>
> The shipped image must include an empty manifest file at
> `/etc/bes/firstboot-script` (every variant) and at
> `/boot/firmware/firstboot-script` (`pi` variant only).
>
> Manifest format (blank lines and lines whose first non-whitespace character
> is `#` are ignored): exactly two meaningful lines, in order:
>
> 1. A URL using either the `http` or `https` scheme.
> 2. A checksum in the form `sha256:<64-hex>`.
>
> A manifest with no meaningful lines (empty or comments-only) must be
> treated as "no script to run": the service writes the marker and returns
> success without fetching anything.
>
> When a manifest with meaningful content exists, the service must download
> the URL, verify that the sha256 digest of the downloaded bytes matches
> the manifest, then execute the downloaded file as root.
>
> The marker `/etc/bes/firstboot-script.done` and the deletion of all
> manifest files must happen after a successful download+checksum (or after
> determining that no manifest has content), and before the downloaded
> file is executed. The marker therefore reflects "this image has had its
> first-boot opportunity consumed", independent of whether the operator's
> script itself succeeded. If the download fails or the checksum does not
> match, neither the marker nor any manifest file may be touched, so a
> subsequent boot retries.
>
> On failure (anywhere in the pipeline) the service must log the error but
> must not prevent boot. The service must be ordered after the tailscale
> first-boot auth service from `r[image.tailscale.firstboot-auth]`, but must
> not require that service to succeed. The service must additionally be
> ordered after `network-online.target` and `local-fs.target`.

## Disk Growth

> r[image.growth.service+4]
> A systemd service `grow-root-filesystem.service` must run early at boot,
> before user sessions and after first-boot identity rotation has completed
> (see r[image.identity.luks-rekey]) — this ordering is why that
> re-encryption is guaranteed to cover only the image-sized area, never any
> space this service later adds. It expands the root partition and
> filesystem if additional disk space is available, and must, in order:
>
> 1. Move the GPT secondary header to the end of the disk.
> 2. Expand the root partition to fill available space.
> 3. If LUKS is active, resize the LUKS container.
> 4. Resize the BTRFS filesystem to fill the partition (or LUKS volume).

## Credentials

r[image.credentials.ubuntu-user]
A `ubuntu` user must exist. On the metal and Pi images it must have the
pre-set password `bes`, marked expired so that console login forces an
immediate password change. On the cloud image the account must have no usable
password and must not be marked expired: cloud instances authenticate with
keys provisioned by cloud-init, and an expired password makes every login
session demand a password change, including sessions that authenticated by
key or through Tailscale SSH.

r[image.credentials.root-disabled]
The `root` user must have its shell set to `/sbin/nologin`.

r[image.credentials.no-root-ssh]
SSH access for the `root` user must be disabled via `PermitRootLogin no`.

r[image.credentials.ssh-password-auth]
The cloud build-time image must have SSH password authentication disabled;
only key-based authentication is permitted. The metal build-time image must
have SSH password authentication enabled so that the pre-set `ubuntu` user
credentials are usable over SSH.

r[image.credentials.no-host-keys+2]
The image must not contain SSH host keys (`/etc/ssh/ssh_host_*`). The
openssh-server package generates host keys at install time, but these must
be deleted during the image build so that each deployed instance generates
its own unique keys on first boot. Shipping shared host keys is a security
risk (enables MITM) and leaks the build machine's hostname in the key
comment.

r[image.credentials.host-key-regen]
A service must be installed and enabled that regenerates SSH host keys on
first boot when they are missing. The service must run before the SSH
daemon starts and must be conditioned on a host key file not existing so
that it is a no-op on subsequent boots. It must make an Ed25519 key, an ECDSA
P-384 key and an RSA key of 3072 bits, and no other first-boot step may make
host keys of other types.

## Cloud-Init

r[image.cloud-init.enabled]
cloud-init must be installed and enabled, allowing cloud providers and NoCloud
data sources to inject configuration (networking, SSH keys) at first boot.

r[image.cloud-init.apt-codename]
A booted instance's APT sources must reference the suite the system is
actually running. cloud-init rewrites those sources on first boot and
resolves the codename by executing `lsb_release`, substituting the literal
string `UNAVAILABLE` for every field when that fails; the image must make
that lookup succeed, since otherwise APT cannot fetch anything at all.

r[image.cloud-init.no-hostname-file]
cloud-init must be configured with `create_hostname_file: false` so that the
hostname is provided by DHCP rather than a static file.

r[image.cloud-init.no-network]
cloud-init must not have network configs in the image.

r[image.cloud-init.no-machineid]
The /etc/machine-id file must be blank in the image so it's unique per install.

## Hostname

r[image.hostname.metal-dhcp+2]
The metal build-time image must ship with an empty `/etc/hostname` (zero
bytes) so that `systemd-hostnamed` accepts DHCP-provided transient
hostnames. `/etc/hosts` must contain only `localhost` entries (no
`127.0.1.1` line).

r[image.hostname.cloud-default+2]
The cloud build-time image must ship with `ubuntu` as the static hostname
in `/etc/hostname`. Cloud-init with `create_hostname_file: false` prevents
cloud-init from touching this file; the hostname comes from DHCP or
instance metadata at runtime.

## Encryption (Metal Build Variant)

### LUKS

r[image.luks.format]
The root partition must be formatted with LUKS2 using an empty passphrase in
key slot 0.

r[image.luks.keyfile]
An empty keyfile must be installed at `/etc/luks/empty-keyfile` with mode 000.
Dracut must be configured to include this keyfile in the initramfs.

r[image.luks.crypttab]
`/etc/crypttab` must be configured to automatically decrypt the root on boot.

## First-boot identity

r[image.identity.record]
The image must carry a record of its build-time identifiers — the GPT disk
GUID, each partition's PARTUUID, the LUKS UUID and volume-key digest where
the variant is encrypted, the btrfs filesystem ID, the xboot UUID, and the
boot1 FAT volume serial — at `/etc/bes/build-identity`. The record must be
present in both the root filesystem and the initramfs.

r[image.identity.rotate]
At boot, before the root filesystem is mounted, every identifier that still
equals its recorded value must be replaced with a fresh random one. The
xboot UUID is exempt from this on GRUB variants, since the boot loader
embeds it in a way that cannot be rewritten before the root filesystem is
mounted without an unrecoverable power-loss window — see
r[image.identity.grub-repair] for how GRUB variants instead keep booting
correctly. A system whose identifiers already differ from the record must
be left untouched.

r[image.identity.luks-rekey]
On encrypted variants, while the volume's master key is still the one it
was built with, or while a re-encryption is already in progress, the volume
must be re-encrypted under a fresh master key before it is unlocked for
use. Interruption at any point must leave a volume that the next boot can
unlock and finish re-encrypting. This must complete before the root
filesystem is grown, so that only the image-sized area is rewritten.

r[image.identity.grub-repair]
On GRUB variants, a `grub.cfg` that references a recorded identifier must
be rewritten to the current values, with no window in which it is
partially written. If the running boot was started from a reference that
no longer resolves, the system must reboot once the repair is durable.

## Output

r[image.output.raw]
A raw disk image file (`.img`) must be produced, and compressed with zstd.

r[image.output.vmdk]
A VMDK image must be produced.

r[image.output.qcow2]
A qcow2 image must be produced.

r[image.output.checksum]
SHA256 checksums of all output files must be written to a `SHA256SUMS` file.

> r[image.output.aws-ami]
> On a tagged release, the cloud variant image for every (suite, architecture)
> combination that is published must be registered as an AWS AMI in the
> `ap-southeast-2` region. The set of currently-published suites and
> architectures is captured by the build matrix in
> `.github/workflows/build.yml`.
>
> Each registered AMI must be named
> `ubuntu-<ubuntu-version>-bes-cloud-<arch>-<version>`, where
> `<ubuntu-version>` is the numeric Ubuntu release corresponding to the
> suite, `<arch>` is the image architecture, and `<version>` is the release
> version without the leading `v`. AMIs from different suites must therefore
> not collide on a name even when registered from the same release tag.
>
> Each registered AMI must carry the following AWS resource tags: `Name`,
> `Os`, `OsVersion`, `Variant`, `Architecture`, `Version`, `Features`, and
> `Builder`. `OsVersion` must hold the numeric Ubuntu release
> (`<ubuntu-version>` above).

> r[image.output.aws-ami-public+4]
> Each released AMI must be made publicly launchable, and a public copy must be
> registered in every mirror region listed in the build matrix, so consumers
> can launch directly in their own region without first copying the AMI across
> regions.
>
> AWS caps the number of public images allowed per region. To stay within that
> cap, publishing a release's AMIs in a region must first make any public AMIs
> from earlier releases in that region private. After a region has been
> published, the only AMIs left public in it must be those belonging to the
> release being published.
