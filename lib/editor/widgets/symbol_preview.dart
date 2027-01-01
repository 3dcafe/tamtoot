import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../../core/opencode/tools.dart'
    show SymbolLocation, editorDeclarationComment;

class SymbolPreview {
  Timer? _timer;
  OverlayEntry? _entry;
  int _epoch = 0;

  void hide() {
    _epoch++;
    _timer?.cancel();
    _entry?.remove();
    _entry?.dispose();
    _entry = null;
  }

  void schedule(
    BuildContext context,
    Offset global, {
    required bool touch,
    required Future<(String, SymbolLocation)?> Function() resolve,
  }) {
    hide();
    final epoch = _epoch;
    _timer = Timer(Duration(milliseconds: touch ? 100 : 450), () async {
      if (!context.mounted) return;
      try {
        final target = await resolve();
        if (target == null || epoch != _epoch) return;
        final doc = await editorDeclarationComment(target.$1, target.$2);
        if (doc == null || epoch != _epoch || !context.mounted) return;
        if (ModalRoute.of(context)?.isCurrent == false) return;
        final overlay = Overlay.of(context);
        if (!overlay.mounted) return;
        final box = overlay.context.findRenderObject() as RenderBox;
        final pos = box.globalToLocal(global);
        final media = MediaQuery.of(context);
        final bottom =
            box.size.height -
            media.viewInsets.bottom -
            media.padding.bottom -
            8;
        final top = media.padding.top + 8;
        final width = math.min(360.0, box.size.width - 24);
        if (width < 100 || bottom - top < 80) return;
        final above = pos.dy - top > bottom - pos.dy;
        final anchor = (pos.dy + (above ? -26 : 26))
            .clamp(top, bottom)
            .toDouble();
        final entry = OverlayEntry(
          builder: (_) => Positioned(
            left: (pos.dx - 36)
                .clamp(12.0, box.size.width - width - 12)
                .toDouble(),
            width: width,
            top: above ? null : anchor,
            bottom: above ? box.size.height - anchor : null,
            child: IgnorePointer(
              child: Material(
                elevation: 6,
                borderRadius: BorderRadius.circular(10),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: above ? anchor - top : bottom - anchor,
                  ),
                  child: SingleChildScrollView(
                    primary: false,
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          target.$2.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.bold),
                        ),
                        const SizedBox(height: 4),
                        Text(doc, maxLines: 6, overflow: TextOverflow.ellipsis),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        overlay.insert(entry);
        _entry = entry;
        if (touch) _timer = Timer(const Duration(seconds: 7), hide);
      } on Exception {
        // Documentation is optional while the index is rebuilding.
      }
    });
  }
}
