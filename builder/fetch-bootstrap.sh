#!/bin/bash
# Ensures a local Docker base image built from the official
# Arch Linux ARM aarch64 bootstrap tarball exists. No registry hosts an
# arm64 Arch container image, so we import the bootstrap directly.
#
# Runs on the host, before docker build. Idempotent: skips when the image
# is already imported, unless --force is given.

set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
docker_bin="${DOCKER:-docker}"
base_image=omarchy-mx-mac-alarm-base
# The round-robin mirror hands out stale members that 404 the current
# bootstrap; try known-good mirrors explicitly before giving up.
bootstrap_mirrors=()
if [[ -n ${ALARM_BOOTSTRAP_MIRRORS:-} ]]; then
  # The override is a space-separated mirror list.
  # shellcheck disable=SC2206
  bootstrap_mirrors+=($ALARM_BOOTSTRAP_MIRRORS)
fi
bootstrap_mirrors+=(
  http://fl.us.mirror.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz
  http://de3.mirror.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz
  http://mirror.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz
)
cache_dir="$repo_root/.cache"

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

force=0
[[ ${1:-} == "--force" ]] && force=1
(( $# <= 1 )) || fail "Usage: fetch-bootstrap.sh [--force]"

if (( force == 0 )) && "$docker_bin" image inspect "$base_image" >/dev/null 2>&1; then
  printf '=> Base image %s already imported\n' "$base_image"
  exit 0
fi

command -v curl >/dev/null 2>&1 || fail "curl is unavailable."
mkdir -p "$cache_dir"

tar_path="$cache_dir/ArchLinuxARM-aarch64-latest.tar.gz"
bootstrap_url=
if [[ ! -f $tar_path ]]; then
  downloaded=0
  for candidate_url in "${bootstrap_mirrors[@]}"; do
    [[ -n $candidate_url ]] || continue
    printf '=> Downloading %s from %s\n' "${candidate_url##*/}" "${candidate_url%/*}"
    if curl --fail --location --retry 3 --output "$tar_path.part" "$candidate_url"; then
      mv "$tar_path.part" "$tar_path"
      bootstrap_url=$candidate_url
      downloaded=1
      break
    fi
    rm -f "$tar_path.part"
  done
  (( downloaded == 1 )) || fail "Could not download the Arch Linux ARM bootstrap from any mirror."
fi

printf '=> Verifying checksum\n'
# The md5 lives on the flaky http mirror; a cached-and-verified tarball
# skips it entirely so repeat builds work offline.
marker="$tar_path.verified"
if [[ -f $marker ]]; then
  printf '=> Bootstrap tarball already verified\n'
else
  expected=
  for candidate_url in ${bootstrap_url:+"$bootstrap_url"} "${bootstrap_mirrors[@]}"; do
    [[ -n $candidate_url ]] || continue
    if expected=$(curl --fail --location --retry 3 -s --max-time 30 "$candidate_url.md5" | awk '{ print $1 }') &&
      [[ $expected =~ ^[0-9a-f]{32}$ ]]; then
      break
    fi
    expected=
  done
  [[ -n $expected ]] || fail "Could not download the bootstrap checksum."
  if command -v md5sum >/dev/null 2>&1; then
    actual=$(md5sum "$tar_path" | awk '{ print $1 }')
  else
    actual=$(md5 -q "$tar_path")
  fi
  [[ $actual == "$expected" ]] || fail "Bootstrap checksum mismatch."
  touch "$marker"
fi

printf '=> Importing %s into Docker\n' "$base_image"
gzip -dc "$tar_path" | "$docker_bin" import \
  --change 'CMD ["/bin/bash"]' \
  - "$base_image" >/dev/null
printf '=> Base image %s ready\n' "$base_image"
