// 定位条左右偏好（LensStore.workRailSide）持久化契约：
// - 常量值固定 'left'/'right'，prefs key 固定 'lens.workRailSide'
// - 默认（未写）→ right；显式选择跨实例有效
// - 读取非法值 → right；set 是白名单（非法值按 right 落盘）
// 风格对齐 workFontSizeScale：String 枚举 + 未知值退化默认。
// 默认值由 left 改 right（需求：默认应该在右侧）；键名与枚举值不变，老用户
// 已显式存 'left' 的仍是 left，无需迁移。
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

  test('常量与默认值：left/right 字面量固定，未写入时默认 right', () async {
    final store = await makeStore();
    expect(LensStore.workRailSideLeft, 'left');
    expect(LensStore.workRailSideRight, 'right');
    expect(store.workRailSide, LensStore.workRailSideRight, reason: '默认右侧');
  });

  test('显式写 left：落盘 key 与跨实例读回（老用户显式选择永久有效）', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = LensStore(prefs);
    await store.setWorkRailSide(LensStore.workRailSideLeft);
    expect(prefs.getString(key), 'left', reason: 'prefs key 必须是 lens.workRailSide');
    expect(LensStore(prefs).workRailSide, LensStore.workRailSideLeft, reason: '新实例读回显式选择');
    await store.setWorkRailSide(LensStore.workRailSideRight);
    expect(prefs.getString(key), 'right');
    expect(store.workRailSide, LensStore.workRailSideRight);
  });

  test('set 白名单：非法值按 right 落盘（不是原样写入）', () async {
    SharedPreferences.setMockInitialValues({key: 'left'});
    final prefs = await SharedPreferences.getInstance();
    final store = LensStore(prefs);
    expect(store.workRailSide, LensStore.workRailSideLeft);
    await store.setWorkRailSide('middle');
    expect(prefs.getString(key), 'right', reason: '非法值必须落盘为 right');
    expect(store.workRailSide, LensStore.workRailSideRight);
  });

  test('读非法值（未来档位/脏数据）→ right', () async {
    final store = await makeStore(seed: {key: 'top'});
    expect(store.workRailSide, LensStore.workRailSideRight);
  });
}
