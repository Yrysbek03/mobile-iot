# Лабораторная работа 7. Real-Time Telemetry (WebSocket)

**Цель.** Real-time слой через backend-WebSocket: подписка по видимости, catch-up после разрыва, защита UI от высокочастотных данных.

Файлы этой лабы: результаты команд `*.txt` и `screenshots/` — рядом с этим отчётом (`docs/lab07/`).

## Что реализовано

- Backend (backend_patches/app/realtime/ws_hub.py): протокол auth/subscribe/unsubscribe/pong, проверка владения устройствами (BOLA), лимит 50 подписок, ping каждые 20 с, server_ts, fan-out между инстансами через Redis pub/sub; тесты pytest.
- WsRealtimeSource: токен первым сообщением (не в URL), автомат disconnected/connecting/catchingUp/connected/backoff (+ polling), heartbeat watchdog 45 с, реконнект backoff + jitter, защита от событий старого соединения (generation).
- Catch-up: live буферизуется с момента подключения, затем GET /telemetry?since=<lastTs>, затем сброс буфера через дедупликацию — без дыр и дублей на стыке.
- Подписка по видимости: VisibilityRegistry — карточки регистрируются при построении (GridView.builder, cacheExtent 0), экран детали — «фокус» на одно устройство; debounce 300 мс; diff subscribe/unsubscribe.
- Throttling: карточки 4 Гц (throttleLatest 250 мс), график хранит все точки (кольцевой буфер 600 — защита от OOM) и перерисовывается 2 Гц. --dart-define=THROTTLE=false для эксперимента.
- Индикатор соединения в AppBar с состояниями и tooltip; lifecycle: paused → закрыть WS, resumed → reconnect + catch-up.
- Latency: backend→UI (now - server_ts) и device→UI (now - ts) — p50/p95 и гистограмма на экране диагностики.
- Graceful degradation: после 3 неудач — polling REST раз в 30 с с уведомлением в индикаторе.
- scripts/experiments.py ws-load — 100 одновременных соединений, p95 доставки.
- Тесты test/realtime/ws_source_test.dart — 6 (автомат, протокол, catch-up без дыр/дублей, watchdog, polling, backoff).

## Как запустить и проверить

```bash
./run.sh app ws --profile          # замеры только в profile/release
./run.sh app nothrottle --profile  # эксперимент a «без throttling»
./run.sh device --hz 20            # 20 Гц телеметрии
./run.sh exp ws                    # 100 WS-клиентов, p95
docker compose up -d --scale backend=2   # fan-out через Redis
```

## Эксперименты

| # | Эксперимент | Результат |
|---|---|---|
| a | 20 Гц: fps в DevTools без throttling / с throttling | [ЗАПОЛНИТЬ] / [ЗАПОЛНИТЬ] |
| b | Сеть выключена 60 с: backoff, catch-up — дыры/дубли | [ЗАПОЛНИТЬ] |
| c | Рестарт backend: время восстановления соединения | [ЗАПОЛНИТЬ] с |
| d | Трафик за 5 мин: подписка на всё / по видимости (байт, экран диагностики) | [ЗАПОЛНИТЬ] / [ЗАПОЛНИТЬ] (в [ЗАПОЛНИТЬ] раз) |
| e | Latency device→UI, 30 замеров: p50 / p95 (+ гистограмма — скриншот) | [ЗАПОЛНИТЬ] |
| adv | 100 WS-соединений: p95 доставки | [ЗАПОЛНИТЬ] |

> Риск токена в query-параметре: URL пишется в access-логи прокси/балансировщика и историю, поэтому клиент передаёт токен первым сообщением {"op":"auth"}; query оставлен на сервере только для совместимости.

## Ответы на вопросы защиты

**1. Какая end-to-end latency и из чего складывается?**

Измерено: [ЗАПОЛНИТЬ]. Складывается из: публикации устройства в брокер, доставки брокером ingest'у, валидации и записи в БД, публикации в Redis, fan-out на инстанс, отправки по WS, разбора и throttling в UI (до 250 мс на карточке).

**2. Как избежали дублей на стыке catch-up и live?**

Live-сообщения с момента подключения буферизуются, затем догружается REST since=lastTs, затем буфер сбрасывается — всё через Deduplicator по ключу device|metric|ts. Тест «catch-up после разрыва: нет дыр и нет дублей».

**3. Что происходит при уходе в background и обратно?**

paused/hidden → stop(): WS закрывается, таймеры отменяются. resumed → start(): подключение, auth, subscribe по текущей видимости, catch-up с lastTs, параллельно REST-обновление списка.

**4. Во сколько раз подписка по видимости снизила трафик?**

В [ЗАПОЛНИТЬ] раз (эксперимент d).

**5. Зачем свой heartbeat, если у TCP есть keep-alive?**

TCP keep-alive по умолчанию срабатывает через часы и настраивается ОС, а не приложением; он не обнаруживает «полуоткрытые» соединения после смены сети/NAT быстро. Ping сервера раз в 20 с и watchdog 45 с на клиенте обнаруживают мёртвое соединение за секунды.

**6. Как backend доставит сообщение клиенту на другом инстансе?**

Ingest публикует точку в Redis-канал telemetry:{device_id}; каждый инстанс подписан на telemetry:* и рассылает своим локальным подписчикам. Проверено docker compose --scale backend=2.

**7. Что будет при 20 Гц без throttling?**

Каждое сообщение пересобирает сетку и перерисовывает график — кадры не укладываются в 16 мс, fps падает (замер: [ЗАПОЛНИТЬ]). С throttling — 4 Гц обновлений карточек и 2 Гц графика.
