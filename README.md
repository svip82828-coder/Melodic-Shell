# Melodic Music

飞牛私有云（FNOS）平台的第三方音乐客户端。通过飞牛 NAS 自带的音乐服务 API获取音乐库、播放流和歌词数据，提供完整的在线音乐播放体验。

基于 [NagoMusic](https://github.com/Keduoli03/NagoMusic) 项目深度魔改适配。


## 开源协议

本项目基于上游 [NagoMusic](https://github.com/Keduoli03/NagoMusic) 项目的开源协议发布。

音乐数据匹配功能移植自 [Lyrico](https://github.com/Replica0110/Lyrico)（[Apache License 2.0](https://www.apache.org/licenses/LICENSE-2.0)）：
- 歌词格式（逐字 / 增强逐字 / 逐行 / TTML，含翻译、罗马音）对齐 Lyrico 的 `LrcDocumentFormat`；
- 后端数据源搜索逻辑移植自 [musicdl](https://github.com/CharlesPikachu/musicdl)（在 FnMusicEnhance 中实现）。

## 致谢

- [NagoMusic](https://github.com/Keduoli03/NagoMusic) — 本项目的基础
- [Lyrico](https://github.com/Replica0110/Lyrico) — 音乐数据匹配 / 歌词格式（Apache-2.0）
- [musicdl](https://github.com/CharlesPikachu/musicdl) — 后端数据源搜索代码来源
- [HyperLyric](https://github.com/limczhh/HyperLyric) — 焦点通知 / 灵动岛 API 及 Shizuku 绕过白名单实现等移植来源