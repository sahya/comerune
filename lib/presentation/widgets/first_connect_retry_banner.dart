import 'package:flutter/material.dart';

import '../strings/app_strings.dart';

/// Tells that the first connection failed and is being tried again, while it
/// still has not shown any comment (Issue #1035).
class FirstConnectRetryBanner extends StatelessWidget {
  const FirstConnectRetryBanner({
    super.key,
    required this.retryCount,
    required this.maxRetries,
  });

  /// Which retry is running or being waited for, from 1.
  final int retryCount;
  final int maxRetries;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    // The label leaves out the count, so a screen reader reads the banner out
    // once instead of on every retry.
    return Semantics(
      container: true,
      liveRegion: true,
      label: AppStrings.connection.retryingFirstConnect,
      excludeSemantics: true,
      child: Container(
        width: double.infinity,
        color: theme.colorScheme.surfaceContainerHighest,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: <Widget>[
            const SizedBox.square(
              dimension: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                AppStrings.connection.retryingFirstConnectWithCount(
                  retryCount,
                  maxRetries,
                ),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurface,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
