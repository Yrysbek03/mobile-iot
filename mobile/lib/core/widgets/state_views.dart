import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../errors/app_failure.dart';

class EmptyView extends StatelessWidget {
  const EmptyView({
    super.key,
    required this.title,
    required this.hint,
    this.icon = Icons.sensors_off_outlined,
    this.action,
  });

  final String title;
  final String hint;
  final IconData icon;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Center(
      key: const ValueKey('state-empty'),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 72, color: t.colorScheme.outline),
            const SizedBox(height: 16),
            Text(title, style: t.textTheme.titleMedium, textAlign: TextAlign.center),
            const SizedBox(height: 8),
            Text(hint, style: t.textTheme.bodyMedium, textAlign: TextAlign.center),
            if (action != null) ...[const SizedBox(height: 16), action!],
          ],
        ),
      ),
    );
  }
}

/// Экран ошибки: понятный текст + «Повторить» + request_id для поддержки.
class ErrorView extends StatelessWidget {
  const ErrorView({super.key, required this.error, this.onRetry});

  final Object error;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final f = asFailure(error);
    final t = Theme.of(context);
    return Center(
      key: const ValueKey('state-error'),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.error_outline, size: 64, color: t.colorScheme.error),
            const SizedBox(height: 16),
            Text(f.userMessage,
                style: t.textTheme.titleMedium, textAlign: TextAlign.center),
            if (f.requestId != null) ...[
              const SizedBox(height: 8),
              SelectableText('Код для поддержки: ${f.requestId}',
                  style: t.textTheme.bodySmall),
              TextButton.icon(
                onPressed: () =>
                    Clipboard.setData(ClipboardData(text: f.requestId!)),
                icon: const Icon(Icons.copy, size: 16),
                label: const Text('Скопировать код'),
              ),
            ],
            if (onRetry != null) ...[
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh),
                label: const Text('Повторить'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class OfflineBanner extends StatelessWidget {
  const OfflineBanner({super.key, required this.message});
  final String message;

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    return Material(
      key: const ValueKey('offline-banner'),
      color: s.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          children: [
            Icon(Icons.wifi_off, color: s.onTertiaryContainer, size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: Text(message,
                  style: TextStyle(color: s.onTertiaryContainer)),
            ),
          ],
        ),
      ),
    );
  }
}
