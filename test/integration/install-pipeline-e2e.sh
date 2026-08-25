#!/bin/bash
# End-to-end rehearsal of the install pipeline against loopback images:
# an internal-style disk (Apple partitions + unpartitioned tail) receives the
# release/root.img payload through the exact code path the live TUI drives.
#
# Two scenarios: plain and LUKS2-encrypted. Asserts the safety rails: Apple
# partitions byte-identical in the GPT, the pre-existing ESP content untouched
# outside EFI/BOOT and grub/, correct fstab/crypttab/grub wiring per scenario.
#
# Run as root: sudo bash test/integration/install-pipeline-e2e.sh [payload.img]

set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
payload=${1:-$repo_root/release/root.img}

for lib in disk-safety install-pipeline; do
  # shellcheck disable=SC1090
  source "$repo_root/builder/lib/$lib.sh"
done

(( EUID == 0 )) || { echo "Run me as root."; exit 1; }
[[ -f $payload ]] || { echo "Payload image '$payload' missing (build it first)."; exit 1; }
command -v losetup >/dev/null || { echo "losetup unavailable; skipping"; exit 0; }

pass=0
fail_count=0
ok() { printf 'ok - %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf 'BAD - %s\n' "$1"; fail_count=$((fail_count + 1)); }
check() {
  local what=$1 expected=$2 actual=$3
  if [[ $actual == "$expected" ]]; then ok "$what"; else bad "$what: expected [$expected], got [$actual]"; fi
}

work=$(mktemp -d /var/tmp/mxmac-e2e.XXXXXXXX)
loop_dev=

# Pre-flight hygiene: earlier aborted runs may have left our loop devices,
# the omarchy-root mapping, and mounts under the pipeline mountpoint behind.
# Stale mounts are fatal: they hold the payload's original FSID, so freshly
# copied filesystems look like members of an already-mounted fs.
unmount_pipeline() {
  local mp
  while read -r mp; do
    umount "$mp" 2>/dev/null || true
  done < <(awk '$2 == "/run/omarchy-install/mnt" ||
    $2 ~ /^\/run\/omarchy-install\/mnt\// { print length($2), $2 }' /proc/mounts |
    sort -rn | awk '{ print $2 }')
}
if [[ -e /dev/mapper/$IP_MAPPER ]]; then
  cryptsetup close "$IP_MAPPER" 2>/dev/null || true
fi
unmount_pipeline
while IFS=':' read -r l rest; do
  if grep -q "mxmac-e2e" <<<"$rest"; then
    losetup -d "$l" 2>/dev/null || true
  fi
done < <(losetup -a)

cleanup() {
  set +e
  ip_teardown_chroot
  umount "$IP_MNT/boot/efi" 2>/dev/null || true
  ip_unmount_installed_root
  umount "$work/esp-mnt" "$work/top" 2>/dev/null
  ip_close_luks
  unmount_pipeline
  [[ -n ${loop_dev:-} ]] && losetup -d "$loop_dev" 2>/dev/null
  rm -rf "$work"
}
trap cleanup EXIT

run_scenario() {
  local encrypt_mode=$1 label
  label="[${encrypt_mode}]"

  # --- Fake "internal" disk: ESP + Apple APFS partition + big free tail -----

  local target="$work/target-$encrypt_mode.img"
  truncate -s 14G "$target"
  sfdisk --quiet "$target" <<'EOF'
label: gpt
name=mxmac-test-esp, size=131072, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
name=sys, size=2097152, type=7C3457EF-0000-11AA-AA11-00306543ECAC
EOF

  loop_dev=$(losetup --find --show --partscan "$target")
  udevadm settle 2>/dev/null || sleep 2
  [[ -b ${loop_dev}p2 ]] || { echo "$label Loop partitions did not appear"; exit 1; }

  local esp_partuuid bootbin_sha_before table_before table_after
  esp_partuuid=$(lsblk -nrpo PARTUUID "${loop_dev}p1")
  mkfs.vfat "${loop_dev}p1" >/dev/null
  rm -rf "$work/esp-mnt"
  mkdir "$work/esp-mnt"
  mount "${loop_dev}p1" "$work/esp-mnt"
  mkdir -p "$work/esp-mnt/m1n1" "$work/esp-mnt/vendorfw" "$work/esp-mnt/asahi" \
    "$work/esp-mnt/EFI/Microsoft"
  printf 'pretend-m1n1-stage1' >"$work/esp-mnt/m1n1/boot.bin"
  printf 'pretend-fw' >"$work/esp-mnt/vendorfw/fw.cpio"
  umount "$work/esp-mnt"

  table_before=$(sfdisk -d "$target" | grep ' : ')
  bootbin_sha_before=$(printf 'pretend-m1n1-stage1' | sha256sum | awk '{ print $1 }')

  # --- Drive the pipeline exactly like the live installer -------------------

  export IP_DRY_RUN=0
  export IP_PLAN_LOG="$work/plan.log"
  export IP_TARGET_KIND=free-space
  export IP_TARGET_DISK=$loop_dev
  export IP_PAYLOAD_DEVICE=$payload
  export IP_SYSTEM_ESP_PARTUUID=$esp_partuuid
  export hostname=e2e-host username=e2euser password=e2e-pass keymap=us
  export encrypt=$encrypt_mode IP_LUKS_PASSPHRASE=e2e-luks-pass
  mkdir -p /run/omarchy-install
  : >"$IP_PLAN_LOG"

  local free_start free_sectors part real_root root_spec
  IFS='|' read -r free_start _ free_sectors <<<"$(ip_largest_free_area "$loop_dev")"
  [[ -n $free_sectors ]] || { echo "$label No free area found"; exit 1; }

  part=$(ip_create_root_partition "$loop_dev" "$free_start" "$free_sectors")
  if [[ $encrypt_mode == yes ]]; then
    real_root=$(ip_luks_format_open "$part")
  else
    real_root=$part
  fi
  ip_dd_payload "$real_root"
  ip_finalize_btrfs "$real_root"
  ip_mount_installed_root "$real_root"

  local esp_dir="$IP_MNT/boot/efi"
  mkdir -p "$esp_dir"
  mount "/dev/disk/by-partuuid/$esp_partuuid" "$esp_dir"
  if [[ $encrypt_mode == yes ]]; then
    root_spec=/dev/mapper/$IP_MAPPER
  else
    root_spec="UUID=$(cat /run/omarchy-install/root-fsuuid)"
  fi
  ip_personalize "$root_spec" "$esp_partuuid"
  ip_install_boot "$esp_dir"
  umount "$esp_dir"

  # --- Assertions -----------------------------------------------------------

  table_after=$(sfdisk -d "$target" | grep ' : ')
  if [[ "$(head -2 <<<"$table_before")" == "$(head -2 <<<"$table_after")" ]]; then
    ok "$label Apple + ESP GPT entries untouched"
  else
    bad "$label GPT entries drifted"
  fi
  check "$label exactly one partition added" "3" "$(wc -l <<<"$table_after")"

  mount "/dev/disk/by-partuuid/$esp_partuuid" "$work/esp-mnt"
  check "$label installed GRUB binary present" "present" \
    "$([[ -f $work/esp-mnt/EFI/BOOT/BOOTAA64.EFI ]] && echo present)"
  check "$label installed marker present" "present" \
    "$([[ -f $work/esp-mnt/omarchy-installed ]] && echo present)"
  check "$label vendorfw untouched" "pretend-fw" "$(cat "$work/esp-mnt/vendorfw/fw.cpio")"
  check "$label m1n1 boot.bin untouched" "$bootbin_sha_before" \
    "$(sha256sum "$work/esp-mnt/m1n1/boot.bin" | awk '{ print $1 }')"
  local grub_cfg fsuuid
  grub_cfg=$(cat "$work/esp-mnt/grub/grub.cfg")
  fsuuid=$(cat /run/omarchy-install/root-fsuuid)
  grep -q "search --no-floppy --fs-uuid --set=root $fsuuid" <<<"$grub_cfg" &&
    ok "$label grub.cfg finds the new filesystem UUID" ||
    bad "$label grub.cfg lacks the new root UUID"
  grep -q "root=$root_spec " <<<"$grub_cfg" &&
    ok "$label kernel cmdline uses the right root" ||
    bad "$label kernel cmdline root wrong"
  if [[ $encrypt_mode == yes ]]; then
    grep -qE "^    insmod luks2$" <<<"$grub_cfg" &&
      ok "$label grub.cfg unlocks LUKS" ||
      bad "$label grub.cfg lacks luks2 modules"
    grep -q "cryptomount -u $(tr -d - <"/run/omarchy-install/luks-uuid")" <<<"$grub_cfg" &&
      ok "$label cryptomount uses the real LUKS UUID" ||
      bad "$label cryptomount UUID missing"
    grep -qF "omarchy-root UUID=$(cat /run/omarchy-install/luks-uuid)" "$IP_MNT/etc/crypttab" &&
      ok "$label crypttab maps omarchy-root" ||
      bad "$label crypttab wrong"
    grep -q "dm_crypt" "$IP_MNT/etc/mkinitcpio.conf.d/omarchy-mx-mac.conf" &&
      ok "$label dm_crypt module in initramfs policy" ||
      bad "$label dm_crypt missing"
  fi
  umount "$work/esp-mnt"

  check "$label hostname written" "e2e-host" "$(cat "$IP_MNT/etc/hostname")"
  grep -q "^e2euser:" "$IP_MNT/etc/passwd" && ok "$label user created" ||
    bad "$label user missing"
  grep -q "^e2euser:" "$IP_MNT/etc/shadow" && ok "$label password set" ||
    bad "$label no password hash"
  grep -qxF '%wheel ALL=(ALL:ALL) ALL' "$IP_MNT/etc/sudoers.d/10-omarchy-wheel" &&
    ok "$label wheel sudoers installed" || bad "$label sudoers missing"
  check "$label locale configured" "LANG=en_US.UTF-8" "$(cat "$IP_MNT/etc/locale.conf")"
  check "$label keymap configured" "KEYMAP=us" "$(cat "$IP_MNT/etc/vconsole.conf")"
  grep -q "subvol=@" "$IP_MNT/etc/fstab" && ok "$label fstab uses subvolumes" ||
    bad "$label fstab wrong"
  grep -q "PARTUUID=$esp_partuuid" "$IP_MNT/etc/fstab" &&
    ok "$label fstab mounts the System ESP" || bad "$label fstab lacks ESP entry"
  grep -q "asahi" "$IP_MNT/etc/mkinitcpio.conf.d/omarchy-mx-mac.conf" &&
    ok "$label asahi hook enabled" || bad "$label no asahi hook"
  grep -q "dwc3_apple" "$IP_MNT/etc/mkinitcpio.conf.d/omarchy-mx-mac.conf" &&
    ok "$label USB modules included" || bad "$label no dwc3_apple"
  [[ -f $IP_MNT/boot/vmlinuz-linux-asahi ]] && ok "$label kernel staged in /boot" ||
    bad "$label kernel missing from /boot"
  [[ -f $IP_MNT/boot/initramfs-linux-asahi.img ]] && ok "$label initramfs built" ||
    bad "$label initramfs missing"
  if [[ $encrypt_mode == no ]]; then
    local crypttab_lines=0
    crypttab_lines=$(grep -cvE '^[[:space:]]*(#|$)' "$IP_MNT/etc/crypttab" 2>/dev/null) || crypttab_lines=0
    [[ $crypttab_lines == 0 ]] && ok "$label no active crypttab for plain install" ||
      bad "$label unexpected crypttab entry"
  fi
  ! grep -q '^DisableSandbox' "$IP_MNT/etc/pacman.conf" &&
    ok "$label sandbox restored in target pacman.conf" || bad "$label DisableSandbox leaked"

  mkdir -p "$work/top"
  mount -o subvol=/ "$real_root" "$work/top"
  [[ -d $work/top/@factory ]] && ok "$label @factory snapshot exists" ||
    bad "$label @factory missing"
  btrfs property get "$work/top/@factory" ro 2>/dev/null | grep -q true &&
    ok "$label @factory snapshot read-only" || bad "$label @factory not read-only"
  umount "$work/top"

  ip_unmount_installed_root
  if [[ $encrypt_mode == yes ]]; then
    ip_close_luks
  fi
  losetup -d "$loop_dev"
  loop_dev=
  rm -f "$target"
}

run_scenario no
run_scenario yes

printf '\n%d passed, %d failed\n' "$pass" "$fail_count"
(( fail_count == 0 ))
