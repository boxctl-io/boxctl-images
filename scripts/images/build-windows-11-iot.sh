#!/usr/bin/env bash
# Builds the windows-11-iot image on a ch host, at the path the catalog
# boots it from (/opt/win-images/windows-11-iot.raw, imagecatalog.HostPath).
#
# The image is "external": nothing publishes it. Windows can't be
# redistributed, and the evaluation licence covers the machine that installs
# it, so every host builds its own from Microsoft's own ISO. Run as root:
#
#   sudo scripts/images/build-windows-11-iot.sh
#
# Needs KVM, qemu-system-x86_64, qemu-img, OVMF (/usr/share/OVMF), genisoimage,
# socat, curl and the ntfs3 kernel module. Takes about 20-30 minutes, mostly
# unattended Setup. Steps:
#   1. download the Windows 11 IoT Enterprise LTSC 2024 evaluation ISO
#      (90 days; it needs no TPM, so Cloud Hypervisor can boot it without
#      Setup's LabConfig bypass), virtio-win and cloudbase-init;
#   2. install it under QEMU+OVMF from images/windows-11-iot/autounattend.xml
#      onto a SATA disk, so Setup needs no storage driver;
#   3. at first logon images/windows-11-iot/setup.ps1 binds viostor and
#      NetKVM to a dummy virtio disk and NIC (so the disk boots under Cloud
#      Hypervisor's virtio-blk), sets up OpenSSH and cloudbase-init, then
#      runs sysprep, which powers the VM off;
#   4. check the disk really was generalized, then move it into place.
#
# The build VM's Administrator password ends up in $WORK/admin-password; a
# box made from the image gets the SSH key onctl passes, via cloudbase-init.
set -euo pipefail

NAME=windows-11-iot
DEST=${DEST:-/opt/win-images/$NAME.raw}
WORK=${WORK:-/opt/win-images/$NAME-build}
DISK_GB=${DISK_GB:-64}
TIMEOUT_MIN=${TIMEOUT_MIN:-120}
ISO_URL=${ISO_URL:-"https://go.microsoft.com/fwlink/?linkid=2270353&clcid=0x409&culture=en-us&country=us"}
VIRTIO_URL=${VIRTIO_URL:-https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso}
CLOUDBASE_URL=${CLOUDBASE_URL:-https://www.cloudbase.it/downloads/CloudbaseInitSetup_Stable_x64.msi}
OVMF_CODE=${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}
OVMF_VARS=${OVMF_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}
SRC="$(cd "$(dirname "$0")/../../images/$NAME" && pwd)"

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
for c in qemu-system-x86_64 qemu-img genisoimage socat curl losetup; do
  command -v $c >/dev/null || { echo "missing $c" >&2; exit 1; }
done
[ -e /dev/kvm ] || { echo "no /dev/kvm" >&2; exit 1; }

mkdir -p "$WORK/cfg"
cd "$WORK"
fetch() { [ -s "$2" ] || { echo "downloading $2"; curl -fSL --retry 3 -o "$2.part" "$1"; mv "$2.part" "$2"; }; }
fetch "$ISO_URL" windows.iso
fetch "$VIRTIO_URL" virtio-win.iso
fetch "$CLOUDBASE_URL" CloudbaseInitSetup_Stable_x64.msi

[ -s admin-password ] || (umask 077; printf '%sa1!' "$(od -An -N10 -tx1 /dev/urandom | tr -d ' \n')" > admin-password)
sed "s/__ADMIN_PASSWORD__/$(cat admin-password)/g" "$SRC/autounattend.xml" > cfg/autounattend.xml
cp "$SRC/setup.ps1" CloudbaseInitSetup_Stable_x64.msi admin-password cfg/
genisoimage -quiet -J -r -V ONCTLCFG -o cfg.iso cfg
chmod 600 cfg/autounattend.xml cfg/admin-password cfg.iso

rm -f disk.raw dummy-virtio.raw serial.log mon.sock
qemu-img create -q -f raw disk.raw "${DISK_GB}G"
qemu-img create -q -f raw dummy-virtio.raw 1G
cp "$OVMF_VARS" OVMF_VARS.fd

# disable-legacy=on gives the modern virtio IDs Cloud Hypervisor uses
# (1af4:1042 block, 1af4:1041 net), so the drivers bind to those.
qemu-system-x86_64 -name "$NAME-build" -enable-kvm -machine q35 -cpu host -smp 4 -m 6144 \
  -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
  -drive if=pflash,format=raw,file=OVMF_VARS.fd \
  -device ahci,id=ahci0 \
  -drive if=none,id=disk0,format=raw,file=disk.raw -device ide-hd,bus=ahci0.0,drive=disk0,bootindex=0 \
  -drive if=none,id=cd0,media=cdrom,readonly=on,file=windows.iso -device ide-cd,bus=ahci0.1,drive=cd0,bootindex=1 \
  -drive if=none,id=cd1,media=cdrom,readonly=on,file=virtio-win.iso -device ide-cd,bus=ahci0.2,drive=cd1 \
  -drive if=none,id=cd2,media=cdrom,readonly=on,file=cfg.iso -device ide-cd,bus=ahci0.3,drive=cd2 \
  -drive if=none,id=vdummy,format=raw,file=dummy-virtio.raw -device virtio-blk-pci,disable-legacy=on,drive=vdummy \
  -netdev user,id=net0,hostfwd=tcp:127.0.0.1:2222-:22 -device e1000,netdev=net0 \
  -netdev user,id=net1,restrict=on -device virtio-net-pci,disable-legacy=on,netdev=net1 \
  -serial file:serial.log -monitor unix:mon.sock,server,nowait -vnc 127.0.0.1:15 \
  -daemonize -pidfile qemu.pid

# The ISO asks to "press any key to boot from CD" on the first boot only;
# later boots find Windows on the disk first.
for _ in $(seq 1 40); do echo 'sendkey spc' | socat - UNIX-CONNECT:mon.sock >/dev/null 2>&1 || true; sleep 0.5; done
echo "installing (progress: $WORK/serial.log, console: vnc 127.0.0.1:15, ssh -p 2222 Administrator@127.0.0.1 once set up)"

deadline=$((SECONDS + TIMEOUT_MIN * 60))
while kill -0 "$(cat qemu.pid)" 2>/dev/null; do
  if grep -aq SYSPREP-FAILED serial.log 2>/dev/null; then
    grep -a ONCTL serial.log | tail -12 >&2
    echo "sysprep failed; the VM is left running for a look" >&2; exit 1
  fi
  [ $SECONDS -lt $deadline ] || { echo "timed out after $TIMEOUT_MIN min; the VM is left running" >&2; exit 1; }
  sleep 10
done
grep -a ONCTL serial.log || true

# A shutdown alone doesn't prove sysprep ran: check the image was resealed.
mnt=$(mktemp -d)
loop=$(losetup -rfP --show disk.raw)
trap 'umount "$mnt" 2>/dev/null || true; losetup -d "$loop" 2>/dev/null || true; rmdir "$mnt"' EXIT
mount -t ntfs3 -o ro "${loop}p3" "$mnt"
state=$(tr -d '\0\r' < "$mnt/Windows/Setup/State/State.ini" | sed -n 's/^ImageState=//p')
umount "$mnt"; losetup -d "$loop"; trap - EXIT; rmdir "$mnt"
[ "$state" = IMAGE_STATE_GENERALIZE_RESEAL_TO_OOBE ] || { echo "image not generalized (ImageState=$state)" >&2; exit 1; }

mkdir -p "$(dirname "$DEST")"
mv disk.raw "$DEST"
chmod 600 "$DEST"
echo "built $DEST"
