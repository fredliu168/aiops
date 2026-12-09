#!/usr/bin/env python3
"""Package an existing Release app without losing framework links or modes."""
import argparse
import hashlib
import os
import pathlib
import plistlib
import subprocess
import tempfile


def run(*args):
    subprocess.run(args, check=True)


def verify(app):
    with (app / 'Contents/Info.plist').open('rb') as stream:
        info = plistlib.load(stream)
    executable = app / 'Contents/MacOS' / info['CFBundleExecutable']
    if not executable.is_file() or not os.access(executable, os.X_OK):
        raise SystemExit('App executable is missing or has lost execute permission')
    run('codesign', '--verify', '--deep', '--strict', '--verbose=2', str(app))
    for path in app.rglob('*'):
        if path.is_symlink() and not path.exists():
            raise SystemExit(f'Broken bundle symlink: {path}')
        if not path.is_file() or path.is_symlink():
            continue
        kind = subprocess.check_output(['file', '-b', str(path)], text=True)
        if 'Mach-O' in kind:
            architectures = subprocess.check_output(['lipo', '-archs', str(path)], text=True).split()
            if not {'arm64', 'x86_64'}.issubset(architectures):
                raise SystemExit(f'Non-universal library: {path}: {architectures}')


def main():
    client = pathlib.Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=pathlib.Path,
                        default=client / 'build/macos/Build/Products/Release/xingxun_desktop.app')
    parser.add_argument('--output', type=pathlib.Path,
                        default=client.parent / 'dist/xingxun-desktop-macos-universal.dmg')
    args = parser.parse_args()
    app, output = args.app.resolve(), args.output.resolve()
    verify(app)
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='xingxun-package-') as temporary:
        root = pathlib.Path(temporary)
        contents = root / 'contents'
        contents.mkdir()
        staged = contents / app.name
        run('ditto', str(app), str(staged))
        verify(staged)
        (contents / 'Applications').symlink_to('/Applications')
        (contents / '安装说明.txt').write_text(
            '将 xingxun_desktop.app 拖入 Applications 后启动。\n'
            '本包包含 Intel 与 Apple Silicon 架构。\n'
            '当前构建尚未经过 Developer ID 签名及 Apple 公证。\n'
            '如系统提示无法验证开发者，请先核对安装包来源和 SHA-256，'
            '再按 Apple 官方说明处理该应用的安全提示。\n'
            'https://support.apple.com/102445\n', encoding='utf-8')
        image = root / 'application.dmg'
        run('hdiutil', 'create', '-quiet', '-fs', 'HFS+', '-format', 'UDZO',
            '-volname', '星巡 AI 智能运维', '-srcfolder', str(contents), str(image))
        run('hdiutil', 'verify', str(image))
        os.replace(image, output)
    digest = hashlib.sha256(output.read_bytes()).hexdigest()
    output.with_suffix('.dmg.sha256').write_text(f'{digest}  {output.name}\n')
    print(f'Package: {output}\nSHA-256: {digest}')


if __name__ == '__main__':
    main()
