import 'dart:io';

import 'package:flutter/services.dart';

class AndroidPlatformService {
  AndroidPlatformService._();

  static final AndroidPlatformService instance = AndroidPlatformService._();

  static const MethodChannel _channel = MethodChannel(
    'com.feiniu.music/downloads',
  );

  int? _sdkInt;

  Future<int> sdkInt() async {
    if (!Platform.isAndroid) return 0;
    final cached = _sdkInt;
    if (cached != null) return cached;
    try {
      final value = await _channel.invokeMethod<int>('getAndroidSdkInt');
      _sdkInt = value ?? 0;
    } catch (_) {
      _sdkInt = 0;
    }
    return _sdkInt!;
  }

  /// 用系统文件管理器打开公共 Download 下的目录（应用自己打的 Download/Melodic）。
  /// 成功返回 true；打不开（没有 DocumentsUI / 厂商改过）返回 false，调用方再兜底。
  Future<bool> openDownloadFolder({String subdirectory = 'Melodic'}) async {
    if (!Platform.isAndroid) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('openDownloadFolder', {
        'subdirectory': subdirectory,
      });
      return ok ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 把已下载的音频文件写进公共 Music/Melodic（走 MediaStore，Android 10+ 不需要
  /// 存储权限也能写；Android 9 及以下直接写公共目录）。
  ///
  /// 返回写入后文件的**可读路径**（MediaStore 的 DATA 列），拿不到返回 null。
  /// 为什么要它：直接往 /storage/emulated/0/Music 写文件，在华为/小米等机型上
  /// 会被 scoped storage 拦掉（能建目录、写不进文件），只有 MediaStore 这条路稳。
  Future<String?> saveToMusic({
    required String sourcePath,
    required String fileName,
    required String mimeType,
    String subdirectory = 'Melodic',
  }) async {
    if (!Platform.isAndroid) return null;
    try {
      final v = await _channel.invokeMethod<String>('saveToMusic', {
        'sourcePath': sourcePath,
        'fileName': fileName,
        'mimeType': mimeType,
        'subdirectory': subdirectory,
      });
      return (v == null || v.isEmpty) ? null : v;
    } catch (_) {
      return null;
    }
  }

  /// 从公共 Music/Melodic 删掉一个文件（按文件名，MediaStore 里查）。
  /// 删不到/权限不够都返回 0，不抛异常。
  Future<int> deleteFromMusic({
    required String fileName,
    String subdirectory = 'Melodic',
  }) async {
    if (!Platform.isAndroid) return 0;
    try {
      final v = await _channel.invokeMethod<int>('deleteFromMusic', {
        'fileName': fileName,
        'subdirectory': subdirectory,
      });
      return v ?? 0;
    } catch (_) {
      return 0;
    }
  }

  Future<bool> supportsNotificationCustomActions() async {
    if (!Platform.isAndroid) return true;
    final sdk = await sdkInt();
    if (sdk == 0) return false;
    // Media-style notification custom actions are supported on old Android
    // versions too. Low-version devices may show fewer actions depending on
    // the system UI/OEM skin, but the feature itself is available.
    return sdk >= 21;
  }
}
