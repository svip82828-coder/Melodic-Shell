import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:feiniu_music/app/state/settings_fn_state.dart';
import 'package:feiniu_music/pages/settings/settings_page.dart';

/// 设置页 FN Connect 入口的可见性。
///
/// 通过 FNID 连接（lastFnId 非空）时显示「FN Connect」入口（候选链路管理）；
/// 通过链接直连（lastFnId 为空）时该入口无意义，应隐藏。
///
/// 入口现在收在「功能设置」这个折叠分组里（默认收起），所以断言前要先点开它。
void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AppFnConnectionSettings.resetForTest();
    AppFnConnectionSettings.ensureLoaded();
  });

  tearDown(() {
    AppFnConnectionSettings.resetForTest();
  });

  Future<void> pumpPage(WidgetTester tester) async {
    // SettingsPage.build 同步读取 AppFnConnectionSettings.lastFnId，单次 pump 即可。
    // 页面含常驻动画，不能用 pumpAndSettle（会超时）。
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: SettingsPage())),
    );
    await tester.pump();
  }

  /// 点开「功能设置」折叠分组（收起时的副标题当锚点，避免和分组标题重名）。
  Future<void> expandFeatureSection(WidgetTester tester) async {
    final header = find.text('音量 · 元数据 · 启动 · 缓存 · DLNA');
    expect(header, findsOneWidget);
    await tester.tap(header);
    await tester.pump();
    // 展开是 AnimatedSize 滑出来的（180ms）。
    await tester.pump(const Duration(milliseconds: 250));
  }

  testWidgets('lastFnId 非空（FNID 连接）→ 显示 FN Connect 入口', (tester) async {
    AppFnConnectionSettings.lastFnId = 'myid';

    await pumpPage(tester);
    await expandFeatureSection(tester);
    expect(find.text('FN Connect'), findsOneWidget);
  });

  testWidgets('lastFnId 为空（链接直连）→ 隐藏 FN Connect 入口', (tester) async {
    AppFnConnectionSettings.lastFnId = null;

    await pumpPage(tester);
    await expandFeatureSection(tester);
    expect(find.text('FN Connect'), findsNothing);
  });

  testWidgets('收起时不渲染任何子项（FN Connect / 音量设置都不在树里）', (tester) async {
    AppFnConnectionSettings.lastFnId = 'myid';

    await pumpPage(tester);
    expect(find.text('FN Connect'), findsNothing);
    expect(find.text('音量设置'), findsNothing);
  });

  testWidgets('其他功能项不受影响（音量设置仍在）', (tester) async {
    AppFnConnectionSettings.lastFnId = null;

    await pumpPage(tester);
    await expandFeatureSection(tester);
    // 锚点原来是「播放器控制」，那一项已经搬到「我的 → 主题外观」里了。
    // 这条用例要验的是「FN Connect 隐藏时不误伤同单元的其它项」，
    // 换一个还留在「功能」里的条目当锚点即可。
    expect(find.text('音量设置'), findsOneWidget);
    expect(find.text('FN Connect'), findsNothing);
  });
}
