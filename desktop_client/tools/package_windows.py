#!/usr/bin/env python3
"""Bundle the complete Windows Release directory, including DLLs and assets."""
import argparse
import hashlib
import pathlib
import struct
import tempfile
import zipfile


def main():
    client = pathlib.Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=pathlib.Path,
                        default=client / 'build/windows/x64/runner/Release')
    parser.add_argument('--output', type=pathlib.Path,
                        default=client.parent / 'dist/xingxun-desktop-windows-x64.zip')
    parser.add_argument('--lan-dir', type=pathlib.Path,
                        help='Separate clean output from lan/tools/package_windows.py')
    args = parser.parse_args()
    app, output = args.app.resolve(), args.output.resolve()
    if (app / 'lan').exists():
        raise SystemExit('Keep LAN files outside the Release tree and pass --lan-dir')
    lan_files = []
    if args.lan_dir:
        expected = {'xingxun-lan.exe', 'wintun.dll', 'WINTUN-LICENSE.txt', 'SHA256SUMS',
                    'Install.cmd', 'Start.cmd', 'Stop.cmd', 'PanelKey.cmd', 'Uninstall.cmd',
                    'Manage.ps1', 'README.txt'}
        lan_files = sorted(args.lan_dir.iterdir())
        if {f.name for f in lan_files} != expected or any(
                f.is_symlink() or not f.is_file() or not f.stat().st_size for f in lan_files):
            raise SystemExit('Incomplete or unexpected LAN files, refusing to package')
        sums = (args.lan_dir / 'SHA256SUMS').read_text(encoding='ascii').splitlines()
        for f in lan_files:
            if f.name != 'SHA256SUMS' and f'{hashlib.sha256(f.read_bytes()).hexdigest()}  {f.name}' not in sums:
                raise SystemExit(f'Invalid LAN checksum: {f.name}')
    for relative in ['xingxun_desktop.exe', 'flutter_windows.dll', 'data/icudtl.dat',
                     'flutter_inappwebview_windows_plugin.dll', 'WebView2Loader.dll',
                     'data/flutter_assets/assets/neopanic-wallpaper.svg',
                     'data/flutter_assets/assets/golden-gate-photo.png',
                     'data/flutter_assets/assets/macos-icons/browser.png',
                     'data/flutter_assets/assets/macos-icons/system.png',
                     'data/flutter_assets/assets/macos-icons/files.png',
                     'data/flutter_assets/assets/macos-icons/folder.png',
                     'data/flutter_assets/assets/macos-icons/servers.png',
                     'data/flutter_assets/assets/macos-icons/file.png',
                     'msvcp140.dll', 'vcruntime140.dll']:
        component = app / relative
        if not component.is_file() or not component.stat().st_size:
            raise SystemExit(f'Missing runtime component: {relative}')
    # Validate the actual executable, not just the source encoding. This guards
    # the native title against locale-dependent MSVC builds before publishing.
    title_utf16 = '星巡 AI 智能运维'.encode('utf-16-le')
    if title_utf16 not in (app / 'xingxun_desktop.exe').read_bytes():
        raise SystemExit('Native window title is not valid UTF-16; check the runner /utf-8 setting')
    for path in [*app.rglob('*'), *lan_files]:
        if path.is_file() and path.suffix.lower() in {'.exe', '.dll'}:
            with path.open('rb') as stream:
                if stream.read(2) != b'MZ':
                    raise SystemExit(f'Invalid PE executable: {path}')
                stream.seek(0x3c)
                pe_offset = struct.unpack('<I', stream.read(4))[0]
                stream.seek(pe_offset)
                if stream.read(4) != b'PE\0\0' or struct.unpack('<H', stream.read(2))[0] != 0x8664:
                    raise SystemExit(f'Expected Windows x64 executable: {path}')
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent, prefix='windows-package-') as temporary:
        archive = pathlib.Path(temporary) / output.name
        with zipfile.ZipFile(archive, 'w', zipfile.ZIP_DEFLATED) as bundle:
            for path in sorted(app.rglob('*')):
                if path.is_file():
                    bundle.write(path, 'xingxun-desktop/' + path.relative_to(app).as_posix())
            for path in lan_files:
                bundle.write(path, 'xingxun-desktop/lan/' + path.name)
            lan_note = ('需要异地组网时，请先阅读 lan/README.txt。使用普通 HTTPS 或 SSH 连接无需安装网卡。\n\n'
                        if lan_files else '')
            bundle.writestr('xingxun-desktop/安装说明.txt',
                            '请完整解压后运行 xingxun_desktop.exe。\n'
                            '请保留同目录的 DLL 和 data 文件夹，不要仅复制 EXE。\n\n'
                            + lan_note + '内置浏览器需要 Microsoft Edge WebView2 Runtime。\n'
                            '如果提示缺少运行时，请从微软官网下载 Evergreen 安装程序，'
                            '安装后重新打开内置浏览器。其他功能可照常使用。\n'
                            'https://developer.microsoft.com/microsoft-edge/webview2/#download-section\n')
        with zipfile.ZipFile(archive) as bundle:
            if bundle.testzip() is not None:
                raise SystemExit('ZIP integrity check failed')
        archive.replace(output)
    digest = hashlib.sha256(output.read_bytes()).hexdigest()
    output.with_suffix('.zip.sha256').write_text(f'{digest}  {output.name}\n')
    print(f'Package: {output}\nSHA-256: {digest}')


if __name__ == '__main__':
    main()
