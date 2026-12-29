// 1.3.7 视频录制纯逻辑：视频画质档位、档位→camera 预设/码率映射、
// MP4 嗅探、UploadItem 视频字段兼容旧记录。
import 'dart:typed_data';

import 'package:camera/camera.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:lens_mate/core/api.dart';
import 'package:lens_mate/core/quality_options.dart';
import 'package:lens_mate/core/upload_queue.dart';
import 'package:lens_mate/core/video_quality.dart';

void main() {
  test('视频档位 360/720/1080 顺序与 LensStore 常量一致', () {
    expect(videoQualityOptions.map((e) => e.$1).toList(), [
      LensStore.videoQuality360,
      LensStore.videoQuality720,
      LensStore.videoQuality1080,
    ]);
  });

  test('videoQualityEntry 未知值退化为 720P（与 LensStore 默认一致）', () {
    expect(videoQualityEntry('bogus').$1, LensStore.videoQuality720);
    expect(videoQualityEntry('').$1, LensStore.videoQuality720);
    expect(videoQualityEntry(LensStore.videoQuality1080).$2, '1080P');
  });

  test('分辨率档映射：360→low / 720→high / 1080→veryHigh', () {
    expect(videoResolutionPreset(LensStore.videoQuality360), ResolutionPreset.low);
    expect(videoResolutionPreset(LensStore.videoQuality720), ResolutionPreset.high);
    expect(videoResolutionPreset(LensStore.videoQuality1080), ResolutionPreset.veryHigh);
    expect(videoResolutionPreset('unknown'), ResolutionPreset.high);
  });

  test('码率映射：1080 > 720 > 360 且 60s 内不超 100MB 默认上限', () {
    final b360 = videoBitrateFor(LensStore.videoQuality360);
    final b720 = videoBitrateFor(LensStore.videoQuality720);
    final b1080 = videoBitrateFor(LensStore.videoQuality1080);
    expect(b1080, greaterThan(b720));
    expect(b720, greaterThan(b360));
    // 1080P 8Mbps × 60s = 60MB < 100MB
    expect(b1080 * maxVideoRecordSeconds / 8, lessThan(100 * 1024 * 1024));
  });

  test('LensStore.videoQuality 默认 720P，未知值退化，写入非法值落 720P', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final store = LensStore(await SharedPreferences.getInstance());
    expect(store.videoQuality, LensStore.videoQuality720);
    await store.setVideoQuality(LensStore.videoQuality1080);
    expect(store.videoQuality, LensStore.videoQuality1080);
    await store.setVideoQuality('bogus');
    expect(store.videoQuality, LensStore.videoQuality720);
  });

  test('sniffMediaType：MP4 ftyp 识别为 video/mp4，JPEG/PNG 不变', () {
    final mp4 = Uint8List.fromList([
      0, 0, 0, 0x20, 0x66, 0x74, 0x79, 0x70, // ....ftyp
      0x69, 0x73, 0x6F, 0x6D, 0, 0, 0, 0,
    ]);
    expect(sniffMediaType(mp4), 'video/mp4');
    expect(sniffMediaType(Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0])), 'image/jpeg');
    expect(sniffMediaType(Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0, 0, 0, 0])), 'image/png');
  });

  test('UploadItem：旧记录无视频字段时按 photo 读；视频字段可 round-trip', () {
    final legacy = UploadItem.fromJson({
      'id': 'i1',
      'uploadId': 'u1',
      'filePath': '/tmp/a.jpg',
      'name': 'a.jpg',
      'capturedAt': 1,
      'bytes': 2,
    });
    expect(legacy.kind, 'photo');
    expect(legacy.mediaType, 'image/jpeg');
    expect(legacy.durationMs, 0);
    expect(legacy.quality, isNull);

    final video = UploadItem.fromJson({
      'id': 'i2',
      'uploadId': 'u2',
      'filePath': '/tmp/a.mp4',
      'name': 'a.mp4',
      'capturedAt': 1,
      'bytes': 100,
      'kind': 'video',
      'mediaType': 'video/mp4',
      'durationMs': 5000,
      'quality': '720p',
    });
    expect(video.kind, 'video');
    expect(video.mediaType, 'video/mp4');
    expect(video.durationMs, 5000);
    expect(video.quality, '720p');
    final back = UploadItem.fromJson(video.toJson());
    expect(back.kind, 'video');
    expect(back.durationMs, 5000);
    expect(back.quality, '720p');
  });
}
