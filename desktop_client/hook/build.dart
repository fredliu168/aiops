import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

Future<void> main(List<String> args) => build(args, (input, output) async {
  if (!input.config.buildCodeAssets) return;
  final config = input.config.code;
  final os = config.targetOS;
  final triple = switch (os) {
    OS.macOS => 'apple-darwin',
    OS.windows => 'pc-windows-msvc',
    OS.linux => 'unknown-linux-gnu',
    _ => throw UnsupportedError('Unsupported desktop OS: $os'),
  };
  final arch = switch (config.targetArchitecture) {
    Architecture.arm64 => 'aarch64',
    Architecture.x64 => 'x86_64',
    _ => throw UnsupportedError(
      'Unsupported architecture: ${config.targetArchitecture}',
    ),
  };
  final target = '$arch-$triple';
  final source = input.packageRoot.resolve('rdp/');
  for (final path in ['Cargo.toml', 'Cargo.lock', 'src/lib.rs']) {
    output.dependencies.add(source.resolve(path));
  }
  Future<void> compile(bool align) async {
    Map<String, String>? environment;
    if (os == OS.macOS) {
      final sdk = await Process.run('xcrun', [
        '--sdk',
        'macosx',
        '--show-sdk-path',
      ]);
      if (sdk.exitCode != 0) {
        throw StateError('Cannot locate macOS SDK: ${sdk.stderr}');
      }
      final sdkPath = (sdk.stdout as String).trim();
      final targetKey = target.replaceAll('-', '_');
      environment = {
        'SDKROOT': sdkPath,
        'CFLAGS_$targetKey': '-isysroot $sdkPath',
        'CXXFLAGS_$targetKey': '-isysroot $sdkPath',
      };
    }
    final result = await Process.run(
      'cargo',
      [
        'build',
        '--release',
        if (align) ...['--features', 'align-linkedit'],
        '--locked',
        '--target',
        target,
        '--target-dir',
        'target',
      ],
      workingDirectory: source.toFilePath(),
      environment: environment,
    );
    if (result.exitCode != 0) {
      throw StateError('IronRDP build failed: ${result.stderr}');
    }
  }

  final library = os.dylibFileName('xingxun_rdp');
  final file = input.outputDirectory.resolve(library);
  final binary = File.fromUri(
    source.resolve('target/$target/release/$library'),
  );
  // dyld requires 8-byte alignment of LC_SYMTAB.stroff on recent macOS.
  Future<bool> aligned() async {
    final info = await Process.run('xcrun', ['otool', '-l', binary.path]);
    final match = RegExp(r'\bstroff\s+(\d+)').firstMatch(info.stdout as String);
    if (match == null) {
      throw StateError('Cannot inspect Mach-O symbols: ${info.stderr}');
    }
    return int.parse(match[1]!) % 8 == 0;
  }

  await compile(os == OS.macOS);
  if (os == OS.macOS && !await aligned()) {
    await compile(false);
    if (!await aligned()) throw StateError('Unaligned Mach-O symbol table');
  }
  await binary.copy(file.toFilePath());
  output.assets.code.add(
    CodeAsset(
      package: input.packageName,
      name: 'rdp_client.dart',
      linkMode: DynamicLoadingBundled(),
      file: file,
    ),
  );
});
