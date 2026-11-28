// 定位条总开关与压缩裁剪偏好（LensStore.workRailEnabled /
// LensStore.workRailSkipCompacted）持久化契约：
// - 两者默认都开（老用户行为不变，升级后不突然少东西）
// - prefs key 固定 lens.workRailEnabled / lens.workRailSkipCompacted
// - 显式写入跨实例读回
// 风格对齐 lens_store_rail_side_test.dart。
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';

void main() {
  const enabledKey = 'lens.workRailEnabled';
  const skipKey = 'lens.workRailSkipCompacted';

  Future<LensStore> makeStore({Map<String, Object> seed = const {}}) async {
    SharedPreferences.setMockInitialValues(Map<String, Object>.from(seed));
    final prefs = await SharedPreferences.getInstance();
    return LensStore(prefs);
  }

  test('默认值：总开关开、压缩裁剪开（未写入时）', () async {
    final store = await makeStore();
    expect(store.workRailEnabled, isTrue, reason: '默认显示定位条');
    expect(store.workRailSkipCompacted, isTrue, reason: '默认压缩前历史不占刻度');
  });

  test('总开关写入 false：落盘 key 正确且跨实例读回', () async {
    final store = await makeStore();
    await store.setWorkRailEnabled(false);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(enabledKey), isFalse, reason: 'prefs key 必须是 lens.workRailEnabled');

    final reopened = LensStore(prefs);
    expect(reopened.workRailEnabled, isFalse, reason: '新实例读回显式关闭');

    await reopened.setWorkRailEnabled(true);
    expect(prefs.getBool(enabledKey), isTrue);
    expect(reopened.workRailEnabled, isTrue);
  });

  test('压缩裁剪写入 false：落盘 key 正确且跨实例读回', () async {
    final store = await makeStore();
    await store.setWorkRailSkipCompacted(false);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool(skipKey), isFalse, reason: 'prefs key 必须是 lens.workRailSkipCompacted');
    expect(LensStore(prefs).workRailSkipCompacted, isFalse);
  });

  test('两个偏好互相独立：关总开关不影响裁剪值', () async {
    final store = await makeStore();
    await store.setWorkRailEnabled(false);
    expect(store.workRailSkipCompacted, isTrue,
        reason: '总开关不该连带改写子设置——重新打开时仍保持原选择');
  });
}
