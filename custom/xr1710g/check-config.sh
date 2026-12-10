#!/usr/bin/env bash
set -euo pipefail
config=${1:-.config}
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
while IFS= read -r setting; do
  [[ $setting == CONFIG_*=y ]] || continue
  grep -qxF "$setting" "$config" || { printf 'Missing required setting: %s\n' "$setting" >&2; exit 1; }
done < "$here/build.config"
selected=$(grep -Ec '^CONFIG_TARGET_DEVICE_.*=y$' "$config" || true)
[[ $selected == 1 ]] || { echo 'Exactly one target device must be selected' >&2; exit 1; }
grep -qxF 'CONFIG_PACKAGE_u-boot-an7581_gemtek_xr1710g=y' "$config" || { echo 'XR1710G chainloader is not selected' >&2; exit 1; }
for pkg in kmod-phy-realtek rtl826x-firmware \
  kmod-mt7996e kmod-mt7996-firmware airoha-en7581-mt7996-npu-firmware kmod-hwmon-nct7802 fitblk; do
  grep -qE "^CONFIG_PACKAGE_$pkg=[ym]$" "$config" || { echo "Missing device dependency: $pkg" >&2; exit 1; }
done
echo 'XR1710G target, image dependencies, devmem and LuCI configuration verified'
