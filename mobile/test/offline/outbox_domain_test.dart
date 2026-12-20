// Lab 12: автомат outbox, классификация ошибок, backoff, TTL, конфликты (чистый домен).
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile/core/errors/app_failure.dart';
import 'package:mobile/features/sync/domain/conflicts.dart';
import 'package:mobile/features/sync/domain/outbox.dart';
import 'package:mobile/features/sync/domain/sync_errors.dart';

final t0 = DateTime.utc(2026, 12, 8, 12);

OutboxEntry entry({OutboxStatus status = OutboxStatus.queued, DateTime? expiresAt}) => OutboxEntry(
      id: 'e1',
      seq: 1,
      kind: OutboxKind.command,
      deviceId: 'dev-000',
      type: 'relay',
      payload: const {'params': {'on': true}},
      createdAt: t0,
      expiresAt: expiresAt,
      status: status,
    );

/// Random, который всегда даёт максимум — детерминированный backoff.
class MaxRandom implements Random {
  @override
  int nextInt(int max) => max - 1;
  @override
  double nextDouble() => 1;
  @override
  bool nextBool() => true;
}

void main() {
  group('автомат outbox', () {
    test('все разрешённые переходы проходят', () {
      for (final from in OutboxStatus.values) {
        for (final to in outboxTransitions[from]!) {
          expect(entry(status: from).moveTo(to, at: t0).status, to, reason: '${from.name}→${to.name}');
        }
      }
    });

    test('запрещённые переходы — исключение (ошибка программы, а не сети)', () {
      const illegal = [
        (OutboxStatus.queued, OutboxStatus.sent), // нельзя «отправить» без sending
        (OutboxStatus.queued, OutboxStatus.confirmed),
        (OutboxStatus.sent, OutboxStatus.queued), // ушедшую команду не повторяем
        (OutboxStatus.sent, OutboxStatus.cancelled), // ушедшую — уже не отменить
        (OutboxStatus.confirmed, OutboxStatus.queued),
        (OutboxStatus.expired, OutboxStatus.sending),
        (OutboxStatus.cancelled, OutboxStatus.queued),
        (OutboxStatus.failed, OutboxStatus.queued),
      ];
      for (final (from, to) in illegal) {
        expect(() => entry(status: from).moveTo(to, at: t0), throwsA(isA<IllegalOutboxTransition>()),
            reason: '${from.name}→${to.name}');
      }
    });

    test('терминальные и ожидающие состояния', () {
      expect(OutboxStatus.values.where((s) => s.isPending),
          [OutboxStatus.queued, OutboxStatus.sending, OutboxStatus.sent]);
      for (final s in [OutboxStatus.confirmed, OutboxStatus.failed, OutboxStatus.expired, OutboxStatus.cancelled]) {
        expect(s.isTerminal, isTrue);
        expect(outboxTransitions[s], isEmpty);
      }
    });

    test('тексты статусов: expired — не «выполнено», failed — с причиной', () {
      expect(OutboxStatus.queued.text, 'Будет отправлено при появлении сети');
      expect(OutboxStatus.expired.text, 'Устройство не ответило / команда просрочена');
      final f = entry(status: OutboxStatus.sending).moveTo(OutboxStatus.failed, at: t0, lastError: 'реле заклинило');
      expect(f.statusText, 'Устройство сообщило об ошибке: реле заклинило');
    });

    test('moveTo сохраняет данные и обновляет attempts/next_attempt_at/last_error', () {
      final e = entry(status: OutboxStatus.sending).moveTo(OutboxStatus.queued,
          at: t0, attempts: 3, nextAttemptAt: t0.add(const Duration(seconds: 8)), lastError: 'сеть');
      expect((e.attempts, e.nextAttemptAt, e.lastError), (3, t0.add(const Duration(seconds: 8)), 'сеть'));
      expect(e.payload, {'params': {'on': true}});
      expect(e.isDueAt(t0), isFalse);
      expect(e.isDueAt(t0.add(const Duration(seconds: 8))), isTrue);
      expect(e.moveTo(OutboxStatus.sending, at: t0, clearError: true).lastError, isNull);
    });
  });

  group('TTL команд', () {
    test('по типу: relay 120 с, identify 30 с, reboot 10 мин', () {
      expect(commandTtl('relay'), const Duration(seconds: 120));
      expect(commandTtl('identify'), const Duration(seconds: 30));
      expect(commandTtl('reboot'), const Duration(minutes: 10));
    });

    test('граница: в момент expires_at команда уже просрочена', () {
      final e = entry(expiresAt: t0.add(const Duration(seconds: 120)));
      expect(e.isExpiredAt(t0.add(const Duration(seconds: 119))), isFalse);
      expect(e.isExpiredAt(t0.add(const Duration(seconds: 120))), isTrue);
      expect(entry().isExpiredAt(t0.add(const Duration(days: 30))), isFalse, reason: 'конфигурация — без TTL');
    });
  });

  group('классификация ошибок', () {
    ClassifiedError c(Object e) => classifyOutboxError(e);

    test('сеть, таймаут, 5xx, неизвестная — устранимые и останавливают push', () {
      for (final e in [
        const NetworkFailure(),
        const NetworkFailure(isTimeout: true),
        const ServerFailure(statusCode: 503),
        const UnknownFailure(),
        StateError('x'),
      ]) {
        expect((c(e).kind, c(e).stopsPush), (OutboxErrorClass.retryable, true), reason: '$e');
      }
    });

    test('429 — устранимая, Retry-After сохраняется, другие устройства не блокирует', () {
      final r = c(const ServerFailure(statusCode: 429, retryAfter: Duration(seconds: 42)));
      expect((r.kind, r.retryAfter, r.stopsPush), (OutboxErrorClass.retryable, const Duration(seconds: 42), false));
    });

    test('401 — ждём новую сессию', () {
      expect(c(const UnauthorizedFailure()).kind, OutboxErrorClass.auth);
      expect(c(const UnauthorizedFailure()).stopsPush, isTrue);
    });

    test('400/403/404/422 и 409 command_replay — неустранимые', () {
      for (final e in [
        const ValidationFailure(statusCode: 400),
        const ForbiddenFailure(),
        const NotFoundFailure(),
        const ValidationFailure(statusCode: 422, code: 'stale_command', message: 'Время команды…'),
        const ValidationFailure(statusCode: 409, code: 'command_replay'),
      ]) {
        expect(c(e).kind, OutboxErrorClass.fatal, reason: '$e');
        expect(c(e).stopsPush, isFalse);
      }
      expect(c(const ValidationFailure(statusCode: 422, message: 'Время команды…')).message, 'Время команды…');
    });

    test('409 version_conflict — конфликт с данными сервера, 410 — просрочена', () {
      final r = c(const ValidationFailure(statusCode: 409, code: 'version_conflict', detail: {'version': 4}));
      expect(r.kind, OutboxErrorClass.conflict);
      expect(r.detail, {'version': 4});
      expect(c(const ValidationFailure(statusCode: 410, code: 'expired')).kind, OutboxErrorClass.expired);
    });
  });

  group('RetryPolicy', () {
    test('потолок 2^n·base с ограничением max', () {
      final p = RetryPolicy();
      expect([for (var i = 0; i < 10; i++) p.ceilingFor(i).inSeconds], [2, 4, 8, 16, 32, 64, 128, 256, 300, 300]);
    });

    test('equal jitter: задержка в [ceil/2, ceil]', () {
      final p = RetryPolicy(random: Random(7));
      for (var a = 0; a < 12; a++) {
        final ceil = p.ceilingFor(a);
        for (var i = 0; i < 50; i++) {
          final d = p.delayFor(a);
          expect(d >= ceil ~/ 2 && d <= ceil, isTrue, reason: 'attempt=$a d=$d ceil=$ceil');
        }
      }
    });

    test('Retry-After — нижняя граница задержки', () {
      final p = RetryPolicy(random: MaxRandom());
      expect(p.delayFor(0, retryAfter: const Duration(seconds: 30)), const Duration(seconds: 30));
      expect(p.delayFor(5, retryAfter: const Duration(seconds: 1)), const Duration(seconds: 64));
    });
  });

  group('конфликты конфигурации (4 случая) и LWW имени', () {
    const server = {'threshold_high': 30.0, 'telemetry_interval': 10, 'version': 5};

    test('1. версия не менялась — не конфликт', () {
      expect(configConflicts(server: server, baseVersion: 5, base: {'threshold_high': 25.0}, changes: {'threshold_high': 27.0}), isEmpty);
    });
    test('2. сервер менял другое поле — слияние', () {
      expect(configConflicts(server: server, baseVersion: 4, base: {'threshold_high': 30}, changes: {'threshold_high': 27.0}), isEmpty,
          reason: '30 и 30.0 — одно значение');
    });
    test('3. то же поле на сервере → конфликт', () {
      expect(configConflicts(server: server, baseVersion: 4, base: {'threshold_high': 25.0}, changes: {'threshold_high': 27.0}),
          ['threshold_high']);
    });
    test('4. одинаковое решение на обеих сторонах — не конфликт', () {
      expect(configConflicts(server: server, baseVersion: 4, base: {'threshold_high': 25.0}, changes: {'threshold_high': 30}), isEmpty);
    });
    test('LWW: побеждает более поздняя правка, без меток — запись', () {
      expect(nameWins(serverChangedAt: t0, clientChangedAt: t0.add(const Duration(minutes: 1))), isTrue);
      expect(nameWins(serverChangedAt: t0, clientChangedAt: t0.subtract(const Duration(hours: 2))), isFalse);
      expect(nameWins(serverChangedAt: null, clientChangedAt: t0), isTrue);
    });
  });
}
