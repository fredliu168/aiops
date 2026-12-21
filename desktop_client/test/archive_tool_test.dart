import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/archive_tool.dart';

/// 取出 startCommand 里 heredoc 之后真正执行的 python3 调用行。
String _invocation(String command) =>
    command.split('XINGXUN_EXTRACT_SCRIPT_EOF').last.trim();

void main() {
  test('识别支持的压缩包后缀', () {
    for (final name in [
      'backup.zip',
      'backup.tar',
      'backup.tar.gz',
      'backup.tgz',
      'backup.tar.bz2',
      'backup.tbz2',
      'backup.tar.xz',
      'backup.txz',
      'log.gz',
      'LOG.ZIP',
      'dir/nested/app.tar.gz',
    ]) {
      expect(isArchiveName(name), isTrue, reason: name);
    }
    for (final name in [
      'notes.txt',
      'archive.tar.gz.bak',
      'no-extension',
      '.zip',
      'photo.png',
    ]) {
      expect(isArchiveName(name), isFalse, reason: name);
    }
  });

  test('按后缀推断默认解压目录', () {
    expect(defaultExtractTarget('/data/backup.tar.gz'), '/data/backup');
    expect(defaultExtractTarget('/data/logs/app.zip'), '/data/logs/app');
    expect(defaultExtractTarget('/data/a.b/c.tgz'), '/data/a.b/c');
    expect(defaultExtractTarget('/data/readme.gz'), '/data/readme');
    expect(defaultExtractTarget('/data/plain'), '/data/plain');
  });

  test('命令里的路径使用单引号转义', () {
    expect(shellQuote('/data/a b'), "'/data/a b'");
    expect(shellQuote("it's"), r"'it'\''s'");
  });

  test('启动命令写入脚本并在后台执行', () {
    final request = ExtractRequest(
      id: 'abc123',
      archivePath: '/data/backup.tar.gz',
      targetPath: '/data/backup',
      overwrite: true,
      maxBytes: 1024,
    );
    final command = request.startCommand;
    expect(command, contains("cat > '/tmp/.xingxun-extract-abc123.py'"));
    expect(command, contains('XINGXUN_EXTRACT_SCRIPT_EOF'));
    expect(command, contains("python3 -I '/tmp/.xingxun-extract-abc123.py'"));
    expect(command, contains("'/data/backup.tar.gz'"));
    expect(command, contains("'/data/backup'"));
    expect(_invocation(command), contains('--overwrite'));
    expect(_invocation(command), contains('--max-bytes=1024'));
    expect(
      command,
      contains("> '/tmp/.xingxun-extract-abc123.log' 2>&1 </dev/null &"),
    );
    expect(command.trimRight(), endsWith('echo started'));
    expect(request.pollCommand, contains("'/tmp/.xingxun-extract-abc123.log'"));
    expect(request.cleanupCommand, contains('rm -f'));
  });

  test('默认解压上限为 64 GiB，足以处理大型部署包', () {
    expect(extractMaxBytes, 64 * 1024 * 1024 * 1024);
    expect(extractScript, contains('DEFAULT_MAX_BYTES = 68719476736'));
  });

  test('不加覆盖标记时不带 --overwrite', () {
    final request = ExtractRequest(
      id: 'x1',
      archivePath: '/a.zip',
      targetPath: '/b',
    );
    // 只看 python3 调用那一行，脚本注释里也会出现 --overwrite 字样。
    final invocation = _invocation(request.startCommand);
    expect(invocation, isNot(contains('--overwrite')));
    expect(invocation, contains('--max-bytes=$extractMaxBytes'));
  });

  test('解析进度与结束标记', () {
    expect(parseExtractLog(''), isNull);
    expect(parseExtractLog('garbage\n'), isNull);

    final running = parseExtractLog(
      '@@XINGXUN-EXTRACT@@ {"phase":"running","files":3,"bytes":1024}\n',
    );
    expect(running, isNotNull);
    expect(running!.done, isFalse);
    expect(running.files, 3);
    expect(running.bytes, 1024);

    final done = parseExtractLog('''
@@XINGXUN-EXTRACT@@ {"phase":"running","files":3,"bytes":1024}
@@XINGXUN-EXTRACT-DONE@@ {"status":"ok","files":3,"bytes":4096,"skipped":1,"dirs":2,"target":"/data/backup"}
''');
    expect(done, isNotNull);
    expect(done!.done, isTrue);
    expect(done.ok, isTrue);
    expect(done.files, 3);
    expect(done.bytes, 4096);
    expect(done.skipped, 1);
    expect(done.dirs, 2);
    expect(done.target, '/data/backup');

    final failed = parseExtractLog(
      '@@XINGXUN-EXTRACT-DONE@@ {"status":"error","message":"目标文件已存在：a/b.txt"}\n',
    );
    expect(failed, isNotNull);
    expect(failed!.done, isTrue);
    expect(failed.ok, isFalse);
    expect(failed.message, contains('已存在'));

    // 非法 JSON 行被忽略，保留上一条有效结果。
    final mixed = parseExtractLog('''
@@XINGXUN-EXTRACT-DONE@@ not json
@@XINGXUN-EXTRACT@@ {"phase":"running","files":1,"bytes":2}
''');
    expect(mixed!.done, isFalse);
    expect(mixed.files, 1);
  });

  test('嵌入的解压脚本与 tools/extract_archive.py 保持一致', () {
    final source = File('tools/extract_archive.py');
    expect(source.existsSync(), isTrue, reason: '缺少 tools/extract_archive.py');
    expect(
      extractScript,
      source.readAsStringSync(),
      reason: '运行 tools/embed_extract_script.py 同步脚本内容',
    );
  });
}
