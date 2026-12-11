#!/usr/bin/env python3
"""Regression tests for the build's config and final-image acceptance gates."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('verify_rootfs', HERE / 'verify-rootfs.py')
verification = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verification)


class ImageChecks(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.root = self.base / 'rootfs'
        payload = {
            'bin/busybox': b'\x7fELFfixture',
            'usr/libexec/rpcd/luci.airoha_npu': b'#!/bin/sh\n',
            'usr/share/luci/menu.d/luci-app-airoha-npu.json': b'{"menu": {}}',
            'usr/share/rpcd/acl.d/luci-app-airoha-npu.json': b'{"acl": {}}',
            'www/luci-static/resources/view/airoha_npu/status.js': b"'require view';\n",
            'etc/apk/keys/public-key.pem': b'public-key-fixture',
            'etc/config/firewall': b"config defaults\n option flow_offloading '1'\n option flow_offloading_hw '1'\n",
        }
        for name, content in payload.items():
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content)
        (self.root / 'usr/libexec/rpcd/luci.airoha_npu').chmod(0o755)
        (self.root / 'usr/sbin').mkdir(parents=True)
        (self.root / 'usr/sbin/devmem').symlink_to('/bin/busybox')
        self.kernel = self.base / 'kernel.config'
        self.kernel.write_text('CONFIG_DEVMEM=y\nCONFIG_DEBUG_FS=y\n')
        self.busybox = self.base / 'busybox.config'
        self.busybox.write_text('CONFIG_DEVMEM=y\n')
        self.key = self.base / 'public-key.pem'
        self.key.write_bytes(b'public-key-fixture')
        self.packages = self.base / 'packages.json'
        self.packages.write_text(json.dumps([{'name': name} for name in (
            'busybox', 'luci-app-airoha-npu', 'kmod-phy-realtek', 'rtl826x-firmware',
            'kmod-mt7996e', 'kmod-mt7996-firmware', 'airoha-en7581-mt7996-npu-firmware',
            'kmod-hwmon-nct7802', 'fitblk', 'kmod-nft-tproxy', 'kmod-tun',
            'kmod-nft-offload', 'kmod-nf-conntrack-netlink', 'kmod-ipt-ipset')]))

    def verify(self):
        verification.verify(self.root, self.kernel, self.busybox, self.key, self.packages)

    def test_device_package_missing_from_image(self):
        self.packages.write_text('[{"name":"busybox"}]')
        with self.assertRaisesRegex(ValueError, 'Missing image packages'):
            self.verify()

    def test_valid_image_and_absolute_symlink(self):
        self.verify()

    def test_requested_modules_must_be_installed(self):
        packages = json.loads(self.packages.read_text())
        for missing in ('kmod-nft-tproxy', 'kmod-tun', 'kmod-nf-conntrack-netlink', 'kmod-ipt-ipset'):
            with self.subTest(package=missing):
                self.packages.write_text(json.dumps([p for p in packages if p['name'] != missing]))
                with self.assertRaisesRegex(ValueError, missing):
                    self.verify()

    def test_both_offload_flags_must_be_enabled(self):
        config = self.root / 'etc/config/firewall'
        valid = config.read_text()
        for name in ('flow_offloading', 'flow_offloading_hw'):
            with self.subTest(option=name):
                config.write_text(valid.replace(f"{name} '1'", f"{name} '0'"))
                with self.assertRaisesRegex(ValueError, 'offloading'):
                    self.verify()

    def test_offload_flags_in_a_zone_are_not_defaults(self):
        (self.root / 'etc/config/firewall').write_text(
            "config defaults\nconfig zone\n option flow_offloading 1\n option flow_offloading_hw 1\n")
        with self.assertRaisesRegex(ValueError, 'offloading'):
            self.verify()

    def test_missing_busybox_applet(self):
        self.busybox.write_text('# CONFIG_DEVMEM is not set\n')
        with self.assertRaisesRegex(ValueError, 'BusyBox'):
            self.verify()

    def test_missing_kernel_support(self):
        self.kernel.write_text('CONFIG_DEBUG_FS=y\n')
        with self.assertRaisesRegex(ValueError, 'Kernel'):
            self.verify()

    def test_wrong_trusted_key(self):
        self.key.write_bytes(b'another-build-key')
        with self.assertRaisesRegex(ValueError, 'trust'):
            self.verify()

    def test_trusted_key_must_not_resolve_on_build_host(self):
        image_key = self.root / 'etc/apk/keys/public-key.pem'
        image_key.unlink()
        image_key.symlink_to(self.key)
        with self.assertRaises(FileNotFoundError):
            self.verify()

    def test_bad_acl(self):
        (self.root / 'usr/share/rpcd/acl.d/luci-app-airoha-npu.json').write_text('not json')
        with self.assertRaises(json.JSONDecodeError):
            self.verify()

    def test_non_executable_backend(self):
        (self.root / 'usr/libexec/rpcd/luci.airoha_npu').chmod(0o644)
        with self.assertRaisesRegex(ValueError, 'executable'):
            self.verify()

    def test_symlink_must_not_escape_root(self):
        link = self.root / 'usr/sbin/devmem'
        link.unlink()
        link.symlink_to('../../../bin/busybox')
        with self.assertRaisesRegex(ValueError, 'escapes'):
            self.verify()


@unittest.skipUnless(os.name == 'posix', 'Config gate needs Bash')
class ConfigChecks(unittest.TestCase):
    def test_public_key_is_copied_and_legacy_symlink_is_replaced(self):
        source = (HERE / 'build.sh').read_text()
        start = source.index('prepare_keys() {')
        end = source.index('\n}\n', start) + 3
        with tempfile.TemporaryDirectory() as temporary:
            top = Path(temporary) / 'source'
            top.mkdir()
            keys = Path(temporary) / 'keys'
            script = 'set -e\nfail() { echo "$*" >&2; exit 1; }\n' + source[start:end] + '''
cd "$TOP"
prepare_keys
test -L private-key.pem
test ! -L public-key.pem
cmp public-key.pem "$KEY_DIR/public-key.pem"
before=$(sha256sum "$KEY_DIR/private-key.pem")
rm public-key.pem
ln -s "$KEY_DIR/public-key.pem" public-key.pem
prepare_keys
test ! -L public-key.pem
cmp public-key.pem "$KEY_DIR/public-key.pem"
test "$before" = "$(sha256sum "$KEY_DIR/private-key.pem")"
'''
            result = subprocess.run(['bash', '-c', script],
                                    env={**os.environ, 'TOP': str(top), 'KEY_DIR': str(keys)},
                                    capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr.decode())

    def test_defconfig_must_preserve_devmem_and_single_device(self):
        deps = ('u-boot-an7581_gemtek_xr1710g', 'kmod-phy-realtek', 'rtl826x-firmware',
                'kmod-mt7996e', 'kmod-mt7996-firmware', 'airoha-en7581-mt7996-npu-firmware',
                'kmod-hwmon-nct7802', 'fitblk')
        valid = (HERE / 'build.config').read_text() + ''.join(f'CONFIG_PACKAGE_{p}=y\n' for p in deps)
        with tempfile.TemporaryDirectory() as temporary:
            config = Path(temporary) / '.config'
            for content, expected in (
                (valid, 0),
                (valid.replace('CONFIG_KERNEL_DEVMEM=y', '# CONFIG_KERNEL_DEVMEM is not set'), 1),
                (valid + 'CONFIG_TARGET_DEVICE_airoha_an7581_DEVICE_gemtek_w1700k-ubi=y\n', 1),
            ):
                config.write_text(content)
                result = subprocess.run(['bash', str(HERE / 'check-config.sh'), str(config)], capture_output=True)
                self.assertEqual(result.returncode, expected, result.stderr.decode())


if __name__ == '__main__':
    unittest.main()
