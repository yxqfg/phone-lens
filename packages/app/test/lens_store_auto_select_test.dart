// 「自动选择可用连接」的候选探测（2026-12-27 需求5）：候选 = 已配对电脑里
// 排除当前 active、保持存储顺序；第一个可达即返回；全不可达 null。
// 探测实现由调用方注入，生产是 LensApi.reachable(GET /status)。
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:lens_mate/core/api.dart';

void main() {
  Future<LensStore> makeStore() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    return LensStore(await SharedPreferences.getInstance());
  }

  test('自动选择可用连接默认开启（1.4.0）；显式关闭后保持关闭', () async {
    final store = await makeStore();
    expect(store.autoSelect, isTrue);
    await store.setAutoSelect(false);
    expect(store.autoSelect, isFalse);
    await store.setAutoSelect(true);
    expect(store.autoSelect, isTrue);
  });

  PairedServer srv(String id, String host) => PairedServer(
        id: id,
        name: host,
        host: host,
        port: 8791,
        deviceId: 'dev',
        deviceName: 'dev',
        deviceModel: 'm',
        token: 'tok-$id',
      );

  /// addServer 会给每台新 host:port 生成记录 id 并自动置 active——测试统一
  /// 按 host 断言，active 取真实记录 id 再设。
  Future<LensStore> threeServers({required String activeHost}) async {
    final store = await makeStore();
    await store.addServer(srv('a', '10.0.0.1'));
    await store.addServer(srv('b', '10.0.0.2'));
    await store.addServer(srv('c', '10.0.0.3'));
    final active = store.servers().firstWhere((s) => s.host == activeHost);
    await store.setActive(active.id);
    return store;
  }

  test('候选排除当前 active 且保持存储顺序', () async {
    final store = await threeServers(activeHost: '10.0.0.2');
    expect(store.server?.host, '10.0.0.2');
    expect(
      store.autoSelectCandidates().map((s) => s.host),
      ['10.0.0.1', '10.0.0.3'],
    );
  });

  test('并行探测：返回候选顺序中第一个可达的（全部候选同时探测）', () async {
    final store = await threeServers(activeHost: '10.0.0.2');
    final probed = <String>[];
    final hit = await store.pickReachableReceiverWith((s) async {
      probed.add(s.host);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      // 两台都可达 → 候选顺序 .1 在 .3 之前，应返回 .1
      return s.host == '10.0.0.1' || s.host == '10.0.0.3';
    });
    expect(hit?.host, '10.0.0.1');
    expect(probed.toSet(), {'10.0.0.1', '10.0.0.3'});
  });

  test('单个 probe 抛异常不会中断：当作不可达，其余候选照常判定', () async {
    final store = await threeServers(activeHost: '10.0.0.2');
    final hit = await store.pickReachableReceiverWith((s) async {
      if (s.host == '10.0.0.1') throw StateError('boom');
      return s.host == '10.0.0.3';
    });
    expect(hit?.host, '10.0.0.3');
  });

  test('全不可达返回 null', () async {
    final store = await threeServers(activeHost: '10.0.0.2');
    final hit = await store.pickReachableReceiverWith((s) async => false);
    expect(hit, isNull);
  });

  test('只有一台已配对 → 无候选（探测永不触发）', () async {
    final store = await makeStore();
    await store.addServer(srv('a', '10.0.0.1'));
    var probes = 0;
    final hit = await store.pickReachableReceiverWith((s) async {
      probes++;
      return true;
    });
    expect(hit, isNull);
    expect(probes, 0);
  });

  test('没有 active 记录 → 无候选（不猜）', () async {
    final store = await makeStore();
    final hit = await store.pickReachableReceiverWith((s) async => true);
    expect(hit, isNull);
  });

  test('pickReachableReceiverRetrying: 首轮落空后按间隔重试，命中即返回', () async {
    final store = await threeServers(activeHost: '10.0.0.2');
    var rounds = 0;
    var waits = 0;
    final hit = await store.pickReachableReceiverRetrying(
      (s) async => s.host == '10.0.0.3' && rounds >= 2,
      window: const Duration(seconds: 2),
      interval: const Duration(milliseconds: 20),
      onRetryWait: () {
        waits++;
        rounds++;
      },
    );
    expect(hit?.host, '10.0.0.3');
    expect(rounds, greaterThanOrEqualTo(2));
    expect(waits, rounds);
  });

  test('pickReachableReceiverRetrying: isCancelled 为 true 时立即结束', () async {
    final store = await threeServers(activeHost: '10.0.0.2');
    var probes = 0;
    final hit = await store.pickReachableReceiverRetrying(
      (s) async {
        probes++;
        return false;
      },
      window: const Duration(seconds: 5),
      interval: const Duration(milliseconds: 20),
      isCancelled: () => true,
    );
    expect(hit, isNull);
    expect(probes, 0);
  });

  test('pickReachableReceiverRetrying: 窗口到期返回 null（有界，不无限重试）', () async {
    final store = await threeServers(activeHost: '10.0.0.2');
    final sw = Stopwatch()..start();
    final hit = await store.pickReachableReceiverRetrying(
      (s) async => false,
      window: const Duration(milliseconds: 120),
      interval: const Duration(milliseconds: 20),
    );
    sw.stop();
    expect(hit, isNull);
    expect(sw.elapsedMilliseconds, lessThan(1500));
  });
}
