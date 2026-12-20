# FEX + Proton: дорожная карта оптимизации для Winlator / Redmi 14C

Дата актуализации: 2026-12-20  
Рабочая ветка: `android-fsync-wait-registry`  
Целевой runtime: Winlator на Redmi 14C (Android 16, 8 ГБ RAM, MediaTek MT6768/MT6769, Mali-G52).  
Базовый Proton: DroidDeck-Proton 11-19.2; Wine source: `The412Banner/proton-wine`, branch `banner-proton/11.19`, ожидаемый commit `d234818bb65b8dd15b5225025cc4f38839543b07`.

> Главный принцип: оптимизируем Proton/Wine в среде Winlator. FEX уже предоставляет сам Winlator. Не дублируем его поставку, сборку или установку внутри Proton. Никаких промежуточных APK/WCP и установок без отдельного согласованного плана.

## 1. Зафиксированная архитектура и границы ответственности

- **Winlator** — Android frontend и runtime; он самостоятельно получает, выбирает и предоставляет FEX.
- **FEX-Emu** — внешняя runtime-зависимость Winlator: x86/x86-64 translation и используемый Winlator ARM64EC/WoW64 backend.
- **Proton/Wine** — наша зона разработки: Windows API, процессы/потоки, WoW64/ARM64EC contract, syscalls, signals/exceptions, memory mappings, synchronization и границы вызовов FEX.
- **DXVK/VKD3D-Proton** — Direct3D translation поверх Vulkan; их поведение анализируется отдельно от CPU translation.
- **Android Bionic/seccomp/MediaTek graphics stack** — ограничения целевой среды.
- **Mali-G52** — целевой GPU. Системный Mali driver остаётся контрольной конфигурацией; PanVK тестируется отдельно и не смешивается с baseline.

### Что мы НЕ делаем по умолчанию

1. Не вендорим FEX в Proton и не создаём второй механизм его установки.
2. Не pin-им, не обновляем и не собираем FEX в этом Proton-репозитории.
3. Не переносим автоматически patch stack FEX или Box64. FEX и Box64 не взаимозаменяемы.
4. Не меняем FEX только ради гипотетического прироста FPS.
5. Не правим FEX, пока измерениями не доказано, что ограничение находится внутри самого FEX, а не в Proton/Wine, Winlator, драйвере или игре.

**Исключение:** если измерения покажут конкретный дефект FEX, можно отдельно исследовать патч/пересборку в репозитории и workflow, которыми управляет Winlator. Это отдельная задача с отдельным обоснованием; не часть обычной сборки Proton.

## 2. Этап 0 — инвентаризация FEX, который предоставляет Winlator

Статус: **[В ОЧЕРЕДИ]**. Это фиксация внешней зависимости, а не подготовка собственной сборки FEX.

- [ ] Определить фактическую версию/commit FEX, которую Winlator устанавливает на целевом устройстве.
- [ ] Определить фактический ABI и доступные runtime-компоненты: x86, x86-64, WoW64/ARM64EC, Vulkan thunk и loader integration.
- [ ] Установить, где Winlator хранит runtime и как Proton получает путь/переменные окружения.
- [ ] Зафиксировать версию Winlator, FEX runtime, ABI, хеши реально используемых бинарников и конфигурацию запуска, если эти сведения доступны без root.
- [ ] Проверить, обновляется ли FEX независимо от Proton и как обнаруживается несовместимое обновление.
- [ ] Если Winlator не раскрывает версию или хеш, явно записать «неизвестно», не подставлять версию из чужого репозитория.

Критерий готовности: имеется достоверная карточка внешнего FEX runtime, предоставляемого Winlator, и понятен контракт его подключения к Proton.

## 3. Этап 1 — Proton/Wine ↔ FEX integration

Статус: **[В ОЧЕРЕДИ]**, после фиксации этапа 0.

- [ ] Сопоставить Wine WoW64/ARM64EC entry points и callbacks с интерфейсом FEX, который реально использует Winlator.
- [ ] Проверить передачу thread state, register/context state, stack и exception state между Wine и FEX.
- [ ] Проверить создание/завершение потоков, suspend/resume, signal delivery и возврат из обработчиков.
- [ ] Проверить executable memory: mmap/mprotect, code-page permissions, self-modifying code и invalidation JIT-кода на границе Wine/FEX.
- [ ] Проверить guest address-space assumptions, 32-bit address limits, shared mappings и поведение при нехватке адресного пространства.
- [ ] Проверить syscall boundary: какие вызовы исполняются через FEX, какие идут напрямую из Wine/Bionic, и как обрабатываются ENOSYS/EPERM/EACCES.
- [ ] Искать glibc-only assumptions в нашем Wine/Proton port; не приписывать их автоматически FEX.

Критерий готовности: документирован контракт интеграции, а тесты x86, x86-64 и ARM64EC/WoW64 проходят без потери контекста, SIGSYS/SIGBUS, зависаний и утечек.

## 4. Этап 2 — Android Bionic, syscalls и seccomp

- [ ] Проверить реальные доступные syscalls из процесса Winlator, а не только наличие syscall в ядре.
- [ ] Отдельно проверить futex/futex_waitv, mmap/mprotect, memfd_create, process_vm_readv/writev, ptrace, openat2, rseq и сигнальные syscall.
- [ ] Учитывать seccomp: наличие syscall в Linux 6.6 не означает, что Android разрешает его приложению.
- [ ] Проверить Bionic ABI, errno, libc symbols и поведение потоков.
- [ ] Для запрещённых вызовов проверить корректные fallback-пути; не обходить ограничения безопасности небезопасными способами.

Критерий готовности: понятна таблица syscall support/errno/fallback именно для Winlator на Redmi 14C.

## 5. Этап 3 — синхронизация Wine и FEX: FSYNC, затем ESYNC

Текущий приоритет проекта.

### FSYNC

- [x] Подтверждено, что на Redmi 14C нет доступного DRM timeline syncobj; DRM-based Android FSYNC reference port напрямую не подходит.
- [x] Выявлено ограничение Android seccomp на futex_waitv для обычного приложения.
- [x] Создан userspace waitv emulation prototype на shared futex.
- [x] Добавлены standalone tests: cross-process shared mmap, wait-any changed index, timeout, notification race.
- [x] Добавлен selective waiter registry, keyed by shared FSYNC object index, с fallback sequence.
- [x] Исправлены устаревшие forward declarations в ntdll integration script.
- [x] Ложные/spurious wakeups теперь перепроверяют состояние объектов и повторно ставят waiter на ожидание с новым поколением слота.
- [x] APC/alertable waits используют global-sequence fallback, поскольку alert fd не является FSYNC shared-memory key.
- [x] Integration CI проверил spurious-wake test и fallback wiring (run 50661509597, commit 87ce3c8).
- [x] Targeted Android ARM64EC compile-only job ранее успешно собрал `dlls/ntdll/unix/fsync.o` (GitHub Actions run 50660333045).
- [x] FSYNC integration validation workflow прошёл все структурные проверки и standalone tests (run 50660333096).
- [x] Compile-only Android ARM64EC workflow успешно собрал `server/fsync.o` и `dlls/ntdll/unix/fsync.o` на актуальном source state (run 50661742187, attempt 2).
- [x] Повторная compile-only проверка актуального FSYNC source state успешно собрала оба объекта `server/fsync.o` и `dlls/ntdll/unix/fsync.o` (run 50666583268).
- [ ] Провести semantic audit: wait-any/wait-all, alertable waits, APC, abandoned mutex, mixed FSYNC/server objects, cross-process, timeout/clock semantics. Отдельно добавлен runtime harness для APC/no-key sequence fallback; он прошёл (run 50666583293).
- [ ] Проверить registry slot reuse, stale wake, generation/owner validation, dead waiter cleanup и spurious wake retry.
- [x] Разделены два случая ложного пробуждения: raw futex wake без изменения поколения просто возвращает waiter к ожиданию; stale registry notification меняет поколение, но при неизменном объекте waiter перевооружает слот и повторно проверяет состояние. Регрессионный тест повторных stale notifications прошёл (run 50667629208, commit 7c8f3ad).
- [x] Добавлен regression test повторного использования того же registry slot: старый object key не будит нового waiter, новый key будит его штатно. Тест прошёл (run 50667741384, commit 76578b8).
- [x] Standalone registry tests покрывают absolute monotonic timeout и передачу `EINTR`; оба сценария прошли в run 50667741384.
- [x] Проверен upstream wait-all flow: он последовательно вызывает `do_single_wait`; Android patch передаёт `obj->shm_idx` для mutex и event, а wiring checks проверяют оба callsite. Это структурная проверка, не runtime proof.
- [x] Проверен server-side abandoned-mutex notifier hook: `fsync_abandon_mutex()` уведомляет waiter registry по соответствующему `shm_idx`; полноценный abandoned-mutex runtime test ещё нужен.
- [ ] Mixed FSYNC/server-object waits остаются upstream FIXME (`Can't wait on fsync and server objects at the same time`); не считать этот сценарий поддержанным.
- [ ] Остался low-priority robustness вопрос: процесс, завершившийся внутри sequence fallback, может оставить `fallback_waiters` завышенным до перезапуска wineserver; это лишние global-sequence wakeups, а не подтверждённая потеря корректности.
- [ ] Только после compile + semantic audit подготовить минимальный WCP для отдельного тест-плана. Не устанавливать его автоматически.

Важно: CI compile и standalone tests не доказывают работу FSYNC в Android runtime и не доказывают прирост скорости.

### ESYNC (после FSYNC)

- [ ] Отдельно разобрать прежний SIGBUS в `memfd:droiddeck-esync` на поле slot flags.
- [ ] Проверить shared-memory slot lifecycle, fd/eventfd lifecycle, initialization/teardown и межпроцессные гонки.
- [ ] Проверить wakeups, stale descriptors, container restart и длительные сессии.
- [ ] Не включать FSYNC и ESYNC одновременно в одном диагностическом эксперименте.
- [ ] Не заявлять, что FSYNC быстрее ESYNC без A/B теста на устройстве.

## 6. Этап 4 — Vulkan thunk и графическая граница

- [ ] Проверить наличие и включение 32-bit Vulkan thunk в runtime Winlator/FEX, который реально используется.
- [ ] Проверить Vulkan loader/driver mapping, handle conversion, ABI structs и extension filtering.
- [ ] Разделить 32-bit и 64-bit DXVK tests.
- [ ] Разделить системный Mali driver и PanVK результаты.
- [ ] Не считать успешный Vulkan startup доказательством корректного рендеринга; проверять артефакты, swapchain, memory и стабильность.

Критерий готовности: 32/64-bit Vulkan тесты корректны, а результаты привязаны к конкретному драйверу и runtime.

## 7. Этап 5 — измерение производительности и памяти

Сначала профилирование, затем оптимизация.

- [ ] Разделить CPU time между FEX/JIT, Wine, DXVK/VKD3D и драйвером.
- [ ] Измерить cold/warm launch, code cache, syscall boundary overhead и guest↔host transitions.
- [ ] Проверить CPU feature exposure и реальные HWCAP/доступные host instructions.
- [ ] Измерить RSS/PSS, allocator fragmentation, 32-bit address-space pressure, shader cache и code cache отдельно.
- [ ] Проверить термальный троттлинг и устойчивую производительность после прогрева.
- [ ] Любую настройку проверять A/B: один параметр, одинаковая сцена, разрешение, драйвер, длительность и температура.
- [ ] Для игровых измерений делать минимум три повтора; фиксировать average FPS, 1% low/frame time, PSS/RSS, температуру и артефакты.

Критерий готовности: bottleneck подтверждён измерениями и локализован в конкретном компоненте.

## 8. Этап 6 — оптимизация FEX только при доказанной необходимости

Статус: **[УСЛОВНЫЙ ЭТАП, НЕ НАЧИНАТЬ БЕЗ ПРОФИЛЯ]**.

Если profiling докажет, что bottleneck находится внутри FEX:
- [ ] Сформулировать минимальный воспроизводимый тест и конкретный участок FEX.
- [ ] Проверить, можно ли устранить проблему в Proton/Wine integration или настройках Winlator без изменения FEX.
- [ ] Если нельзя, открыть отдельную задачу в репозитории Winlator/FEX runtime, а не встраивать FEX в Proton.
- [ ] Сравнить baseline и патч на Redmi 14C, проверить корректность x86/x86-64/ARM64EC и регрессии.
- [ ] Отказаться от изменения, если выигрыш не воспроизводится или ухудшается совместимость/стабильность.

## 9. Этап 7 — стабилизация

- [ ] Smoke tests x86, x86-64, ARM64EC/WoW64, syscalls, signals, memory, Vulkan 32/64-bit и synchronization.
- [ ] Длительные игровые сессии и повторные старты контейнера.
- [ ] Проверка fd/shared memory/code cache leaks и зависших потоков.
- [ ] Сравнение baseline vs optimized при одинаковой конфигурации.
- [ ] Только после проверок — единая целевая сборка и согласованный device test.

## 10. Измерительная дисциплина и ограничения

Для каждого изменения фиксировать:
1. commit Proton/Wine и версию Winlator;
2. фактический FEX runtime version/ABI, если доступно;
3. системный графический драйвер или PanVK и версии DXVK/VKD3D;
4. тест/игру, разрешение, настройки и длительность;
5. FPS/frame-time, CPU time, PSS/RSS, температуру и артефакты;
6. число повторов и разброс.

Ограничения проекта:
- устройство: Redmi 14C, Android 16, 8 ГБ RAM, MediaTek MT6768/MT6769, Mali-G52;
- без root и без разблокировки bootloader;
- не заменять системный драйвер;
- не устанавливать промежуточные APK/WCP;
- не получать полные логи сборки Wine; целевые диагностические логи держать меньше 87 000 строк на действие;
- GitHub CI используется для структурных тестов и compile-only, но не заменяет тест на телефоне.

## 11. Поток выполнения

```mermaid
flowchart TD
    A["Инвентаризация FEX runtime от Winlator"] --> B["Proton/Wine ↔ FEX contract"]
    B --> C["Bionic, syscalls, seccomp"]
    C --> D["FSYNC correctness, затем ESYNC audit"]
    D --> E["Vulkan thunk и Mali"]
    E --> F["Profiling CPU / memory / thermal"]
    F --> G{"Bottleneck доказан внутри FEX?"}
    G -- "Нет" --> H["Оптимизировать Proton / Winlator integration"]
    G -- "Да" --> I["Отдельная FEX задача в Winlator runtime"]
    H --> J["Стабилизация и device validation"]
    I --> J
    J --> K["Одна целевая сборка"]
```

**Текущее активное направление:** довести FSYNC до compile + semantic correctness. FEX остаётся внешним runtime Winlator; его пересборка не является текущей задачей.
