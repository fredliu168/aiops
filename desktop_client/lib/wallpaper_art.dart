part of 'main.dart';

/// The desktop and the picker use the same artwork, including the photo crop.
class _WallpaperArt extends StatelessWidget {
  const _WallpaperArt({required this.preset});

  final String preset;

  @override
  Widget build(BuildContext context) {
    if (preset == 'neopanic') {
      return SizedBox.expand(
        child: SvgPicture.asset(
          'assets/neopanic-wallpaper.svg',
          fit: BoxFit.cover,
          excludeFromSemantics: true,
        ),
      );
    }
    if (preset == 'dusk' || preset == 'sonoma') {
      return SizedBox.expand(
        child: CustomPaint(painter: _LandscapePainter(preset), isComplex: true),
      );
    }

    // Only the first 1664 rows of the 4096 × 2160 source contain the photo.
    return SizedBox.expand(
      child: FittedBox(
        fit: BoxFit.cover,
        clipBehavior: Clip.hardEdge,
        child: SizedBox(
          width: 4096,
          height: 1664,
          child: ClipRect(
            child: OverflowBox(
              alignment: Alignment.topCenter,
              maxHeight: 2160,
              child: Image.asset(
                'assets/golden-gate-photo.png',
                width: 4096,
                height: 2160,
                fit: BoxFit.fill,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LandscapePainter extends CustomPainter {
  const _LandscapePainter(this.preset);

  final String preset;

  @override
  void paint(ui.Canvas canvas, ui.Size size) {
    if (size.isEmpty) return;
    // Keep the crests in the same relative positions at every aspect ratio.
    canvas.save();
    try {
      canvas.scale(size.width / 1000, size.height / 500);
      if (preset == 'dusk') {
        _dusk(canvas);
      } else {
        _sonoma(canvas);
      }
    } finally {
      // The picker paints several thumbnails on the same canvas.
      canvas.restore();
    }
  }

  static void _layer(
    ui.Canvas canvas,
    ui.Path ridge,
    ui.Offset from,
    ui.Offset to,
    List<int> colors,
  ) {
    ridge
      ..lineTo(1000, 500)
      ..lineTo(0, 500)
      ..close();
    canvas.drawPath(
      ridge,
      ui.Paint()
        ..shader = ui.Gradient.linear(
          from,
          to,
          colors.map(Color.new).toList(),
          List<double>.generate(colors.length, (i) => i / (colors.length - 1)),
        ),
    );
  }

  void _dusk(ui.Canvas canvas) {
    _layer(
      canvas,
      ui.Path()..lineTo(1000, 0),
      const Offset(0, 0),
      const Offset(960, 375),
      [0xffcbd5e0, 0xffdcd5d9, 0xffeedbd7],
    );
    _layer(
      canvas,
      ui.Path()
        ..moveTo(0, 285)
        ..cubicTo(139, 297, 200, 209, 377, 221)
        ..cubicTo(540, 231, 585, 96, 715, 101)
        ..cubicTo(812, 104, 924, 190, 1000, 186),
      const Offset(300, 91),
      const Offset(400, 399),
      [0xffd49a99, 0xffc492a2, 0xffaa8fa9],
    );
    _layer(
      canvas,
      ui.Path()
        ..moveTo(0, 399)
        ..cubicTo(136, 389, 236, 379, 397, 285)
        ..cubicTo(562, 189, 619, 157, 716, 181)
        ..cubicTo(812, 204, 876, 302, 1000, 277),
      const Offset(570, 167),
      const Offset(529, 486),
      [0xffe3b5a9, 0xffc9a3a8, 0xff9d8aab],
    );
    _layer(
      canvas,
      ui.Path()
        ..moveTo(0, 312)
        ..cubicTo(90, 299, 185, 414, 316, 388)
        ..cubicTo(460, 360, 549, 291, 661, 303)
        ..cubicTo(778, 316, 859, 454, 1000, 448),
      const Offset(460, 293),
      const Offset(444, 566),
      [0xff5c6d91, 0xff818eac, 0xffadb4ca],
    );
  }

  void _sonoma(ui.Canvas canvas) {
    _layer(
      canvas,
      ui.Path()..lineTo(1000, 0),
      const Offset(730, -100),
      const Offset(849, 228),
      [0xffd5e0ff, 0xffaebeff, 0xff7794fc],
    );
    _layer(
      canvas,
      ui.Path()
        ..moveTo(0, 0)
        ..lineTo(634, 0)
        ..cubicTo(802, 18, 921, 18, 1000, 60),
      const Offset(905, -32),
      const Offset(827, 126),
      [0xff849aff, 0xffb3b6ff, 0xff7e95fc],
    );
    _layer(
      canvas,
      ui.Path()
        ..moveTo(0, 0)
        ..lineTo(449, 0)
        ..cubicTo(712, 24, 808, 10, 1000, 168),
      const Offset(738, 0),
      const Offset(640, 272),
      [0xff6679ff, 0xff967df5, 0xffd389d4, 0xfff1b99c],
    );
    _layer(
      canvas,
      ui.Path()
        ..moveTo(0, 0)
        ..lineTo(301, 0)
        ..cubicTo(514, 39, 593, 98, 741, 202)
        ..cubicTo(891, 308, 961, 278, 1000, 116),
      const Offset(418, -23),
      const Offset(372, 232),
      [0xffee566d, 0xfff57858, 0xffefae5c],
    );
    _layer(
      canvas,
      ui.Path()
        ..moveTo(0, 21)
        ..cubicTo(173, 108, 394, 126, 564, 206)
        ..cubicTo(783, 310, 913, 351, 1000, 118),
      const Offset(105, 53),
      const Offset(796, 319),
      [0xfff06953, 0xffce413b, 0xff983126, 0xff662d24],
    );
    _layer(
      canvas,
      ui.Path()
        ..moveTo(0, 354)
        ..cubicTo(481, 356, 642, 186, 830, 239)
        ..cubicTo(913, 263, 966, 233, 1000, 114),
      const Offset(861, 291),
      const Offset(1000, 189),
      [0xff254514, 0xff658307, 0xffbbcc26],
    );
    _layer(
      canvas,
      ui.Path()
        ..moveTo(0, 62)
        ..cubicTo(241, 137, 378, 164, 563, 242)
        ..cubicTo(737, 315, 885, 381, 1000, 247),
      const Offset(640, 238),
      const Offset(551, 471),
      [0xff133c19, 0xff285916, 0xff78a31c, 0xffafcd27],
    );
    _layer(
      canvas,
      ui.Path()
        ..moveTo(0, 308)
        ..cubicTo(186, 209, 368, 404, 532, 349)
        ..cubicTo(708, 290, 805, 534, 1000, 393),
      const Offset(370, 291),
      const Offset(330, 510),
      [0xff3a700a, 0xff8ebc1a, 0xffc7e338],
    );
    _layer(
      canvas,
      ui.Path()
        ..moveTo(0, 331)
        ..cubicTo(286, 216, 272, 440, 520, 409)
        ..cubicTo(711, 386, 797, 532, 1000, 444),
      const Offset(149, 453),
      const Offset(655, 520),
      [0xffc8e837, 0xff719f08, 0xff477806, 0xff82ad15],
    );
    _layer(
      canvas,
      ui.Path()
        ..moveTo(0, 403)
        ..cubicTo(157, 290, 186, 325, 322, 393)
        ..cubicTo(438, 451, 439, 510, 630, 479)
        ..cubicTo(798, 451, 911, 500, 1000, 500),
      const Offset(203, 341),
      const Offset(180, 519),
      [0xffdbed3e, 0xffa8cc13, 0xff427001],
    );
    _layer(
      canvas,
      ui.Path()
        ..moveTo(0, 492)
        ..cubicTo(101, 362, 199, 393, 265, 444)
        ..cubicTo(371, 526, 484, 378, 658, 500)
        ..lineTo(1000, 500),
      const Offset(270, 399),
      const Offset(307, 538),
      [0xff73a809, 0xffd5eb3b, 0xff98c113],
    );
  }

  @override
  bool shouldRepaint(_LandscapePainter oldDelegate) =>
      oldDelegate.preset != preset;
}
