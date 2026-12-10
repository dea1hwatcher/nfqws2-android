### Изменения в v3.3.2:

RU

- Проверка DNS: эталон берётся из ответов самого прогона, резолверы проверяются параллельно — тест укладывается в отведённое время
- DoT (порт 853) проверяется с настоящей цепочкой сертификатов: перехват виден как «MITM», а не как «блок», отсутствие корневых сертификатов в системе больше не выдаётся за блокировку
- Подмена DNS определяется по чужому IP в ответе, а не только по виду ответа
- TCP 16–20 КБ: показывается килобайт, на котором оборвалась сессия, и отдельно отличаются сбой TLS и недоступность
- Новая вкладка «Telegram»: проверка дата-центров DC1–DC5 и скорости медиа
- Новый тест «Белый SNI»: для заблокированного оператора подбирается имя, которое фильтр пропускает
- Редирект на чужой сайт считается признаком заглушки, а не успешным ответом
- У каждой вкладки свой лимит времени, поэтому обход не обрывается на середине

EN

- DNS check: the reference answer is measured by the run itself and resolvers are probed in parallel, so the test fits its time budget
- DoT (port 853) is verified against the real certificate chain: interception shows as MITM rather than a block, and a missing system trust store is no longer reported as blocking
- DNS substitution is detected by a foreign IP in the answer, not by the shape of the answer alone
- TCP 16–20 KB: the kilobyte where the session died is reported, with a TLS failure kept apart from an unreachable host
- New Telegram tab: DC1–DC5 checks and media speed
- New "White SNI" test: for a blocked operator it finds a name the filter lets through
- A redirect to another site counts as a stub, not as a successful answer
- Each tab has its own time budget, so a sweep is no longer cut short

### Изменения в v3.3.1:

RU

- Исправлено применение стратегий с большим набором параметров («Argument list too long»)

EN

- Fixed applying strategies with a large parameter set ("Argument list too long")

### Изменения в v3.3.0:

RU

- Обновления стратегий и списков
- Обновление WebUI
- Добавлены проверки ТСПУ

EN

- Updated strategies and lists
- Updated WebUI
- Added TSPU diagnostics

### Изменения в v3.2.4:

RU

- Обновление стратегий

EN

- Strategies update

### Изменения в v3.2.3:

RU

- Фиксы WebUI и движка

EN

- WebUI and engine fixes

### Изменения в v3.2.2:

RU

- Улучшен Умный режим

EN

- Improved Smart mode

### Изменения в v3.2.1:

RU

- Добавлены стратегии youtube_ws и youtube_ws2;
- В умном режиме (smart.conf, SMART_CONF_VER=30) добавлен профиль tls_meta для доменов Meta
- Удален патч для YouTube

EN

- Added youtube_ws and youtube_ws2 strategies
- Added dedicated tls_meta smart-mode profile (SMART_CONF_VER=30) for Meta domains
- Nuked YouTube patch

### Изменения в v3.2.0:

RU

- Восстановлена корректная упаковка META-INF
- Оптимизирован состав модуля
- Исправлены ошибки WebUI

EN

- Restored META-INF packaging in installer and CI workflows
- Trimmed module footprint
- Fixed WebUI errors

### Изменения в v3.1.5:

RU

- Фиксы по исследованию circumvolve
- Прочие исправления

EN

- Circumvolve research fixes
- Other fixes

### Изменения в v3.1.4:

RU

- Обновление бинарников nfqws2 (v1.0.8)
- Исправление задержки при выборе стратегии и перезапуске процесса nfqws2
- Оптимизация и исправление ошибок

EN

- Update nfqws2 binaries (v1.0.8)
- Fix delay at strategy selection and daemon restart
- Optimization and bug fixes

### Изменения в v3.1.3:

RU

- Оптимизация и исправление ошибок

EN

- Optimization and bug fixes

### Изменения в v3.1.2:

RU

- Синхронизация с исходниками zapret2
- Исправления и улучшения

EN

- Synchronized with latest zapret2 sources
- Fixes and improvements

### Изменения в v3.1.1:

RU

- Оптимизация листов и файлов стратегий

EN

- Lists and strategies files optimization

### Изменения в v3.1.0:

RU

- Добавлен Патч для YouTube —  отдельный режим обработки при особо тяжелых блокировках. Не включать без  необходимости!
- 34 новые стратегии (Flowseal 1.10.4,), обновлена alt11 с фиксом для Discord,
- Прочие исправления и улучшения

EN

- Added YouTube patch: a separate profile for heavy blocks of TSPU. Don`t turn on unnecessary
- 34 new strategies (Flowseal 1.10.4), updated alt11 with Discord fix.
- Other fixes and enchantments

### Изменения в v3.0.3:

RU

- Исправлено ложное отключение обхода при активных вызовах по Wi-Fi
- Устранены задержки и буферизация YouTube
- Синхронизация с апстримом zapret2

EN

- Fixed false bypass pause on active Wi-Fi Calling (VoWiFi IPsec interface)
- Eliminated YouTube buffering stalls
- Upstream sync with zapret2

### Изменения в v3.0.2:

RU

- Исправлена ошибка «LUA SHUTDOWN»
- Полная очистка данных модуля  при удалении через KernelSU / APatch / Magisk
- Синхронизация с апстримом zapret2
- Обновление стратегии hardcorp74

EN

- Fixed "LUA SHUTDOWN" error 
- Module data cleanup (/data/adb/nfqws2) upon uninstall via KernelSU / APatch / Magisk
- Upstream sync with zapret2
- Updated hardcorp74 strategy

### Изменения в v3.0.1:

RU

- Добавлено описание режимов работы скрытия модуля

EN

- Added root module hiding description

### Изменения в v3.0.0:

RU

- Новые стратегии: z2r_rocket, Universal V13, fake_disorder, rostelecom и z_attacker
- Исправлена работа голосовых каналов Discord 
- Обновлен умный режим
- Добавлено скрытие процесса модуля от рут-детекторов
Возвращена поддержка legacy версий Magisk
Оптимизация WebUI и исправления ошибок

EN

- New strategies: z2r_rocket, Universal V13, fake_disorder, rostelecom, z_attacker
- Fixed Discord Voice channel
- Updated smart mode 
- Added root detection hide
- Restored legacy Magisk support
- WebUI optimizations, bug fixes

### Изменения в v2.2.1:

RU

- Добавлена стратегия из nzapret
- Фиксы движка zapret2

EN

- Added nzapret strategy
- zapret2 engine fixes

### Изменения в v2.2.0:

RU

- Добавлены стратегии для ТСПУ Турции
- Добавлено README_EN
- Исправлена Точка доступа с nfqws2 на Exynos
- Прочие исправления и улучшения

EN

- Added strategies for Turkey's DPI
- Added README_EN
- Fixed Access point with nfqws2 on Exynos devices
- Other fixes and enchantments

### Изменения в v2.1.1:

- Оптимизация WebUI, обновление бинарников zapret2

### Изменения в v2.1.0:

- Фиксы WebUI

### Изменения в v2.0.5:

- Синхронизация с upstream `dpi-detector` (Rust v5.0.0-alpha.21)
- Исправления ошибок и повышение стабильности

### Изменения в v2.0.4:

- Синхронизация с апстримом zapret2
- Исправления и улучшения 

### Изменения в v2.0.3:

- Поддержка рабочих профилей Android (Shelter, Island, Insular, Dual Apps, Private Space) 
- Фикс изоляции трафика при применении исключения обработки процессом nfqws2 приложения
- Фикс отображения статуса модуля в рут-менеджерах (KernelSU, Magisk, APatch)
- Исправления и улучшения

### Изменения в v2.0.2:

- Редизайн экрана «Умный режим» в едином стиле интерфейса
- Исправлено включение умного режима из WebUI
- Исправления ошибок и повышение стабильности

### Изменения в v2.0.1:

- Улучшения умного режима
- Остановка работы при белых списках
- Улучшения в WebUI

### Изменения в v2.0.0:
- Умный режим: автоподбирает стратегию из ограниченного пула стратегий
- Улучшения классического автоподбора
- Фиксы WebUI
- Исправления и улучшения

### Изменения в v1.13.0:

- Починен список приложений

### Изменения в v1.12.0:

- Устранен конфликт MTProto/WebProxy с nfqws2

### Изменения в v1.11.0:

- Фикс dpi-detector
- Фиксы автоподбора стратегий
- Оптимизация размера модуля

### Изменения в v1.10.0:

- Автоматическая пауза обхода при активном VPN
- Выбор папки экспорта логов и резервных копий
- Дедупликатор строк в редакторе списков с автоматическим подсчетом удаленных повторов
- Фиксы и улучшения

### Изменения в v1.9.6:

- Переключатель «Точка доступа с nfqws2» вынесен на главный экран под «Блокировать QUIC»
- Material Design 3 переключатели для параметров в Настройках («Стратегии по сетям», «Отключение анимаций»)
- Монолитное объединение контейнеров групп настроек в единые карточки (по аналогии с фильтром приложений)
- Устранено дублирование пункта отключения анимаций из шторки «Тема оформления», убрано избыточное описание

### Изменения в v1.9.5:

- Поддержка раздачи интернета (Wi-Fi Hotspot, USB-модем, Bluetooth): перехват транзитного трафика в цепочке FORWARD mangle (nfqws_fwd), защита от утечек и блокировка QUIC
- Переключатель раздачи интернета (ENABLE_HOTSPOT) в настройках модуля и WebUI
- Привязка и кэширование стратегий по сетям (NET_STRATEGY): автоматическое запоминание выбранной стратегии отдельно для каждой Wi-Fi сети (по SSID) и мобильного оператора
- Автопереключение стратегий при смене сети на сохранённую для новой сети (в фоне через Netlink ip monitor)
- Твик net.ipv4.tcp_timestamps = 1 для корректной работы десинхронизации/сплиттинга без сброса сессий ТСПУ
- Новые CLI-команды: current-network, list-net-strategies, clear-net-strategies

### Изменения в v1.9.0:

- Автоматическая сборка бинарников nfqws2 для Android (arm, arm64, x86, x86_64) в CI с оптимизацией -Oz
- Экспорт логов и резервной копии через системный файловый менеджер Android (File Picker / Share / ACTION_SEND)
- Восстановление резервной копии из любого выбранного .tar архива
- Фильтр системных и пользовательских приложений в окне выбора приложений
- Монохромная тема оформления Material 3 с поддержкой чистого чёрного AMOLED
- Анимация нажатия и морфинга контейнеров карточек и списков
- Отображение потребления оперативной памяти (ОЗУ / RSS) процессом nfqws2 в диагностике
- Настройка отключения анимаций с мгновенными переходами между экранами
- Приведение заголовков шторок и диалогов к стандарту типографики Material Design 3 (Regular 400)
- Исправлено сохранение параметра --fastpath-workaround при импорте стратегий
- Исправлено отображение сетевой информации на экране проверки DPI

### Изменения в v1.8.1:

- фикс стратегий

### Изменения в v1.8.0:

- добавлен автоподбор стратегий

### Изменения в v1.7.0:

- фиксы dpi-detector

### Изменения в v1.6.7:

- пофикшены галочки чекбоксов

### Изменения в v1.6.6:

- починено слипание контейнеров в списке приложений

### Изменения в v1.6.5:

- исправление работы фильтра приложений

### Изменения в v1.6.4:

- оптимизация кода
- оптимизациия работы WebUI
