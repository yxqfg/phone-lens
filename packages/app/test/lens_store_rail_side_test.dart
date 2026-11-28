// 定位条左右偏好（LensStore.workRailSide）持久化契约：
// - 常量值固定 'left'/'right'，prefs key 固定 'lens.workRailSide'
// - 默认（未写）→ left；显式选择跨实例有效
// - 读取非法值 → left；set 是白名单（非法值按 left 落盘）
// 风格对齐 workFontSizeScale：String 枚举 + 未知值退化默认。
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';

void main() {
  const key = 'lens.workRailSide';

  Future<LensStore> makeStore({Map<String, Object> seed = const {}}) async {
    SharedPreferences.setMockInitialValues(Map<String, Object>.from(seed));
    final prefs = await SharedPreferences.getInstance();
    return LensStore(prefs);
  }

  test('常量与默认值：left/right 字面量固定，未写入时默认 left', () async {
    final store = await makeStore();
    expect(LensStore.workRailSideLeft, 'left');
    expect(LensStore.workRailSideRight, 'right');
    expect(store.workRailSide, LensStore.workRailSideLeft, reason: '默认左侧');
  });

  test('显式写 right：落盘 key 与跨实例读回', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = LensStore(prefs);
    await store.setWorkRailSide(LensStore.workRailSideRight);
    expect(prefs.getString(key), 'right', reason: 'prefs key 必须是 lens.workRailSide');
    expect(LensStore(prefs).workRailSide, LensStore.workRailSideRight, reason: '新实例读回显式选择');
    await store.setWorkRailSide(LensStore.workRailSideLeft);
    expect(prefs.getString(key), 'left');
    expect(store.workRailSide, LensStore.workRailSideLeft);
  });

  test('set 白名单：非法值按 left 落盘（不是原样写入）', () async {
    SharedPreferences.setMockInitialValues({key: 'right'});
    final prefs = await SharedPreferences.getInstance();
    final store = LensStore(prefs);
    expect(store.workRailSide, LensStore.workRailSideRight);
    await store.setWorkRailSide('middle');
    expect(prefs.getString(key), 'left', reason: '非法值必须落盘为 left');
    expect(store.workRailSide, LensStore.workRailSideLeft);
  });

  test('读非法值（未来档位/脏数据）→ left', () async {
    final store = await makeStore(seed: {key: 'top'});
    expect(store.workRailSide, LensStore.workRailSideLeft);
  });
}
