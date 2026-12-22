#!/usr/bin/env python3
"""Create a clean Windows x64 LAN kit for the desktop bundle or standalone use."""
import argparse
import hashlib
import io
import struct
import urllib.request
import zipfile
from pathlib import Path


LAN = Path(__file__).resolve().parents[1]
SCRIPTS = LAN / 'tools' / 'windows'
SCRIPT_NAMES = ('Install.cmd', 'Start.cmd', 'Stop.cmd', 'PanelKey.cmd',
                'Uninstall.cmd', 'Manage.ps1', 'README.txt')
WINTUN_URL = 'https://www.wintun.net/builds/wintun-0.14.1.zip'
WINTUN_SHA256 = '07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51'


def check_pe(data, name, *, dll=False):
    """Check the AMD64 COFF header, image type and PE32+ optional header."""
    if data.startswith(b'MZ') and len(data) >= 64:
        offset = struct.unpack_from('<I', data, 0x3c)[0]
        if 64 <= offset <= len(data) - 26:
            sig, machine, size, flags, magic = struct.unpack_from(
                '<4sH14xHHH', data, offset)
            if (sig == b'PE\0\0' and machine == 0x8664 and magic == 0x20b
                    and size >= 112 and offset + 24 + size <= len(data)
                    and flags & 2 and bool(flags & 0x2000) == dll):
                return
    raise ValueError(f'Expected Windows x64 {"DLL" if dll else "executable"}: {name}')


def wintun_files(local_zip):
    if local_zip is None:
        with urllib.request.urlopen(WINTUN_URL, timeout=60) as response:
            data = response.read()
    else:
        data = local_zip.read_bytes()
    if hashlib.sha256(data).hexdigest() != WINTUN_SHA256:
        raise ValueError('Wintun 0.14.1 ZIP SHA-256 mismatch')
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        dll = archive.read('wintun/bin/amd64/wintun.dll')
        license_text = archive.read('wintun/LICENSE.txt')
    check_pe(dll, 'wintun.dll', dll=True)
    return {'wintun.dll': dll, 'WINTUN-LICENSE.txt': license_text}


def payload(exe, wintun_zip):
    # Never copy a build directory or a pairing directory into a distributable.
    files = {'xingxun-lan.exe': exe.read_bytes()}
    check_pe(files['xingxun-lan.exe'], exe)
    if {p.name for p in SCRIPTS.iterdir()} != set(SCRIPT_NAMES):
        raise ValueError(f'Missing or unexpected Windows kit files in {SCRIPTS}')
    for name in SCRIPT_NAMES:
        path = SCRIPTS / name
        if path.is_symlink() or not path.is_file():
            raise ValueError(f'Expected a regular Windows kit file: {path}')
        text = path.read_text(encoding='utf-8-sig')
        if not text.strip() or '\0' in text:
            raise ValueError(f'Invalid Windows kit text: {path}')
        encoding = 'utf-8' if name.endswith('.cmd') else 'utf-8-sig'
        files[name] = text.replace('\n', '\r\n').encode(encoding)
    files.update(wintun_files(wintun_zip))
    files['SHA256SUMS'] = ''.join(
        f'{hashlib.sha256(files[name]).hexdigest()}  {name}\r\n'
        for name in sorted(files)
    ).encode('ascii')
    return files


def package(exe, wintun_zip, output, archive):
    targets = [output]
    if archive is not None:
        checksum = archive.with_name(archive.name + '.sha256')
        if output.resolve() in archive.resolve().parents or output == archive:
            raise ValueError('Place the ZIP outside the LAN kit directory')
        targets.extend([archive, checksum])
    for target in targets:
        if target.exists() or target.is_symlink():
            raise FileExistsError(f'Refusing to reuse existing output: {target}')

    files = payload(exe, wintun_zip)
    output.mkdir(parents=True)
    for name, data in files.items():
        with (output / name).open('xb') as fp:
            fp.write(data)
    print(f'LAN kit: {output}')
    if archive is not None:
        archive.parent.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(archive, 'x') as bundle:
            for name, data in sorted(files.items()):
                # A fixed timestamp keeps the archive reproducible across builds.
                member = zipfile.ZipInfo('lan/' + name, (1980, 1, 1, 0, 0, 0))
                member.create_system = 0
                bundle.writestr(member, data, compress_type=zipfile.ZIP_DEFLATED)
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        with checksum.open('x', encoding='utf-8', newline='\n') as fp:
            fp.write(f'{digest}  {archive.name}\n')
        print(f'ZIP: {archive}\nSHA-256: {digest}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--exe', type=Path,
                        default=LAN / 'target/release/xingxun-lan.exe')
    parser.add_argument('--wintun-zip', type=Path,
                        help='Local Wintun 0.14.1 ZIP (default: download from wintun.net)')
    parser.add_argument('--output', type=Path,
                        default=LAN.parent / 'dist/windows-lan/lan',
                        help='New directory for the assembled kit')
    parser.add_argument('--zip', type=Path, help='Also create this new standalone ZIP')
    args = parser.parse_args()
    try:
        package(args.exe, args.wintun_zip, args.output, args.zip)
    except (OSError, ValueError, zipfile.BadZipFile) as exc:
        parser.error(str(exc))


if __name__ == '__main__':
    main()
