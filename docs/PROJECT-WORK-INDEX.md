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
| B | Proton/Wine Android port | [DroidDeck-Proton-winlator](https://github.com/DeadFallen/DroidDeck-Proton-winlator/tree/android-fsync-wait-registry), `android-fsync-wait-registry` | Активное основное направление | Wine 11.19 Android/ARM64EC integration, build system, Winlator compatibility, WCP contract |
| C | FSYNC / ESYNC | Тот же Proton repo, отдельные design/tests/workflows | Статическая работа частично пройдена; device runtime не пройден | Android futex wait emulation, Wine server + ntdll wiring, tests, затем FSYNC device test; ESYNC отдельно после FSYNC |
| D | FEX runtime compatibility audit | FEX поставляется Winlator; аудит отражён в Proton docs | **ПАУЗА ПО УКАЗАНИЮ ПОЛЬЗОВАТЕЛЯ** | Никаких новых FEX исследований, патчей, экспериментов или сборок до отдельного возобновления |
| E | PanVK custom driver | Отдельный PanVK fork | Эксперимент / изолировано | Winlator WCP only; артефакты и высокое потребление памяти не закрыты; не смешивать с системным Mali и Wine FSYNC |

## Порядок работы сейчас

1. **Не трогать направление D (FEX).** Сохранить его документы и существующие результаты как архивную точку состояния.
2. Продолжить направление B: аудит и подготовка Proton/Wine 11.19 для Winlator. Не начинать full build без отдельной причины.
3. В направлении C завершать только независимые статические проверки FSYNC. Устройство пока не тестировало текущую реализацию; не ставить статус ready.
4. Направление A вести только по собственному Winlator roadmap, не затаскивать туда Proton/FEX изменения.
5. Направление E не использовать как средство исправления Wine synchronization; PanVK sync_fd не равен DRM timeline FSYNC.

## Границы ответственности и зависимости

- Winlator отвечает за Android app/container, поставку runtime components и интеграцию драйверов.
- Proton/Wine отвечает за Windows API/runtime, Android port и ARM64EC/WoW64 integration.
- FSYNC/ESYNC — механизмы синхронизации Wine; они находятся в Proton/Wine направлении, а не являются задачей FEX или PanVK.
- FEX — внешний x86/x86-64 translation runtime, который Winlator уже предоставляет. Proton должен корректно с ним взаимодействовать, но не поставлять его повторно.
- PanVK — отдельный Vulkan driver experiment; он не заменяет Mali system driver и не является обязательной зависимостью Proton.

## Документы по направлениям

- [FEX compatibility roadmap (заморожено)](fex-redmi14c-optimization-roadmap.md)
- [Android ARM64EC port audit](android-arm64ec-port-audit.md)
- [Android FSYNC futex emulation design](android-fsync-futex-emulation-design.md)
- [Android patch compatibility](android-patch-compatibility.md)
- [Winlator WCP contract](winlator-wcp.md)

## Правило обновления статуса

После каждого законченного шага обновлять документ именно своего направления и этот индекс только если изменились приоритет, зависимость или статус. В отчёте пользователю всегда указывать: направление (A–E), конкретное изменение, проверку/доказательство, следующий шаг. Не выдавать план за выполненную работу.
