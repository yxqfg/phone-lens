/// 上传画质档位目录 —— 设置页（拍摄与上传 → 上传画质）与取景页右上角
/// 快捷画质钮共用同一份定义，避免两处文案/顺序漂移。
///
/// 值必须与 [LensStore] 的 quality* 常量一致；顺序即「从高到低」的展示
/// 顺序。默认档是 medium（与 LensStore.uploadQuality 的读侧默认一致，
/// 见 [uploadQualityEntry] 的 orElse）。名称/说明与设置页此前的私有常量
/// 逐字一致——搬到共享文件不改变任何用户可见文案。
library;

import 'api.dart';

/// (存储值, 档位名, 说明)
const uploadQualityOptions = <(String, String, String)>[
  (LensStore.qualityHigh, '原图', '原始尺寸'),
  (LensStore.qualityMedium, '高', '2048px,细节最全;传输慢、费用高'),
  (LensStore.qualityLow, '中(默认)', '1280px,覆盖多数需求'),
  (LensStore.qualityVeryLow, '低', '960px,省流量'),
  (LensStore.qualityUltraLow, '极低', '320px,细节不可辨'),
];

/// 按存储值取档位；未知值退化为默认档 medium（与 LensStore.uploadQuality
/// 的读侧降级口径一致——脏 prefs 不抛异常）。
(String, String, String) uploadQualityEntry(String value) =>
    uploadQualityOptions.firstWhere(
      (e) => e.$1 == value,
      orElse: () => uploadQualityOptions[1],
    );

/// 视频画质档位（1.3.7：设置 → 拍摄与上传 → 视频画质）。值即相机录像的
/// 分辨率档（映射见 core/video_quality.dart）；360P 档在 Android 上实际
/// 分辨率随设备（camera 插件最低档约 320×240），文案已注明。
const videoQualityOptions = <(String, String, String)>[
  (LensStore.videoQuality360, '360P', '省流量,适合快速分享(实际分辨率随设备)'),
  (LensStore.videoQuality720, '720P(默认)', '1280×720,清晰与体积均衡'),
  (LensStore.videoQuality1080, '1080P', '1920×1080,细节最全、体积大;设备不支持时自动降档'),
];

/// 按存储值取视频档位；未知值退化 720P（与 LensStore.videoQuality 一致）。
(String, String, String) videoQualityEntry(String value) =>
    videoQualityOptions.firstWhere(
      (e) => e.$1 == value,
      orElse: () => videoQualityOptions[1],
    );
