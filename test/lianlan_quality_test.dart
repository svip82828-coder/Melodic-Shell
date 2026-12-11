import 'package:flutter_test/flutter_test.dart';

import 'package:feiniu_music/app/services/unblock/unblock_source.dart';

void main() {
  test('聆澜音质映射：128k→320k，flac24bit→flac', () {
    expect(UnblockSourceService.lianlanQuality('128k'), '320k');
    expect(UnblockSourceService.lianlanQuality('flac24bit'), 'flac');
    expect(UnblockSourceService.lianlanQuality('320k'), '320k');
    expect(UnblockSourceService.lianlanQuality('flac'), 'flac');
    expect(UnblockSourceService.lianlanQuality('hires'), 'flac');
    expect(UnblockSourceService.lianlanQuality('atmos'), 'flac');
  });
}