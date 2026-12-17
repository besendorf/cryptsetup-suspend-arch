#!/bin/sh
# Install an Arch Linux test VM for cryptsetup-suspend from the official ISO
# image. The root filesystem is ext4 directly on LUKS2 ("LUKS on a
# partition" in the Arch wiki), unlocked by systemd in a mkinitcpio
# initramfs (sd-encrypt hook), with GRUB and an unencrypted /boot.
#
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright © 2026 Janik Besendorf <janik@besendorf.org>
# Assisted-by: Claude Opus 5.5
#
# Usage: install-vm-arch.sh WORKDIR
# Needs qemu-system-x86_64 with KVM, curl, bsdtar, gpgv, ssh-keygen and the
# Arch Linux keyring (/usr/share/pacman/keyrings/archlinux.gpg from the
# archlinux-keyring package, or ARCH_KEYRING=FILE) to check the ISO's
# signature. Downloads the latest ISO (about 1.4 GB) from ARCH_MIRROR
# (default https://geo.mirror.pkgbuild.com). Generates a random LUKS
# passphrase (WORKDIR/luks-pass.txt) and an SSH key for root
# (WORKDIR/id_ed25519). Then use vm.py --dir WORKDIR boot.

set -eu
DIR="$1"
MIRROR="${ARCH_MIRROR:-https://geo.mirror.pkgbuild.com}"
KEYRING="${ARCH_KEYRING:-/usr/share/pacman/keyrings/archlinux.gpg}"

mkdir -p "$DIR"
cd "$DIR"
umask 077

curl -sSfL -o sha256sums.txt "$MIRROR/iso/latest/sha256sums.txt"
ISO="$(sed -n 's/^[0-9a-f]\{64\}  \(archlinux-[0-9][0-9.]*-x86_64\.iso\)$/\1/p' sha256sums.txt | head -1)"
[ -n "$ISO" ] || { echo "no ISO image listed in $MIRROR/iso/latest/sha256sums.txt" >&2; exit 1; }
if [ ! -f "$ISO" ] || ! grep "  $ISO\$" sha256sums.txt | sha256sum -c --quiet; then
    curl -sSfL --retry 5 -C - -o "$ISO" "$MIRROR/iso/latest/$ISO" || \
        curl -sSfL --retry 5 -o "$ISO" "$MIRROR/iso/latest/$ISO"
    grep "  $ISO\$" sha256sums.txt | sha256sum -c --quiet
fi
curl -sSfL -o "$ISO.sig" "$MIRROR/iso/latest/$ISO.sig"
if gpgv --keyring "$KEYRING" "$ISO.sig" "$ISO" >/dev/null 2>&1; then
    echo "$ISO: signature OK (key from $KEYRING)"
else
    # The keyring package may not have the current release signing key yet.
    # https://archlinux.org/download/ says to get it from WKD.
    GNUPGHOME="$(mktemp -d)"
    export GNUPGHOME
    gpg -q --auto-key-locate clear,wkd --locate-external-key pierre@archlinux.org >/dev/null 2>&1 || true
    if ! gpg --status-fd 1 --verify "$ISO.sig" "$ISO" 2>/dev/null | grep -q '^\[GNUPG:\] VALIDSIG '; then
        rm -rf "$GNUPGHOME"
        echo "$ISO: bad signature (checked against $KEYRING and the WKD key of pierre@archlinux.org)" >&2
        exit 1
    fi
    rm -rf "$GNUPGHOME"
    unset GNUPGHOME
    echo "$ISO: signature OK (key of pierre@archlinux.org from WKD)"
fi
bsdtar -xf "$ISO" --strip-components 3 arch/boot/x86_64/vmlinuz-linux arch/boot/x86_64/initramfs-linux.img

[ -f luks-pass.txt ] || head -c 18 /dev/urandom | base64 | tr -d '/+=' | head -c 20 >luks-pass.txt
[ -f id_ed25519 ] || ssh-keygen -q -t ed25519 -N '' -C csp-test -f id_ed25519

# The ISO's root login on tty1 runs the script given with script= on the
# kernel command line; QEMU hands it over through fw_cfg. Its output goes to
# the serial console. It powers the VM off when it's done.
{
    printf '#!/bin/bash\nPASS=%s\nPUBKEY=%s\nMIRROR=%s\n' \
        "'$(cat luks-pass.txt)'" "'$(cat id_ed25519.pub)'" "'$MIRROR'"
    cat <<'EOF'
exec >/dev/ttyS0 2>&1
set -eu
trap 'echo "csp-install: exit status $?"; sync; poweroff' EXIT
echo "csp-install: start"

# one mirror instead of waiting for reflector; network and pacman keyring
systemctl stop reflector.service || true
echo "Server = $MIRROR/\$repo/os/\$arch" >/etc/pacman.d/mirrorlist
until curl -sfI -o /dev/null "$MIRROR/"; do sleep 2; done
systemctl start pacman-init.service

DISK=/dev/vda
sfdisk -q "$DISK" <<'PARTS'
label: gpt
size=1MiB, type=21686148-6449-6E6F-744E-656564454649
size=1GiB, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
PARTS
udevadm settle
mkfs.ext4 -q -L boot "${DISK}2"
printf '%s' "$PASS" | cryptsetup luksFormat -q --type luks2 --key-file - "${DISK}3"
printf '%s' "$PASS" | cryptsetup open --key-file - "${DISK}3" cryptroot
mkfs.ext4 -q -L root /dev/mapper/cryptroot
mount /dev/mapper/cryptroot /mnt
mount --mkdir "${DISK}2" /mnt/boot

echo "csp-install: pacstrap"
pacstrap -K /mnt base linux mkinitcpio grub openssh base-devel namcap >/dev/null
genfstab -U /mnt >>/mnt/etc/fstab

echo "csp-install: configure"
arch-chroot /mnt /bin/bash -eu -s "$(blkid -s UUID -o value "${DISK}3")" "$PUBKEY" <<'CHROOT'
UUID="$1" PUBKEY="$2"
ln -sf /usr/share/zoneinfo/UTC /etc/localtime
echo 'en_US.UTF-8 UTF-8' >/etc/locale.gen
locale-gen >/dev/null
echo 'LANG=en_US.UTF-8' >/etc/locale.conf
echo 'KEYMAP=us' >/etc/vconsole.conf
echo 'csp-arch' >/etc/hostname
sed -i 's/^HOOKS=.*/HOOKS=(base systemd autodetect microcode modconf kms keyboard sd-vconsole block sd-encrypt filesystems fsck)/' /etc/mkinitcpio.conf
mkinitcpio -P
sed -i -e 's/^GRUB_TIMEOUT=.*/GRUB_TIMEOUT=1/' \
    -e 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT=""/' \
    -e "s|^GRUB_CMDLINE_LINUX=.*|GRUB_CMDLINE_LINUX=\"rd.luks.name=$UUID=cryptroot root=/dev/mapper/cryptroot console=tty0 console=ttyS0,115200n8\"|" \
    /etc/default/grub
grub-install --target=i386-pc /dev/vda
grub-mkconfig -o /boot/grub/grub.cfg
printf '[Match]\nName=en*\n\n[Network]\nDHCP=yes\n' >/etc/systemd/network/20-wired.network
systemctl enable systemd-networkd.service systemd-resolved.service sshd.service
install -d -m 0700 /root/.ssh
printf '%s\n' "$PUBKEY" >/root/.ssh/authorized_keys
chmod 0600 /root/.ssh/authorized_keys
passwd -q -l root
# makepkg doesn't run as root
useradd -m builder
CHROOT
ln -sf ../run/systemd/resolve/stub-resolv.conf /mnt/etc/resolv.conf

sync
umount -R /mnt
cryptsetup close cryptroot
echo "csp-install: done"
EOF
} >install.sh

[ -f disk.qcow2 ] || qemu-img create -q -f qcow2 disk.qcow2 20G
rm -f install-serial.log
timeout 3600 qemu-system-x86_64 -enable-kvm -machine q35 -cpu host -smp 4 -m 4096 \
    -drive file=disk.qcow2,if=virtio,format=qcow2,cache=unsafe \
    -drive file="$ISO",media=cdrom,readonly=on \
    -kernel vmlinuz-linux -initrd initramfs-linux.img \
    -append "archisobasedir=arch archisodevice=/dev/sr0 cow_spacesize=1G modules-load=qemu_fw_cfg console=tty0 console=ttyS0,115200n8 script=/sys/firmware/qemu_fw_cfg/by_name/opt/csp/install/raw" \
    -fw_cfg name=opt/csp/install,file=install.sh \
    -netdev user,id=n0 -device virtio-net-pci,netdev=n0 \
    -display none -monitor none -serial file:install-serial.log -no-reboot || true
rm -f install.sh

grep -q 'csp-install: done' install-serial.log
