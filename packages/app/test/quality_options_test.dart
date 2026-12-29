// 上传画质档位共享常量（core/quality_options.dart）：设置页与取景页快捷
// 画质钮同一份定义。钉住档位顺序、默认档、钮面单字与 LensStore 读侧降级口径。
import 'package:flutter_test/flutter_test.dart';
import 'package:lens_mate/core/api.dart';
import 'package:lens_mate/core/quality_options.dart';

void main() {
  test('五档按 从高到低 排列且与 LensStore 常量一致', () {
    expect(uploadQualityOptions.map((e) => e.$1).toList(), [
      LensStore.qualityHigh,
      LensStore.qualityMedium,
      LensStore.qualityLow,
      LensStore.qualityVeryLow,
      LensStore.qualityUltraLow,
    ]);
  });

  test('未知值退化档与 LensStore.uploadQuality 新装默认一致（medium）', () {
    expect(uploadQualityOptions[1].$1, LensStore.qualityMedium);
    expect(uploadQualityEntry('bogus').$1, LensStore.qualityMedium);
    expect(uploadQualityEntry('').$1, LensStore.qualityMedium);
  });

  test('每档名称首字（取景页钮面单字）互不相同', () {
    final shorts = uploadQualityOptions
        .map((e) => e.$2.substring(0, 1))
        .toList();
    expect(shorts.toSet().length, uploadQualityOptions.length);
    expect(shorts, ['原', '高', '中', '低', '极']);
  });

  test('uploadQualityEntry 未知值退化为默认档（中）', () {
    expect(uploadQualityEntry('bogus').$1, LensStore.qualityMedium);
    expect(uploadQualityEntry('').$1, LensStore.qualityMedium);
  });

  test('uploadQualityEntry 命中存储值原样返回该档', () {
    expect(uploadQualityEntry(LensStore.qualityHigh).$2, '原图');
    expect(
      uploadQualityEntry(LensStore.qualityUltraLow).$3,
      '320px,细节不可辨',
    );
  });
}
