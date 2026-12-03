import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:lens_mate/core/api.dart';
import 'package:lens_mate/features/work/work_presets.dart';

void main() {
  const modeKey = 'lens.workNewSessionMode';
  const presetKey = 'lens.workDefaultPreset';

  Future<LensStore> makeStore({Map<String, Object> seed = const {}}) async {
    SharedPreferences.setMockInitialValues(Map<String, Object>.from(seed));
    final prefs = await SharedPreferences.getInstance();
    return LensStore(prefs);
  }

  test('缺省值：每次选择模式 + 标准模式', () async {
    final store = await makeStore();
    expect(store.workNewSessionMode, LensStore.workNewSessionAsk);
    expect(store.workDefaultPreset, LensStore.workPresetStandard);
  });

  test('显式选择落盘，且新实例读回', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = LensStore(prefs);

    await store.setWorkNewSessionMode(LensStore.workNewSessionDirect);
    await store.setWorkDefaultPreset(LensStore.workPresetPtc);
    expect(prefs.getString(modeKey), 'direct');
    expect(prefs.getString(presetKey), 'ptc');

    final reopened = LensStore(prefs);
    expect(reopened.workNewSessionMode, LensStore.workNewSessionDirect);
    expect(reopened.workDefaultPreset, LensStore.workPresetPtc);
  });

  test('读取未知启动方式或默认模式时退化到安全默认值', () async {
    final store = await makeStore(
      seed: {modeKey: 'future-mode', presetKey: 'future-preset'},
    );
    expect(store.workNewSessionMode, LensStore.workNewSessionAsk);
    expect(store.workDefaultPreset, LensStore.workPresetStandard);
  });

  test('setter 白名单：非法值落盘为默认值', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final store = LensStore(prefs);

    await store.setWorkNewSessionMode('invalid');
    await store.setWorkDefaultPreset('invalid');
    expect(prefs.getString(modeKey), LensStore.workNewSessionAsk);
    expect(prefs.getString(presetKey), LensStore.workPresetStandard);
  });

  test('切换启动方式不覆盖已保存的默认模式', () async {
    SharedPreferences.setMockInitialValues({});
    final store = LensStore(await SharedPreferences.getInstance());

    await store.setWorkDefaultPreset(LensStore.workPresetCordis);
    await store.setWorkNewSessionMode(LensStore.workNewSessionDirect);
    await store.setWorkNewSessionMode(LensStore.workNewSessionAsk);
    expect(store.workDefaultPreset, LensStore.workPresetCordis);
  });

  test('四种内置模式 id 均被默认模式白名单接受', () async {
    final store = await makeStore();
    expect(
      workPresetModes.map((mode) => mode.id),
      LensStore.workDefaultPresets,
      reason: '设置页与 LensStore 不能漂移出不同模式集合',
    );
    for (final mode in workPresetModes) {
      await store.setWorkDefaultPreset(mode.id);
      expect(store.workDefaultPreset, mode.id);
    }
  });
}
