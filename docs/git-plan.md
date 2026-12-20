# План веток и коммитов

Одна ветка на лабу, PR `lab-0N → main`, небольшие осмысленные коммиты.

## lab-01

1. `chore: структура монорепозитория, .gitignore, README`
1. `chore: docker-compose стенд + smoke.sh`
1. `feat(theme): светлая/тёмная тема, StatusColors`
1. `feat(ui): DeviceCard`
1. `feat(ui): адаптивный DeviceListScreen, мок-данные, pull-to-refresh`
1. `feat(ui): shimmer и анимации`
1. `ci: GitHub Actions analyze + test`
1. `test: DeviceCard 4 статуса`

## lab-02

1. `feat(domain): freezed-сущности`
1. `feat(parser): TelemetryParser с 10 проверками`
1. `feat(streams): dedupe, movingWindow, gapDetector, throttle`
1. `feat(rules): гистерезис и EWMA`
1. `feat(pipeline): TelemetryPipeline + метрики`
1. `feat(cli): telemetry_cli + бенчмарк`
1. `test: 37 unit-тестов`
1. `docs: отчёт lab02`

## lab-03

1. `refactor: feature-first структура`
1. `feat(devices): DeviceRepository + MockDeviceRepository`
1. `feat(router): go_router + StatefulShellRoute + guard`
1. `feat(ui): экраны и 5 состояний`
1. `feat(ui): actuator с переходными состояниями`
1. `feat: deep links`
1. `test: widget + golden`

## lab-04

1. `feat(network): dio, таймауты, логирование без секретов`
1. `feat(data): DTO + мапперы`
1. `feat(network): ApiErrorMapper, Retry, CircuitBreaker`
1. `feat(data): DeviceRepositoryImpl — замена мока (1 строка)`
1. `feat(ui): история с keyset-пагинацией`
1. `test: сетевой слой`

## lab-05

1. `feat(auth): TokenStore, AuthRemoteDataSource`
1. `feat(auth): AuthInterceptor с мьютексом`
1. `feat(auth): экраны входа/регистрации, guard`
1. `feat(auth): роли, биометрия, logout, сессии`
1. `test: auth`
1. `docs: security report`

## lab-06

1. `chore(mqtt): ACL, passwd, TLS`
1. `feat(mqtt): MqttTelemetrySource`
1. `feat(mqtt): команды с ack и таймаутом`
1. `feat: lifecycle и реконнект`
1. `feat(sim): lab_device с LWT и идемпотентностью`
1. `test: mqtt`
1. `docs: эксперименты`

## lab-07

1. `feat(backend): WS-хаб, Redis fan-out`
1. `feat(realtime): WsRealtimeSource, catch-up`
1. `feat(ui): подписка по видимости, throttling`
1. `feat(diag): latency, гистограмма`
1. `test: ws`
1. `docs: lab07-realtime`
