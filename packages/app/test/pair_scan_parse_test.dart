// 1.3.7 配对扫码 payload 解析：
// - v1 旧局域网码 → http / lan
// - v2 远程码 → scheme 由 payload 决定，transport=remote
// - v2 虚拟网码（lan=1）→ 按局域网语义：http / lan（App 侧不要求「远程连接」开关、
//   可推流预览）
import 'package:flutter_test/flutter_test.dart';
import 'package:lens_mate/features/pair/pair_screen.dart';

void main() {
  test('v1 旧局域网码 → http/lan', () {
    final info = parsePairScanPayload(
      'lensmate://pair?v=1&host=192.168.1.5&port=8791&code=ABCD1234',
    );
    expect(info, isNotNull);
    expect(info!.version, 1);
    expect(info.host, '192.168.1.5');
    expect(info.port, 8791);
    expect(info.code, 'ABCD1234');
    expect(info.scheme, 'http');
    expect(info.transport, 'lan');
    expect(info.virtualLan, isFalse);
  });

  test('v2 远程码 → remote（http/https 按 payload）', () {
    final https = parsePairScanPayload(
      'lensmate://pair?v=2&scheme=https&host=lens.example.com&port=443&code=ABCD1234',
    )!;
    expect(https.version, 2);
    expect(https.scheme, 'https');
    expect(https.transport, 'remote');
    expect(https.virtualLan, isFalse);

    final http = parsePairScanPayload(
      'lensmate://pair?v=2&scheme=http&host=2408%3A8207%3A%3A1&port=8792&code=C',
    )!;
    expect(http.scheme, 'http');
    expect(http.transport, 'remote');
    expect(http.virtualLan, isFalse);
    expect(http.host, '2408:8207::1');
    expect(http.port, 8792);
  });

  test('v2 虚拟网码（lan=1）→ 按局域网语义 http/lan，不要求远程开关', () {
    final info = parsePairScanPayload(
      'lensmate://pair?v=2&scheme=http&host=10.144.144.10&port=8791&code=ABCD1234&lan=1',
    )!;
    expect(info.version, 2);
    expect(info.host, '10.144.144.10');
    expect(info.port, 8791);
    expect(info.code, 'ABCD1234');
    expect(info.scheme, 'http');
    expect(info.transport, 'lan');
    expect(info.virtualLan, isTrue);
  });

  test('v3 未来格式保留 version 供上层报「版本过新」', () {
    final info = parsePairScanPayload(
      'lensmate://pair?v=3&scheme=https&host=h&port=443&code=C',
    )!;
    expect(info.version, 3);
  });

  test('非 lensmate://pair payload / 缺字段 → null 或空字段', () {
    expect(parsePairScanPayload('https://example.com'), isNull);
    expect(parsePairScanPayload('lensmate://other?v=1&host=h'), isNull);
    final empty = parsePairScanPayload('lensmate://pair?v=1');
    expect(empty, isNotNull);
    expect(empty!.host, isNull);
    expect(empty.code, isNull);
  });
}
