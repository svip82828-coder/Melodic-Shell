import 'dart:convert';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 扫码状态。
enum KuwoScanState { waiting, scanned, expired, success, error }

class KuwoScanResult {
  const KuwoScanResult(this.state, {this.nickname, this.message});
  final KuwoScanState state;
  final String? nickname;
  final String? message;
}

/// 酷我扫码登录（手机酷我 App 扫电脑端二维码）。
///
/// 实测 2026-12-02，`i.kuwo.cn/qrlogin`：
/// 1. `GET /qrlogin/token?devId=&devName=PC&src=mbox&from=pc&devType=pc&version=1.0.0`
///    → `{ret:0, token}`；
/// 2. `GET /qrlogin/qrcode/unionPC/<token>` → JPEG；
/// 3. `GET /qrlogin/check/<token>` 轮询：
///    - `ret:1001` / `11000` 等扫码
///    - `ret:1002` 已扫、等确认
///    - `ret:1003` / `1004` 过期
///    - 成功时带 `uid` + `sid`（有时包在 `data` 里）。
///
/// 存下来的是 `loginUid` / `loginSid`。用来拉自己的歌单和「我喜欢」。
/// 播放仍走海棠 / 解灰 / antiserver，不读这份登录态（官方会员直链要另一套签名）。
class KuwoAuth {
  KuwoAuth._();
  static final KuwoAuth instance = KuwoAuth._();

  static const String _prefsUid = 'kuwo.auth.uid';
  static const String _prefsSid = 'kuwo.auth.sid';
  static const String _prefsNick = 'kuwo.auth.nickname';

  static const String _ua =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';

  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 10),
      validateStatus: (_) => true,
      headers: {
        'User-Agent': _ua,
        'Referer': 'https://www.kuwo.cn/',
      },
    ),
  );

  String loginUid = '';
  String loginSid = '';
  String nickname = '';
  String _token = '';

  final ValueNotifier<bool> isLoggedIn = ValueNotifier(false);
  Future<void>? _loading;

  Future<void> ensureLoaded() => _loading ??= _load();

  Future<void> reloadFromStorage() {
    loginUid = '';
    loginSid = '';
    nickname = '';
    isLoggedIn.value = false;
    _loading = null;
    return ensureLoaded();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      loginUid = prefs.getString(_prefsUid) ?? '';
      loginSid = prefs.getString(_prefsSid) ?? '';
      nickname = prefs.getString(_prefsNick) ?? '';
      isLoggedIn.value = loginUid.isNotEmpty && loginSid.isNotEmpty;
    } catch (_) {}
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsUid, loginUid);
      await prefs.setString(_prefsSid, loginSid);
      await prefs.setString(_prefsNick, nickname);
    } catch (_) {}
  }

  Future<void> logout() async {
    loginUid = '';
    loginSid = '';
    nickname = '';
    _token = '';
    isLoggedIn.value = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_prefsUid);
      await prefs.remove(_prefsSid);
      await prefs.remove(_prefsNick);
    } catch (_) {}
  }

  /// 拉一张 JPEG 二维码。失败返回 null。
  Future<Uint8List?> fetchQrCode() async {
    _token = '';
    try {
      final dev = _devId();
      final res = await _dio.get<dynamic>(
        'https://i.kuwo.cn/qrlogin/token',
        queryParameters: {
          'devId': dev,
          'devName': 'PC',
          'src': 'mbox',
          'from': 'pc',
          'devType': 'pc',
          'version': '1.0.0',
        },
      );
      final json = _asMap(res.data);
      final token = json?['token']?.toString() ?? '';
      if (json?['ret'] != 0 || token.isEmpty) {
        debugPrint('[KuwoAuth] token 失败：${res.data}');
        return null;
      }
      final img = await _dio.get<List<int>>(
        'https://i.kuwo.cn/qrlogin/qrcode/unionPC/$token',
        options: Options(responseType: ResponseType.bytes),
      );
      final bytes = img.data;
      if (bytes == null || bytes.length < 32 || bytes[0] != 0xFF) {
        debugPrint('[KuwoAuth] 二维码不是图片：${bytes?.length}');
        return null;
      }
      _token = token;
      return Uint8List.fromList(bytes);
    } catch (e) {
      debugPrint('[KuwoAuth] 取码失败：$e');
      return null;
    }
  }

  Future<KuwoScanResult> poll() async {
    if (_token.isEmpty) {
      return const KuwoScanResult(KuwoScanState.error, message: '还没有二维码');
    }
    try {
      final res = await _dio.get<dynamic>(
        'https://i.kuwo.cn/qrlogin/check/$_token',
      );
      final json = _asMap(res.data);
      if (json == null) {
        return const KuwoScanResult(KuwoScanState.error, message: '登录状态读不出来');
      }
      final ret = int.tryParse('${json['ret']}') ?? -1;
      if (ret == 1001 || ret == 11000) {
        return const KuwoScanResult(KuwoScanState.waiting);
      }
      if (ret == 1002) {
        return const KuwoScanResult(KuwoScanState.scanned);
      }
      if (ret == 1003 || ret == 1004) {
        return const KuwoScanResult(KuwoScanState.expired);
      }
      final nested = _asMap(json['data']) ?? const {};
      final uid = _pick(json, nested, const [
        'uid',
        'userid',
        'userId',
        'loginUid',
        'netid',
        'kuwoId',
      ]);
      final sid = _pick(json, nested, const [
        'sid',
        'sessionid',
        'sessionId',
        'loginSid',
        'session',
      ]);
      if (uid.isEmpty || sid.isEmpty) {
        final msg = json['msg']?.toString();
        debugPrint('[KuwoAuth] 未识别的登录返回：$json');
        return KuwoScanResult(
          KuwoScanState.error,
          message: (msg == null || msg.isEmpty) ? '扫码后没拿到登录信息' : msg,
        );
      }
      loginUid = uid;
      loginSid = sid;
      nickname = _pick(json, nested, const ['nickname', 'nick', 'uname']);
      isLoggedIn.value = true;
      await _persist();
      return KuwoScanResult(KuwoScanState.success, nickname: nickname);
    } catch (e) {
      debugPrint('[KuwoAuth] 轮询失败：$e');
      return const KuwoScanResult(KuwoScanState.waiting);
    }
  }

  static String _devId() {
    final r = Random();
    return List.generate(16, (_) => '0123456789abcdef'[r.nextInt(16)]).join();
  }

  static Map<String, dynamic>? _asMap(dynamic data) {
    if (data is Map) return data.cast<String, dynamic>();
    if (data is String && data.isNotEmpty) {
      try {
        final decoded = jsonDecode(data);
        if (decoded is Map) return decoded.cast<String, dynamic>();
      } catch (_) {}
    }
    return null;
  }

  static String _pick(
    Map<String, dynamic> a,
    Map<String, dynamic> b,
    List<String> keys,
  ) {
    for (final key in keys) {
      final v = (a[key] ?? b[key])?.toString() ?? '';
      if (v.isNotEmpty && v != 'null' && v != '0') return v;
    }
    return '';
  }
}
