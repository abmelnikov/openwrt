#!/usr/bin/env python3
"""Check the filesystem extracted from the final FIT, without executing ARM code."""
import json
import os
from pathlib import Path, PurePosixPath
import shlex
import sys


def require(condition, message):
    if not condition:
        raise ValueError(message)


def resolve_in_root(root, relative):
    """Resolve absolute target symlinks inside the image, never on the build host."""
    pending = list(PurePosixPath(relative).parts)
    resolved = []
    links = 0
    while pending:
        part = pending.pop(0)
        if part in ('', '.', '/'):
            continue
        if part == '..':
            require(bool(resolved), 'Symlink escapes rootfs')
            resolved.pop()
            continue
        candidate = root.joinpath(*resolved, part)
        if candidate.is_symlink():
            links += 1
            require(links <= 40, 'Symlink loop in rootfs')
            target = os.readlink(candidate)
            if target.startswith('/'):
                resolved = []
            pending = list(PurePosixPath(target).parts) + pending
        else:
            resolved.append(part)
    return root.joinpath(*resolved)


def verify(root, kernel_config, busybox_config, public_key, packages_json):
    require('CONFIG_DEVMEM=y' in kernel_config.read_text().splitlines(), 'Kernel lacks CONFIG_DEVMEM')
    require('CONFIG_DEBUG_FS=y' in kernel_config.read_text().splitlines(), 'Kernel lacks debugfs')
    require('CONFIG_DEVMEM=y' in busybox_config.read_text().splitlines(), 'BusyBox lacks devmem')
    busybox = resolve_in_root(root, 'bin/busybox')
    require(busybox.read_bytes()[:4] == b'\x7fELF', 'BusyBox executable is missing')
    links = [p for p in root.rglob('devmem') if p.is_symlink()]
    require(any(resolve_in_root(root, str(p.relative_to(root))) == busybox for p in links), 'devmem does not resolve to BusyBox')
    backend = root / 'usr/libexec/rpcd/luci.airoha_npu'
    require(backend.is_file() and backend.stat().st_mode & 0o111, 'NPU RPC backend is not executable')
    for path in ('usr/share/luci/menu.d/luci-app-airoha-npu.json', 'usr/share/rpcd/acl.d/luci-app-airoha-npu.json'):
        require(bool(json.loads((root / path).read_text())), f'Invalid or empty JSON: {path}')
    require((root / 'www/luci-static/resources/view/airoha_npu/status.js').stat().st_size > 0, 'LuCI view is missing')
    image_key = resolve_in_root(root, 'etc/apk/keys/public-key.pem')
    require(image_key.read_bytes() == public_key.read_bytes(), 'Image does not trust this build key')
    packages = json.loads(packages_json.read_text())
    if isinstance(packages, dict):
        packages = packages['packages']
    installed = {package['name'] for package in packages}
    required = {'busybox', 'luci-app-airoha-npu', 'kmod-phy-realtek', 'rtl826x-firmware',
                'kmod-mt7996e', 'kmod-mt7996-firmware', 'airoha-en7581-mt7996-npu-firmware',
                'kmod-hwmon-nct7802', 'fitblk', 'kmod-nft-tproxy', 'kmod-tun',
                'kmod-nft-offload', 'kmod-nf-conntrack-netlink', 'kmod-ipt-ipset'}
    require(required <= installed, f'Missing image packages: {sorted(required - installed)}')
    defaults = {}
    in_defaults = False
    for line in (root / 'etc/config/firewall').read_text().splitlines():
        fields = shlex.split(line, comments=True)
        if fields and fields[0] == 'config':
            in_defaults = fields[1:2] == ['defaults']
        elif in_defaults and len(fields) == 3 and fields[0] == 'option':
            defaults[fields[1]] = fields[2]
    require(defaults.get('flow_offloading') == '1' and defaults.get('flow_offloading_hw') == '1',
            'Software and hardware offloading must default to 1')


if __name__ == '__main__':
    try:
        verify(*(Path(value) for value in sys.argv[1:]))
    except (OSError, ValueError, TypeError) as error:
        sys.exit(f'Rootfs verification failed: {error}')
    print('Final image rootfs, devmem, NPU panel and APK public key verified')
