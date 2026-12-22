import hashlib
import importlib.util
import io
import struct
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch


spec = importlib.util.spec_from_file_location(
    'package_windows', Path(__file__).resolve().parents[1] / 'tools/package_windows.py')
kit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(kit)


def pe(machine=0x8664, *, dll=False):
    data = bytearray(512)
    data[:2] = b'MZ'
    struct.pack_into('<I', data, 0x3c, 128)
    struct.pack_into('<4sH', data, 128, b'PE\0\0', machine)
    struct.pack_into('<HHH', data, 148, 240, 0x2022 if dll else 0x22, 0x20b)
    return bytes(data)


class WindowsKitTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.out = root / 'folder' / 'lan'
        self.zip = root / 'archives' / 'node.zip'
        self.exe = root / 'client.exe'
        self.exe.write_bytes(pe())
        (root / 'node.json').write_bytes(b'must not be distributed')
        self.scripts = root / 'scripts'
        self.scripts.mkdir()
        for name in kit.SCRIPT_NAMES:
            (self.scripts / name).write_bytes('line1\n第二行\r\n'.encode())
        self.driver = root / 'wintun.zip'
        with zipfile.ZipFile(self.driver, 'w') as z:
            z.writestr('wintun/bin/amd64/wintun.dll', pe(dll=True))
            z.writestr('wintun/bin/x86/wintun.dll', pe(0x14c, dll=True))
            z.writestr('wintun/LICENSE.txt', b'original license\n')
        for key, value in [('SCRIPTS', self.scripts),
                           ('WINTUN_SHA256', hashlib.sha256(self.driver.read_bytes()).hexdigest())]:
            mocked = patch.object(kit, key, value)
            mocked.start()
            self.addCleanup(mocked.stop)

    def test_kit_archive_and_checksums(self):
        kit.package(self.exe, self.driver, self.out, self.zip)
        expected = set(kit.SCRIPT_NAMES) | {
            'wintun.dll', 'xingxun-lan.exe', 'WINTUN-LICENSE.txt'}
        files = {p.name: p.read_bytes() for p in self.out.iterdir()}
        self.assertEqual(set(files), expected | {'SHA256SUMS'})
        self.assertEqual(files['wintun.dll'], pe(dll=True))
        self.assertEqual(files['WINTUN-LICENSE.txt'], b'original license\n')
        self.assertEqual(files['xingxun-lan.exe'], pe())
        for name in kit.SCRIPT_NAMES:
            encoding = 'utf-8' if name.endswith('.cmd') else 'utf-8-sig'
            self.assertEqual(files[name], 'line1\r\n第二行\r\n'.encode(encoding))
        sums = ''.join(f'{hashlib.sha256(files[n]).hexdigest()}  {n}\r\n'
                       for n in sorted(expected))
        self.assertEqual(files['SHA256SUMS'], sums.encode('ascii'))
        with zipfile.ZipFile(self.zip) as z:
            self.assertEqual({n: z.read(n) for n in z.namelist()},
                             {'lan/' + n: data for n, data in files.items()})
        digest = hashlib.sha256(self.zip.read_bytes()).hexdigest()
        self.assertEqual(self.zip.with_suffix('.zip.sha256').read_text(),
                         digest + '  node.zip\n')

    def test_download_and_offline_payload_match(self):
        with patch.object(kit.urllib.request, 'urlopen',
                          return_value=io.BytesIO(self.driver.read_bytes())) as get:
            kit.package(self.exe, None, self.out, None)
            get.assert_called_once_with(kit.WINTUN_URL, timeout=60)
        self.assertEqual(kit.payload(self.exe, self.driver),
                         {p.name: p.read_bytes() for p in self.out.iterdir()})

    def test_rejects_modified_archive_and_non_x64_executables(self):
        for data in [b'invalid', pe(0x14c), pe(0xaa64), pe(dll=True), pe()[:200]]:
            self.exe.write_bytes(data)
            with self.assertRaisesRegex(ValueError, 'x64'):
                kit.package(self.exe, self.driver, self.out, None)
            self.assertFalse(self.out.exists())
        self.exe.write_bytes(pe())
        self.driver.write_bytes(b'not a Wintun ZIP')
        with self.assertRaisesRegex(ValueError, 'SHA-256'):
            kit.package(self.exe, self.driver, self.out, None)
        self.assertFalse(self.out.exists())

    def test_rejects_extra_sources_and_existing_destinations(self):
        secret = self.scripts / 'relay.json'
        secret.write_bytes(b'never package')
        with self.assertRaisesRegex(ValueError, 'unexpected'):
            kit.package(self.exe, self.driver, self.out, self.zip)
        self.assertFalse(self.out.exists())
        secret.unlink()
        with self.assertRaisesRegex(ValueError, 'outside'):
            kit.package(self.exe, self.driver, self.out, self.out / 'inside.zip')
        self.zip.parent.mkdir()
        self.zip.write_bytes(b'previous build')
        with self.assertRaises(FileExistsError):
            kit.package(self.exe, self.driver, self.out, self.zip)
        self.assertFalse(self.out.exists())
        self.assertEqual(self.zip.read_bytes(), b'previous build')
        self.out.mkdir(parents=True)
        (self.out / 'a.json').write_bytes(b'untouched')
        with self.assertRaises(FileExistsError):
            kit.package(self.exe, self.driver, self.out, None)
        self.assertEqual((self.out / 'a.json').read_bytes(), b'untouched')


if __name__ == '__main__':
    unittest.main()
