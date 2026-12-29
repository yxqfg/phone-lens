/// 视频画质 → camera 插件分辨率档 / 码率的纯映射（1.3.7 视频录制）。
///
/// camera 0.11 / camera_android 的 ResolutionPreset 没有 640×360 档：
/// - 360P → ResolutionPreset.low（设备上通常落到 320×240 / QVGA，实测随设备）
/// - 720P → ResolutionPreset.high（与取景页默认一致，录像无需重建相机）
/// - 1080P → ResolutionPreset.veryHigh（设备不支持时插件会自动逐级降档）
///
/// 码率随档位给上限，避免 1080P 走设备默认 profile（12-17Mbps）让 60s
/// 录像突破上传上限（8Mbps × 60s ≈ 60MB < 100MB 默认上限）。
library;

import 'package:camera/camera.dart';

import 'api.dart';

ResolutionPreset videoResolutionPreset(String value) {
  switch (value) {
    case LensStore.videoQuality1080:
      return ResolutionPreset.veryHigh;
    case LensStore.videoQuality360:
      return ResolutionPreset.low;
    default:
      return ResolutionPreset.high;
  }
}

int videoBitrateFor(String value) {
  switch (value) {
    case LensStore.videoQuality1080:
      return 8000000;
    case LensStore.videoQuality360:
      return 1500000;
    default:
      return 4000000;
  }
}

/// 录像时长上限（秒）：到点自动停录并入队（60s × 8Mbps ≈ 60MB）。
const int maxVideoRecordSeconds = 60;
