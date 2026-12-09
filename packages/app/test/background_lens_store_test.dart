// A6 提醒与后台偏好（契约 #8 的 LensStore 部分）：
// - key 固定：lens.backgroundActivity / lens.notifySessionDone /
//   lens.notifySilentInForeground / lens.notifySoundUri；
// - 默认 false / true / true / null；
// - 显式值跨实例读回；铃声 null 删除 key、'' 原样保留（静音）；
// - 旧键 lens.notifyInForeground（「前台也提醒」）读迁移：取反后定稿。
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';

void main() {
  Future<LensStore> makeStore({Map<String, Object> seed = const {}}) async {
    SharedPreferences.setMockInitialValues(Map<String, Object>.from(seed));
    return LensStore(await SharedPreferences.getInstance());
  }

  test('默认值：后台活动关 / 消息提醒开 / 前台时不提醒开 / 铃声系统默认', () async {
    final store = await makeStore();
    expect(store.backgroundActivityEnabled, isFalse, reason: '后台活动默认关闭');
    expect(store.notifySessionDone, isTrue, reason: '消息提醒默认开启');
    expect(store.notifySilentInForeground, isTrue, reason: '默认前台不提醒');
    expect(store.notifySoundUri, isNull, reason: 'null = 系统默认铃声');
  });

  test('四个 key 的字面量固定（老数据/跨版本可读）', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final prefs = await SharedPreferences.getInstance();
    final store = LensStore(prefs);
    await store.setBackgroundActivityEnabled(true);
    await store.setNotifySessionDone(false);
    await store.setNotifySilentInForeground(false);
    await store.setNotifySoundUri('content://media/internal/audio/media/7');
    expect(prefs.getBool('lens.backgroundActivity'), isTrue);
    expect(prefs.getBool('lens.notifySessionDone'), isFalse);
    expect(prefs.getBool('lens.notifySilentInForeground'), isFalse);
    expect(
      prefs.getString('lens.notifySoundUri'),
      'content://media/internal/audio/media/7',
    );
  });

  test('显式值跨实例读回', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final prefs = await SharedPreferences.getInstance();
    final store = LensStore(prefs);
    await store.setBackgroundActivityEnabled(true);
    await store.setNotifySessionDone(false);
    await store.setNotifySilentInForeground(false);
    await store.setNotifySoundUri('');

    final reread = LensStore(prefs);
    expect(reread.backgroundActivityEnabled, isTrue);
    expect(reread.notifySessionDone, isFalse);
    expect(reread.notifySilentInForeground, isFalse);
    expect(reread.notifySoundUri, '', reason: "'' 是静音，不能退化成 null");
  });

  test("setNotifySoundUri(null) 删除 key（回到系统默认）", () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final prefs = await SharedPreferences.getInstance();
    final store = LensStore(prefs);
    await store.setNotifySoundUri('content://ringtone/1');
    expect(prefs.containsKey('lens.notifySoundUri'), isTrue);
    await store.setNotifySoundUri(null);
    expect(prefs.containsKey('lens.notifySoundUri'), isFalse);
    expect(store.notifySoundUri, isNull);
  });

  test('非法存储值退化默认（bool 项）', () async {
    // SharedPreferences 的类型转换会跳过类型不符的条目（返回 null），
    // 读取侧必须落到默认值而不是抛异常。
    final store = await makeStore(seed: {
      'lens.backgroundActivity': 'yes',
      'lens.notifySessionDone': 1,
      'lens.notifySilentInForeground': 'true',
    });
    expect(store.backgroundActivityEnabled, isFalse);
    expect(store.notifySessionDone, isTrue);
    expect(store.notifySilentInForeground, isTrue);
  });

  group('旧键 lens.notifyInForeground 读迁移（语义取反）', () {
    test('旧键缺省 → 新默认 true（前台不提醒）', () async {
      final store = await makeStore();
      expect(store.notifySilentInForeground, isTrue);
    });

    test('旧键 false（老默认：仅后台提醒）→ 迁移为 true', () async {
      final store = await makeStore(seed: {'lens.notifyInForeground': false});
      expect(store.notifySilentInForeground, isTrue);
    });

    test('旧键 true（老用户显式开了「前台也提醒」）→ 迁移为 false', () async {
      final store = await makeStore(seed: {'lens.notifyInForeground': true});
      expect(
        store.notifySilentInForeground,
        isFalse,
        reason: '老用户显式要前台也提醒 = 新语义下「前台时不提醒」关闭',
      );
    });

    test('迁移是幂等定稿：读一次后旧键被删，不会二次取反', () async {
      SharedPreferences.setMockInitialValues({'lens.notifyInForeground': true});
      final prefs = await SharedPreferences.getInstance();
      final store = LensStore(prefs);
      expect(store.notifySilentInForeground, isFalse);
      // 迁移是 fire-and-forget 的，让出一拍让写盘落地。
      await Future<void>.delayed(Duration.zero);
      expect(prefs.containsKey('lens.notifyInForeground'), isFalse);
      expect(prefs.getBool('lens.notifySilentInForeground'), isFalse);
      // 再读一次（跨实例）不能因为旧键还在而被取反回 true。
      final reread = LensStore(prefs);
      expect(reread.notifySilentInForeground, isFalse);
    });

    test('新键优先：两者并存时旧键不生效', () async {
      final store = await makeStore(seed: {
        'lens.notifySilentInForeground': true,
        'lens.notifyInForeground': true,
      });
      expect(store.notifySilentInForeground, isTrue);
    });

    test('写入新值会清掉旧键（否则下次读会被取反覆盖）', () async {
      SharedPreferences.setMockInitialValues({'lens.notifyInForeground': true});
      final prefs = await SharedPreferences.getInstance();
      final store = LensStore(prefs);
      await store.setNotifySilentInForeground(true);
      expect(prefs.containsKey('lens.notifyInForeground'), isFalse);
      expect(prefs.getBool('lens.notifySilentInForeground'), isTrue);
      expect(LensStore(prefs).notifySilentInForeground, isTrue);
    });
  });
}
