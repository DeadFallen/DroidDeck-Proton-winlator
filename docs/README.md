# Документация проекта

- [Главный индекс работ](PROJECT-WORK-INDEX.md) — разделение направлений Winlator, Proton/Wine, FSYNC/ESYNC, FEX и PanVK; приоритеты и границы ответственности. Использовать перед началом любой новой задачи.

- [FEX-Emu: roadmap оптимизации для Winlator / Redmi 14C](fex-redmi14c-optimization-roadmap.md) — граница ответственности Winlator/FEX и Proton, инвентаризация внешнего FEX runtime, этапы проверки интеграции и оптимизации.
- [Android ARM64EC port audit](android-arm64ec-port-audit.md) — статус Android/Bionic-порта, совместимость патчей и требования к Winlator WCP.
- [Android FSYNC futex emulation design](android-fsync-futex-emulation-design.md) — архитектура Android FSYNC без DRM timeline syncobj.
- [Android patch compatibility](android-patch-compatibility.md) — проверка Android reference patch series на закреплённом Wine source.
- [Winlator WCP](winlator-wcp.md) — требования к структуре и упаковке Winlator component archive.

Статусы в документах различают наличие кода в исходниках и подтверждённую работу на Redmi 14C. Успешная CI-компиляция сама по себе не считается устройственной проверкой.
