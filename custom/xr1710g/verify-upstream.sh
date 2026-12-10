#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# XR1710G checks adapted from akorshun/openwrt's firmware-gemtek-xr1710g.yml
# Source commit: 1ee4f831192b98401949541ae0668f60dbe830c9
# The caller supplies DEVICE, DTS, UBOOT, TARGET_DIR and RUN_DIR.

verify_source() {
  fail=0
  chk() { [ -e "$1" ] || { echo "::error::missing $1"; fail=1; }; }
  BF=target/linux/airoha/an7581/base-files
  PD=target/linux/airoha/patches-6.18
  chk "target/linux/airoha/dts/${DTS}.dts"
  chk package/boot/uboot-airoha/patches/403-add-gemtek-xr1710g.patch
  for p in 204-pinctrl-airoha-mux-requested-AN7581-pins-as-GPIO \
           620-net-pcs-airoha-fix-USXGMII-rate-adaptation-on-speed-changes \
           623-net-pcs-airoha-use-SDK-crossing-search-for-RX-calibration \
           630-net-pcs-airoha-apply-resolved-pause-and-enable-USXGMII-data-after-MAC-setup \
           743-net-phy-realtek-restore-optional-RTK-SerDes-patch \
           744-net-phy-realtek-replay-RTK-SerDes-until-carrier-is-up \
           746-net-dsa-mt7530-deassert-child-PHY-reset-GPIOs-before-MDIO-scan \
           917-PCI-mediatek-gen3-configure-EN7581-link-before-PERST \
           918-PCI-mediatek-gen3-order-EN7581-dual-HIF-PERST-release \
           919-phy-airoha-an7581-usb-support-PCIe-mode-on-USB3-SerDes \
           925-net-airoha-replay-PHY-and-PCS-after-USXGMII-speed-transitions \
           934-net-airoha-npu-recover-stalled-cores-and-quiesce-teardown \
           935-net-airoha-npu-allocate-mailboxes-from-reserved-low-DMA-pool \
           938-net-airoha-ppe-bind-bridge-flows-on-L2-cache-miss; do
    chk "$PD/$p.patch"
  done
  chk target/linux/generic/pending-6.18/709-02-netfilter-nft_flow_offload-add-bridging-support.patch
  chk package/kernel/mac80211/patches/subsys/520-wifi-cfg80211-keep-wiphy-radios-in-one-split-dump-fragment.patch
  chk package/kernel/mt76/patches/130-wifi-mt76-mt7996-sequence-NPU-recovery-and-owned-stop-handshake.patch
  grep -q "^define Device/${DEVICE}$" target/linux/airoha/image/an7581.mk \
    || { echo "::error::an7581.mk has no Device/${DEVICE}"; fail=1; }
  grep -q "ARTIFACT/chainload-uboot.itb := an7581-chainloader gemtek_xr1710g$" \
    target/linux/airoha/image/an7581.mk \
    || { echo "::error::the XR1710G does not build its own chainloader"; fail=1; }
  grep -q "^define U-Boot/${UBOOT}$" package/boot/uboot-airoha/Makefile \
    || { echo "::error::uboot-airoha has no ${UBOOT} variant"; fail=1; }
  grep -qE "^[[:space:]]+${UBOOT}([[:space:]]|$)" package/boot/uboot-airoha/Makefile \
    || { echo "::error::${UBOOT} is not in UBOOT_TARGETS"; fail=1; }
  # A board missing from any of these boots, but with the wrong ports,
  # no U-Boot env access, no fan curve, or a sysupgrade that writes the
  # image the NAND way and bricks the device.
  for f in "$BF/etc/board.d/01_leds" "$BF/etc/board.d/02_network" \
           "$BF/etc/init.d/airoha_fan" \
           "$BF/lib/upgrade/platform.sh" \
           package/boot/uboot-tools/uboot-envtools/files/airoha_an7581; do
    grep -q 'gemtek,xr1710g-ubi' "$f" \
      || { echo "::error::$f has no gemtek,xr1710g-ubi entry"; fail=1; }
  done
  # The case branch of the board inside one function of platform.sh
  branch() {
    awk -v fn="$1" '$0 ~ "^" fn "[(]" { p=1 } p && /gemtek,xr1710g-ubi/ { f=1 } f && /;;/ { exit } f' \
      "$BF/lib/upgrade/platform.sh"
  }
  branch platform_check_image | grep -q fit_check_image \
    || { echo "::error::platform.sh does not check the FIT image of the XR1710G"; fail=1; }
  branch platform_do_upgrade | grep -q fit_do_upgrade \
    || { echo "::error::platform.sh does not use fit_do_upgrade for the XR1710G"; fail=1; }
  [ "$(grep -c 'realtek,patch-rtk-serdes;' "target/linux/airoha/dts/${DTS}.dts")" = 2 ] \
    || { echo "::error::the DTS does not enable the RTK SerDes patch on both 10G PHYs"; fail=1; }
  [ "$fail" = 0 ] || exit 1
  echo "XR1710G support present"
}

verify_kernel() {
  KSRC=$(find build_dir/target-* -maxdepth 2 -type d -name 'linux-6.18*' | sed -n '1p')
  [ -n "$KSRC" ] || { echo "::error::prepared kernel tree not found"; exit 1; }
  fail=0
  grep -q 'realtek,patch-rtk-serdes' "$KSRC/drivers/net/phy/realtek/realtek_main.c" \
    || { echo "::error::the RTK SerDes patch (743) is not in the tree"; fail=1; }
  grep -q 'Keep the last major value above the target crossing' \
    "$KSRC/drivers/net/pcs/airoha/pcs-an7581.c" \
    || { echo "::error::the PCS RX calibration fix (623) is not in the tree"; fail=1; }
  grep -q 'gpio_request_enable' "$KSRC/drivers/pinctrl/airoha/pinctrl-airoha.c" \
    || { echo "::error::the force-GPIO pinctrl fix (204) is not in the tree"; fail=1; }
  grep -q 'airoha,wait-for-pcie0-perst' "$KSRC/drivers/pci/controller/pcie-mediatek-gen3.c" \
    || { echo "::error::the dual-HIF PERST sequencing fix (918) is not in the tree"; fail=1; }
  grep -q 'airoha_npu_init_mboxes' "$KSRC/drivers/net/ethernet/airoha/airoha_npu.c" \
    || { echo "::error::the NPU reserved mailbox pool fix (935) is not in the tree"; fail=1; }
  [ "$fail" = 0 ] || exit 1
  echo "carried kernel patches applied"
}

verify_dtb() {
  KDTB=$(find build_dir -name "image-${DTS}.dtb" 2>/dev/null | sed -n '1p')
  [ -n "$KDTB" ] || { echo "::error::no image-${DTS}.dtb found in build_dir"; exit 1; }
  echo "DTB: $KDTB"
  dtc -I dtb -O dts "$KDTB" > "$RUN_DIR/xr1710g.dts" 2>/dev/null \
    || { echo "::error::the DTB does not decompile"; exit 1; }
  fail=0
  grep -q 'model = "Gemtek XR1710G (UBI)"' "$RUN_DIR/xr1710g.dts" \
    || { echo "::error::DTB model string is wrong"; fail=1; }
  # dtc prints a string list as "a\0b\0c", so match the first entry only.
  grep -q '^	compatible = "gemtek,xr1710g-ubi\\0' "$RUN_DIR/xr1710g.dts" \
    || { echo "::error::DTB compatible is wrong"; fail=1; }
  for l in vendor chainloader ubi reserved_bmt; do
    grep -q "label = \"$l\"" "$RUN_DIR/xr1710g.dts" \
      || { echo "::error::partition $l is missing"; fail=1; }
  done
  [ "$(grep -c 'realtek,patch-rtk-serdes;' "$RUN_DIR/xr1710g.dts")" = 2 ] \
    || { echo "::error::the RTK SerDes patch is not enabled on both 10G PHYs"; fail=1; }
  for n in lan2 wan; do
    grep -q "openwrt,netdev-name = \"$n\"" "$RUN_DIR/xr1710g.dts" \
      || { echo "::error::$n is not named in the DTB"; fail=1; }
  done
  for n in lan3 lan4; do
    grep -q "label = \"$n\"" "$RUN_DIR/xr1710g.dts" \
      || { echo "::error::switch port $n is missing"; fail=1; }
  done
  grep -q 'npu-mbox@84a00000' "$RUN_DIR/xr1710g.dts" \
    || { echo "::error::npu-mbox reserved-memory node is missing"; fail=1; }
  [ "$fail" = 0 ] || exit 1
  echo "DTB describes the XR1710G"
}

verify_chainloader() {
  ITB=$(find "${TARGET_DIR}" -maxdepth 1 -name '*gemtek_xr1710g-ubi-chainload-uboot.itb' -print -quit)
  [ -n "$ITB" ] || { echo "::error::no chainload-uboot.itb for the XR1710G"; exit 1; }
  echo "chainloader: $ITB ($(stat -c %s "$ITB") bytes)"
  [ "$(stat -c %s "$ITB")" -le 1048576 ] \
    || { echo "::error::the chainloader does not fit the 1 MiB chainloader partition"; exit 1; }
  # The staged U-Boot may be LZMA compressed, so check the devicetree
  # it was built with and the uncompressed binary in build_dir.
  UDTB=$(find staging_dir -path '*/image/*' -name "${UBOOT}-u-boot.dtb" 2>/dev/null | sed -n '1p')
  [ -n "$UDTB" ] || { echo "::error::no ${UBOOT}-u-boot.dtb in staging_dir"; exit 1; }
  UBIN=$(find build_dir -path "*${UBOOT}*" -name u-boot.bin 2>/dev/null | sed -n '1p')
  [ -n "$UBIN" ] || { echo "::error::no u-boot.bin for ${UBOOT} in build_dir"; exit 1; }
  fail=0
  dtc -I dtb -O dts "$UDTB" 2>/dev/null > "$RUN_DIR/uboot.dts"
  grep -q 'model = "Gemtek XR1710G (UBI)"' "$RUN_DIR/uboot.dts" \
    || { echo "::error::U-Boot does not carry the XR1710G devicetree"; fail=1; }
  grep -q 'reg = <0x1be00000 0x4200000>' "$RUN_DIR/uboot.dts" \
    || { echo "::error::U-Boot does not reserve the 66 MiB vendor BMT pool"; fail=1; }
  grep -aq 'gemtek_xr1710g-ubi-initramfs-recovery.itb' "$UBIN" \
    || { echo "::error::U-Boot does not carry the XR1710G environment"; fail=1; }
  grep -aq 'check_buttons=if button reset ; then run boot_tftp_forever' "$UBIN" \
    || { echo "::error::U-Boot does not check the reset button"; fail=1; }
  grep -aq 'serverip=192.168.1.254' "$UBIN" \
    || { echo "::error::U-Boot TFTP server is not 192.168.1.254"; fail=1; }
  for c in CONFIG_PINCTRL_AIROHA_AN7581 CONFIG_BUTTON_GPIO CONFIG_CMD_BUTTON CONFIG_USE_PREBOOT; do
    grep -qx "$c=y" "$(dirname "$UBIN")/.config" \
      || { echo "::error::U-Boot is built without $c"; fail=1; }
  done
  [ "$fail" = 0 ] || exit 1
  echo "chainloader is the XR1710G U-Boot"
}
