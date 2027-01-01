import 'package:flutter/material.dart';

/// Keep touch targets full size even with large system fonts.
class NavigationTabs<T> extends StatelessWidget {
  const NavigationTabs({
    super.key,
    required this.options,
    required this.selected,
    required this.onChanged,
  });
  final Map<T, String> options;
  final T selected;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colors.outlineVariant)),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        primary: false,
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(
          children: [
            for (final item in options.entries)
              Semantics(
                selected: item.key == selected,
                button: true,
                child: InkWell(
                  onTap: () => onChanged(item.key),
                  child: Container(
                    constraints: const BoxConstraints(
                      minHeight: 48,
                      minWidth: 48,
                    ),
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    decoration: BoxDecoration(
                      border: Border(
                        bottom: BorderSide(
                          width: 2,
                          color: item.key == selected
                              ? colors.primary
                              : Colors.transparent,
                        ),
                      ),
                    ),
                    child: Text(
                      item.value,
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: item.key == selected
                            ? colors.primary
                            : colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
