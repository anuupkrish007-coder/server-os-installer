#!/usr/bin/env bash
set -eo pipefail

echo "===================================================="
echo "  Universal AlmaLinux 8 Installer (Rocky Rescue)"
echo "===================================================="

# 0. Guard: require RPM-based rescue host before touching disks
if command -v dnf >/dev/null 2>&1; then
    PKG_MGR="dnf"
elif command -v yum >/dev/null 2>&1; then
    PKG_MGR="yum"
else
    echo "ERROR: dnf/yum not found. Reboot into Rocky Linux rescue mode first."
    exit 1
fi

$PKG_MGR install -y parted e2fsprogs iproute curl

# 1. Auto-detect active NIC, MAC, IP, CIDR, and Gateway
ACTIVE_IFACE=$(ip route get 1.1.1.1 2>/dev/null | grep -oP 'dev \K\S+' || ip route | awk '/default/ {print $5; exit}')
MAC_ADDR=$(cat "/sys/class/net/${ACTIVE_IFACE}/address" 2>/dev/null || true)
DETECTED_CIDR=$(ip -4 -o addr show dev "$ACTIVE_IFACE" 2>/dev/null | awk '{print $4; exit}')
DETECTED_IP=${DETECTED_CIDR%/*}
DETECTED_PREFIX=${DETECTED_CIDR#*/}
DETECTED_GW=$(ip route | awk '/default/ {print $3; exit}')

echo "--> Detected Interface : $ACTIVE_IFACE ($MAC_ADDR)"
echo "--> Detected Network   : ${DETECTED_IP}/${DETECTED_PREFIX} via ${DETECTED_GW}"
lsblk -d -o NAME,SIZE,TYPE,MODEL,SERIAL

read -rp "Enter target disk name [default: sda]: " OS_INPUT
OS_INPUT=${OS_INPUT:-sda}
OS_INPUT=$(echo "$OS_INPUT" | sed 's|^/dev/||')
OS_DISK="/dev/${OS_INPUT}"

read -rp "Enter Hostname [server.localdomain]: " HOSTNAME
HOSTNAME=${HOSTNAME:-server.localdomain}

read -rp "Enter Server Public IP [${DETECTED_IP}]: " IP_ADDR
IP_ADDR=${IP_ADDR:-$DETECTED_IP}

read -rp "Enter Subnet Netmask or CIDR [${DETECTED_PREFIX}]: " NETMASK_INPUT
NETMASK_INPUT=${NETMASK_INPUT:-$DETECTED_PREFIX}

read -rp "Enter Default Gateway IP [${DETECTED_GW}]: " GATEWAY
GATEWAY=${GATEWAY:-$DETECTED_GW}

read -rsp "Enter Root Password for New OS: " ROOT_PASS
echo ""

cdr() {
    local x=${1##*255.}
    set -- 0^^^128^192^224^240^248^252^254^ $(( (${#1} - ${#x})*2 )) ${x%%.*}
    x=${1%%$3*}
    echo $(( $2 + (${#x}/4) ))
}

if [[ "$NETMASK_INPUT" == *.* ]]; then
    CIDR_PREFIX=$(cdr "$NETMASK_INPUT")
else
    CIDR_PREFIX="$NETMASK_INPUT"
fi

read -rp "WARNING: ALL DATA ON $OS_DISK WILL BE ERASED! Proceed? (type YES): " CONFIRM
if [[ "$CONFIRM" != "YES" ]]; then
    echo "Aborted."
    exit 1
fi

echo "--> Cleaning up target mounts..."
fuser -km /mnt/target 2>/dev/null || true
umount -R -f -l /mnt/target 2>/dev/null || true

echo "--> Partitioning $OS_DISK (MBR layout)..."
dd if=/dev/zero of="$OS_DISK" bs=1M count=20 status=none
parted -s "$OS_DISK" mklabel msdos
parted -s "$OS_DISK" mkpart primary ext4 1MiB 100%
parted -s "$OS_DISK" set 1 boot on
partprobe "$OS_DISK" && sleep 2

if [[ "$OS_INPUT" =~ [0-9]$ ]]; then
    ROOT_PART="${OS_DISK}p1"
else
    ROOT_PART="${OS_DISK}1"
fi

echo "--> Formatting $ROOT_PART..."
mkfs.ext4 -F "$ROOT_PART"

mkdir -p /mnt/target
mount "$ROOT_PART" /mnt/target

echo "--> Configuring bootstrap repositories..."
mkdir -p /mnt/target/etc/yum.repos.d
cat << 'REPO_EOF' > /tmp/almalinux8-bootstrap.repo
[baseos]
name=AlmaLinux 8 - BaseOS
baseurl=https://repo.almalinux.org/almalinux/8/BaseOS/x86_64/os/
enabled=1
gpgcheck=0

[appstream]
name=AlmaLinux 8 - AppStream
baseurl=https://repo.almalinux.org/almalinux/8/AppStream/x86_64/os/
enabled=1
gpgcheck=0
REPO_EOF

echo "--> Bootstrapping AlmaLinux 8 packages (including linux-firmware)..."
dnf -y --config=/tmp/almalinux8-bootstrap.repo \
       --installroot=/mnt/target \
       --releasever=8 \
       --setopt=install_weak_deps=False \
       install almalinux-release basesystem bash coreutils dnf \
               kernel linux-firmware grub2-pc grub2-tools \
               openssh-server NetworkManager iproute passwd hostname

mkdir -p /mnt/target/etc/dnf/vars
echo "8" > /mnt/target/etc/dnf/vars/releasever
cp /mnt/target/etc/skel/.bash* /mnt/target/root/ 2>/dev/null || true

echo "--> Binding virtual filesystems..."
for dir in /dev /dev/pts /proc /sys /run; do
    mount --bind "$dir" "/mnt/target$dir"
done

# DNS & Hostname
rm -f /mnt/target/etc/resolv.conf
cat << 'RESOLV' > /mnt/target/etc/resolv.conf
nameserver 1.1.1.1
nameserver 8.8.8.8
RESOLV

echo "$HOSTNAME" > /mnt/target/etc/hostname

# Static Network Config bound by MAC address (immune to NIC renames across kernels)
mkdir -p /mnt/target/etc/sysconfig/network-scripts
if [[ -n "$MAC_ADDR" ]]; then
    NIC_MATCH_LINE="HWADDR=${MAC_ADDR}"
else
    NIC_MATCH_LINE="DEVICE=${ACTIVE_IFACE}"
fi

cat << NETCFG > /mnt/target/etc/sysconfig/network-scripts/ifcfg-primary
TYPE=Ethernet
NAME=primary
${NIC_MATCH_LINE}
BOOTPROTO=none
ONBOOT=yes
DEFROUTE=yes
IPADDR=${IP_ADDR}
PREFIX=${CIDR_PREFIX}
GATEWAY=${GATEWAY}
DNS1=1.1.1.1
DNS2=8.8.8.8
NETCFG

cat << HOSTS > /mnt/target/etc/hosts
127.0.0.1   localhost localhost.localdomain
::1         localhost localhost.localdomain
${IP_ADDR}  ${HOSTNAME} ${HOSTNAME%%.*}
HOSTS

ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PART")
cat << FSTAB > /mnt/target/etc/fstab
UUID=${ROOT_UUID}  /  ext4  defaults,noatime  0 1
FSTAB

# GRUB defaults (auto-apply intremap=off on HP/HPE hardware)
SYS_VENDOR=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)
EXTRA_KARGS=""
if [[ "$SYS_VENDOR" =~ (HP|Hewlett|HPE) ]]; then
    EXTRA_KARGS="intremap=off"
    echo "--> HP/HPE hardware detected ($SYS_VENDOR): adding intremap=off to GRUB."
fi

mkdir -p /mnt/target/etc/default
cat << GRUBDEF > /mnt/target/etc/default/grub
GRUB_TIMEOUT=5
GRUB_DEFAULT=saved
GRUB_DISABLE_SUBMENU=true
GRUB_TERMINAL_OUTPUT="console"
GRUB_CMDLINE_LINUX="crashkernel=auto ${EXTRA_KARGS}"
GRUB_DISABLE_RECOVERY="true"
GRUB_ENABLE_BLSCFG=false
GRUBDEF

echo "--> Finalizing RPM DB, GRUB, SSH, and services in chroot..."
chroot /mnt/target /bin/bash -s << CHROOT_EOF
set -e

# Convert EL9 SQLite RPM DB to native EL8 BDB cleanly
rm -f /var/lib/rpm/__db.*
rpm --rebuilddb || true
if [[ -s /var/lib/rpm/Packages ]]; then
    rm -f /var/lib/rpm/rpmdb.sqlite*
fi
rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-AlmaLinux || true

mkdir -p /boot/grub2
echo "(hd0) ${OS_DISK}" > /boot/grub2/device.map
grub2-install --target=i386-pc --recheck "${OS_DISK}"
grub2-mkconfig -o /boot/grub2/grub.cfg

sed -i 's/^#*PermitRootLogin.*/PermitRootLogin yes/' /etc/ssh/sshd_config
grep -q '^PermitRootLogin yes' /etc/ssh/sshd_config || echo 'PermitRootLogin yes' >> /etc/ssh/sshd_config
echo "root:${ROOT_PASS}" | chpasswd

systemctl enable NetworkManager
systemctl enable sshd
CHROOT_EOF

sync
umount -R /mnt/target 2>/dev/null || true

echo "===================================================="
echo "  AlmaLinux 8 Installation Complete!"
echo "  Run 'reboot' to boot into the new OS."
echo "===================================================="
