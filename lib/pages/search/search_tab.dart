import 'package:flutter/material.dart';

import 'unified_search_page.dart';

/// 底部导航第 3 项「搜索」。
///
/// 以前这里按当前音乐源分流：选飞牛进飞牛的强类型搜索页，选网易云进网易云
/// 那页，其它源共用一页通用搜索 —— 换源后想搜别家，得先回首页把源换掉，三
/// 页的排版还各不相同。现在收成一页：平台在这一页顶端直接点，点哪个搜哪个。
/// 这一页选的源只影响搜索，不动全局「当前音乐源」，首页不会跟着变。
class SearchTab extends StatelessWidget {
  const SearchTab({super.key});

  @override
  Widget build(BuildContext context) {
    return const UnifiedSearchPage(embedded: true);
  }
}
