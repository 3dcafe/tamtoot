import 'package:flutter/material.dart';
import '../app/ide_session.dart';
import '../workspace/layout/dock_layout.dart';

class DockView extends StatelessWidget {
  const DockView({
    super.key,
    required this.session,
    required this.node,
    this.mobile,
    required this.documents,
    required this.panel,
  });
  final IdeSession session;
  final DockNode node;
  final ({bool side, bool tools, bool narrow})? mobile;
  final Widget Function(String) panel;
  final Widget Function(String) documents;
  @override
  Widget build(BuildContext context) {
    final n = node;
    Widget child(DockNode node) => DockView(
      session: session,
      node: node,
      mobile: mobile,
      documents: documents,
      panel: panel,
    );
    if (!session.layout.isVisible(n)) return const SizedBox.shrink();
    if (n is DocumentNode) return documents(n.id);
    if (n is PanelNode) return panel(n.panel);
    if (n is TabNode) {
      final panels = n.panels
          .where((p) => !session.layout.hidden.contains(p))
          .toList();
      final active = panels.contains(n.active) ? n.active : panels.first;
      return ColoredBox(
        color: Color(session.theme.color('panel')),
        child: Column(
          children: [
            SizedBox(
              height: mobile == null ? 36 : 40,
              child: Row(
                children: [
                  Expanded(
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      children: [
                        for (final id in panels)
                          InkWell(
                            onTap: () => session.run(
                              'layout.activate',
                              MapEntry(n.id, id),
                            ),
                            child: Container(
                              padding: EdgeInsets.symmetric(
                                horizontal: mobile == null ? 18 : 10,
                              ),
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                border: Border(
                                  bottom: BorderSide(
                                    width: 2,
                                    color: active == id
                                        ? Color(session.theme.color('accent'))
                                        : Colors.transparent,
                                  ),
                                ),
                              ),
                              child: Text(
                                '${id[0].toUpperCase()}${id.substring(1)}',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: Color(
                                    session.theme.color(
                                      active == id ? 'foreground' : 'muted',
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (mobile != null && active == 'output')
                    IconButton(
                      key: const ValueKey('output-clear'),
                      tooltip: 'Clear output',
                      onPressed: session.output.isEmpty
                          ? null
                          : session.clearOutput,
                      icon: const Icon(Icons.delete_sweep_outlined, size: 19),
                    ),
                ],
              ),
            ),
            Expanded(child: panel(active)),
          ],
        ),
      );
    }
    final split = n as SplitNode;
    if (!session.layout.isVisible(split.first)) return child(split.second);
    if (!session.layout.isVisible(split.second)) return child(split.first);
    return LayoutBuilder(
      builder: (context, constraints) {
        final horizontal = split.axis == 'horizontal';
        final available =
            (horizontal ? constraints.maxWidth : constraints.maxHeight) - 10;
        if (available <= 0) return const SizedBox.shrink();
        final first = available * split.ratio;
        final divider = Semantics(
          key: ValueKey('resize-${split.id}'),
          label: 'Resize ${split.id}',
          child: MouseRegion(
            cursor: horizontal
                ? SystemMouseCursors.resizeLeftRight
                : SystemMouseCursors.resizeUpDown,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragUpdate: horizontal
                  ? (e) => session.run(
                      'layout.resize',
                      MapEntry(split.id, split.ratio + e.delta.dx / available),
                    )
                  : null,
              onVerticalDragUpdate: !horizontal
                  ? (e) => session.run(
                      'layout.resize',
                      MapEntry(split.id, split.ratio + e.delta.dy / available),
                    )
                  : null,
              onDoubleTap: () => session.run('layout.reset'),
              child: SizedBox(
                width: horizontal ? 10 : null,
                height: horizontal ? null : 10,
                child: Center(
                  child: Container(
                    width: horizontal ? 1 : null,
                    height: horizontal ? null : 1,
                    color: Color(session.theme.color('border')),
                  ),
                ),
              ),
            ),
          ),
        );
        final mode = mobile;
        final sidebar =
            horizontal &&
            split.first is PanelNode &&
            (split.first as PanelNode).panel == 'explorer';
        final tools = !horizontal && split.second is TabNode;
        if (mode != null && (sidebar || tools)) {
          final show = sidebar ? mode.side : mode.tools;
          final full = sidebar
              ? mode.narrow || constraints.maxWidth < 600
              : constraints.maxHeight < 320;
          final extent = sidebar ? constraints.maxWidth : constraints.maxHeight;
          final panelSize = full
              ? extent
              : sidebar
              ? first.clamp(280.0, extent - 280).toDouble()
              : (available - first).clamp(120.0, extent - 180).toDouble();
          final gap = show && !full ? panelSize + 10 : 0.0;
          // Keep the editor, draft and scroll controllers mounted across toggles.
          Widget pane(bool visible, DockNode node) => ExcludeFocus(
            excluding: !visible,
            child: Offstage(
              offstage: !visible,
              child: TickerMode(enabled: visible, child: child(node)),
            ),
          );
          return Stack(
            children: [
              Positioned.fill(
                left: sidebar ? gap : 0,
                bottom: tools ? gap : 0,
                child: pane(
                  !show || !full,
                  sidebar ? split.second : split.first,
                ),
              ),
              Positioned(
                left: 0,
                bottom: 0,
                top: sidebar ? 0 : null,
                right: tools ? 0 : null,
                width: sidebar ? panelSize : null,
                height: tools ? panelSize : null,
                child: pane(show, sidebar ? split.first : split.second),
              ),
              if (show && !full)
                Positioned(
                  left: sidebar ? panelSize : 0,
                  right: tools ? 0 : null,
                  top: sidebar ? 0 : null,
                  bottom: tools ? panelSize : 0,
                  child: divider,
                ),
            ],
          );
        }
        return Flex(
          direction: horizontal ? Axis.horizontal : Axis.vertical,
          children: [
            SizedBox(
              width: horizontal ? first : null,
              height: horizontal ? null : first,
              child: child(split.first),
            ),
            divider,
            Expanded(child: child(split.second)),
          ],
        );
      },
    );
  }
}
