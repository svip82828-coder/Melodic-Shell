import 'package:feiniu_music/app/services/kuwo/kuwo_api_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbk_codec/gbk_codec.dart';

void main() {
  group('酷我 lrcx 解码', () {
    test('GBK 必须双字节解码：gbk_bytes 对，gbk 错', () {
      // 「年轮」的 GBK 字节（C4 EA = 年，C2 D6 = 轮）。
      final bytes = <int>[0xC4, 0xEA, 0xC2, 0xD6];
      expect(gbk_bytes.decode(bytes), '年轮');
      // 回归保护：逐字节的 gbk.decode 会把 GBK 字节当 Latin-1 念成乱码，
      // 这正是之前整屏 ÄêÂÖ 的根因。若有人改回 gbk.decode，这条会失败。
      expect(gbk.decode(bytes), 'ÄêÂÖ');
    });

    test('decodeLrcx 剥 <...> 标签、跳过元信息行、保留时间戳', () {
      final packed = gbk_bytes.encode(
        '[ti:年轮]\n'
        '[ar:汪苏泷]\n'
        '[00:00.000]<651,-651>死<1302,0>结\n'
        '[00:10.460]<14658,-14658>词<27222,-2094>：<39786,10470>汪\n',
      );
      final lrc = KuwoApiClient.decodeLrcx(packed);
      expect(lrc, '[00:00.000]死结\n[00:10.460]词：汪');
    });

    test('无时间戳行时返回 null', () {
      final packed = gbk_bytes.encode('[ti:年轮]\n[ar:汪苏泷]\n');
      expect(KuwoApiClient.decodeLrcx(packed), isNull);
    });
  });
}
