#!/bin/bash
# Unit tests for builder/lib/install-pipeline.sh — pure parsing/discovery
# logic only, exercised against loopback image files. Skips cleanly when
# sfdisk or losetup are unavailable.
#
# Run: bash test/unit/install-pipeline-test.sh

set -uo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

for lib in disk-safety install-pipeline; do
  # shellcheck disable=SC1090
  source "$repo_root/builder/lib/$lib.sh"
done

pass=0
fail_count=0
ok() { printf 'ok - %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf 'BAD - %s\n' "$1"; fail_count=$((fail_count + 1)); }
check() {
  local what=$1 expected=$2 actual=$3
  if [[ $actual == "$expected" ]]; then ok "$what"; else bad "$what: expected [$expected], got [$actual]"; fi
}

if ! command -v sfdisk >/dev/null 2>&1; then
  echo "sfdisk unavailable; skipping"
  exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# --- ip_free_areas / ip_largest_free_area against a real GPT image ---------

img="$work/free.img"
truncate -s 64M "$img"
sfdisk --quiet "$img" <<'EOF'
label: gpt
name=p1, size=20480, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
EOF

areas=$(ip_free_areas "$img")
count=$(wc -l <<<"$areas")
check "one free area detected" "1" "$count"

IFS='|' read -r start end sectors <<<"$areas"
check "free area start follows first partition" "$((2048 + 20480))" "$start"
(( sectors > 100000 )) && ok "free area covers most of the disk" ||
  bad "free area suspiciously small: $sectors"

largest=$(ip_largest_free_area "$img")
check "largest free area matches" "$areas" "$largest"

# Two partitions leave two gaps; largest wins.
sfdisk --quiet --append "$img" <<'EOF'
start=45056, size=20480, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4
EOF
count=$(ip_free_areas "$img" | wc -l)
check "two free areas after second partition" "2" "$count"
IFS='|' read -r start _ sectors <<<"$(ip_largest_free_area "$img")"
check "largest area is the tail gap" "$((45056 + 20480))" "$start"

# --- Apple GUID refusal through the whole-disk path -------------------------

apple_img="$work/apple.img"
truncate -s 32M "$apple_img"
sfdisk --quiet "$apple_img" <<'EOF'
label: gpt
name=sys, size=20480, type=7C3457EF-0000-11AA-AA11-00306543ECAC
EOF
if ds_assert_no_apple_partitions "$apple_img" >/dev/null 2>&1; then
  bad "whole-disk erase must refuse Apple partitions"
else
  ok "whole-disk erase refuses Apple partitions"
fi

# --- dry-run purity: nothing is executed ------------------------------------

plan_img="$work/plan.img"
truncate -s 16M "$plan_img"
IP_DRY_RUN=1
IP_PLAN_LOG="$work/plan.log"
: >"$IP_PLAN_LOG"
out=$(ip_create_root_partition "$plan_img" 2048 4096)
check "dry-run returns a plausible device name" "${plan_img}1" "$out"
check "dry-run logged the sfdisk command" \
  "sfdisk --quiet --append $plan_img" "$(head -1 "$IP_PLAN_LOG" | tr -s ' ' | sed 's/ $//')"
type_line=$(sfdisk -d "$plan_img" 2>/dev/null | grep -c " : ")
check "dry-run wrote no partition" "0" "$type_line"
IP_DRY_RUN=0

# --- live medium detection --------------------------------------------------

check "no live medium on this host" "" "$(ip_live_medium_device || true)"

# --- human sizes -------------------------------------------------------------

check "human size GiB" "6GiB" "$(ip_human_size $((6 * 1024 * 1024 * 1024)))"
check "human size MiB rounding" "512MiB" "$(ip_human_size $((536870912)))"

printf '\n%d passed, %d failed\n' "$pass" "$fail_count"
(( fail_count == 0 ))
