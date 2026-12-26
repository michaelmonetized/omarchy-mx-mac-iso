# shellcheck shell=bash
#
# Install pipeline for the Omarchy MX Mac live environment: turns the answers
# collected by omarchy-mx-mac-install into an installed, bootable system.
#
# This file is sourced, not executed. Every destructive step goes through
# ip_run, which honors IP_DRY_RUN=1 (log only) and appends to the plan log.
#
# Answers environment expected (see omarchy-mx-mac-install):
#   hostname, username, password, keymap, encrypt
# Target selection environment:
#   IP_TARGET_KIND   "free-space" (internal disk, Apple partitions present)
#                    or "whole-disk" (external disk without Apple partitions)
#   IP_TARGET_DISK   block device, e.g. /dev/nvme0n1
#   IP_FREE_START    start sector of the chosen unpartitioned area (free-space)
#   IP_FREE_SECTORS  sector count of the chosen unpartitioned area (free-space)

# Answers come from the sourcing installer; silence unassigned-variable checks.
# shellcheck disable=SC2154
IP_MNT=/run/omarchy-install/mnt
IP_PLAN_LOG=/run/omarchy-mx-mac-plan.log
IP_MAPPER=omarchy-root

ip_fail() {
  printf 'Error: %s\n' "$*" >&2
  return 1
}

ip_run() {
  printf '%s\n' "$*" >>"$IP_PLAN_LOG"
  printf '  + %s\n' "$*" >&2
  if [[ ${IP_DRY_RUN:-0} == 1 ]]; then
    return 0
  fi
  "$@"
}

# ---------------------------------------------------------------------------
# Discovery
# ---------------------------------------------------------------------------

ip_payload_device() {
  # Test seam: IP_PAYLOAD_DEVICE replaces the partlabel lookup.
  local dev=${IP_PAYLOAD_DEVICE:-}
  [[ -n $dev ]] && { readlink -f "$dev" || true; return 0; }
  dev=$(readlink -f /dev/disk/by-partlabel/omarchy-mx-root 2>/dev/null) || return 1
  [[ -b $dev ]] || return 1
  printf '%s\n' "$dev"
}

ip_live_medium_device() {
  local payload dev base
  payload=$(readlink -f /dev/disk/by-partlabel/omarchy-mx-root 2>/dev/null) || return 1
  [[ -b $payload ]] || return 1
  base=${payload%[0-9]*}
  # Partition names are <disk><nr>; strip trailing digits once.
  dev=${base}
  [[ -e $dev ]] || dev=${payload%p*}
  [[ -e $dev ]] || return 1
  printf '%s\n' "$dev"
}

ip_disk_has_apple_partitions() {
  local disk=$1 line guid
  while IFS= read -r line; do
    [[ $line == *" : "* && $line == *"type="* ]] || continue
    guid=${line#*type=}
    guid=${guid%%,*}
    if ds_is_apple_type_guid "$guid"; then
      return 0
    fi
  done < <(sfdisk -d "$disk" 2>/dev/null)
  return 1
}

ip_disk_size_bytes() {
  lsblk -bnro SIZE "$1" 2>/dev/null | head -1
}

ip_is_rotational_usb_ish() {
  # External disks present themselves as sdX on Apple Silicon (dwc3/xhci).
  [[ $1 == /dev/sd[a-z] ]]
}

# Emits candidate targets: KIND|DEVICE|DESCRIPTION|FREE_BYTES
ip_discover_targets() {
  local disk description live_dev size_bytes areas
  live_dev=$(ip_live_medium_device || true)

  while IFS= read -r disk; do
    [[ -b $disk ]] || continue
    disk=/dev/${disk##*/}
    [[ -e $disk ]] || continue
    [[ $disk == "$live_dev" ]] && continue
    # Loop devices and the live medium's siblings are never candidates.
    [[ $disk == /dev/loop* || $disk == /dev/zram* || $disk == /dev/ram* ]] && continue
    size_bytes=$(ip_disk_size_bytes "$disk")
    [[ ${size_bytes:-0} -ge $((8 * 1024 * 1024 * 1024)) ]] || continue
    if ip_disk_has_apple_partitions "$disk"; then
      areas=$(ip_free_areas "$disk" | wc -l)
      (( areas > 0 )) || continue
      description="Internal disk $disk ($(ip_human_size "$size_bytes")) — macOS present, installs into unpartitioned space"
      printf 'free-space|%s|%s|\n' "$disk" "$description"
    else
      description="Disk $disk ($(ip_human_size "${size_bytes:-0}")) — whole-disk install erases everything on it"
      printf 'whole-disk|%s|%s|%s\n' "$disk" "$description" "$size_bytes"
    fi
  done < <(lsblk -ndpo NAME --nodeps 2>/dev/null)
}

ip_human_size() {
  local bytes=$1
  local units=(B KiB MiB GiB TiB)
  local i=0 div=1
  while (( i < 4 && bytes >= div * 1024 )); do
    div=$((div * 1024))
    ((i += 1))
  done
  printf '%d%s' "$(((bytes + div / 2) / div))" "${units[$i]}"
}

# Emits START|END|SECTORS for every unpartitioned area of the disk.
ip_free_areas() {
  local disk=$1 in_table=0 start end sectors
  while IFS= read -r line; do
    if (( in_table )); then
      [[ $line =~ ^[[:space:]]*$ ]] && { in_table=0; continue; }
      read -r start end sectors _ <<<"$line"
      [[ $start =~ ^[0-9]+$ ]] || continue
      printf '%s|%s|%s\n' "$start" "$end" "$sectors"
    elif [[ $line =~ ^[[:space:]]*Start[[:space:]]+End[[:space:]]+Sectors ]]; then
      in_table=1
    fi
  done < <(sfdisk -F "$disk" 2>/dev/null)
}

ip_largest_free_area() {
  local disk=$1 best="" best_sectors=0 start end sectors
  while IFS='|' read -r start end sectors; do
    (( sectors > best_sectors )) && best_sectors=$sectors && best="$start|$end|$sectors"
  done < <(ip_free_areas "$disk")
  [[ -n $best ]] && printf '%s\n' "$best"
}

# ---------------------------------------------------------------------------
# Pipeline steps
# ---------------------------------------------------------------------------

ip_create_root_partition() {
  local disk=$1 start=$2 sectors=$3 index partdev
  printf 'Creating the root partition on %s (sector %s, %s sectors)\n' "$disk" "$start" "$sectors" >&2
  if [[ ${IP_DRY_RUN:-0} != 1 ]]; then
    ip_assert_area_still_free "$disk" "$start" "$sectors"
    ds_dump_gpt "$disk" "/run/omarchy-install/gpt-backup-${disk##*/}.txt"
  fi
  ip_run sfdisk --quiet --append "$disk" >/dev/null <<EOF
start=$start, size=$sectors, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name=omarchy-mx-installed
EOF
  if [[ ${IP_DRY_RUN:-0} == 1 ]]; then
    printf '%s1\n' "$disk"
    return 0
  fi
  # Resolve the new partition by its start sector, never by guessing numbers.
  partdev=$(lsblk -nrpo NAME,START "$disk" 2>/dev/null | awk -v s="$start" '$2 == s { print $1 }')
  [[ -b $partdev ]] || ip_fail "Expected partition at sector $start on '$disk' was not created."
  index=${partdev##*[a-z]}
  ds_record_created_part "$disk" "$index"
  printf '%s\n' "$partdev"
}

ip_assert_area_still_free() {
  local disk=$1 start=$2 sectors=$3 found=0 s _ n
  while IFS='|' read -r s _ n; do
    [[ $s == "$start" && $n == "$sectors" ]] && found=1
  done < <(ip_free_areas "$disk")
  (( found == 1 )) || ip_fail "The unpartitioned area changed under us; refusing to continue."
}

ip_wipe_and_partition_whole_disk() {
  local disk=$1 partdev
  ds_assert_no_apple_partitions "$disk"
  printf 'Erasing the partition table of %s and creating the root partition\n' "$disk" >&2
  ds_dump_gpt "$disk" "/run/omarchy-install/gpt-backup-${disk##*/}.txt" ||
    true  # a blank disk may have nothing to dump yet
  ip_run sfdisk --quiet --wipe=always "$disk" >/dev/null <<EOF
label: gpt
start=2048, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name=omarchy-mx-installed
EOF
  partdev=${disk}1
  if [[ ${IP_DRY_RUN:-0} != 1 ]]; then
    [[ -b $partdev ]] || ip_fail "Expected partition '$partdev' was not created."
    ds_record_created_part "$disk" 1
  fi
  printf '%s\n' "$partdev"
}

ip_luks_format_open() {
  local part=$1 uuid
  printf 'Formatting %s as LUKS2 (pbkdf2 for GRUB compatibility)\n' "$part" >&2
  ip_run cryptsetup luksFormat --type luks2 --pbkdf pbkdf2 --iter-time 5000 \
    --batch-mode "$part" <<<"$IP_LUKS_PASSPHRASE"
  ip_run cryptsetup open "$part" "$IP_MAPPER" <<<"$IP_LUKS_PASSPHRASE"
  if [[ ${IP_DRY_RUN:-0} != 1 ]]; then
    [[ -e /dev/mapper/$IP_MAPPER ]] || ip_fail "LUKS mapping failed."
    uuid=$(cryptsetup luksUUID "$part") || ip_fail "Could not read the LUKS UUID."
    printf '%s\n' "$uuid" >/run/omarchy-install/luks-uuid
  fi
  printf '/dev/mapper/%s\n' "$IP_MAPPER"
}

ip_close_luks() {
  if [[ -e /dev/mapper/$IP_MAPPER ]]; then
    cryptsetup close "$IP_MAPPER" 2>/dev/null || true
  fi
}

# Streams the payload partition (the btrfs root.img living on the stick) onto
# the freshly created destination. Reading the source while the live system
# runs from it is safe: it is mounted read-only.
ip_dd_payload() {
  local src dst
  src=$(ip_payload_device) ||
    ip_fail "Cannot find the live payload partition (omarchy-mx-root)."
  dst=$1
  printf 'Copying the Omarchy payload (%s -> %s); this takes a few minutes\n' "$src" "$dst" >&2
  ip_run dd if="$src" of="$dst" bs=4M status=progress conv=notrunc
  if [[ ${IP_DRY_RUN:-0} != 1 ]]; then
    sync
  fi
}

# Mounts the copied filesystem, gives it a fresh UUID, resizes to fill the
# partition, and takes the read-only @factory snapshot.
ip_finalize_btrfs() {
  local real_root=$1 fsuuid
  mkdir -p "$IP_MNT"
  if [[ ${IP_DRY_RUN:-0} == 1 ]]; then
    ip_run mount -o subvol=/ "$real_root" "$IP_MNT"
    ip_run btrfstune -f -u "$real_root"
    ip_run mount -o subvol=@ "$real_root" "$IP_MNT"
    ip_run btrfs "filesystem" resize max "$IP_MNT/@"
    ip_run btrfs "subvolume" snapshot "$IP_MNT/@" "$IP_MNT/@factory"
    return 0
  fi
  printf 'Giving the filesystem a fresh UUID\n' >&2
  ip_run btrfstune -f -u "$real_root"
  fsuuid=$(lsblk -nro UUID "$real_root" | head -1)
  [[ $fsuuid =~ ^[0-9a-f-]{36}$ ]] || ip_fail "Could not read the new filesystem UUID."
  printf '%s\n' "$fsuuid" >/run/omarchy-install/root-fsuuid
  ip_run mount -o subvol=/ "$real_root" "$IP_MNT"
  for subvol_name in @ @home @log; do
    [[ -d $IP_MNT/$subvol_name ]] || ip_fail "Subvolume @$subvol_name is missing from the payload."
  done
  printf 'Resizing the filesystem to fill the partition\n' >&2
  ip_run btrfs filesystem resize max "$IP_MNT"
  local at_id
  at_id=$(btrfs subvolume list "$IP_MNT" | awk '$9 == "@" { print $2 }')
  if [[ $at_id =~ ^[0-9]+$ ]]; then
    ip_run btrfs subvolume set-default "$at_id" "$IP_MNT"
  fi
  printf 'Taking the read-only @factory snapshot\n' >&2
  ip_run btrfs subvolume snapshot "$IP_MNT/@" "$IP_MNT/@factory"
  btrfs property set "$IP_MNT/@factory" ro true
  umount "$IP_MNT"
}

# Mounts the personalized root for configuration; called by the installer
# between finalize and boot setup.
ip_mount_installed_root() {
  local real_root=$1
  mkdir -p "$IP_MNT"
  mount -o subvol=@ "$real_root" "$IP_MNT"
  mount -o subvol=@home "$real_root" "$IP_MNT/home"
  mount -o subvol=@log "$real_root" "$IP_MNT/var/log"
}

ip_unmount_installed_root() {
  umount "$IP_MNT/var/log" 2>/dev/null || true
  umount "$IP_MNT/home" 2>/dev/null || true
  umount "$IP_MNT" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Personalization (root mounted at $IP_MNT)
# ---------------------------------------------------------------------------

ip_system_esp_partuuid() {
  # Test seam: IP_SYSTEM_ESP_PARTUUID replaces the device-tree lookup.
  local guid=${IP_SYSTEM_ESP_PARTUUID:-}
  if [[ -n $guid ]]; then
    [[ $guid =~ ^[0-9a-fA-F-]{36}$ ]] || ip_fail "Invalid IP_SYSTEM_ESP_PARTUUID."
    printf '%s\n' "$guid"
    return 0
  fi
  guid=$(tr -d '\0' </proc/device-tree/chosen/asahi,efi-system-partition 2>/dev/null) ||
    guid=$(tr -d '\0' </proc/device-tree/asahi,efi-system-partition 2>/dev/null)
  [[ $guid =~ ^[0-9a-fA-F-]{36}$ ]] || ip_fail "Could not read the System ESP PARTUUID from the device tree."
  printf '%s\n' "$guid"
}

# Mounts the internal System ESP (the one the Asahi provision created) inside
# the installed root, where /etc/fstab also expects it. We only ever write
# EFI/BOOT/ and grub/ there; m1n1/boot.bin, vendorfw/, and asahi/ stay as the
# provision left them.
ip_mount_system_esp() {
  local mount_point=$1 partuuid
  partuuid=$(ip_system_esp_partuuid) || return 1
  if [[ ${IP_DRY_RUN:-0} == 1 ]]; then
    ip_run mount -t vfat "PARTUUID=$partuuid" "$mount_point"
    return 0
  fi
  mkdir -p "$mount_point"
  mount -t vfat -o rw "/dev/disk/by-partuuid/$partuuid" "$mount_point" ||
    ip_fail "Could not mount the System ESP (PARTUUID=$partuuid)."
}

ip_write_fstab() {
  local root_spec=$1 esp_partuuid=$2
  printf 'Writing /etc/fstab\n'
  ip_run tee "$IP_MNT/etc/fstab" >/dev/null <<EOF
# Written by omarchy-mx-mac-install
$root_spec / btrfs rw,noatime,compress=zstd:3,x-systemd.growfs,subvol=@ 0 1
$root_spec /home btrfs rw,noatime,compress=zstd:3,subvol=@home 0 2
$root_spec /var/log btrfs rw,noatime,compress=zstd:3,subvol=@log 0 2
PARTUUID=$esp_partuuid /boot/efi vfat rw,relatime,fmask=0022,dmask=0022,codepage=437,iocharset=iso8859-1,shortname=mixed,errors=remount-ro 0 2
EOF
}

ip_personalize() {
  local root_spec=$1 esp_partuuid=$2
  printf 'Personalizing the installed system\n'

  if [[ ${IP_DRY_RUN:-0} == 1 ]]; then
    printf '  + write fstab, crypttab, hostname=%s, keymap=%s, create user %s\n' \
      "$hostname" "$keymap" "$username"
    return 0
  fi

  # DisableSandbox exists only for the build container; an installed system
  # keeps pacman's normal protections.
  sed -i '/^DisableSandbox$/d' "$IP_MNT/etc/pacman.conf"

  ip_write_fstab "$root_spec" "$esp_partuuid"

  if [[ ${encrypt:-no} == yes ]]; then
    printf 'omarchy-root UUID=%s none luks\n' "$(cat /run/omarchy-install/luks-uuid)" |
      ip_run tee "$IP_MNT/etc/crypttab" >/dev/null
  fi

  printf '%s\n' "$hostname" | ip_run tee "$IP_MNT/etc/hostname" >/dev/null

  # Locale: UTF-8 English base; the chosen keymap applies to console and X.
  printf 'LANG=en_US.UTF-8\n' | ip_run tee "$IP_MNT/etc/locale.conf" >/dev/null
  printf 'en_US.UTF-8 UTF-8\n' >"$IP_MNT/etc/locale.gen"
  ip_run chroot "$IP_MNT" locale-gen

  printf 'KEYMAP=%s\n' "$keymap" | ip_run tee "$IP_MNT/etc/vconsole.conf" >/dev/null

  mkdir -p "$IP_MNT/boot/efi"

  printf 'Creating user %s (wheel)\n' "$username" >&2
  ip_run chroot "$IP_MNT" useradd -m -G wheel -s /bin/bash "$username"
  ip_run tee "$IP_MNT/etc/sudoers.d/10-omarchy-wheel" >/dev/null <<'EOF'
%wheel ALL=(ALL:ALL) ALL
EOF
  chmod 0440 "$IP_MNT/etc/sudoers.d/10-omarchy-wheel"
  printf '%s:%s\n' "$username" "$password" |
    ip_run env -u LC_ALL LC_ALL=C chroot "$IP_MNT" chpasswd

  # Seed SDDM's remembered user so the password-only greeter works on first
  # boot (mirrors omarchy-install-asahi-fresh).
  install -d -m 0755 "$IP_MNT/var/lib/sddm"
  {
    printf '[Last]\nSession=omarchy.desktop\nUser=%s\n' "$username"
  } | ip_run tee "$IP_MNT/var/lib/sddm/state.conf" >/dev/null

  ln -sf ../run/systemd/resolve/stub-resolv.conf "$IP_MNT/etc/resolv.conf"
  for service in systemd-resolved.service NetworkManager.service iwd.service; do
    ip_run chroot "$IP_MNT" systemctl enable "$service"
  done
}

# ---------------------------------------------------------------------------
# Boot wiring (chroot into $IP_MNT), then GRUB onto the existing ESP.
#
# Hard rule from plans/apple-silicon-image.md: we only ever write EFI/BOOT/
# and grub/ on the internal ESP. m1n1/boot.bin, vendorfw/, and asahi/ stay
# exactly as the Asahi provision left them.
# ---------------------------------------------------------------------------

ip_grub_efi_modules() {
  local base="linux fat ext2 btrfs part_gpt search search_label search_fs_uuid echo normal configfile gzio reboot sleep test"
  if [[ ${encrypt:-no} == yes ]]; then
    # AES ships as gcry_rijndael; there is no gcry_aes module.
    printf '%s luks2 cryptodisk gcry_sha256 gcry_sha512 gcry_rijndael argon2 pbkdf2\n' "$base"
  else
    printf '%s\n' "$base"
  fi
}

ip_install_boot() {
  local esp_mount=$1 fsuuid root_param grub_modules
  printf 'Rebuilding the target initramfs\n'
  ip_run mount --bind /proc "$IP_MNT/proc"
  ip_run mount --bind /sys "$IP_MNT/sys"
  ip_run mount --bind /dev "$IP_MNT/dev"
  # Authoritative initramfs policy for Apple Silicon: the asahi hook pulls
  # vendorfw from the System ESP (without it: no WiFi/GPU firmware), udev
  # replaces the stock systemd hooks so the classic asahi hook runs, and
  # dwc3_apple keeps USB sticks visible inside the initramfs.
  {
    printf 'MODULES=(dwc3_apple)\n'
    [[ ${encrypt:-no} == yes ]] && printf 'MODULES+=(dm_crypt)\n'
    printf 'FILES=()\n'
    printf 'HOOKS=(base asahi udev autodetect modconf kms keyboard keymap consolefont block filesystems fsck)\n'
  } | ip_run tee "$IP_MNT/etc/mkinitcpio.conf.d/omarchy-mx-mac.conf" >/dev/null
  if [[ ${IP_DRY_RUN:-0} != 1 ]]; then
    # The build stages the image with pacman hooks disabled, so no kernel
    # preset exists yet; generate it from the mkinitcpio template exactly as
    # the 90-mkinitcpio-install hook would have.
    local pkgbase_path pkgbase
    mkdir -p "$IP_MNT/etc/mkinitcpio.d"
    for pkgbase_path in "$IP_MNT"/usr/lib/modules/*/pkgbase; do
      [[ -e $pkgbase_path ]] || continue
      read -r pkgbase <"$pkgbase_path"
      if [[ ! -e $IP_MNT/etc/mkinitcpio.d/$pkgbase.preset ]]; then
        sed "s|%PKGBASE%|$pkgbase|g" "$IP_MNT/usr/share/mkinitcpio/hook.preset" |
          install -Dm644 /dev/stdin "$IP_MNT/etc/mkinitcpio.d/$pkgbase.preset"
      fi
    done
    # The mkinitcpio alpm script copies the kernel into /boot when the preset
    # references it; make sure it landed, with a manual fallback.
    if [[ ! -f $IP_MNT/boot/vmlinuz-linux-asahi ]]; then
      local kver_dir
      kver_dir=$(ls -1d "$IP_MNT"/usr/lib/modules/*/vmlinuz 2>/dev/null | sort -V | tail -1) ||
        ip_fail "No kernel image found in the installed root."
      install -Dm0644 "$kver_dir" "$IP_MNT/boot/vmlinuz-linux-asahi"
    fi
  fi
  ip_run chroot "$IP_MNT" mkinitcpio -P

  fsuuid=$(cat /run/omarchy-install/root-fsuuid 2>/dev/null || echo ROOTFSUUID)
  local luks_uuid_compact=
  if [[ ${encrypt:-no} == yes ]]; then
    root_param=/dev/mapper/$IP_MAPPER
    luks_uuid_compact=$(tr -d - <<<"$(cat /run/omarchy-install/luks-uuid 2>/dev/null || echo LUKSUUUID)")
  else
    root_param="UUID=$fsuuid"
  fi

  # The embedded GRUB config only finds THIS ESP — via the omarchy-installed
  # marker the live stick does not carry — and hands over to the real menu.
  cat >/run/omarchy-install/grub-embed.cfg <<'EOF'
search --no-floppy --file /omarchy-installed --set=root
configfile /grub/grub.cfg
EOF

  printf 'Building standalone GRUB for the installed system\n'
  grub_modules=$(ip_grub_efi_modules)
  # shellcheck disable=SC2086  # word splitting of the module list is intended
  ip_run grub-mkstandalone -O arm64-efi \
    --fonts="" --locales="" --themes="" \
    --install-modules="$grub_modules" \
    --modules="$grub_modules" \
    -o "/run/omarchy-install/BOOTAA64.EFI" \
    "boot/grub/grub.cfg=/run/omarchy-install/grub-embed.cfg" ||
    return 1

  printf 'Writing the menu to %s/grub/grub.cfg\n' "$esp_mount"
  ip_run mkdir -p "$esp_mount/grub"
  ip_run tee "$esp_mount/grub/grub.cfg" >/dev/null <<EOF
# Written by omarchy-mx-mac-install. The payload lives in subvol @; paths are
# explicit so this works regardless of the filesystem's default subvolume.

set timeout=3
set default=0

search --no-floppy --file /omarchy-installed --set=root

menuentry 'Omarchy MX Mac' {
$(if [[ ${encrypt:-no} == yes ]]; then
    printf '    insmod luks2\n'
    printf '    insmod cryptodisk\n'
    printf '    cryptomount -u %s\n' "$luks_uuid_compact"
    printf '    search --no-floppy --fs-uuid --set=root %s\n' "$fsuuid"
  else
    printf '    search --no-floppy --fs-uuid --set=root %s\n' "$fsuuid"
  fi)
    linux /@/boot/vmlinuz-linux-asahi root=$root_param rootflags=subvol=@ rw quiet
    initrd /@/boot/initramfs-linux-asahi.img
}
EOF
  ip_run touch "$esp_mount/omarchy-installed"
  ip_run mkdir -p "$esp_mount/EFI/BOOT"
  ip_run cp /run/omarchy-install/BOOTAA64.EFI "$esp_mount/EFI/BOOT/BOOTAA64.EFI"
}

ip_teardown_chroot() {
  umount "$IP_MNT/dev" 2>/dev/null || true
  umount "$IP_MNT/sys" 2>/dev/null || true
  umount "$IP_MNT/proc" 2>/dev/null || true
}

