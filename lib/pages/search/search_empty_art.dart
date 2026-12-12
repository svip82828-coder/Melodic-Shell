import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 搜索页空态插画：放大镜 + 波形 + 音符 + 唱片。
///
/// 纯矢量画（[CustomPainter]），不引 SVG 依赖，也不占图片资源。配色跟着
/// 主题亮度走：浅色一套暖米，深色一套冷灰，见 [_ArtPalette]。
class SearchEmptyArt extends StatelessWidget {
  const SearchEmptyArt({super.key, this.size = 192});

  final double size;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _SearchArtPainter(dark: dark),
        isComplex: true,
      ),
    );
  }
}

/// 一整套配色。坐标全部按 200×200 的画布写死，绘制前统一缩放。
class _ArtPalette {
  const _ArtPalette({
    required this.glow,
    required this.glowAlpha,
    required this.ring,
    required this.lens,
    required this.bar,
    required this.handle,
    required this.disc,
    required this.note,
    required this.dot,
    required this.hiAlpha,
  });

  final Color glow;
  final double glowAlpha;
  final List<Color> ring;
  final List<Color> lens;
  final List<Color> bar;
  final List<Color> handle;
  final List<Color> disc;
  final Color note;
  final Color dot;
  final double hiAlpha;

  static const _ArtPalette warm = _ArtPalette(
    glow: Color(0xFFFFF1E2),
    glowAlpha: 0.95,
    ring: [Color(0xFFF8EADB), Color(0xFFE6D0B7), Color(0xFFC6AA8E)],
    lens: [Color(0xFFFFFDFA), Color(0xFFF6EADD)],
    bar: [Color(0xFFC9A88A), Color(0xFF8A6A4E)],
    handle: [Color(0xFFDCC5AE), Color(0xFFAE8E78)],
    disc: [Color(0xFFF3E1CC), Color(0xFFC6AB92)],
    note: Color(0xFFC9AC90),
    dot: Color(0xFFD9C4AC),
    hiAlpha: 0.9,
  );

  static const _ArtPalette cool = _ArtPalette(
    glow: Color(0xFF9FC2EC),
    glowAlpha: 0.22,
    ring: [Color(0xFF6E87A0), Color(0xFF56708A), Color(0xFF3A4E63)],
    lens: [Color(0xFF243040), Color(0xFF1A2431)],
    bar: [Color(0xFF8FA6BE), Color(0xFFC3D3E4)],
    handle: [Color(0xFF5A7591), Color(0xFF3C5169)],
    disc: [Color(0xFF2C3A4B), Color(0xFF1E2A38)],
    note: Color(0xFF7E96AF),
    dot: Color(0xFF3E5165),
    hiAlpha: 0.28,
  );
}

class _SearchArtPainter extends CustomPainter {
  _SearchArtPainter({required this.dark});

  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final p = dark ? _ArtPalette.cool : _ArtPalette.warm;
    canvas.save();
    canvas.scale(size.width / 200, size.height / 200);

    _glow(canvas, p);
    _sideBars(canvas, p);
    _disc(canvas, p);
    _handle(canvas, p);
    _ring(canvas, p);
    _lens(canvas, p);
    _wave(canvas, p);
    _notes(canvas, p);
    _dots(canvas, p);

    canvas.restore();
  }

  /// 插画后面那层柔光。深色下图省一点，别把背景照亮成一块灰。
  void _glow(Canvas canvas, _ArtPalette p) {
    const center = Offset(100, 94);
    final paint = Paint()
      ..shader = RadialGradient(
        colors: [
          p.glow.withValues(alpha: p.glowAlpha),
          p.glow.withValues(alpha: 0),
        ],
      ).createShader(Rect.fromCircle(center: center, radius: 78));
    canvas.drawCircle(center, 78, paint);
  }

  /// 两侧渐隐的声波柱。
  void _sideBars(Canvas canvas, _ArtPalette p) {
    const bars = <List<double>>[
      [24, 90, 9, 0.32],
      [31, 85, 19, 0.46],
      [38, 78, 33, 0.60],
      [45, 88, 13, 0.40],
      [152, 88, 13, 0.40],
      [159, 78, 33, 0.60],
      [166, 85, 19, 0.46],
      [173, 90, 9, 0.32],
    ];
    final paint = Paint()..color = p.bar[1];
    for (final b in bars) {
      paint.color = Color.lerp(
        p.bar[1],
        p.bar[0],
        0.35,
      )!.withValues(alpha: b[3]);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(b[0], b[1], 3, b[2]),
          const Radius.circular(1.5),
        ),
        paint,
      );
    }
  }

  /// 左下角那张小唱片。
  void _disc(Canvas canvas, _ArtPalette p) {
    const center = Offset(60, 132);
    canvas.drawCircle(
      center,
      18,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: p.disc,
        ).createShader(Rect.fromCircle(center: center, radius: 18)),
    );
    final hi = Paint()
      ..style = PaintingStyle.stroke
      ..color = Colors.white.withValues(alpha: p.hiAlpha * 0.55);
    canvas.drawCircle(center, 18, hi..strokeWidth = 0.9);
    canvas.drawCircle(center, 11.5, hi..strokeWidth = 0.7);
    canvas.drawCircle(center, 4.6, Paint()..color = p.disc[0]);
    canvas.drawCircle(
      center,
      4.6,
      hi
        ..strokeWidth = 0.8
        ..color = p.ring.last.withValues(alpha: 0.55),
    );
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: 18),
      -math.pi / 2 - 0.15,
      0.62,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = 1.7
        ..color = Colors.white.withValues(alpha: p.hiAlpha),
    );
  }

  /// 45° 的手柄。
  void _handle(Canvas canvas, _ArtPalette p) {
    canvas.save();
    canvas.translate(126, 116);
    canvas.rotate(math.pi / 4);
    final body = RRect.fromRectAndRadius(
      const Rect.fromLTWH(0, 0, 36, 13),
      const Radius.circular(6.5),
    );
    canvas.drawRRect(
      body,
      Paint()
        ..shader = LinearGradient(
          colors: p.handle,
        ).createShader(const Rect.fromLTWH(0, 0, 36, 13)),
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(2, 3, 33, 3.6),
        const Radius.circular(1.8),
      ),
      Paint()..color = Colors.white.withValues(alpha: p.hiAlpha * 0.35),
    );
    canvas.restore();
  }

  /// 镜圈：外白描边 + 渐变粗环 + 左上高光。
  void _ring(Canvas canvas, _ArtPalette p) {
    const center = Offset(100, 89);
    canvas.drawCircle(
      center,
      41.5,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.1
        ..color = Colors.white.withValues(alpha: p.hiAlpha * 0.7),
    );
    canvas.drawCircle(
      center,
      36.5,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 9.5
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: p.ring,
        ).createShader(Rect.fromCircle(center: center, radius: 41)),
    );
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: 41),
      -2.36,
      0.52,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = 2.6
        ..color = Colors.white.withValues(alpha: p.hiAlpha),
    );
  }

  void _lens(Canvas canvas, _ArtPalette p) {
    const center = Offset(100, 89);
    canvas.drawCircle(
      center,
      32,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: p.lens,
        ).createShader(Rect.fromCircle(center: center, radius: 32)),
    );
  }

  /// 镜片里的波形。
  void _wave(Canvas canvas, _ArtPalette p) {
    const heights = [10.0, 20.0, 33.0, 16.0, 27.0, 13.0, 22.0, 9.0];
    final paint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.bottomCenter,
        end: Alignment.topCenter,
        colors: p.bar,
      ).createShader(Rect.fromLTWH(78, 56, 43, 66));
    for (var i = 0; i < heights.length; i++) {
      final x = 78 + i * 5.6;
      final h = heights[i];
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, 89 - h / 2, 3.4, h),
          const Radius.circular(1.7),
        ),
        paint,
      );
    }
  }

  /// 两个八分音符。
  void _notes(Canvas canvas, _ArtPalette p) {
    _note(canvas, const Offset(62, 46), -0.17, 1, p.note);
    _note(canvas, const Offset(142, 52), 0.21, 0.86, p.note);
  }

  void _note(Canvas canvas, Offset at, double rotation, double scale, Color c) {
    canvas.save();
    canvas.translate(at.dx, at.dy);
    canvas.rotate(rotation);
    canvas.scale(scale);
    final paint = Paint()..color = c;
    canvas.save();
    canvas.rotate(-0.31);
    canvas.drawOval(
      Rect.fromCenter(center: Offset.zero, width: 10.8, height: 8.6),
      paint,
    );
    canvas.restore();
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        const Rect.fromLTWH(4.2, -25, 2.3, 25),
        const Radius.circular(1.15),
      ),
      paint,
    );
    final flag = Path()
      ..moveTo(4.2, -25)
      ..cubicTo(11.4, -22.4, 12.4, -18.2, 11.7, -14.4)
      ..cubicTo(10.2, -18.4, 7.5, -20.6, 4.2, -21.2)
      ..close();
    canvas.drawPath(flag, paint);
    canvas.restore();
  }

  /// 零星的小圆点，让画面别太空。
  void _dots(Canvas canvas, _ArtPalette p) {
    final paint = Paint()..color = p.dot.withValues(alpha: 0.55);
    canvas.drawCircle(const Offset(44, 72), 2.2, paint);
    canvas.drawCircle(const Offset(154, 112), 2.6, paint);
    canvas.drawCircle(const Offset(80, 122), 1.7, paint);
    canvas.drawCircle(const Offset(128, 62), 1.6, paint);
  }

  @override
  bool shouldRepaint(covariant _SearchArtPainter oldDelegate) =>
      oldDelegate.dark != dark;
}
