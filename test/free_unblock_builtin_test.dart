import 'package:flutter_test/flutter_test.dart';
import 'package:feiniu_music/app/services/unblock/free_unblock_sources.dart';

void main() {
  test('海棠只收 code 200 且歌名对得上的直链', () {
    const ok = '''
{"code":200,"data":{"name":"晴天","url":"http://cdn.example/a.mp3"}}
''';
    expect(
      FreeUnblockSources.parseHaitangUrl(ok, name: '晴天'),
      'https://cdn.example/a.mp3',
    );
    expect(
      FreeUnblockSources.parseHaitangUrl(ok, name: '七里香'),
      isNull,
    );
    expect(
      FreeUnblockSources.parseHaitangUrl(
        '{"code":200,"data":{"name":"晴天","url":"None"}}',
        name: '晴天',
      ),
      isNull,
    );
  });

  test('巡回寺只认音频 music_url', () {
    const body = '''
{"music_url":"http://isure.stream.qqmusic.qq.com/a.m4a","link":"https://y.qq.com/n/ryqq/songDetail/x"}
''';
    expect(
      FreeUnblockSources.parseXunhuisiUrl(body),
      'https://isure.stream.qqmusic.qq.com/a.m4a',
    );
    expect(
      FreeUnblockSources.parseXunhuisiUrl(
        '{"music_url":"https://y.qq.com/n/ryqq/songDetail/x"}',
      ),
      isNull,
    );
  });

  test('溯音歌手对不上就丢掉', () {
    const body = '''
{"code":1,"data":{"song":"晴天","singer":"周杰伦","url":"https://migu.example/a.mp3"}}
''';
    expect(
      FreeUnblockSources.parseOiapiUrl(body, singer: '周杰伦'),
      'https://migu.example/a.mp3',
    );
    expect(
      FreeUnblockSources.parseOiapiUrl(body, singer: '林俊杰'),
      isNull,
    );
  });
}
