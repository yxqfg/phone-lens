// 1.3.7 远程连接隔离：PairedServer 的 scheme/transport 旧数据缺省回退、
// 同 host:port 的局域网/远程记录互不覆盖、远程开关默认关、limits 视频上限。
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:lens_mate/core/api.dart';

void main() {
  Future<LensStore> makeStore() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    return LensStore(await SharedPreferences.getInstance());
  }

  Map<String, dynamic> legacyJson() => {
        'id': 'rec1',
        'name': '192.168.1.20:8791',
        'host': '192.168.1.20',
        'port': 8791,
        'deviceId': 'dev',
        'deviceName': 'phone',
        'deviceModel': 'm',
        'token': 'tok',
      };

  test('旧记录（无 scheme/transport）反序列化回退 http/lan，baseUrl/wsBase 不变', () {
    final s = PairedServer.fromJson(legacyJson())!;
    expect(s.scheme, 'http');
    expect(s.transport, 'lan');
    expect(s.isRemote, isFalse);
    expect(s.baseUrl, 'http://192.168.1.20:8791');
    expect(s.wsBase, 'ws://192.168.1.20:8791');
  });

  test('https/remote 记录生成 wss 且可 round-trip', () {
    final s = PairedServer.fromJson({
      ...legacyJson(),
      'host': 'lens.example.com',
      'port': 443,
      'scheme': 'https',
      'transport': 'remote',
    })!;
    expect(s.scheme, 'https');
    expect(s.transport, 'remote');
    expect(s.isRemote, isTrue);
    expect(s.baseUrl, 'https://lens.example.com:443');
    expect(s.wsBase, 'wss://lens.example.com:443');
    final again = PairedServer.fromJson(s.toJson())!;
    expect(again.scheme, 'https');
    expect(again.transport, 'remote');
    expect(again.host, 'lens.example.com');
  });

  test('非法 scheme/transport 归一化为默认 http/lan', () {
    final s = PairedServer.fromJson({
      ...legacyJson(),
      'scheme': 'ftp',
      'transport': 'weird',
    })!;
    expect(s.scheme, 'http');
    expect(s.transport, 'lan');
  });

  test('同 host:port 的 LAN 与远程记录并存，同 transport/scheme 才互相替换', () async {
    final store = await makeStore();
    await store.addServer(PairedServer(
      id: 'a',
      name: 'lan',
      host: '10.0.0.5',
      port: 8791,
      deviceId: 'dev-lan',
      deviceName: 'p',
      deviceModel: 'm',
      token: 't1',
    ));
    await store.addServer(PairedServer(
      id: 'b',
      name: 'remote',
      host: '10.0.0.5',
      port: 8791,
      deviceId: 'dev-remote',
      deviceName: 'p',
      deviceModel: 'm',
      token: 't2',
      scheme: 'https',
      transport: 'remote',
    ));
    expect(store.servers().length, 2);
    // 再配一次同样的远程（换 token）→ 替换而不是新增
    await store.addServer(PairedServer(
      id: 'b2',
      name: 'remote',
      host: '10.0.0.5',
      port: 8791,
      deviceId: 'dev-remote',
      deviceName: 'p',
      deviceModel: 'm',
      token: 't2-new',
      scheme: 'https',
      transport: 'remote',
    ));
    expect(store.servers().length, 2);
    final rem = store.servers().firstWhere((s) => s.isRemote);
    expect(rem.token, 't2-new');
    expect(rem.id, isNotEmpty);
  });

  test('远程开关默认开启；remoteDeviceId 默认空', () async {
    final store = await makeStore();
    expect(store.remoteEnabled, isTrue);
    expect(store.remoteDeviceId, '');
    await store.setRemoteEnabled(false);
    expect(store.remoteEnabled, isFalse);
    await store.setRemoteEnabled(true);
    expect(store.remoteEnabled, isTrue);
    await store.setRemoteDeviceId('rid');
    expect(store.remoteDeviceId, 'rid');
  });

  test('limits：maxVideoUploadBytes 默认 100MB，saveLimits 可持久化视频上限', () async {
    final store = await makeStore();
    expect(store.maxVideoUploadBytes, 100 * 1024 * 1024);
    await store.saveLimits(1234, maxVideoUploadBytes: 5678);
    expect(store.maxUploadBytes, 1234);
    expect(store.maxVideoUploadBytes, 5678);
    // 旧调用签名仍兼容（不带视频上限时回退默认）
    await store.saveLimits(4321);
    expect(store.maxUploadBytes, 4321);
    expect(store.maxVideoUploadBytes, 100 * 1024 * 1024);
  });

  test('IPv6 字面量：存裸地址，URL authority 自动包方括号，fromJson 去括号', () {
    final s = PairedServer.fromJson({
      ...legacyJson(),
      'host': '[2408:8207::1]',
      'port': 8792,
      'scheme': 'https',
      'transport': 'remote',
    })!;
    expect(s.host, '2408:8207::1');
    expect(s.authority, '[2408:8207::1]');
    expect(s.baseUrl, 'https://[2408:8207::1]:8792');
    expect(s.wsBase, 'wss://[2408:8207::1]:8792');
    // 再序列化后 host 仍是裸地址
    final again = PairedServer.fromJson(s.toJson())!;
    expect(again.host, '2408:8207::1');
    expect(again.baseUrl, 'https://[2408:8207::1]:8792');
    expect(authorityForHost('192.168.1.2'), '192.168.1.2');
    expect(authorityForHost('lens.example.com'), 'lens.example.com');
  });

  test('仅 P2P 直连默认开启；setP2pOnly 同步全局镜像', () async {
    final store = await makeStore();
    globalP2pOnly = true;
    expect(store.p2pOnly, isTrue);
    await store.setP2pOnly(false);
    expect(store.p2pOnly, isFalse);
    expect(globalP2pOnly, isFalse);
    await store.setP2pOnly(true);
    expect(store.p2pOnly, isTrue);
    expect(globalP2pOnly, isTrue);
  });

  test('虚拟网标志：round-trip、typeLabel、addServer 保留、markServerVirtual 回填', () async {
    // 序列化：virtual 缺省 false；true 可 round-trip
    final legacy = PairedServer.fromJson(legacyJson())!;
    expect(legacy.virtualNet, isFalse);
    expect(legacy.typeLabel, isNull);
    final vpn = PairedServer.fromJson({
      ...legacyJson(),
      'host': '10.144.144.10',
      'virtual': true,
    })!;
    expect(vpn.virtualNet, isTrue);
    expect(vpn.isRemote, isFalse); // 行为仍是局域网（可推流）
    expect(vpn.typeLabel, '远程(虚拟网)');
    expect(PairedServer.fromJson(vpn.toJson())!.virtualNet, isTrue);
    // typeLabel：远程 http/https 保持原含义
    final remoteHttp = PairedServer.fromJson({
      ...legacyJson(),
      'scheme': 'http',
      'transport': 'remote',
    })!;
    expect(remoteHttp.typeLabel, '远程(未加密)');
    final remoteHttps = PairedServer.fromJson({
      ...legacyJson(),
      'scheme': 'https',
      'transport': 'remote',
    })!;
    expect(remoteHttps.typeLabel, '远程');

    // addServer：新记录的 virtual 标志落盘；替换已有记录时只升不降
    final store = await makeStore();
    await store.addServer(PairedServer(
      id: 'x',
      name: '10.144.144.10:8791',
      host: '10.144.144.10',
      port: 8791,
      deviceId: 'dev',
      deviceName: 'p',
      deviceModel: 'm',
      token: 't1',
      virtual: true,
    ));
    expect(store.servers().single.virtualNet, isTrue);
    // 重新配对（无 virtual 标志）→ 保留原 true
    await store.addServer(PairedServer(
      id: 'x',
      name: '10.144.144.10:8791',
      host: '10.144.144.10',
      port: 8791,
      deviceId: 'dev',
      deviceName: 'p',
      deviceModel: 'm',
      token: 't2',
    ));
    expect(store.servers().single.virtualNet, isTrue);
    expect(store.servers().single.token, 't2');

    // markServerVirtual：host /status viaVirtual 回填历史/手动记录（只升不降）
    final store2 = await makeStore();
    await store2.addServer(PairedServer(
      id: 'y',
      name: '10.144.144.10:8791',
      host: '10.144.144.10',
      port: 8791,
      deviceId: 'dev',
      deviceName: 'p',
      deviceModel: 'm',
      token: 't',
    ));
    expect(store2.servers().single.virtualNet, isFalse);
    await store2.markServerVirtual(store2.servers().single.id);
    expect(store2.servers().single.virtualNet, isTrue);
    expect(store2.servers().single.typeLabel, '远程(虚拟网)');
  });
}
