#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Check release archive contents without extracting them."""
import json
from pathlib import Path, PurePosixPath
import re
import struct
import sys
import tarfile

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / 'scripts/kclink'))
from macho import CPU_TYPE_ARM64, HEADER, Image, MH_EXECUTE, MH_FILESET, MH_MAGIC_64, MH_OBJECT

KIT_SCRIPTS = {
    'scripts/apple-kc/im4p.py',
    'scripts/apple-kc/link.sh',
    'scripts/kc-amfi-platform.py',
    'scripts/kclink/kclink.py',
    'scripts/kclink/kextld.py',
    'scripts/kclink/macho.py',
}
METAL_FILES = {
    'Contents/Info.plist',
    'Contents/MacOS/XnuCpuMetal',
    *(f'Contents/Frameworks/{name}.dylib' for name in
      ('libxnu_m2v', 'libvulkan.1', 'libvulkan_lvp', 'libvulkan_virtio')),
    *(f'Contents/Resources/{path}{name}_icd.aarch64.json'
      for path in ('', 'vulkan/icd.d/') for name in ('lvp', 'virtio')),
}
METAL_OPTIONAL_FILES = {'Contents/_CodeSignature/CodeResources'}
FREE_KC_ENTRIES = {
    'com.apple.kernel',
    'com.apple.kec.corecrypto',
    'com.apple.kec.amfi',
    'com.apple.kec.pthread',
    'com.apple.iokit.IOStorageFamily',
    'com.apple.filesystems.hfs.encodings.kext',
    'com.apple.filesystems.hfs.kext',
}


def check_macho(file, filetype):
    header = file.read(HEADER.size)
    magic, cpu, _, kind, _, command_size, _, _ = HEADER.unpack(header)
    if (magic, cpu, kind) != (MH_MAGIC_64, CPU_TYPE_ARM64, filetype):
        raise ValueError(f'{file.name}: unexpected Mach-O type or architecture')
    if filetype == MH_FILESET:
        return Image(header + file.read(command_size))


def check_kit(read):
    manifest = json.load(read('kit.json'))
    if not re.fullmatch(r'[0-9a-f]{64}', manifest['kernelcache_sha256']):
        raise ValueError('kit.json: invalid kernelcache SHA-256')

    native = {p.stem: json.loads(p.read_text())['bundle'] for p in (ROOT / 'kexts').glob('*/*.json')}
    if 'kexts/nfs/nfs.json' in manifest['native']:
        native.update(triggers='com.apple.kext.triggers', nfs='com.apple.filesystems.nfs')
    specs = {f'kexts/{name}/{name}.json' for name in native}
    if sorted(manifest['native']) != sorted(specs):
        raise ValueError('kit.json: expected all source-built kexts')
    expected = {'kit.json', 'kernel.macho', 'kc-free.bin'} | KIT_SCRIPTS | specs
    for name, bundle in native.items():
        spec = json.load(read(f'kexts/{name}/{name}.json'))
        objects_path = f'kexts/{name}/objects.json'
        if (spec['name'], spec['bundle'], spec['objects']) != (name, bundle, objects_path):
            raise ValueError(f'{name}: invalid kext description')
        expected.add(objects_path)
        objects = json.load(read(objects_path))
        if not objects or len(set(objects)) != len(objects):
            raise ValueError(f'{objects_path}: expected unique source-built objects')
        for obj in objects:
            if not re.fullmatch(rf'kexts/{name}/[\w.+-]+\.o', obj, re.ASCII):
                raise ValueError(f'unexpected kext object {obj}')
            with read(obj) as file:
                check_macho(file, MH_OBJECT)
            expected.add(obj)

    for script in KIT_SCRIPTS:
        with read(script) as file:
            if file.read() != (ROOT / script).read_bytes():
                raise ValueError(f'{script}: differs from the checkout')
    with read('kernel.macho') as file:
        check_macho(file, MH_EXECUTE)
    with read('kc-free.bin') as file:
        collection = check_macho(file, MH_FILESET)
    entries = {name for name, _, _ in collection.entries}
    # The source-only collection links three of the native kexts with the free-kc kexts.
    free_native = {native[name] for name in ('XnuCPU', 'XnuDisk', 'XnuDrm')}
    if entries != FREE_KC_ENTRIES | free_native:
        differences = sorted(entries ^ (FREE_KC_ENTRIES | free_native))
        raise ValueError(f'kc-free.bin: unexpected fileset entries ({differences})')
    return expected


def check_archive(path):
    if path.name in {'apple-kc-kit.tar', 'apple-kc-kit.tar.gz'}:
        root = 'apple-kc-kit'
    elif path.name == 'XnuCpuMetal.bundle.tar.gz':
        root = 'XnuCpuMetal.bundle'
    else:
        raise ValueError(f'unexpected release archive {path.name}')

    with tarfile.open(path, 'r:gz' if path.suffix == '.gz' else 'r:') as tar:
        members = {}
        for member in tar:
            name = member.name
            if name in members or not (name == root or name.startswith(root + '/')):
                raise ValueError(f'unexpected or duplicate archive entry {name}')
            regular = member.type in (tarfile.REGTYPE, tarfile.AREGTYPE) and member.size > 0 and not member.issparse()
            if not (member.isdir() or regular):
                raise ValueError(f'expected a directory or nonempty regular file: {name}')
            members[name] = member

        # tarfile stops at the first zero block. Check the end marker, padding and gzip CRC.
        tar.fileobj.seek(tar.offset)
        if tar.fileobj.read(1024) != bytes(1024) or any(
                block.strip(b'\0') for block in iter(lambda: tar.fileobj.read(65536), b'')):
            raise ValueError('invalid archive end marker or trailing data')

        def read(name):
            member = members.get(f'{root}/{name}')
            if member is None or not member.isfile():
                raise ValueError(f'missing archive file {root}/{name}')
            return tar.extractfile(member)

        expected = check_kit(read) if root == 'apple-kc-kit' else METAL_FILES
        optional = set() if root == 'apple-kc-kit' else METAL_OPTIONAL_FILES
        files = {f'{root}/{name}' for name in expected}
        allowed_files = files | {f'{root}/{name}' for name in optional}
        dirs = {str(parent) for name in allowed_files for parent in PurePosixPath(name).parents} - {'.'}
        actual_files = {name for name, member in members.items() if member.isfile()}
        actual_dirs = members.keys() - actual_files
        if actual_files - allowed_files or files - actual_files or actual_dirs - dirs:
            raise ValueError(
                f'archive contents: unexpected {sorted((actual_files - allowed_files) | (actual_dirs - dirs))}, '
                f'missing {sorted(files - actual_files)}')


if __name__ == '__main__':
    for filename in sys.argv[1:]:
        try:
            check_archive(Path(filename))
        except (OSError, EOFError, tarfile.TarError, ValueError, KeyError, TypeError, struct.error) as error:
            sys.exit(f'{filename}: {error}')
        print(f'{filename}: release contents verified')
