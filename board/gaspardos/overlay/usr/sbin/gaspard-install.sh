#!/bin/sh
set -eu
export LC_ALL=C
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

die() { printf '%s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die 'Run this script as root.'
grep -Eq '(^| )gaspardos[.]install=1( |$)' /proc/cmdline ||
	die 'Boot from the GaspardOS installation image.'
[ ! -d /sys/firmware/efi ] || die 'This image installs GRUB in BIOS mode.'
[ -s /boot/bzImage ] && [ -f /usr/share/gaspardos/disk-init ] ||
	die 'The kernel or initramfs template is missing from this image.'

for tool in sfdisk blkid mkfs.ext4 grub-install rsync cpio gzip findmnt flock; do
	command -v "$tool" >/dev/null || die "Required tool missing: $tool"
done

# BusyBox also installs lsblk, but lacks util-linux's --nodeps and columns.
lsblk_bin=
for candidate in /bin/lsblk /usr/bin/lsblk; do
	if "$candidate" --version 2>/dev/null | grep -q 'util-linux'; then
		lsblk_bin=$candidate
		break
	fi
done
[ -n "$lsblk_bin" ] || die 'The util-linux version of lsblk is required.'

exec 9>/run/gaspard-install.lock
flock -n 9 || die 'An installation is already in progress.'

rsync_capabilities=$(rsync --version) || die 'Could not check rsync capabilities.'
# Match supported capabilities, excluding entries such as "no ACLs".
rsync_capabilities=$(printf '%s\n' "$rsync_capabilities" | sed 's/no ACLs//g; s/no xattrs//g')
rsync_metadata=
if printf '%s\n' "$rsync_capabilities" | grep -qw ACLs; then
	rsync_metadata=${rsync_metadata}A
fi
if printf '%s\n' "$rsync_capabilities" | grep -qw xattrs; then
	rsync_metadata=${rsync_metadata}X
fi

# Exclude device trees and other transient state even when they share the live root.
copy_root() {
	rsync "-aHx$rsync_metadata" --numeric-ids \
		--exclude='/dev/*' --exclude='/proc/*' --exclude='/sys/*' \
		--exclude='/run/*' --exclude='/tmp/*' --exclude='/mnt/*' \
		--exclude='/media/*' --exclude='/boot/grub/*' \
		--exclude='/boot/initramfs-gaspardos.cpio.gz' \
		--exclude='/init' "$@" / "$target/"
}

"$lsblk_bin" -d -o PATH,SIZE,MODEL,TYPE,RO
printf 'Target disk, for example /dev/sda (Enter to cancel): '
IFS= read -r disk || exit 1
[ -n "$disk" ] || exit 0
[ -b "$disk" ] || die 'Block device not found.'
disk=$(readlink -f "$disk")
case "$disk" in /dev/*) ;; *) die 'Select a disk under /dev.' ;; esac

check_disk() {
	[ "$("$lsblk_bin" -dnro TYPE "$disk")" = disk ] || die 'Select a whole disk.'
	[ "$("$lsblk_bin" -dnro RO "$disk")" = 0 ] || die 'This disk is read-only.'
	nodes=$("$lsblk_bin" -nrpo NAME "$disk") || die 'Could not read the partition table.'
	for node in $nodes; do
		mountpoint=$("$lsblk_bin" -dnro MOUNTPOINT "$node") ||
			die "Could not check mount points for $node."
		if findmnt -rn -S "$node" >/dev/null || [ -n "$mountpoint" ]; then
			die "$node is mounted or in use as swap."
		fi
		if awk -v node="$node" '$1 == node { found=1 } END { exit !found }' /proc/swaps; then
			die "$node is in use as swap."
		fi
		for holder in /sys/class/block/"${node##*/}"/holders/*; do
			[ ! -e "$holder" ] || die "$node is in use by another device."
		done
	done
}

check_disk
printf 'Partition table for GRUB BIOS\n  1. GPT (default)\n  2. MBR (DOS)\nChoice: '
IFS= read -r layout || exit 1
case "$layout" in
	1|'')
		table=GPT
		disk_label=gpt
		grub_module=part_gpt
		root_number=2
		root_type=0fc63daf-8483-4772-8e79-3d69d8477de4
		;;
	2)
		table=MBR
		disk_label=dos
		grub_module=part_msdos
		root_number=1
		root_type=83
		;;
	*) die 'Invalid partition table choice.' ;;
esac

work=$(mktemp -d /run/gaspard-install.XXXXXX)
target=$work/root
mkdir "$target"
cleanup() {
	if mountpoint -q "$target"; then
		umount "$target" || { printf 'Could not unmount: %s\n' "$target" >&2; return 1; }
	fi
	rm -rf "$work"
}
trap 'cleanup' EXIT
trap 'exit 1' HUP INT TERM

copy_root --dry-run --stats > "$work/rsync.stats"
required=$(awk '/^Total file size:/ { gsub(/[^0-9]/, "", $0); print; exit }' "$work/rsync.stats")
capacity=$("$lsblk_bin" -bdnro SIZE "$disk")
[ -n "$required" ] && [ "$capacity" -ge "$((required + required / 8 + 134217728))" ] ||
	die 'Insufficient disk space for the system image and ext4 metadata.'
if [ "$table" = MBR ]; then
	sector_size=$("$lsblk_bin" -dnro LOG-SEC "$disk")
	[ "$sector_size" -gt 0 ] && [ "$capacity" -le "$((4294967296 * sector_size))" ] ||
		die 'This disk exceeds the MBR size limit. Choose GPT.'
fi

printf 'All data on %s will be erased (%s partition table). Type ERASE %s: ' "$disk" "$table" "$disk"
IFS= read -r answer || exit 1
[ "$answer" = "ERASE $disk" ] || die 'Installation canceled.'
check_disk

if [ "$table" = GPT ]; then
	sfdisk --wipe always --wipe-partitions always "$disk" <<'PARTITIONS'
label: gpt

size=2MiB, type=21686148-6449-6E6F-744E-656564454649, name="GRUB BIOS"
type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="GaspardOS"
PARTITIONS
else
	# Reserve the first MiB for the GRUB BIOS boot code.
	sfdisk --wipe always --wipe-partitions always "$disk" <<'PARTITIONS'
label: dos

start=1MiB, type=83, bootable
PARTITIONS
fi

sfdisk --dump "$disk" > "$work/partitions" ||
	die 'Could not read back the partition table.'
actual_label=$(awk '$1 == "label:" { print $2; exit }' "$work/partitions")
[ "$actual_label" = "$disk_label" ] || die "The $table partition table was not found after partitioning."
actual_type=$(sfdisk --part-type "$disk" "$root_number") ||
	die 'Could not verify the Linux partition type.'
[ "$(printf '%s' "$actual_type" | tr '[:upper:]' '[:lower:]')" = "$root_type" ] ||
	die 'Unexpected partition type. Formatting canceled.'

case "$disk" in
	*[0-9]) rootpart=${disk}p${root_number} ;;
	*) rootpart=${disk}${root_number} ;;
esac
for delay in 1 2 3 4 5; do
	[ -b "$rootpart" ] && break
	sleep 1
done
[ -b "$rootpart" ] || die 'Linux partition not found after partitioning.'
mkfs.ext4 -L GASPARDOS -m 0 "$rootpart"
partuuid=$(blkid -c /dev/null -s PARTUUID -o value "$rootpart")
fsuuid=$(blkid -c /dev/null -s UUID -o value "$rootpart")
[ -n "$partuuid" ] && [ -n "$fsuuid" ] || die 'Could not read the partition or filesystem UUID.'
mount -t ext4 "$rootpart" "$target"
copy_root
awk -v uuid="$fsuuid" '
	$1 !~ /^#/ && $2 == "/" { print "UUID=" uuid " / ext4 rw,noauto 0 1"; next }
	{ print }
' "$target/etc/fstab" > "$work/fstab"
install -m 0644 "$work/fstab" "$target/etc/fstab"

initramfs=$work/initramfs
mkdir -p "$initramfs"/bin "$initramfs"/dev "$initramfs"/proc "$initramfs"/sys "$initramfs"/newroot
install -m 0755 /usr/share/gaspardos/disk-init "$initramfs/init"
install -m 0755 /bin/busybox "$initramfs/bin/busybox"
for app in sh mount umount sleep switch_root; do
	ln -s busybox "$initramfs/bin/$app"
done
# Use the same i686 glibc loader and resolved libraries as the live BusyBox.
loader=/lib/ld-linux.so.2
blkid_bin=$(command -v blkid)
install -m 0755 "$blkid_bin" "$initramfs/bin/blkid"
"$loader" --list /bin/busybox > "$work/busybox.libs"
"$loader" --list "$blkid_bin" >> "$work/busybox.libs"
awk '$2 == "=>" && $3 ~ /^\// { print $3 }' "$work/busybox.libs" > "$work/busybox.paths"
printf '%s\n' "$loader" >> "$work/busybox.paths"
while IFS= read -r library; do
	install -D -m 0755 "$library" "$initramfs$library"
done < "$work/busybox.paths"
mknod -m 0600 "$initramfs/dev/console" c 5 1
mknod -m 0666 "$initramfs/dev/null" c 1 3
(cd "$initramfs" && find . -print0 > "$work/initramfs.list" &&
	cpio -o -0 -H newc < "$work/initramfs.list" > "$work/initramfs.cpio")
gzip -c "$work/initramfs.cpio" > "$target/boot/initramfs-gaspardos.cpio.gz"

grub-install --target=i386-pc --boot-directory="$target/boot" "$disk"
cat > "$target/boot/grub/grub.cfg" <<GRUB
set timeout=3
set default=0
terminal_input console
terminal_output console
set gfxpayload=text

menuentry 'GaspardGnuLinux (x86)' {
	insmod $grub_module
	insmod ext2
	search --no-floppy --fs-uuid --set=root $fsuuid
	linux /boot/bzImage root=PARTUUID=$partuuid rw console=tty0
	initrd /boot/initramfs-gaspardos.cpio.gz
}
GRUB
sync
umount "$target"
printf 'GaspardLinux OS is installed on %s. Remove the installation media before rebooting.\n' "$disk"
