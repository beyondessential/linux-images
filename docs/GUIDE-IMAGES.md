# Guide for BES Linux direct-to-disk images

The disk images are pre-prepared volumes containing a working Ubuntu Server Linux system
configured as per BES's preferences for disk and system layout.
Select the right image for your environment and CPU architecture, write it to your disk and configure EFI to boot from it.

## Checksums

SHA256 checksums are provided.
Please verify images before writing them to disks.

All images are signed by [GitHub Attestations](https://docs.github.com/en/actions/how-tos/secure-your-work/use-artifact-attestations/use-artifact-attestations#verifying-an-artifact-attestation-for-binaries) to establish provenance:

```console
$ gh attestation verify --owner beyondessential ubuntu-26.04-bes-cloud-amd64-20260312.img.zst
```

## Version

The images are based on **Ubuntu Server 26.04 LTS**.

Ubuntu Server 24.04 LTS images are no longer built.
Earlier releases still carry them for anyone with a specific need.
Non-LTS versions e.g. 25.10 will not be supported.

## Boot

For `metal` and `cloud` images, UEFI is required.
We will not add "BIOS" / non-UEFI support.

`pi` images target Raspberry Pi 5 hardware specifically and boot via the Pi's
EEPROM bootloader; they are not UEFI images.
Flash a `pi` image to an SD card, USB drive, or NVMe (with HAT) using
`rpi-imager` or `dd`; the Pi 5 boots it directly with no other configuration.

### Encryption

Cloud images have a plaintext system partition.

Metal and Pi images have an encrypted system partition.
They will rotate their volume master key on first boot, which will add a few minutes to the boot process.

The encrypted partition is configured with an empty password.
This provides little security immediately, but can be trivially bound to a TPM or other hardware key later (note: Raspberry Pi 5 has no native TPM).
It also means that wiping a disk securely is cheap (erase the first megabyte of the partition, "destroying" the data by losing the volume master key).

### Firmware

Cloud images only have generic Linux modules, supporting basic x86/ARM64 hardware and paravirtualisation (virtio, KVM, etc).

Metal images ship with the full set of Linux firmware and driver modules, supporting more exotic storage and networking configurations.

Pi images ship the Raspberry-Pi-specific kernel (`linux-raspi`) and firmware (`linux-firmware-raspi`), which together cover the Pi 5's onboard hardware.

### Tryboot rollback (pi)

Pi images use the Raspberry Pi bootloader's A/B "tryboot" mechanism via `flash-kernel-piboot`. Each kernel `apt upgrade` stages the new kernel/initramfs/DTB into `/boot/firmware/new/`; the first reboot trials those assets, and a single failed boot rolls back to the previous known-good set in `/boot/firmware/current/`. A second successful boot promotes the new assets.

This requires Pi 5 EEPROM firmware dated `2025-02-11` or later. New images ship a compatible EEPROM via `just pi-eeprom-img`.

Pi images flashed before this layout was introduced can be migrated in place by SSHing in and running `sudo scripts/migrate-pi-to-piboot.sh` from a checkout of this repo (or copy the script over and run it directly).

## Hardening

The images ship hardened kernel parameters, a block list of unused and vulnerable kernel modules, hardened boot parameters, and AppArmor.
How the images compare with the CIS Ubuntu benchmark, and why they differ where they do, is in [HARDENING.md](../HARDENING.md).

The kernel boots in integrity lockdown, which refuses kernel modules that are not signed.
Modules built locally with DKMS will not load: some RAID controllers and network cards need these, and so does Jool, which Seedling uses for NAT64.
DKMS signs what it builds with a local key, and the kernel only trusts that key on systems that boot through the Secure Boot shim, which these images do not.
If you need one, remove `lockdown=integrity` from `/etc/default/grub.d/99-bes-hardening.cfg` and run `sudo update-grub`, or set `kernel_lockdown_enabled: false` for the server if it is managed by BES.

### Sessions

Idle shells are logged out after 15 minutes at the prompt; a running command is never interrupted.
sudo logs every use to `/var/log/sudo.log`.

New files are created with umask `027`, so they are not readable by other users.
This applies to commands run through `sudo` too: a file you create by hand under `/etc` (with `sudo tee`, say) will be readable by root and its group only.
If a service that runs as another user needs to read it, set its mode explicitly, for example with `sudo chmod 644`.

## Networking

**cloud-init user-data** is enabled, allowing e.g. cloud images to be configured by cloud providers for networking purposes at first boot.
Otherwise it's assumed a DHCP network is available.

### Firewall

The system is configured to block all incoming ports except for SSH and HTTP ports.
Outgoing and forwarding traffic is allowed.

### Hostname

The direct-to-disk images ship with **no default hostname** and **cloud-init enabled**.
This lets you assign a hostname either through cloud-init (if deploying in a compatible cloud or on-prem virtualisation system) or through DHCP (matching on the MAC address).

If neither of these are available, you should set the hostname manually.
Some disk imaging software will let you customise the /etc/hostname file directly from the imager, though that is only likely to work with the "cloud" image.
Otherwise, use `sudo hostnamectl set-hostname yourhostname` on first login.

## Timezone

The system timezone is set to `UTC`.

**cloud-init** may be used to configure this on first boot.

Otherwise, set the timezone using `timedatectl set-timezone Australia/Melbourne`.

### Time sync

NTP is configured using [Chrony](https://chrony-project.org/), which is the Ubuntu default since 26.04.
Both the Canonical and ntp.org pools are used, and the AWS pool may also be used in EC2.

You can check on the sync status using `chronyc tracking`.

## Login

The `ubuntu` user is the only login account.
It has passwordless `sudo` access.

### cloud image

SSH password authentication is disabled, and the `ubuntu` account has no password at all, so console and serial-console logins are not possible either.
Access is by SSH key or Tailscale SSH only.

Normally your cloud-init user-data (or the cloud's key injection, as on EC2) provides the keys.
If you're installing the cloud image on hardware, add SSH keys to `/home/ubuntu/.ssh/authorized_keys` before booting, or set a password there too if you want console access.

### metal image

SSH password authentication is enabled.

The initial password is `bes`.
You will be prompted to change it at first login.

### Passwords

Passwords must have at least 14 characters, must not be based on a dictionary word, and must not repeat a character or run a sequence (`abcd`, `1234`) more than 3 times in a row; the last 24 passwords cannot be reused.
No particular mix of digits, capitals or symbols is required: a few unrelated words joined together make a good one.
The rules apply to root too. You can check a candidate with `pwscore` before setting it.

After 4 failed password attempts in a row, an account is locked for 15 minutes.
SSH key and Tailscale SSH logins are not affected; `sudo faillock --user ubuntu --reset` unlocks the account early.

### Root account

The `root` user has no password and its shell is set to `/sbin/nologin`, so direct root login is not possible.

### Break-glass access

If you are locked out entirely — no usable key, no password — you can still get a root shell, provided you have console or serial-console access.

1. Reboot and interrupt the GRUB menu within its 5-second timeout.
2. Press `e` on the default entry, append `rd.break` to the `linux` line, and press `Ctrl+X` to boot.
3. dracut drops to an unauthenticated shell just before switching root, with the root filesystem at `/sysroot`.

On metal and Pi this happens after the initramfs has unlocked the root volume, so you may be asked for the recovery passphrase first.

That shell is the initramfs, not the installed system: it has `sh`, `mount`, `sed`, `grep`, `cat` and `systemctl`, but no `chroot`, `passwd`, `chage` or `date`.
So edit `/sysroot/etc/shadow` directly, then `exit` to resume booting.

Start by making it writable:

```
mount -o remount,rw /sysroot
```

If a login is stuck demanding a password change, clear the expiry — the `ubuntu` account is the only one whose last-change and minimum-age fields are both zero, so this one substitution hits it and nothing else:

```
sed -i 's/:0:0:/:1:0:/' /sysroot/etc/shadow
```

If the account has no password at all (the cloud image), empty its password field instead:

```
sed -i 's/^ubuntu:[^:]*:/ubuntu::/' /sysroot/etc/shadow
```

Check that either edit landed, since `sed` says nothing when its pattern does not match:

```
grep ^ubuntu: /sysroot/etc/shadow
```

You can then log in at the console by pressing Enter at the password prompt, because PAM is configured with `nullok`.
Set a real password with `passwd` as soon as you are in.
Remote password logins stay impossible throughout, since the cloud image's SSH daemon has password authentication disabled.

`systemd.unit=emergency.target` is not an alternative: the emergency shell runs `sulogin`, and root has no password and `/sbin/nologin` as its shell, so it refuses to open a session.

## Tailscale

Tailscale is pre-installed.

You can run `ts-up` once logged in to connect Tailscale.
This will ask for an "authkey", which you can paste in if you have one.
Otherwise, it will print a URL and a QR code (useful when you can't copy text from the console) to do interactive authentication; send it to BES (or use it directly if you're connecting to your own Tailscale account).

For `pi` images, you can also pre-stage an auth key without booting first: write the key into a file named `tailscale-authkey` on the FAT `FIRMWARE` partition (the first partition on the disk).
On first boot, with network reachable and tailscale not yet authenticated, the system will use the key to join the tailnet and delete the file.
If tailscale is already authenticated when the system boots, the file is left in place untouched.

Once Tailscale is successfully connected, SSH access will be forbidden outside of LAN and link-local IP ranges.
The only access available remotely will be via Tailscale.

## First-boot script

You can have the system fetch and run an arbitrary script *once*, on first boot, by editing the manifest file the image ships with: `/boot/firmware/firstboot-script` on pi images (mount the FAT partition on a workstation before first boot), or `/etc/bes/firstboot-script` on any image (e.g. via the installer).

The manifest is two lines (blank lines and `#` comments are ignored):

```
https://example.com/path/to/script.sh
sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
```

On boot, after the network is up, and after the tailscale first-boot-auth has had a chance to run, the system downloads the URL, verifies the sha256 against the bytes received, then executes the file as root.
The script can be a shell script, a binary, or anything with a working shebang; it is `chmod +x`'d before execution.

This runs at most once per image. If the download fails or the checksum does not match, the next boot retries.

## Disk layout

The disk layout is as follows:
- 512MB EFI System Partition, FAT32, label `efi`
- 1GB Extended Boot Partition, ext4, label `xboot`
- 4+GB Linux system partition, BTRFS, label `root`

The filesystem is BTRFS, and has a subvolume-based inner layout, with the `@` subvolume mounted as `/`, the `@postgres` subvolume mounted as `/var/lib/postgresql`, and the `@var_tmp` subvolume mounted as `/var/tmp`.
`/tmp`, `/var/tmp` and `/dev/shm` are mounted `nodev,nosuid,noexec`: programs cannot be run from them.
Simple quotas are enabled to track per-subvolume disk usage.

Transparent filesystem compression is enabled system-wide.

The system partition can be grown or shrunk while online.
Shrinking is a manual process, but growing is performed automatically if more space is available at first boot.
