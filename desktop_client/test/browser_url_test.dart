import 'package:flutter_test/flutter_test.dart';
import 'package:xingxun_desktop/main.dart';

void main() {
  test('网页标题优先，空标题回退域名', () {
    expect(browserPageTitle('文档中心', 'https://example.com/docs'), '文档中心');
    expect(browserPageTitle(' ', 'https://example.com/docs'), 'example.com');
    expect(browserPageTitle('', ''), '浏览器');
  });
  test('地址栏输入整理成 URL', () {
    // 自带协议原样保留。
    expect(
      browserUrlFrom('https://example.com/a?b=1'),
      'https://example.com/a?b=1',
    );
    expect(browserUrlFrom('http://10.0.0.3:9000/'), 'http://10.0.0.3:9000/');

    // 裸域名补 https。
    expect(browserUrlFrom('github.com'), 'https://github.com');
    expect(
      browserUrlFrom('news.ycombinator.com/newest'),
      'https://news.ycombinator.com/newest',
    );

    // 本机/内网补 http。
    expect(browserUrlFrom('localhost:8080'), 'http://localhost:8080');
    expect(browserUrlFrom('grafana:3000/d'), 'http://grafana:3000/d');
    expect(browserUrlFrom('[::1]:8080'), 'http://[::1]:8080');
    expect(browserUrlFrom('192.168.50.153'), 'http://192.168.50.153');
    expect(browserUrlFrom('nas.local'), 'http://nas.local');

    // 其它当搜索词。
    expect(
      browserUrlFrom('flutter 桌面开发'),
      'https://www.bing.com/search?q=flutter%20%E6%A1%8C%E9%9D%A2%E5%BC%80%E5%8F%91',
    );
    expect(browserUrlFrom('   '), '');
    // 前后空格被去掉。
    expect(browserUrlFrom('  github.com  '), 'https://github.com');
  });

  test('标题取主机名和路径', () {
    expect(
      browserTitleFrom('https://github.com/explore'),
      'github.com/explore',
    );
    expect(browserTitleFrom('http://localhost:8080/'), 'localhost:8080');
    expect(browserTitleFrom('not a url'), 'not a url');
  });
}
