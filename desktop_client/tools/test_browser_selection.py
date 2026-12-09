"""Exercise the production WebKit selection bridge with an isolated pasteboard."""
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / 'macos/Runner/MainFlutterWindow.swift').read_text()
handler = source[source.index('final class BrowserHoverHandler:'):]
script = 'let hoverScript = """' + source.split('let hoverScript = """', 1)[1].split('"""', 1)[0] + '"""'
probe = (root / 'test/support/browser_selection_probe.swift').read_text()
probe = probe.replace('// INJECT_HANDLER', handler).replace('// INJECT_SCRIPT', script)
with tempfile.TemporaryDirectory(prefix='browser-selection-') as directory:
    swift = Path(directory) / 'probe.swift'
    executable = Path(directory) / 'probe'
    swift.write_text(probe)
    env = {**os.environ, 'DEVELOPER_DIR': '/Applications/Xcode.app/Contents/Developer'}
    subprocess.run(['xcrun', 'swiftc', str(swift), '-o', str(executable)], env=env, check=True)
    subprocess.run([str(executable)], env=env, check=True, timeout=25)
