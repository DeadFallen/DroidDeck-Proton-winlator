# Главный индекс работ: Winlator / Proton / Redmi 14C

Этот документ — единственная точка входа для выбора следующей задачи. Направления независимы: не переносить задачи, выводы и статусы между репозиториями без явной технической зависимости.

## Цель устройства

Winlator на Redmi 14C (8/256, Android 16 / HyperOS 3, ARM64, MediaTek MT6768/MT6769, Mali). Без root, без разблокировки загрузчика, без замены системного драйвера. Оптимизация должна быть общей, а не набором патчей под отдельные игры.

## Жёсткие рабочие ограничения

- Не устанавливать промежуточные APK/WCP.
- Не запускать полную сборку Wine/Proton ради одной диагностики.
- Не получать лог одного шага полной сборки Wine, если он может превышать 87 000 строк. В таком случае попросить пользователя скачать именно этот лог и прикрепить.
- Другие логи получать только в пределах 87 000 строк на действие; предпочтительны фильтрованные diagnostics.
- Не собирать релизный WCP до завершения compile-only/unit checks и согласованного плана устройства.
- Winlator сам поставляет FEX. Не собирать, не вендорить и не упаковывать FEX в Proton.
- Не путать FEX и Box64. Не переносить Box64-патчи без доказательств.
- Не объявлять FSYNC рабочим по одному CI: нужен runtime-тест на Redmi 14C.
- Любое направление менять только в его репозитории и документировать там.

## Карта направлений

| ID | Направление | Репозиторий / ветка | Статус | Что входит |
|---|---|---|---|---|
| A | Winlator Android/native | [Winlator-Ludashi-redmi14c](https://github.com/DeadFallen/Winlator-Ludashi-redmi14c/tree/5.0), `5.0` | Отдельный roadmap | JNI, память, потоки, EGL/DisplayX, Vulkan, Mali, CPU/translators, RAM, стабильность |
| B | Proton/Wine Android port | [DroidDeck-Proton-winlator](https://github.com/DeadFallen/DroidDeck-Proton-winlator/tree/fsync-registry-owner-recovery), `fsync-registry-owner-recovery` | Активное основное направление | Развитие уже используемого DroidDeck-Proton 11-19.2 для Winlator: Wine 11.19 Android/ARM64EC integration, synchronization, build system, compatibility and WCP contract |
| C | FSYNC / ESYNC | Тот же Proton repo, отдельные design/tests/workflows | Исходниковая интеграция и host/NDK проверки частично пройдены; device runtime и matched performance A/B ещё не пройдены | Проверить errno capability probe и подтверждение wineserver FSYNC init на Redmi 14C; затем проверить waiter/wake paths. ESYNC отдельно после FSYNC |
| D | FEX runtime compatibility for FSYNC | FEX поставляется Winlator; аудит отражён в Proton docs | Условно разрешено в рамках FSYNC | Проверять FEX 2612 только на конкретной границе Wine FSYNC/ARM64EC/runtime; патчить только при воспроизводимом дефекте. Не делать общий FEX audit и не менять runtime ради гипотетической оптимизации |
| E | PanVK custom driver | Отдельный PanVK fork | Эксперимент / изолировано | Winlator WCP only; артефакты и высокое потребление памяти не закрыты; не смешивать с системным Mali и Wine FSYNC |

## Порядок работы сейчас

1. Продолжать направление C: после новой диагностики получить результат FUTEX_WAIT_BITSET probe и подтверждение FSYNC init; затем runtime-проверить waiter/wake paths на Redmi 14C с фактическим FEX 2612.
2. Если runtime-трассы укажут на проблему на границе Wine FSYNC ↔ ARM64EC/FEX, разрешён точечный аудит направления D и минимальный патч в FEX/Winlator repo с отдельным compile/test доказательством.
3. Не исследовать FEX futex_waitv passthrough как объяснение Wine FSYNC без доказательства: Wine Android FSYNC использует обычные futex wait/wake операции; FEX guest Linux futex_waitv — другой syscall path.
4. Продолжить направление B: аудит и подготовка Proton/Wine 11.19 для Winlator. Не начинать full build без отдельной причины.
5. Направление A вести только по собственному Winlator roadmap, не затаскивать туда Proton/FEX изменения.
6. Направление E не использовать как средство исправления Wine synchronization; PanVK sync_fd не равен DRM timeline FSYNC.

## Границы ответственности и зависимости

- Winlator отвечает за Android app/container, поставку runtime components и интеграцию драйверов.
- Proton/Wine отвечает за Windows API/runtime, Android port и ARM64EC/WoW64 integration.
- FSYNC/ESYNC — механизмы синхронизации Wine; реализация FSYNC находится в Proton/Wine. FEX может быть проверен как runtime-зависимость на интеграционной границе, но не заменяет Wine FSYNC.
- FEX — внешний x86/x86-64 translation runtime, который Winlator уже предоставляет. Proton должен корректно с ним взаимодействовать, но не поставлять его повторно. Изменения FEX допустимы только при воспроизводимом дефекте, мешающем FSYNC.
- PanVK — отдельный Vulkan driver experiment; он не заменяет Mali system driver и не является обязательной зависимостью Proton.

## Документы по направлениям

- [FEX compatibility roadmap (заморожено)](fex-redmi14c-optimization-roadmap.md)
- [Android ARM64EC port audit](android-arm64ec-port-audit.md)
- [Android FSYNC futex emulation design](android-fsync-futex-emulation-design.md)
- [Android patch compatibility](android-patch-compatibility.md)
- [Winlator WCP contract](winlator-wcp.md)

## Правило обновления статуса

После каждого законченного шага обновлять документ именно своего направления и этот индекс только если изменились приоритет, зависимость или статус. В отчёте пользователю всегда указывать: направление (A–E), конкретное изменение, проверку/доказательство, следующий шаг. Не выдавать план за выполненную работу.
