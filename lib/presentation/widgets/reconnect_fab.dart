import 'package:flutter/foundation.dart' show AsyncCallback;
import 'package:flutter/material.dart';

class ReconnectFab extends StatelessWidget {
  const ReconnectFab({super.key, required this.onPressed});

  final AsyncCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    const double visualSize = 40;
    const double tapTargetSize = 48;
    return Semantics(
      button: true,
      container: true,
      label: '再接続',
      child: Tooltip(
        message: '再接続',
        child: SizedBox(
          width: tapTargetSize,
          height: tapTargetSize,
          child: Center(
            child: SizedBox(
              width: visualSize,
              height: visualSize,
              child: Material(
                color: theme.colorScheme.errorContainer.withValues(alpha: 0.55),
                surfaceTintColor: Colors.transparent,
                shape: const CircleBorder(),
                elevation: 6,
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () => onPressed(),
                  customBorder: const CircleBorder(),
                  child: Center(
                    child: Icon(
                      Icons.refresh,
                      size: 22,
                      color: theme.colorScheme.onErrorContainer,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
