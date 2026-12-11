import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:feiniu_music/app/services/player_service.dart';
import 'package:feiniu_music/app/state/settings_state.dart';
import 'package:feiniu_music/app/state/song_state.dart';
import 'package:feiniu_music/components/player/mini_player/mini_player_bar.dart';

/// 播放条左右甩切歌的手势行为。
///
/// 现在的实现不再弹「上一曲 / 下一曲」文字提示：整块歌曲信息跟手横向位移、
/// 越拖越淡；松手时没过阈值就回弹归位，过了阈值就顺着方向甩出去、换歌后再
/// 从另一侧滑进来（见 `_SwipeableInfo._switchSong`）。
///
/// 所以这里直接量内容区那层 Transform.translate 的横向位移与不透明度，
/// 不再断言那段已经不存在的提示文案。
///
/// 注意 `tester.drag` 会被手势识别器的 touch slop 吃掉一段（约 20px），
/// 拖动 40px 时内容实际只位移约 20px、拖动 120px 时约 100px——断言都按
/// 「相对阈值 60px」来写，不要求精确等于拖动距离。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PlayerService.instance.currentSong.value = const SongEntity(
      id: 'song-1',
      title: '测试歌曲',
      artist: '[{"guid":"a1","name":"测试歌手"}]',
    );
  });

  tearDown(() {
    PlayerService.instance.currentSong.value = null;
  });

  Widget buildBar({double width = 360}) {
    return MaterialApp(
      home: Scaffold(
        body: Center(
          child: SizedBox(width: width, child: MiniPlayerBar()),
        ),
      ),
    );
  }

  /// 内容区当前的横向位移（px）：取包住标题的那层 Transform.translate。
  ///
  /// 拖动后必须 pump 一帧再读，否则读到的还是上一帧的矩阵。
  double contentDx(WidgetTester tester) {
    final transform = tester.widget<Transform>(
      find
          .ancestor(of: find.text('测试歌曲'), matching: find.byType(Transform))
          .first,
    );
    return transform.transform.storage[12];
  }

  /// 内容区当前不透明度：拖得越远越淡。
  double contentOpacity(WidgetTester tester) {
    return tester
        .widget<Opacity>(
          find
              .ancestor(of: find.text('测试歌曲'), matching: find.byType(Opacity))
              .first,
        )
        .opacity;
  }

  testWidgets('拖动未过阈值：内容跟手位移、越拖越淡，松手回弹归位', (tester) async {
    await tester.pumpWidget(buildBar());
    await tester.pump();

    expect(contentDx(tester), 0);
    expect(contentOpacity(tester), 1);

    // 拖 40px（扣掉 slop 后内容约位移 20px）：没到 60px 的甩出阈值，
    // 只跟手、不切歌。
    await tester.drag(find.byType(MiniPlayerBar), const Offset(40, 0));
    await tester.pump();

    final dragged = contentDx(tester);
    expect(dragged, greaterThan(0));
    expect(dragged, lessThan(60));
    expect(contentOpacity(tester), lessThan(1));

    // 松手回弹（260ms 缓动）后归位、恢复不透明。
    await tester.pump(const Duration(milliseconds: 400));
    expect(contentDx(tester), 0);
    expect(contentOpacity(tester), 1);
  });

  testWidgets('右滑过阈值：内容继续朝右甩出（走「下一曲」分支）', (tester) async {
    await tester.pumpWidget(buildBar());
    await tester.pump();

    // 拖 120px（扣掉 slop 后约 100px）已越过 60px 阈值，松手后不再回弹，
    // 而是顺着方向加速甩到整宽。
    await tester.drag(find.byType(MiniPlayerBar), const Offset(120, 0));
    await tester.pump();

    final released = contentDx(tester);
    expect(released, greaterThan(60));

    await tester.pump(const Duration(milliseconds: 80));
    expect(contentDx(tester), greaterThan(released));

    // 甩出 → 换歌 → 从镜像一侧滑回原位。
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(contentDx(tester), closeTo(0, 0.5));
  });

  testWidgets('左滑过阈值：内容继续朝左甩出（走「上一曲」分支）', (tester) async {
    await tester.pumpWidget(buildBar());
    await tester.pump();

    await tester.drag(find.byType(MiniPlayerBar), const Offset(-120, 0));
    await tester.pump();

    final released = contentDx(tester);
    expect(released, lessThan(-60));

    await tester.pump(const Duration(milliseconds: 80));
    expect(contentDx(tester), lessThan(released));

    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(contentDx(tester), closeTo(0, 0.5));
  });

  testWidgets('高斯模糊层不被缓存，避免桌面窗口变换时播放栏重影', (tester) async {
    AppGlassSettings.liquidGlassEnabled.value = false;
    AppBackgroundSettings.panelBlurEnabled.value = true;
    AppBackgroundSettings.panelBlurStrength.value = 20;

    await tester.pumpWidget(buildBar());
    await tester.pump();

    final backdrop = find.byType(BackdropFilter);
    expect(backdrop, findsOneWidget);
    var backdropCachedInsideBar = false;
    tester.element(backdrop).visitAncestorElements((element) {
      if (element.widget is MiniPlayerBar) return false;
      if (element.widget is RepaintBoundary) backdropCachedInsideBar = true;
      return true;
    });
    expect(backdropCachedInsideBar, isFalse);

    final contentBoundary = find.descendant(
      of: find.byType(MiniPlayerBar),
      matching: find.byType(RepaintBoundary),
    );
    expect(contentBoundary, findsWidgets);
  });
}
