import 'package:flutter/material.dart';

/// One line of text that, when it does not fit, drops the middle instead of
/// the end, so a filename keeps its extension: `holiday_phot…2026_final.jpg`.
class MiddleEllipsisText extends StatefulWidget {
  const MiddleEllipsisText(this.text, {super.key, this.style});

  final String text;
  final TextStyle? style;

  @override
  State<MiddleEllipsisText> createState() => _MiddleEllipsisTextState();
}

/// Everything the shortened text depends on.
typedef _Fit = ({
  String text,
  TextStyle style,
  double maxWidth,
  TextDirection direction,
  TextScaler scaler,
});

class _MiddleEllipsisTextState extends State<MiddleEllipsisText> {
  // Finding the cut lays the text out several times, and a progress card
  // rebuilds many times a second with the same filename.
  _Fit? _fitted;
  String _shown = '';

  @override
  void initState() {
    super.initState();
    PaintingBinding.instance.systemFonts.addListener(_forget);
  }

  @override
  void dispose() {
    PaintingBinding.instance.systemFonts.removeListener(_forget);
    super.dispose();
  }

  void _forget() => setState(() => _fitted = null);

  @override
  Widget build(BuildContext context) {
    final resolved = DefaultTextStyle.of(context).style.merge(widget.style);
    final direction = Directionality.of(context);
    final scaler = MediaQuery.textScalerOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final fit = (
          text: widget.text,
          style: resolved,
          maxWidth: constraints.maxWidth,
          direction: direction,
          scaler: scaler,
        );
        if (fit != _fitted) {
          _fitted = fit;
          _shown = constraints.maxWidth.isFinite
              ? _shortenToFit(fit)
              : widget.text;
        }
        return Semantics(
          label: widget.text,
          excludeSemantics: true,
          child: Text(
            _shown,
            style: widget.style,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.clip,
          ),
        );
      },
    );
  }

  static String _shortenToFit(_Fit fit) {
    final painter = TextPainter(
      textDirection: fit.direction,
      textScaler: fit.scaler,
      maxLines: 1,
    );
    double widthOf(String candidate) {
      painter
        ..text = TextSpan(text: candidate, style: fit.style)
        ..layout();
      return painter.width;
    }

    try {
      final width = widthOf(fit.text);
      if (width <= fit.maxWidth) return fit.text;
      // Whole characters: half of an emoji is not valid text and cannot be
      // laid out at all.
      final characters = fit.text.characters.toList(growable: false);
      // Characters kept around the ellipsis, the tail getting the larger half.
      String shorten(int kept) {
        final tail = (kept + 1) ~/ 2 + (kept > 8 ? 2 : 0);
        final head = kept - tail;
        return '${characters.take(head < 0 ? 0 : head).join()}…'
            '${characters.skip(characters.length - tail).join()}';
      }

      bool fits(int kept) => widthOf(shorten(kept)) <= fit.maxWidth;

      // The answer lies in low..high. The share of the text that has room is a
      // close first guess, so step outwards from it until the edge is between
      // two probes, then halve.
      var low = 1;
      var high = characters.length - 1;
      var probe = (characters.length * fit.maxWidth / width).floor() - 1;
      var step = 1;
      bool? last;
      var bracketed = false;
      while (low < high) {
        probe = probe.clamp(low + 1, high);
        final fitted = fits(probe);
        if (fitted) {
          low = probe;
        } else {
          high = probe - 1;
        }
        bracketed = bracketed || (last != null && last != fitted);
        last = fitted;
        if (bracketed) {
          probe = (low + high + 1) ~/ 2;
        } else {
          probe = fitted ? low + step : high + 1 - step;
          step *= 2;
        }
      }
      return shorten(low);
    } finally {
      painter.dispose();
    }
  }
}
