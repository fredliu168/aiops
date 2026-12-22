"""Exercise the actual x64 ZIP in a disposable Windows GitHub Actions VM."""
import hmac
import json
import os
import socket
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path


def run(*args, stdin=b'', cwd=None):
    result = subprocess.run(args, cwd=cwd, input=stdin, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=55)
    if result.returncode:
        # These invocations never request or print the control key.
        sys.stdout.buffer.write(result.stdout)
        detail = result.stdout.decode('utf-8', 'replace').strip()[-700:]
        raise RuntimeError(f'{args[0]} failed ({result.returncode}) {" ".join(detail.splitlines())}')


def powershell(code):
    run('powershell.exe', '-NoProfile', '-NonInteractive', '-Command',
        "$ErrorActionPreference = 'Stop'\n" + code + '\nexit 0')


def panel(config, cmd):
    key = bytes(config['panel'])
    command = bytes([cmd])
    with socket.create_connection(('127.0.0.1', 27967), timeout=5) as sock:
        with sock.makefile('rb') as reader:
            nonce = reader.read(32)
            sock.sendall(command + hmac.digest(
                key, b'XLAN/1 request' + nonce + command, 'sha256'))
            tag, body = reader.read(32), reader.read(4096)
    expected = hmac.digest(
        key, b'XLAN/1 response' + nonce + command + body, 'sha256')
    if not hmac.compare_digest(tag, expected):
        raise RuntimeError('Invalid panel response')
    status = json.loads(body)
    if any(status[name] != config[name] for name in ('local', 'peer')):
        raise RuntimeError('Unexpected node identity')
    return status


def verify(root):
    kit = root / 'lan'
    exe = kit / 'xingxun-lan.exe'
    pair = root / 'pair'
    powershell(r"""
        if (Get-Service XingxunLAN -ErrorAction SilentlyContinue) { throw 'Service exists' }
        if (Test-Path "$env:ProgramFiles\Xingxun LAN") { throw 'Install directory exists' }
        if (Get-NetAdapter -Name 'Xingxun LAN' -ErrorAction SilentlyContinue) { throw 'Adapter exists' }
    """)
    run(exe, 'init', '127.0.0.1:27966', pair)
    node = pair / 'a.json'
    config = json.loads(node.read_bytes())
    run('powershell.exe', '-NoProfile', '-File', kit / 'Manage.ps1',
        '-Action', 'Install', '-Config', node)
    try:
        powershell(r"""
            $service = Get-Service XingxunLAN
            if ($service.Status -ne 'Running' -or $service.StartType -ne 'Automatic') { throw 'Service' }
            $acl = Get-Acl "$env:ProgramFiles\Xingxun LAN\node.json"
            $rules = $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
            foreach ($entry in $rules) {
                if ($entry.IdentityReference.Value -notin @('S-1-5-18','S-1-5-32-544')) { throw 'ACL' }
            }
            $ip = Get-NetIPAddress -InterfaceAlias 'Xingxun LAN' -AddressFamily IPv4
            if ($ip.IPAddress -ne '10.231.247.1' -or $ip.PrefixLength -ne 30) { throw 'Address' }
            $routes = (Get-NetRoute -InterfaceAlias 'Xingxun LAN').DestinationPrefix
            if ($routes -notcontains '10.231.247.0/30' -or $routes -contains '0.0.0.0/0' -or
                $routes -contains '::/0') { throw 'Route' }
        """)
        if panel(config, 2)['path'] != 'paused' or not panel(config, 4)['relay_only']:
            raise RuntimeError('Could not pause or select relay')
        run('cmd.exe', '/d', '/c', 'Stop.cmd', cwd=kit, stdin=b'\r\n')
        powershell("if ((Get-Service XingxunLAN).Status -ne 'Stopped') { throw 'Stop' }")
        run('cmd.exe', '/d', '/c', 'Start.cmd', cwd=kit, stdin=b'\r\n')
        if panel(config, 0)['relay_only']:
            raise RuntimeError('Restart did not restore automatic mode')
    finally:
        run('cmd.exe', '/d', '/c', 'Uninstall.cmd', cwd=kit, stdin=b'YES\r\n\r\n')
    powershell(r"""
        if (Get-Service XingxunLAN -ErrorAction SilentlyContinue) { throw 'Service still installed' }
        if (Test-Path "$env:ProgramFiles\Xingxun LAN") { throw 'Installation not removed' }
    """)
    if json.loads(node.read_bytes()) != config:
        raise RuntimeError('Uninstall changed the original config')


if __name__ == '__main__':
    if (sys.platform != 'win32' or os.environ.get('GITHUB_ACTIONS') != 'true'
            or os.environ.get('RUNNER_ENVIRONMENT') != 'github-hosted'):
        sys.exit('Only run on a disposable GitHub-hosted Windows runner')
    try:
        with tempfile.TemporaryDirectory(prefix='LAN test ') as directory:
            archive = Path(__file__).resolve().parents[2] / 'dist/xingxun-lan-windows-x64.zip'
            with zipfile.ZipFile(archive) as bundle:
                bundle.extractall(directory)
            verify(Path(directory))
    except Exception as exc:
        print(f'::error title=Windows LAN service::{exc}')
        raise
