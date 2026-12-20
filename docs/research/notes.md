# Research Notes — 15 еженедельных карточек

Дата: 2026-12-20 · Версия: 0.1 (каркас) · Автор: студент курса «Мобильные приложения IoT систем»

> **Это личная работа студента** (силлабус §21). Каркас подготовлен по шаблону §21.3: темы, ключевые слова,
> издания и опорные работы недели взяты из силлабуса. Источник, пункты 1–5 и особенно п. 4 «Ограничение»
> (собственное наблюдение) и п. 5 «Связь с проектом» заполняет студент — здесь ничего не выдумано.
> Подсказка для п. 5: у каждой недели указан компонент проекта, с которым удобно связать статью.

## Неделя 1 — Mobile IoT: архитектурные парадигмы

> **Тема.** Роль мобильных устройств в архитектуре IoT: от клиента к граничному узлу.
> **Ключевые слова:** `mobile IoT architecture`, `smartphone as IoT gateway`, `IoT reference architecture survey`.
> **Издания:** IEEE Internet of Things Journal, IEEE Communications Surveys & Tutorials, ACM Computing Surveys.
> **Опорные работы:** W. Shi et al. «Edge Computing: Vision and Challenges», IEEE IoT Journal, 2016; M. Satyanarayanan, «The Emergence of Edge Computing», IEEE Computer, 2017.
> **Вопрос для размышления:** авторы 2016–2017 гг. предсказывали смещение вычислений к краю. Что из этого реализовалось к настоящему времени, а что — нет? Почему?

*Компонент проекта для п. 5:* docs/architecture/system.md (роль телефона: монитор + provisioner + BLE-шлюз)

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]

## Неделя 2 — Обработка потоков данных на мобильных устройствах

> **Тема.** Модели потоковой обработки, энергоэффективность вычислений на смартфоне.
> **Ключевые слова:** `mobile stream processing`, `energy-efficient data processing smartphone`, `on-device data reduction IoT`.
> **Издания:** IEEE Transactions on Mobile Computing, ACM MobiSys/SenSys proceedings.
> **Вопрос:** какие вычисления выгоднее выполнить на телефоне, а какие — передать в облако, с точки зрения суммарного энергопотребления системы?

*Компонент проекта для п. 5:* mobile/lib/core/streams, core/pipeline (throttle, dedupe на телефоне)

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]

## Неделя 3 — Human factors и UX в IoT-интерфейсах

> **Тема.** Восприятие неопределённости состояния, доверие пользователя к IoT-системе.
> **Ключевые слова:** `smart home usability study`, `IoT user trust`, `uncertainty visualization`, `end-user IoT control`.
> **Издания:** ACM CHI, ACM UbiComp/IMWUT, International Journal of Human-Computer Studies.
> **Вопрос:** какие ошибки интерфейса приводят к тому, что пользователь неверно понимает состояние физического устройства? Как это измеряли исследователи?

*Компонент проекта для п. 5:* статусы «Данные устарели», «Было: в сети», тексты команд (docs/user-manual.md)

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]

## Неделя 4 — Архитектура мобильных приложений и техдолг

> **Тема.** Архитектурные паттерны мобильных приложений, эмпирические исследования их влияния на сопровождаемость.
> **Ключевые слова:** `mobile app architecture empirical study`, `technical debt mobile`, `MVVM Clean Architecture evaluation`, `Flutter architecture study`.
> **Издания:** IEEE Software, Empirical Software Engineering, ICSE/MSR proceedings.
> **Вопрос:** есть ли эмпирические данные о том, что слоистая архитектура снижает стоимость изменений? Как это измеряют?

*Компонент проекта для п. 5:* docs/architecture/mobile.md (0 файлов UI при смене транспорта)

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]

## Неделя 5 — API-дизайн и эволюция интерфейсов

> **Тема.** Эволюция REST API, обратная совместимость, влияние на клиентов.
> **Ключевые слова:** `web API evolution study`, `breaking changes API clients`, `REST API design IoT`.
> **Издания:** Empirical Software Engineering, IEEE Transactions on Software Engineering, ICWS.
> **Вопрос:** какова доля изменений API, ломающих клиентов, по эмпирическим данным? Какие практики снижают этот показатель?

*Компонент проекта для п. 5:* docs/api/README.md (версионирование /api/v1, добавляющие изменения)

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]

## Неделя 6 — Безопасность аутентификации в IoT

> **Тема.** Модели аутентификации устройств и пользователей в IoT, анализ уязвимостей.
> **Ключевые слова:** `IoT authentication survey`, `IoT device identity`, `cloud IoT platform security analysis`, `BOLA API vulnerability`.
> **Издания:** IEEE Communications Surveys & Tutorials, USENIX Security, ACM CCS, NDSS.
> **Вопрос:** какие классы уязвимостей аутентификации чаще всего обнаруживаются в коммерческих IoT-платформах? Есть ли систематические исследования?

*Компонент проекта для п. 5:* refresh-ротация, BOLA (docs/security/threat-model.md T-02, T-13)

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]

## Неделя 7 — Протоколы прикладного уровня IoT

> **Тема.** Сравнительный анализ MQTT, CoAP, AMQP, HTTP по производительности и энергопотреблению.
> **Ключевые слова:** `MQTT CoAP performance comparison`, `IoT protocol energy evaluation`, `MQTT 5 features analysis`, `MQTT-SN`.
> **Издания:** IEEE IoT Journal, Sensors (MDPI), IEEE Access.
> **Вопрос:** при каких условиях CoAP превосходит MQTT? Совпадают ли выводы разных экспериментальных исследований и почему могут расходиться?

*Компонент проекта для п. 5:* docs/architecture/mqtt-topics.md (QoS 0 для телеметрии, 1 для команд)

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]

## Неделя 8 — Real-time системы и Mobile Edge Computing

> **Тема.** MEC, offloading вычислений, гарантии задержки.
> **Ключевые слова:** `mobile edge computing survey`, `computation offloading`, `latency-aware IoT`, `MEC 5G`.
> **Издания:** IEEE Communications Surveys & Tutorials, IEEE Network, IEEE Transactions on Mobile Computing.
> **Опорная работа:** обзорные статьи по MEC в IEEE COMST (проверить актуальный выпуск).
> **Вопрос:** какие задачи имеет смысл выгружать на edge, а какие — нет? Какова точка безубыточности по энергии и задержке?

*Компонент проекта для п. 5:* WS-хаб + Redis fan-out (docs/final/bench-ws.txt)

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]

## Неделя 9 — BLE: производительность, энергия, безопасность

> **Тема.** Экспериментальные исследования BLE: пропускная способность, задержка, срок службы батареи, уязвимости.
> **Ключевые слова:** `BLE performance evaluation`, `BLE energy model`, `BLE security vulnerabilities`, `BLE pairing attacks`, `BLE mesh`.
> **Издания:** IEEE IoT Journal, Sensors (MDPI), ACM SenSys, USENIX Security (для атак).
> **Вопрос:** какие практические атаки на BLE описаны в литературе и какие контрмеры доступны разработчику приложения (а не производителю чипа)?

*Компонент проекта для п. 5:* AES-GCM-конверт поверх BLE, счётчик против replay (Lab 8, 10)

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]

## Неделя 10 — Time-series: хранение, сжатие, визуализация

> **Тема.** Специализированные СУБД временных рядов, алгоритмы сжатия и downsampling.
> **Ключевые слова:** `time series database benchmark`, `time series compression Gorilla`, `downsampling visualization LTTB`, `anomaly detection time series survey`.
> **Опорные работы:** T. Pelkonen et al. «Gorilla: A Fast, Scalable, In-Memory Time Series Database», VLDB, 2015; S. Steinarsson, «Downsampling Time Series for Visual Representation», MSc thesis, University of Iceland, 2013.
> **Вопрос:** какого коэффициента сжатия достигают современные подходы для телеметрии и за счёт каких свойств данных?

*Компонент проекта для п. 5:* TimescaleDB: сжатие 15,9×, LTTB (docs/architecture/database.md)

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]

## Неделя 11 — Provisioning и onboarding IoT-устройств

> **Тема.** Протоколы ввода устройств в эксплуатацию, безопасность и удобство.
> **Ключевые слова:** `IoT device onboarding security`, `secure provisioning IoT`, `Matter commissioning`, `zero-touch provisioning`, `usability of IoT setup`.
> **Издания:** IEEE Security & Privacy, ACM CCS, SOUPS (usable security).
> **Вопрос:** существует ли протокол, одновременно безопасный и удобный? Какие компромиссы выявлены исследователями?

*Компонент проекта для п. 5:* QR + BLE + proof-of-presence (docs/architecture/provisioning-sequence.md)

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]

## Неделя 12 — Уведомления, внимание пользователя, alert fatigue

> **Тема.** Исследования восприятия уведомлений, прерываний, alarm management.
> **Ключевые слова:** `mobile notification overload`, `interruptibility`, `alarm fatigue`, `notification management study`.
> **Издания:** ACM CHI, ACM IMWUT/UbiComp, Human Factors.
> **Вопрос:** какое число уведомлений в сутки исследователи считают порогом раздражения? Какие стратегии снижения нагрузки эмпирически эффективны?

*Компонент проекта для п. 5:* гистерезис + cooldown: 116 → 5,3 push за 4 ч (docs/lab11/debounce.txt)

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]

## Неделя 13 — Безопасность и приватность IoT

> **Тема.** Утечки данных, реидентификация по телеметрии, приватность умного дома.
> **Ключевые слова:** `smart home privacy inference`, `IoT traffic analysis`, `NILM non-intrusive load monitoring privacy`, `IoT security survey`, `differential privacy IoT`.
> **Издания:** PETS (Privacy Enhancing Technologies), USENIX Security, ACM CCS, IEEE S&P.
> **Вопрос:** какой объём информации о жильцах можно извлечь из зашифрованного сетевого трафика умного дома? Какие защитные меры предлагаются?

*Компонент проекта для п. 5:* T-15/T-18 threat model: присутствие дома по телеметрии

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]

## Неделя 14 — Offline-first, репликация, разрешение конфликтов

> **Тема.** Согласованность данных в слабосвязанных системах, CRDT, локальное-первично.
> **Ключевые слова:** `local-first software`, `CRDT`, `eventual consistency mobile`, `offline-first synchronization`, `conflict resolution replicated data`.
> **Опорные работы:** M. Kleppmann et al. «Local-First Software: You Own Your Data, in spite of the Cloud», Onward! 2019; M. Shapiro et al. «Conflict-Free Replicated Data Types», SSS, 2011.
> **Вопрос:** применимы ли CRDT к управлению физическими устройствами? Где они помогают, а где принципиально не работают?

*Компонент проекта для п. 5:* outbox, server-authoritative / version / LWW (docs/architecture/offline-sync.md)

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]

## Неделя 15 — Перспективные направления

> **Тема (на выбор):** TinyML, AIoT, Federated Learning, Digital Twins, 5G/6G для IoT, Matter/Thread.
> **Ключевые слова:** `TinyML survey`, `federated learning IoT`, `digital twin architecture`, `6G IoT vision`, `on-device machine learning`.
> **Опорные работы:** B. McMahan et al. «Communication-Efficient Learning of Deep Networks from Decentralized Data», AISTATS, 2017; K. Bonawitz et al. «Towards Federated Learning at Scale: System Design», MLSys, 2019; P. Warden, D. Situnayake, *TinyML*, O'Reilly, 2019.
> **Вопрос:** какие из перспективных технологий готовы к промышленному применению сегодня, а какие остаются исследовательскими? Обоснуйте критерии зрелости.

*Компонент проекта для п. 5:* энергорасчёт батарейного датчика (docs/architecture/iot.md)

**Источник:** [ЗАПОЛНИТЬ: авторы, название, издание, год, DOI]  
**Тип:** [survey / experimental / position / system paper]

1. **Проблема.** [ЗАПОЛНИТЬ]
2. **Подход.** [ЗАПОЛНИТЬ]
3. **Оценка.** [ЗАПОЛНИТЬ]
4. **Ограничение (своё наблюдение).** [ЗАПОЛНИТЬ]
5. **Связь с моим проектом.** [ЗАПОЛНИТЬ]
