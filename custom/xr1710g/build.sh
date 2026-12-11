#!/usr/bin/env bash
set -euo pipefail
umask 022
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TOP=$(cd "$HERE/../.." && pwd)
cd "$TOP"
export LC_ALL=C
export PATH="$TOP/staging_dir/host/bin:$PATH"
DEVICE=gemtek_xr1710g-ubi
DTS=an7581-gemtek_xr1710g-ubi
UBOOT=an7581_gemtek_xr1710g
TARGET_DIR=bin/targets/airoha/an7581
JOBS=${JOBS:-6}
[[ $JOBS =~ ^[1-9][0-9]*$ ]] || { echo 'JOBS must be positive' >&2; exit 1; }
RUN_DIR="$TOP/artifacts-xr1710g/$(date -u +%Y%m%dT%H%M%SZ)-$$"
export RUN_DIR
mkdir -p "$RUN_DIR/logs"
exec 9>.xr1710g-build.lock
flock -n 9 || { echo 'Another build is running in this checkout' >&2; exit 1; }
exec > >(tee "$RUN_DIR/logs/build.log") 2>&1
on_exit() {
  local result=$?
  printf '%s\n' "$result" > "$RUN_DIR/exit-code"
  if (( result != 0 )); then echo "Build failed; see $RUN_DIR/logs"; fi
}
trap on_exit EXIT
# shellcheck source=verify-upstream.sh
source "$HERE/verify-upstream.sh"

fail() { echo "ERROR: $*" >&2; exit 1; }
run_make() {
  local stage=$1; shift
  if ! make -j"$JOBS" "$@" 2>&1 | tee "$RUN_DIR/logs/$stage.log"; then
    make -j1 V=s "$@" 2>&1 | tee "$RUN_DIR/logs/$stage-retry.log"
  fi
}
verify_feeds() {
  local type name source expected actual
  [[ ! -e feeds.conf ]] || cmp -s feeds.conf feeds.conf.default || fail 'feeds.conf overrides pinned feeds'
  while read -r type name source; do
    [[ $type == src-git ]] || continue
    expected=${source##*^}
    [[ $expected =~ ^[0-9a-f]{40}$ ]] || fail "Feed is not pinned: $name"
    actual=$(git -C "feeds/$name" rev-parse HEAD)
    [[ $actual == "$expected" ]] || fail "Wrong revision for feed: $name"
    [[ -z $(git -C "feeds/$name" status --porcelain --untracked-files=normal) ]] || fail "Feed contains local changes: $name"
  done < feeds.conf.default
}
prepare_keys() {
  local keydir
  keydir=${KEY_DIR:-$(dirname "$TOP")/xr1710g-private-keys}
  mkdir -p "$keydir"
  keydir=$(cd "$keydir" && pwd)
  [[ $keydir != "$TOP" && $keydir != "$TOP/"* ]] || fail 'KEY_DIR must be outside the source checkout'
  chmod 0700 "$keydir"
  if [[ ! -s $keydir/private-key.pem ]]; then
    (umask 077; openssl ecparam -name prime256v1 -genkey -noout -out "$keydir/private-key.pem")
  fi
  openssl pkey -in "$keydir/private-key.pem" -pubout -out "$keydir/public-key.pem"
  if [[ -e private-key.pem || -L private-key.pem ]]; then
    [[ -L private-key.pem && $(readlink -f private-key.pem) == "$keydir/private-key.pem" ]] || fail 'Existing private-key.pem points elsewhere; preserve it before proceeding'
  else
    ln -s "$keydir/private-key.pem" private-key.pem
  fi
  if [[ -L public-key.pem ]]; then
    [[ $(readlink -f public-key.pem) == "$keydir/public-key.pem" ]] || fail 'Existing public-key.pem points elsewhere'
  elif [[ -e public-key.pem ]]; then
    cmp -s public-key.pem "$keydir/public-key.pem" || fail 'Existing public-key.pem belongs to a different signing key'
  fi
  # base-files preserves symlinks: ship the public key bytes, never a host path.
  cp "$keydir/public-key.pem" public-key.pem.new
  mv -f public-key.pem.new public-key.pem
}

[[ $(id -u) != 0 ]] || fail 'Run as the normal builder user'
[[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || fail 'Build requires Linux x86_64'
[[ $TOP != *' '* ]] || fail 'OpenWrt build path must not contain spaces'
git merge-base --is-ancestor 1ee4f831192b98401949541ae0668f60dbe830c9 HEAD || fail 'Wrong source base'
[[ -z $(git ls-files --others --exclude-standard) ]] || fail 'Stage or remove untracked source files before building'
verify_source
available=$(df -Pk . | awk 'NR == 2 { print $4 }')
minimum_gib=100
if [[ -d build_dir ]]; then minimum_gib=20; fi
(( available >= minimum_gib * 1024 * 1024 )) || fail "At least $minimum_gib GiB free disk space is required"
cp "$HERE/sources.txt" "$RUN_DIR/sources.txt"
git rev-parse HEAD > "$RUN_DIR/source-commit.txt"
git diff --binary HEAD > "$RUN_DIR/source.patch"
git status --short > "$RUN_DIR/source-status.txt"
cp feeds.conf.default "$RUN_DIR/feeds.lock.conf"
dpkg-query -W > "$RUN_DIR/host-packages.txt"

./scripts/feeds update -a
verify_feeds
./scripts/feeds uninstall -a > "$RUN_DIR/logs/feeds-uninstall.log" 2>&1
./scripts/feeds install -a
# A prior prereq run may have cached this package before feeds/luci existed.
rm -f tmp/info/.packageinfo-luci-app-airoha-npu tmp/info/.scan-packageinfo.stamp
if [[ -f .config ]]; then cp .config "$RUN_DIR/previous.config"; fi
cp "$HERE/build.config" .config
make defconfig
bash "$HERE/check-config.sh" .config
make prereq
cp .config "$RUN_DIR/build.config"
./scripts/diffconfig.sh > "$RUN_DIR/diffconfig"
./scripts/feeds list -s > "$RUN_DIR/feeds.buildinfo"
prepare_keys
run_make download download
run_make tools tools/install
run_make toolchain toolchain/install
run_make kernel-prepare target/linux/prepare V=s
verify_kernel
run_make firmware IGNORE_ERRORS=m
verify_dtb
verify_chainloader

image=$(find "$TARGET_DIR" -maxdepth 1 -name "*${DEVICE}-squashfs-sysupgrade.itb" -print -quit)
[[ -s $image ]] || fail 'sysupgrade image was not produced'
rootfs_node=$(fdtget -l "$image" /images | grep -E '^rootfs[-@]' | sed -n '1p')
[[ -n $rootfs_node ]] || fail 'FIT has no rootfs node'
offset=$(fdtget -tu "$image" "/images/$rootfs_node" data-position)
size=$(fdtget -tu "$image" "/images/$rootfs_node" data-size)
[[ $offset =~ ^[0-9]+$ && $size =~ ^[0-9]+$ ]] || fail 'Unexpected external FIT data layout'
dd if="$image" of="$RUN_DIR/rootfs.squashfs" iflag=skip_bytes,count_bytes skip="$offset" count="$size" status=none
# /dev/console is a device inode; an unprivileged verifier cannot recreate it.
# Exclude only that runtime node, keeping extraction errors for other files fatal.
unsquashfs -no-progress -excludes -d "$RUN_DIR/rootfs-check" "$RUN_DIR/rootfs.squashfs" dev/console
bbconfig=$(find build_dir -path '*/busybox-*/.config' -print -quit)
[[ -s $bbconfig ]] || fail 'BusyBox build configuration is missing'
staging_dir/host/bin/apk --root "$RUN_DIR/rootfs-check" query --no-network \
  --repositories-file /dev/null --format json --fields name --installed '*' > "$RUN_DIR/rootfs-packages.json"
python3 "$HERE/verify-rootfs.py" "$RUN_DIR/rootfs-check" "$KSRC/.config" "$bbconfig" public-key.pem "$RUN_DIR/rootfs-packages.json"
sh -n "$RUN_DIR/rootfs-check/usr/libexec/rpcd/luci.airoha_npu"
cp "$KSRC/.config" "$RUN_DIR/linux.config"
cp "$bbconfig" "$RUN_DIR/busybox.config"
cp -L public-key.pem "$RUN_DIR/public-key.pem"

for suffix in squashfs-sysupgrade.itb initramfs-recovery.itb chainload-uboot.itb; do
  artifact=$(find "$TARGET_DIR" -maxdepth 1 -name "*${DEVICE}-$suffix" -print -quit)
  [[ -s $artifact ]] || fail "Missing $suffix"
  cp "$artifact" "$RUN_DIR/"
done
cp "$TARGET_DIR/profiles.json" "$RUN_DIR/"
find "$TARGET_DIR" -maxdepth 1 -name '*.manifest' -exec cp '{}' "$RUN_DIR/" \;
cp -a "$HERE" "$RUN_DIR/build-scripts"
cp -a package/luci-app-airoha-npu "$RUN_DIR/luci-app-airoha-npu-source"
pkg="$TARGET_DIR/packages"
[[ -s $pkg/packages.adb ]] || fail 'Signed kmod repository index is missing'
count=$(find "$pkg" -maxdepth 1 -name 'kmod-*.apk' | wc -l)
(( count > 100 )) || fail "Only $count kernel modules were built"
staging_dir/host/bin/apk --keys-dir "$RUN_DIR/rootfs-check/etc/apk/keys" verify "$pkg/packages.adb"
find "$pkg" -maxdepth 1 -name '*.apk' -printf '%f\n' | sort > "$RUN_DIR/kmods.txt"
find logs -name error.txt -print -exec cat '{}' \; > "$RUN_DIR/kmods-failed.txt"
tar -C "$TARGET_DIR" -czf "$RUN_DIR/openwrt-airoha-an7581-${DEVICE}-kmods.tar.gz" packages -C "$RUN_DIR" public-key.pem
find build_dir -name .vermagic -exec cat '{}' \; > "$RUN_DIR/vermagic.txt"
cat > "$RUN_DIR/README.txt" <<'NOTICE'
XR1710G custom build: devmem + rchen14b LuCI NPU panel.
The chainload-uboot.itb is a separate bootloader artifact. Do not install it as sysupgrade.
These modules and their APK index belong to this build, not the original r26 release.
No router installation or hardware test has been performed by this build script.
Review kmods-failed.txt for optional packages that failed to compile.
NOTICE
(
  cd "$RUN_DIR"
  mapfile -d '' -t checksum_files < <(find . -type f ! -path './rootfs-check/*' ! -path './logs/*' \
    ! -name sha256sums ! -name exit-code -print0 | sort -z)
  sha256sum "${checksum_files[@]}" > sha256sums
)
printf 'Build and file verification completed: %s\n' "$RUN_DIR"
