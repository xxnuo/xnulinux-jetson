#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
set -euo pipefail
cd "$(dirname "$0")/../.."
PYTHONDONTWRITEBYTECODE=1 python3 - <<'PY'
import gzip
import io
import json
from pathlib import Path
import runpy
import struct
import subprocess
import sys
import tarfile
import tempfile

validator = 'scripts/check-release-archive.py'
policy = runpy.run_path(validator)


def macho(kind, names=()):
    commands = []
    for name in names:
        data = name.encode() + b'\0'
        size = (32 + len(data) + 7) & ~7
        commands.append(struct.pack('<IIQQII', 0x80000035, size, 0, 0, 32, 0) + data.ljust(size - 32, b'\0'))
    body = b''.join(commands)
    return struct.pack('<8I', 0xfeedfacf, 0x0100000c, 2, kind, len(commands), len(body), 0, 0) + body


def archive(path, files, link=None, trailing=b''):
    root = path.name.removesuffix('.tar.gz')
    with tarfile.open(path, 'w:gz') as tar:
        for name, data in files.items():
            item = tarfile.TarInfo(f'{root}/{name}')
            item.size = len(data)
            tar.addfile(item, io.BytesIO(data))
        if link:
            item = tarfile.TarInfo(f'{root}/{link}')
            item.type = tarfile.SYMTYPE
            item.linkname = '/tmp/kc27.bin'
            tar.addfile(item)
    if trailing:
        with gzip.open(path, 'ab') as file:
            file.write(trailing)


def check(path, expected=None):
    result = subprocess.run([sys.executable, validator, path], capture_output=True, text=True)
    if expected is None:
        assert result.returncode == 0, result.stderr
    else:
        assert result.returncode != 0 and expected in result.stderr, result
    print(f'ok    {expected or path.name + " accepted"}')


native = {p.stem: json.loads(p.read_text())['bundle'] for p in Path('kexts').glob('*/*.json')}
free = policy['FREE_KC_ENTRIES'] | {native[name] for name in ('XnuCPU', 'XnuDisk', 'XnuDrm')}
files = {name: Path(name).read_bytes() for name in policy['KIT_SCRIPTS']}
files.update({'kernel.macho': macho(2), 'kc-free.bin': macho(12, sorted(free))})
specs = []
for name, bundle in native.items():
    base = f'kexts/{name}'
    spec, objects, obj = f'{base}/{name}.json', f'{base}/objects.json', f'{base}/built.o'
    specs.append(spec)
    files[spec] = json.dumps(dict(name=name, bundle=bundle, objects=objects)).encode()
    files[objects] = json.dumps([obj]).encode()
    files[obj] = macho(1)
files['kit.json'] = json.dumps(dict(native=specs, kernelcache_sha256='1' * 64)).encode()

with tempfile.TemporaryDirectory() as tmp:
    kit = Path(tmp, 'apple-kc-kit.tar.gz')
    archive(kit, files)
    check(kit)
    nfs_files = files.copy()
    nfs_specs = specs.copy()
    for name, bundle in [('triggers', 'com.apple.kext.triggers'), ('nfs', 'com.apple.filesystems.nfs')]:
        base = f'kexts/{name}'
        spec, objects, obj = f'{base}/{name}.json', f'{base}/objects.json', f'{base}/built.o'
        nfs_specs.append(spec)
        nfs_files.update({spec: json.dumps(dict(name=name, bundle=bundle, objects=objects)).encode(),
                          objects: json.dumps([obj]).encode(), obj: macho(1)})
        nfs_files['kit.json'] = json.dumps(dict(native=nfs_specs, kernelcache_sha256='1' * 64)).encode()
        archive(kit, nfs_files)
        check(kit, 'expected all source-built kexts' if name == 'triggers' else None)
    for extra in ('kc27.bin', 'kc.bin', 'kexts/AppleAPFS/binary', 'trustcache.bin', 'mac.img'):
        archive(kit, {**files, extra: b'vendor binary'})
        check(kit, f'unexpected [\'apple-kc-kit/{extra}\']')
    archive(kit, {**files, 'kc-free.bin': macho(12, (*sorted(free), 'com.apple.filesystems.apfs'))})
    check(kit, 'unexpected fileset entries')
    archive(kit, {**files, 'kexts/XnuDisk/built.o': macho(11)})
    check(kit, 'unexpected Mach-O type')
    archive(kit, files, link='kexts/XnuDisk/kernelcache')
    check(kit, 'expected a directory or nonempty regular file')
    archive(kit, files, trailing=b'another archive')
    check(kit, 'trailing data')

    metal = Path(tmp, 'XnuCpuMetal.bundle.tar.gz')
    bundle = {name: b'built' for name in policy['METAL_FILES']}
    archive(metal, bundle)
    check(metal)
    archive(metal, {**bundle, 'Contents/_CodeSignature/CodeResources': b'<plist/>'})
    check(metal)
    archive(metal, {**bundle, 'Contents/Resources/kc27.bin': b'vendor binary'})
    check(metal, "unexpected ['XnuCpuMetal.bundle/Contents/Resources/kc27.bin']")
PY
