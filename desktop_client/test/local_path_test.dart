import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  test('目录选择器返回的 Uri 都能转成本地路径', () {
    // 标准 file:// URI。
    expect(
      localPathFrom(Uri.parse('file:///Users/me/Downloads/%E6%B5%8B%E8%AF%95')),
      '/Users/me/Downloads/测试',
    );
    // 没有 scheme 的普通路径（某些版本/平台会这样返回）。
    expect(localPathFrom(Uri.parse('/Users/me/Desktop')), '/Users/me/Desktop');
    // 其它 scheme 原样返回，交给调用方报错。
    expect(
      localPathFrom(Uri.parse('content://tree/primary')),
      'content://tree/primary',
    );
  });
}
