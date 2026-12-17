import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xingxun_desktop/main.dart';

Future<void> _launch(WidgetTester tester, {double width = 1200}) async {
  tester.view.physicalSize = Size(width, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  SharedPreferences.setMockInitialValues({'ui.desktop': true});
  await tester.pumpWidget(const XingxunDesktopApp());
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Dock 右键只隐藏或退出选中的播放器，隐藏后可从原图标恢复', (tester) async {
    await _launch(tester, width: 540);
    final events = <String>[];
    final other = registerMediaPlayer(
      '演示.mp4',
      onHide: () => fail('不应隐藏同名播放器'),
      onRestore: () => fail('不应恢复同名播放器'),
      onClose: () => fail('不应关闭同名播放器'),
    );
    addTearDown(other.dispose);
    late final MediaPlayerDockEntry player;
    player = registerMediaPlayer(
      '演示.mp4',
      onHide: () => events.add('hide'),
      onRestore: () => events.add('restore'),
      onClose: () {
        events.add('quit');
        player.dispose();
      },
    );
    addTearDown(player.dispose);
    await tester.pumpAndSettle();
    final icon = find.byKey(ObjectKey(player));
    Future<void> select(String action) async {
      await tester.tap(
        icon,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(action).hitTestable());
      await tester.pumpAndSettle();
    }

    await select('隐藏');
    expect(events, ['hide']);
    expect(icon.hitTestable(), findsOneWidget);
    await tester.tap(icon);
    await tester.pumpAndSettle();
    await select('退出');
    expect(events, ['hide', 'restore', 'quit']);
    expect(icon, findsNothing);
    expect(find.byKey(ObjectKey(other)), findsOneWidget);
    other.dispose();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('窄屏 Dock 和窗口菜单可以恢复同一播放器，播放结束时移除入口', (tester) async {
    await _launch(tester, width: 540);
    var restores = 0;
    final player = registerMediaPlayer(
      '演示.MP4',
      onHide: () {},
      onRestore: () => restores++,
      onClose: () => fail('已经关闭的播放器不应重复关闭'),
    );
    addTearDown(player.dispose);
    await tester.pumpAndSettle();
    final icon = find.byTooltip('演示.MP4');
    expect(icon.hitTestable(), findsOneWidget);
    expect(
      find.image(const AssetImage('assets/macos-icons/video.png')),
      findsOneWidget,
    );
    await tester.tap(icon);
    await tester.pumpAndSettle();
    expect(restores, 1);
    await tester.tap(find.byTooltip('窗口'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('演示.MP4'));
    await tester.pumpAndSettle();
    expect(restores, 2);
    player.dispose();
    await tester.pumpAndSettle();
    expect(icon, findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('同名窗口独立恢复和关闭，退出时只关闭剩余播放器', (tester) async {
    await _launch(tester);
    final events = <String>[];
    final players = [
      for (var i = 0; i < 2; i++)
        registerMediaPlayer(
          'music.m4a',
          onHide: () {},
          onRestore: () => events.add('restore$i'),
          onClose: () => events.add('close$i'),
        ),
    ];
    await tester.pumpAndSettle();
    for (final player in players) {
      expect(
        find.descendant(
          of: find.byKey(ObjectKey(player)),
          matching: find.image(
            const AssetImage('assets/macos-icons/audio.png'),
          ),
        ),
        findsOneWidget,
      );
    }
    await tester.tap(find.byKey(ObjectKey(players[0])));
    players[0].dispose();
    await tester.pumpAndSettle();
    expect(find.byTooltip('music.m4a'), findsOneWidget);
    await tester.tap(find.byKey(ObjectKey(players[1])));
    await tester.pumpWidget(const SizedBox());
    players[1].dispose();
    expect(events, ['restore0', 'restore1', 'close1']);
  });

  testWidgets('切换布局保留已打开播放器，返回桌面后可以恢复', (tester) async {
    await _launch(tester);
    var restored = false;
    final player = registerMediaPlayer(
      '剪辑.mov',
      onHide: () {},
      onRestore: () => restored = true,
      onClose: () => fail('切换布局不应关闭播放器'),
    );
    addTearDown(player.dispose);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('桌面与外观'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('settings-general')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('现有样式'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('剪辑.mov'), findsNothing);
    await tester.tap(find.text('桌面样式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('剪辑.mov'));
    expect(restored, isTrue);
    player.dispose();
    await tester.pumpWidget(const SizedBox());
  });
}
