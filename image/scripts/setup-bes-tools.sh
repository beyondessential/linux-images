#!/bin/bash
# Configure the BES tools APT repository.
# This runs inside the chroot during image build.
set -euxo pipefail

echo "Configuring bes-tools APT repository..."

# Install signing key
curl -fsSL https://tools.ops.tamanu.io/apt/bes-tools.gpg.key \
    | gpg --dearmor -o /etc/apt/keyrings/bes-tools.gpg

# Add bes-tools apt repository
# r[image.packages.bes-tools]
echo "deb [signed-by=/etc/apt/keyrings/bes-tools.gpg] https://tools.ops.tamanu.io/apt stable main" \
    > /etc/apt/sources.list.d/bes-tools.list

# r[image.packages.bes-tools]: Pin bes-tools so the right packages come from
# the right place. `bestool` is always preferred from bes-tools (it is only
# published there), and so are `upki` (the archive has none before 26.10) and
# `kopia` (r[image.packages.kopia+2], which also owns the kopia user). The
# Ubuntu archive ships a sufficiently recent podman, so everything else is
# preferred from the archive.
cat > /etc/apt/preferences.d/99-bes-tools << 'EOF'
Package: bestool upki kopia
Pin: origin tools.ops.tamanu.io
Pin-Priority: 999

Package: *
Pin: origin tools.ops.tamanu.io
Pin-Priority: 100
EOF

apt-get update -q
# r[image.packages.podman]
# r[image.packages.bestool+2]
# r[image.packages.upki]
# r[impl image.packages.kopia+2]
# upki's postinst enables upki-fetch.timer, which works offline in the chroot.
apt-get install -y podman bestool upki kopia
