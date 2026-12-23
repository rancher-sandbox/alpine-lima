#!/bin/sh
exec >>/var/log/lima-init.log 2>&1
set -eux

export LIMA_CIDATA_MNT="/mnt/lima-cidata"

if [ "${1:-}" != "--local" ]; then
    exec "${LIMA_CIDATA_MNT}"/boot.sh
fi

ln -s /var/log/lima-init.log /var/log/cloud-init-output.log

LIMA_CIDATA_DEV="/dev/disk/by-label/cidata"
mkdir -p -m 700 "${LIMA_CIDATA_MNT}"
mount -o ro,mode=0700,dmode=0700,overriderockperm,exec,uid=0 "${LIMA_CIDATA_DEV}" "${LIMA_CIDATA_MNT}"

# We can't just source lima.env because values might have spaces in them
while read -r line; do export "$line"; done <"${LIMA_CIDATA_MNT}"/lima.env

# Set hostname
LIMA_CIDATA_HOSTNAME="$(awk '/^local-hostname:/ {print $2}' "${LIMA_CIDATA_MNT}"/meta-data)"
hostname "${LIMA_CIDATA_HOSTNAME}"

# Set timezone
LIMA_CIDATA_TIMEZONE="$(awk '/^timezone:/ {print $2}' "${LIMA_CIDATA_MNT}"/user-data)"
if [ -n "${LIMA_CIDATA_TIMEZONE}" ]; then
    if setup-timezone "${LIMA_CIDATA_TIMEZONE}"; then
        echo "${LIMA_CIDATA_TIMEZONE}" >/etc/timezone
    fi
fi

# Create user
# LIMA_CIDATA_HOME has been added in Lima 0.18.0
LIMA_CIDATA_HOMEDIR=${LIMA_CIDATA_HOME:-/home/${LIMA_CIDATA_USER}.linux}
useradd --home-dir "${LIMA_CIDATA_HOMEDIR}" --create-home --comment "${LIMA_CIDATA_COMMENT:-}" --uid "${LIMA_CIDATA_UID}" "${LIMA_CIDATA_USER}"

# Add user to sudoers
echo "${LIMA_CIDATA_USER} ALL=(ALL) NOPASSWD:ALL" >/etc/sudoers.d/90-lima-users

# Create authorized_keys
LIMA_CIDATA_SSHDIR="${LIMA_CIDATA_HOMEDIR}"/.ssh
mkdir -p -m 700 "${LIMA_CIDATA_SSHDIR}"
# Lima currently uses "ssh-authorized-keys", which is invalid and should be "ssh_authorized_keys"
awk '/ssh[-_]authorized[-_]keys/ {flag=1; next} /^ *$/ {flag=0} flag {sub(/^ +- /, ""); gsub(/^"|"$/,""); gsub("\\\\\"", "\""); print $0}' \
	"${LIMA_CIDATA_MNT}"/user-data >"${LIMA_CIDATA_SSHDIR}"/authorized_keys
LIMA_CIDATA_GID=$(id -g "${LIMA_CIDATA_USER}")
chown -R "${LIMA_CIDATA_UID}:${LIMA_CIDATA_GID}" "${LIMA_CIDATA_SSHDIR}"
chmod 600 "${LIMA_CIDATA_SSHDIR}"/authorized_keys

# PCI vendor and device ID of virtio-fs devices. The virtio spec numbers PCI
# devices from 0x1040 up by device type, and a file system is type 26 (0x1a).
VIRTIOFS_PCI_ID="0x1af4:0x105a"

# Make all virtio-fs devices use MSI-X (1) or legacy INTx (0) interrupts
set_virtiofs_msi() { # <0|1>
    # A change to msi_bus only takes effect when a driver binds to the device,
    # so unload the driver first and load it again afterwards. The driver can't
    # be unloaded once a share is mounted.
    rmmod virtiofs || return 0
    for DEV in /sys/bus/pci/devices/*; do
        if [ "$(cat "${DEV}/vendor"):$(cat "${DEV}/device")" = "${VIRTIOFS_PCI_ID}" ]; then
            echo "$1" >"${DEV}/msi_bus"
        fi
    done
    modprobe virtiofs
}

virtiofs_tags() {
    cat /sys/fs/virtiofs/*/tag 2>/dev/null | sort
}

# Check whether virtio-fs devices should use legacy INTx interrupts. VZ guests on
# Apple silicon should, unless the `env` section of lima.yaml sets
# VIRTIOFS_LEGACY_INTERRUPTS to false. Lima writes that section to
# etc_environment. Intel guests keep MSI-X, because VZ doesn't give their virtio
# devices a legacy interrupt line.
use_legacy_interrupts() {
    [ "$(uname -m)" = "aarch64" ] || return 1
    grep -qx "Apple Virtualization Generic Platform" /sys/class/dmi/id/product_name || return 1
    ! grep -qx "VIRTIOFS_LEGACY_INTERRUPTS=false" "${LIMA_CIDATA_MNT}"/etc_environment
}

# When the guest uses MSI-X for a virtio-fs device, Apple's virtio-fs server can
# stop answering for seconds to minutes under many parallel lookups. See
# https://github.com/rancher-sandbox/rancher-desktop/issues/11506.
VIRTIOFS_TAGS="$(virtiofs_tags)"
if [ -n "${VIRTIOFS_TAGS}" ] && use_legacy_interrupts; then
    set_virtiofs_msi 0
    # If a device doesn't have a legacy interrupt line, the driver can't attach
    # to it, and its tag is missing.
    if [ "$(virtiofs_tags)" != "${VIRTIOFS_TAGS}" ]; then
        echo "virtio-fs devices disappeared without MSI-X; moving them back to MSI-X"
        set_virtiofs_msi 1
    fi
fi

# Process mounts
MOUNT_SCRIPT=/etc/lima-mounts
echo "#!/bin/sh -eux" >"${MOUNT_SCRIPT}"
awk -f- "${LIMA_CIDATA_MNT}"/user-data <<'EOF' >>"${MOUNT_SCRIPT}"
/^mounts:/ {
    flag = 1
    next
}
/^- / && flag {
    # Use a pattern unlikely to appear in a filename. "\0" unfortunately doesn't work.
    FS = "<;><><;>"
    sub(/^ *- \[/, "")
    sub(/"?\] *$/, "")
    gsub("\"?, \"?", FS)
    if ($3 == "sshfs") {
        # Workaround for RD #9478: sshfs mounts should not be handled here.
        next
    }
    printf "mkdir -p \"%s\"\n", $2
    printf "mount -t %s -o \"%s\" %s \"%s\"\n", $3, $4, $1, $2
    next
}
{
    flag = 0
}
EOF
chmod +x "${MOUNT_SCRIPT}"
"${MOUNT_SCRIPT}"

# Rename network interfaces according to network-config setting
mkdir -p /var/lib/lima-init
IP_RENAME=/var/lib/lima-init/ip-rename
ip -o link > /var/lib/lima-init/ip-link
awk -f /usr/bin/lima-network.awk \
    /var/lib/lima-init/ip-link \
    "${LIMA_CIDATA_MNT}"/network-config \
    > ${IP_RENAME}
chmod +x ${IP_RENAME}
ip link
${IP_RENAME}
ip link

# Create /etc/network/interfaces
awk -f- "${LIMA_CIDATA_MNT}"/network-config <<'EOF' > /etc/network/interfaces
BEGIN {
    print "auto lo"
    print "iface lo inet loopback\n"
}
/set-name/ {
    print "auto", $2
    print "iface", $2, "inet dhcp\n"
}
EOF

# Assign interface names by MAC address
# TODO: this should automatically assign the right interface names when the instance is
# restarted; alas it doesn't seem to have any effect.
awk -f- "${LIMA_CIDATA_MNT}"/network-config <<'EOF' > /etc/udev/rules.d/70-persistent-net.rules
/macaddress/ {
    gsub("'", "")
    mac = $2
}
/set-name/ {
    printf "SUBSYSTEM==\"NET\", ACTION==\"ADD\", DRIVERS==\"?*\", ATTR{address}==\"%s\", NAME=\"%s\"\n", mac, $2
}
EOF

# Add static nameservers to /etc/resolv.conf
DNS=$(awk '/nameservers:/{flag=1; next} /^[^ ]/{flag=0} flag {gsub("^ +- +", ""); print}' \
          "${LIMA_CIDATA_MNT}"/user-data | tr "\n" " ")

if [ -n "${DNS}" ]; then
    sed -i "/export dns/a dns=\"${DNS}\"" /usr/share/udhcpc/default.script
fi

# Remove default CA certs
if grep -q "^  remove_defaults: true" "${LIMA_CIDATA_MNT}"/user-data >/dev/null; then
    rm /etc/ca-certificates.conf
    rm -rf /usr/share/ca-certificates/*
    update-ca-certificates
fi

# Add user-data CA certs to system certs
LIMA_CA_CERTS=/usr/share/ca-certificates/lima-init-ca-certs.crt
awk -f- "${LIMA_CIDATA_MNT}"/user-data <<'EOF' > ${LIMA_CA_CERTS}
# Lima currently uses "ca-certs", which is deprecated and should be "ca_certs"
/^ca[-_]certs:/ {
    cacerts = 1
    next
}
/^  trusted:/ && cacerts {
    trusted = 1
    next
}
/^  -/ {
    next
}
/^  / && trusted {
    sub(/^ +/, "")
    print
    next
}
# As long as the line is indented we may still be in the ca_certs block, looking for "trusted"
/^  / {
    next
}
{
    cacerts = 0
    trusted = 0
}
EOF
if [ -s ${LIMA_CA_CERTS} ]; then
    echo lima-init-ca-certs.crt >> /etc/ca-certificates.conf
    update-ca-certificates
fi
