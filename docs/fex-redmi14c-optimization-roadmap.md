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

## Рабочие ограничения и CI-логи

- Не собирать и не устанавливать промежуточные APK/WCP; релизный пакет только после отдельного согласованного плана.
- Не запускать полную сборку Wine ради диагностики одного участка; использовать compile-only и точечные тесты.
- Если лог **одного шага сборки Wine** превышает 87 000 строк, не скачивать его через GitHub Actions API, не читать через raw log и не пытаться обходить лимит. Попросить пользователя скачать лог и прикрепить его в чат.
- Логи тестов и остальных шагов получать самостоятельно только в пределах лимита 87 000 строк на действие.
- Не получать полный лог сборки Wine целиком; анализировать только пользовательский файл, если oversized step log необходим.

## 2. Этап 0 — инвентаризация FEX, который предоставляет Winlator

Статус: **[ЧАСТИЧНО: исходники Winlator изучены, устройство ещё не проверено]**. Это фиксация внешней зависимости, а не подготовка собственной сборки FEX.

**Подтверждено по исходникам Winlator-Ludashi, branch `5.0`:**
- [x] Default emulator для контейнера — `FEXCore`; default package identifier/version — `2611` (`DefaultVersion.FEXCORE`), bundled asset — `app/src/main/assets/fexcore/fexcore-2611.tzst`. В Git tree branch `5.0` asset имеет blob SHA-1 `b4abe0dc80746157ed8d4f989023ee2192483a84`, размер 1,326,084 bytes (это fingerprint файла в исходном репозитории, не runtime binary hash). Он был добавлен commit `7c7b8992dd63227abee270fae86cb08a104e0838` от 2026-11-11, заменив пакет `2601`; в том же commit launcher начал проверять/переустанавливать обе FEX Unix libraries.
- [x] ARM64EC launch path выбирает `HODLL=libwow64fex.dll` для FEXCore; альтернативный путь выбирает `wowbox64.dll`.
- [x] Android reference patch в `dlls/wow64/syscall.c` читает `HODLL` из environment и использует его как имя CPU DLL до registry/default selection; это подтверждённая точка подключения Winlator → Wine WoW64 → FEXCore.
- [x] Не смешивать два интерфейса: `HODLL` выбирает WoW64 CPU DLL (например, `libwow64fex.dll`), тогда как ARM64EC loader отдельно загружает `libarm64ecfex.dll` из `system32`; это разные Wine/FEX entry paths.
- [x] В Wine 11.19 зафиксирован WoW64 CPU DLL ABI: `process_init()` загружает выбранный HODLL из host wow64 directory и разрешает `BTCpuGetBopCode`, `BTCpuGetContext`, `BTCpuSetContext`, `BTCpuProcessInit`, `BTCpuThreadInit`, `BTCpuSimulate`, memory/cache notification callbacks, process/thread teardown и `__wine_get_unix_opcode`. `Wow64Transition` и syscall dispatcher связываются с `BTCpuGetBopCode()`.
- [x] В Wine ARM64EC path `dlls/ntdll/loader.c` рано загружает `C:\windows\system32\libarm64ecfex.dll` и вызывает `arm64ec_process_init()`. `signal_arm64ec.c` разрешает `DispatchJump`, `RetToEntryThunk`, `ExitToX64`, `BeginSimulation`, `BTCpu64*` и memory/process/thread callbacks; FEX upstream `libarm64ecfex.def` содержит соответствующие экспорты.
- [x] Source-level ARM64EC bridge проверен: FEX Module.cpp связывает `CHPE_V2_CPU_AREA_INFO`/AMD64 context с FEX thread state, инициализирует FEX context и получает Wine syscall dispatcher/ID через `ntdll`. Это точная зона дальнейшего ABI/syscall/context audit, не основание считать бинарный пакет 2611 уже проверенным.
- [x] UnixLib handshake source-level совпадает: FEX `UnixLib::Init()` сначала запрашивает `MemoryWineLoadUnixLibByName` для `libarm64ecfex`; Wine 11.19 реализует этот information class и `load_unixlib_by_name()`, который ищет `.so` в host `aarch64-unix` path. FEX UnixLib экспортирует `__wine_unix_call_funcs`, который Wine извлекает через `get_unixlib_funcs()`. Проверено именно на pinned Wine commit `d234818bb65b8dd15b5225025cc4f38839543b07`, не только на branch head.
- [ ] Проверить на реальном Winlator runtime, что именно `MemoryWineLoadUnixLibByName` успешно загружает `libarm64ecfex.so`; FEX source содержит fallback на старый `MemoryWineUnixFuncs`, но его совместимость с новым Wine information-class mapping не предполагать без runtime-проверки.
- [x] FEXCore package интегрируется в ImageFS: DLL-компоненты в Wine `system32`, Unix libraries в `usr/lib/wine/aarch64-unix`; launcher проверяет наличие `libarm64ecfex.so` и `libwow64fex.so`.
- [x] Контейнер хранит отдельно выбранные `fexcoreVersion` и `fexcorePreset`; FEXCore preset environment variables добавляются при запуске. Default preset — `INTERMEDIATE`.
- [x] FEXCore version picker получает установленные профили через `ContentsManager`; это отдельный Winlator content/runtime mechanism, не часть Proton package.

**Важно:** исходники Winlator branch `5.0` по-прежнему указывают `2611` как default package. Пользователь сообщил, что в установленном Winlator фактически использует FEXCore `2612`; это отдельная runtime-версия и её нужно считать целевой для дальнейшего аудита. Сам номер `2612` пока не подтверждён выгрузкой runtime metadata/бинарников с устройства и не доказывает конкретный FEX commit.
- [x] Сверен upstream release diff `FEX-2611..FEX-2612` (154 commits). Для Proton/Winlator особенно важны изменения FEX 2612: `SyscallExit()` теперь явно очищает `clear_child_tid` и делает `FUTEX_WAKE`; добавлен synchronous-exception handler; ARM64EC frontend хранит duplicated Windows thread handle для suspend/context operations и освобождает его при thread teardown; удалён старый FEX-only `CONTEXT_ARM64_FEX_YMMSTATE` flag. Это зоны ABI/thread/exception интеграции, а не доказанные дефекты.
- [ ] Сопоставить перечисленные FEX 2612 ARM64EC/thread/exception изменения с pinned Wine `d234818bb65b8dd15b5225025cc4f38839543b07` и Winlator bridge; отдельно проверить, что старый Wine не полагается на FEX YMMSTATE flag и корректно работает с обновлённым thread context lifecycle.

Остаётся проверить на целевом устройстве:
- [ ] Для установленного FEXCore `2612` получить фактическую runtime metadata/commit/build и fingerprint загруженных бинарников; не подменять пользовательскую установленную версию default package `2611` из исходников.
- [ ] Подтвердить ABI и реально установленные компоненты: x86, x86-64, WoW64/ARM64EC, Vulkan thunk и loader integration.
- [ ] Зафиксировать фактические пути, хеши используемых DLL/SO и launch environment без root, если доступно.
- [ ] Проверить, обновляется ли FEXCore независимо от Proton и как Winlator обнаруживает/восстанавливает несовместимое обновление.
- [ ] Если устройство не раскрывает версию или хеш, явно записать «неизвестно», не подставлять версию из чужого репозитория.

Критерий готовности: имеется достоверная карточка фактического FEXCore runtime с целевого Redmi 14C и понятен контракт его подключения к Proton.

## 3. Этап 1 — Proton/Wine ↔ FEX integration

Статус: **[ЧАСТИЧНО: source-level ABI mapping выполнен, device/runtime validation впереди]**.

- [x] Сопоставлены две точки подключения: WoW64 CPU DLL через `HODLL` и ARM64EC DLL через `load_arm64ec_module()`.
- [x] Сопоставлены Wine 11.19 callback names с upstream FEX `libwow64fex.def` и `libarm64ecfex.def`; source-level symbol sets совпадают по используемым Wine entry points.
- [x] Подтверждено, что FEX ARM64EC `ProcessInit()` получает Wine syscall dispatcher и динамические syscall IDs из ntdll; для non-Wine fallback получает syscall IDs из экспортов ntdll. Wine `load_ntdll_functions()` назначает `__wine_syscall_dispatcher` и `__wine_unix_call_dispatcher`; для ARM64EC перенаправляет Unix dispatcher на ARM64EC entry point. FEX читает оба интерфейса и использует прямой trampoline для Unix calls.
- [x] Source-level mapping thread/context найден: Wine вызывает FEX `ProcessInit/ThreadInit/ThreadTerm`, а FEX связывает `CHPE_V2_CPU_AREA_INFO`, AMD64 context и FEX `InternalThreadState`.
- [x] Подтверждено, что FEXCore preset environment variables передаются Winlator launcher в environment, а FEX ARM64EC module загружает конфигурацию из `_environ`.
- [ ] Сравнить exports реального установленного FEXCore package `2612` с source definitions; текущая проверка upstream FEX `main` не доказывает совпадение бинарника package 2612.
- [ ] Проверить передачу thread state, register/context state, stack и exception state в runtime на Redmi 14C.
- [ ] Проверить создание/завершение потоков, suspend/resume, signal delivery и возврат из обработчиков.
- [ ] Проверить executable memory: mmap/mprotect, code-page permissions, self-modifying code и invalidation JIT-кода на границе Wine/FEX.
- [ ] Проверить guest address-space assumptions, 32-bit address limits, shared mappings и поведение при нехватке адресного пространства.
- [ ] Проверить syscall boundary в реальном процессе Winlator и обработку ENOSYS/EPERM/EACCES.
- [ ] Искать glibc-only assumptions в нашем Wine/Proton port; не приписывать их автоматически FEX.

Критерий готовности: документирован контракт интеграции, а тесты x86, x86-64 и ARM64EC/WoW64 проходят без потери контекста, SIGSYS/SIGBUS, зависаний и утечек.

## 4. Этап 2 — Android Bionic, syscalls и seccomp

Статус: **[ЧАСТИЧНО: обнаружен потенциальный FEX futex_waitv/seccomp конфликт; package 2612 и устройство ещё не проверены]**.

- [x] В upstream FEX `main` guest `futex_waitv` регистрируется как прямой host syscall passthrough при kernel version >= 5.16; ARM64 passthrough выполняет `svc #0`. В этой регистрации нет проверки Android seccomp policy или userspace fallback.
- [x] В том же upstream FEX `rseq` и `userfaultfd` явно возвращают `ENOSYS`; это безопасный отказ вместо запрещённого host syscall. `openat2` при ошибке открытия проходит fallback к `openat`/`open`, поэтому его поведение отличается от `futex_waitv`.
- [ ] Проверить `memfd_create` и `process_vm_readv/writev` на Android seccomp; FEX upstream регистрирует их как passthrough, но фактическую policy Redmi 14C ещё не проверяли.
- [x] Для Redmi 14C известны kernel 6.6 и ранее подтверждённый seccomp deny для `futex_waitv`; значит, один лишь kernel-version check в FEX может выбрать passthrough, который на устройстве вернёт `EPERM`.
- [ ] Проверить, сохраняется ли такое поведение в фактическом FEXCore package `2612` и есть ли реальные guest workloads, вызывающие `futex_waitv`.
- [ ] Если подтверждено, рассматривать fallback как отдельную задачу FEX/Winlator runtime; не путать guest syscall с Wine FSYNC waitv emulation и не добавлять второй FEX в Proton.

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
- [x] Compile-only job повторён после расширения regression tests и успешно собрал оба Wine FSYNC объекта на том же production source state (run 50667741346, commit 76578b8).
- [x] Последняя compile-only проверка после усиления function-specific server hook tests также успешно собрала `server/fsync.o` и `dlls/ntdll/unix/fsync.o` (run 50668277259, commit a7bbe11).
- [x] Compile-only проверка после добавления mixed FSYNC/server fallback успешно прошла configure и собрала оба объекта `server/fsync.o` и `dlls/ntdll/unix/fsync.o` (run 50669309705, commit 711bedab).
- [x] Дополнительный host runtime harness проверил abandoned-mutex sentinel keyed wake и APC/no-key fallback (run 50669782906, commit 8e60acd).
- [x] Повторный integration workflow на коммите с slot-reuse regression tests прошёл все source transformations, shared-memory/wake wiring checks, no-DRM checks, extracted helper compile и standalone tests (run 50667741333, commit 76578b8).
- [x] Усилена server hook validation: CI теперь проверяет, что `fsync_set_event()` и `fsync_abandon_mutex()` каждый вызывают notifier с собственным `shm_idx`; проверка прошла (run 50668277275, commit a7bbe11).
- [x] Добавлена защита mixed FSYNC/server waits с fallback на wineserver; integration workflow успешно применил patch и проверил путь fallback (run 50669309785, commit 711bedab).
- [x] Code-level semantic audit закрывает wait-any/wait-all flow, alertable/APC fallback, abandoned-mutex sentinel и mixed FSYNC/server fallback; wait-all остаётся последовательным upstream алгоритмом с передачей `shm_idx` в `do_single_wait`.
- [x] Host runtime harness проверил APC/no-key sequence fallback (run 50666583293) и standalone registry tests покрыли cross-process shared mmap, wait-any, timeout/clock, `EINTR` и notification races (run 50667741384).
- [x] Host runtime harness проверил abandoned-mutex sentinel и keyed wake вместе с APC/no-key fallback (run 50669782906).
- [ ] Провести runtime test FSYNC на Redmi 14C; host Linux harness и Android ARM64EC object compile не воспроизводят Android app seccomp policy.
- [x] Registry slot reuse, stale wake/rearm, generation handling, dead waiter sweep и raw spurious wake покрыты regression tests; старый key не будит переиспользованный slot (runs 50667629208 и 50667741384).
- [x] Разделены два случая ложного пробуждения: raw futex wake без изменения поколения просто возвращает waiter к ожиданию; stale registry notification меняет поколение, но при неизменном объекте waiter перевооружает слот и повторно проверяет состояние. Регрессионный тест повторных stale notifications прошёл (run 50667629208, commit 7c8f3ad).
- [x] Добавлен regression test повторного использования того же registry slot: старый object key не будит нового waiter, новый key будит его штатно. Тест прошёл (run 50667741384, commit 76578b8).
- [x] Standalone registry tests покрывают absolute monotonic timeout и передачу `EINTR`; оба сценария прошли в run 50667741384.
- [x] Проверен upstream wait-all flow: он последовательно вызывает `do_single_wait`; Android patch передаёт `obj->shm_idx` для mutex и event, а wiring checks проверяют оба callsite. Это структурная проверка, не runtime proof.
- [x] Проверен server-side abandoned-mutex notifier hook: `fsync_abandon_mutex()` уведомляет waiter registry по соответствующему `shm_idx`; отдельный host runtime test моделирует переход owner tid в `UINT32_MAX` и keyed wake.
- [x] Закрыт upstream mixed FSYNC/server-object FIXME: Android port освобождает полученные FSYNC references и возвращает `STATUS_NOT_IMPLEMENTED`, после чего `sync.c` переводит весь исходный handle set в `server_wait`. Это корректный server-side fallback, а не selective-FSYNC fast path; wiring проверен в integration CI run 50669309785. Runtime на устройстве ещё не проверен.
- [ ] Остался low-priority robustness вопрос: процесс, завершившийся внутри sequence fallback, может оставить `fallback_waiters` завышенным до перезапуска wineserver; это лишние global-sequence wakeups, а не подтверждённая потеря корректности.
- [ ] На Redmi 14C отдельно подтвердить, что `FUTEX_WAIT_BITSET`, `FUTEX_WAKE` и `tgkill(pid, tid, 0)` разрешены seccomp для Winlator; Linux CI не воспроизводит Android app seccomp policy.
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

## 12. Аудит точного релиза FEX 2612 ↔ pinned Wine 11.19 (2026-12-20)

Проверка привязана к точному tag FEX-2612, а не к текущей основной ветке:
- FEX tag: FEX-2612
- annotated tag object: de8cb3e14de75c286e19c08d38417b0801b3de2c
- commit, на который указывает tag: 76adaa0f69d5534cd4d6978983d3a165ae39242c
- pinned Wine: d234818bb65b8dd15b5225025cc4f38839543b07
- release comparison FEX-2611..FEX-2612: 154 commits.

**Важно о точности источников:** для первичного просмотра был открыт более поздний FEX commit 6fa382e582db374b49bcc3b348fbb125d098c602 от 2026-12-20. Он не является commit tag FEX-2612. Все выводы ниже повторно сверены по точному release commit 76adaa0...; дальнейший аудит должен продолжаться на нём, а не на FEX main.

### Результаты source audit

- [x] **Linux clear_child_tid / set_tid_address:** в FEX-2612 set_tid_address сохраняет guest pointer в ThreadInfo.clear_child_tid. Общая функция SyscallExit() при завершении guest thread атомарно записывает 0 и вызывает обычный FUTEX_WAKE, затем выполняет TLS/thread cleanup. Это реализация Linux guest syscall ABI, а не реализация Windows NtTerminateThread и не замена Wine FSYNC. Обычный FUTEX_WAKE не требует futex_waitv; конфликт с известным Redmi seccomp deny для futex_waitv из этого кода не следует.
- [x] **ARM64EC thread handle lifecycle:** FEX-2612 добавляет owning ScopedHandle в FrontendThreadData; ThreadInit() сохраняет дублированный handle текущего Windows thread с правами query/suspend/get-context. ProcessTerm() вызывает SuspendAllThreads(), использующий эти handles для suspend и context synchronization. При ThreadTerm() FEX удаляет FrontendThreadData, что освобождает owned handle. Это согласуется с Wine 11.19 callback contract: NtTerminateProcess вызывает pProcessTerm для завершения текущего процесса, а NtTerminateThread вызывает pThreadTerm. Source-level контракт подтверждён; реальный suspend/resume и завершение потоков на Redmi ещё не тестировались.
- [x] **Известное ограничение FEX 2612 при внешнем terminate:** комментарий в FEX ProcessTerm() прямо отмечает, что завершение текущего процесса другим процессом может привести к SIGQUIT без предварительного FEX suspend. Wine callback в pinned source вызывается для self-process path (handle == NULL). Не считать это исправленным; отдельный runtime test внешнего terminate не входит в текущий smoke test.
- [x] **Synchronous exceptions:** FEX-2612 назначает frontend SynchronousExceptionHandler в CPU state frame. Handler собирает ARM64EC context и exception record через ReconstructExceptionRecordFromSynchronousFault(), затем вызывает guest exception path. Wine 11.19 KiUserExceptionDispatcher вызывает prepare_exception_arm64ec(), создаёт x64/XSTATE context, вызывает FEX callback ResetToConsistentState и продолжает обычную обработку исключения. Имена callback и направление передачи контекста согласуются на уровне исходников.
- [ ] **Exception runtime:** проверить на Redmi реальные illegal instruction, access violation, breakpoint/single-step и возврат из обработчика; source-level совпадение не доказывает корректность сохранения всех регистров и stack state.
- [x] **Удалённый CONTEXT_ARM64_FEX_YMMSTATE:** release notes FEX-2612 и diff подтверждают удаление установки этого FEX-only flag из ARM64EC context. В pinned Wine 11.19 include/winnt.h нет такого define, а dlls/ntdll/signal_arm64ec.c не обращается к нему. Следовательно, удаление не оставляет в этой версии Wine dangling symbol/bit dependency.
- [x] **AVX/YMM source-level contract:** PR FEX #6123 прямо фиксирует, что Wine уже поддерживает Windows-compatible ARM64 context flags для YMM: CONTEXT_ARM64_FLOATING_POINT_LOW/HIGH; CONTEXT_ARM64_FLOATING_POINT эквивалентен обоим. Pinned Wine 11.19 header действительно объявляет LOW/HIGH, а CONTEXT_ARM64_FULL включает FLOATING_POINT. FEX 2612 формирует CONTEXT_ARM64_FULL, поэтому удаление частного CONTEXT_ARM64_FEX_YMMSTATE flag корректно и не означает отключение YMM state. Wine ARM64EC path также использует стандартный CONTEXT_AMD64_XSTATE / XSTATE_MASK_AVX, а FEX packer восстанавливает обе группы ARM64EC vector registers через ReconstructXMMRegisters.
- [ ] **AVX/YMM runtime:** несмотря на подтверждённый source-level контракт, проверить AVX/AVX2 context round-trip через exception, NtGetContextThread и NtSetContextThread на устройстве; source review не заменяет тест на реальном FEX 2612 package.
- [x] **Wine thread context API:** pinned Wine ARM64EC wrappers переводят NtGetContextThread, NtSetContextThread, NtContinue и NtRaiseException между AMD64 и ARM64 context и передают native context в server syscall. FEX 2612 thread handles дают ему нужный объект для suspend/context операции; ABI-level вызовы присутствуют в обеих сторонах.

### Следующие действия после source audit

1. [ ] Продолжить статическую проверку точного FEX tag и pinned Wine по context conversion/XSTATE, без переключения на FEX main.
2. [ ] Закрыть отдельный review suspend/resume + process/thread termination callbacks.
3. [ ] Добавить/подготовить минимальные тесты AVX/YMM context round-trip и synchronous exception paths, не собирая APK/WCP.
4. [ ] Сверить реальные runtime package files FEX 2612 на устройстве только через доступные Winlator diagnostics; не подменять release tag hash хешем пользовательского пакета.
5. [ ] После статического аудита подготовить device-test plan. Сборку/установку пакета не начинать без отдельного согласованного шага.

Источники:
- FEX-2612 release tag: https://github.com/FEX-Emu/FEX/releases/tag/FEX-2612
- Exact FEX release commit: https://github.com/FEX-Emu/FEX/commit/76adaa0f69d5534cd4d6978983d3a165ae39242c
- FEX-2611 → FEX-2612 diff: https://github.com/FEX-Emu/FEX/compare/FEX-2611...FEX-2612
- FEX ARM64EC Module.cpp at release commit: https://github.com/FEX-Emu/FEX/blob/76adaa0f69d5534cd4d6978983d3a165ae39242c/Source/Windows/ARM64EC/Module.cpp
- FEX guest thread syscalls at release commit: https://github.com/FEX-Emu/FEX/blob/76adaa0f69d5534cd4d6978983d3a165ae39242c/Source/Tools/LinuxEmulation/LinuxSyscalls/Syscalls/Thread.cpp
- Wine pinned ARM64EC signal path: https://github.com/The412Banner/proton-wine/blob/d234818bb65b8dd15b5225025cc4f38839543b07/dlls/ntdll/signal_arm64ec.c
- Wine pinned ARM64EC loader: https://github.com/The412Banner/proton-wine/blob/d234818bb65b8dd15b5225025cc4f38839543b07/dlls/ntdll/loader.c


### Уточнение по FEX-2612 futex_waitv и границе Proton

- [x] Проверен точный FEX-2612 файл Source/Tools/LinuxEmulation/LinuxSyscalls/Syscalls/Passthrough.cpp: при host kernel >= 5.16 FEX регистрирует guest futex_waitv как прямой host syscall passthrough; kernel 6.6 Redmi проходит эту version gate. Код не проверяет Android seccomp allowlist и не добавляет userspace fallback для EPERM.
- [x] Это относится к FEX Linux guest syscall emulation для x86/x86-64 Linux processes. Не переносить этот вывод автоматически на Windows ARM64EC application path Proton: Windows guest syscalls проходят через ARM64EC/Wine syscall bridge, а не через Linux guest RegisterThread/Passthrough dispatch.
- [x] Аналогично, FEX SyscallExit()/clear_child_tid — Linux guest thread-exit ABI. Это не Wine NtTerminateThread callback и не механизм ожидания Wine FSYNC.
- [ ] Если Winlator запускает Linux guest workload через FEX, отдельно проверить futex_waitv EPERM на Redmi; для текущей Proton FSYNC задачи ориентироваться на Wine native Android implementation и её обычные futex operations.

- FEX PR explaining the YMM flag removal and Wine context contract: https://github.com/FEX-Emu/FEX/pull/6123


### Дополнительный source audit: suspend / terminate lifecycle (FEX-2612 + pinned Wine 11.19)

Дата проверки: 2026-12-20. Проверены FEX commit `76adaa0f69d5534cd4d6978983d3a165ae39242c` и Wine commit `d234818bb65b8dd15b5225025cc4f38839543b07`.

- [x] Wine 11.19 вызывает ARM64EC `pThreadTerm(handle, exit_code)` до `syscall_NtTerminateThread()`; callback запускается под `enter_syscall_callback()`. FEX реализует соответствующий экспорт `ThreadTerm`.
- [x] FEX `ThreadTerm` валидирует `THREAD_TERMINATE`, дублирует handle с `QUERY_INFORMATION | SUSPEND_RESUME | GET_CONTEXT`, получает TID/TEB, при удалённом потоке пытается приостановить его и получить CONTROL context, затем удаляет запись из `Threads`, освобождает frontend data, GDT/LDT, CallRetStack, FEXCore thread state и emulator stack. Дублированный handle RAII-закрывается через `ScopedHandle`.
- [!] **Непроверенные результаты suspend:** FEX 2612 не проверяет возвращаемые статусы `NtSuspendThread` и `NtGetContextThread` в `ThreadTerm` перед освобождением FEX thread state. Это не доказывает race/UAF: нужно выяснить, какие состояния/ошибки реально достижимы с валидным дублированным handle и при гонке завершения потока. Не менять код без отдельного воспроизводимого теста.
- [!] **SuspendAllThreads:** цикл для self-process termination вызывает `RtlWow64SuspendThread`, затем при ненулевом suspend count вызывает `NtGetContextThread`; статусы этих вызовов не анализируются. При нулевом count цикл повторяется с паузой 50 ms. Требуется отдельный тест на поток, который одновременно завершает работу, и на отказ suspend/context; пока это robustness risk, не подтверждённая неисправность.
- [x] Wine 11.19 оборачивает `NtTerminateProcess` так, что FEX `ProcessTerm(handle, FALSE, ...)` вызывается только при `handle == NULL`; затем вызывается настоящий syscall, после него вызывается callback с `After=TRUE`. FEX callback при `After == FALSE` запускает `SuspendAllThreads()`.
- [x] **Cross-process termination gap подтверждён самим FEX 2612:** комментарий в `ProcessTerm()` прямо говорит, что внешний процесс может завершить текущий процесс и Wine разошлёт SIGQUIT без предварительного FEX suspend; FEX отмечает, что для корректного перехвата нужны дополнительные Wine patches. Это известное ограничение upstream, не регрессия нашего патча.
- [ ] Проверить, какие реальные Wine callers передают `NULL` против pseudo-handle `NtCurrentProcess()` в `NtTerminateProcess`; не предполагать, что все варианты self-termination проходят через callback.
- [ ] Подготовить минимальные тесты: self terminate, terminate thread by self/remote handle, concurrent thread exit vs terminate, failed suspend/context query, cross-process terminate. Нужны runtime traces; Linux CI не моделирует Windows ARM64EC handle semantics полностью.

**Вывод:** ABI callbacks и порядок вызовов согласованы на уровне исходников, но terminate/suspend lifecycle пока не готов к отметке «проверено». Самый явный upstream gap — cross-process process termination; отдельный потенциальный robustness risk — игнорирование статусов suspend/context в FEX ThreadTerm/SuspendAllThreads. Не добавлять workaround в Proton до теста: изменение порядка termination может повредить уже работающую очистку FEX state.

Источники:
- FEX 2612 Module.cpp: https://github.com/FEX-Emu/FEX/blob/76adaa0f69d5534cd4d6978983d3a165ae39242c/Source/Windows/ARM64EC/Module.cpp
- FEX 2612 Handle.h: https://github.com/FEX-Emu/FEX/blob/76adaa0f69d5534cd4d6978983d3a165ae39242c/Source/Windows/Common/Handle.h
- Wine 11.19 signal_arm64ec.c: https://github.com/The412Banner/proton-wine/blob/d234818bb65b8dd15b5225025cc4f38839543b07/dlls/ntdll/signal_arm64ec.c


#### Уточнение по cross-process terminate: подтверждён путь через Wine server

- [x] Проверен pinned Wine `server/process.c`: server-side `terminate_process()` проходит по thread list и вызывает `kill_thread(thread, 1)` для каждого живого потока.
- [x] Проверен pinned Wine `server/thread.c`: при violent death `kill_thread()` вызывает `send_thread_signal(thread, SIGQUIT)`, затем выполняет server cleanup. Этот путь не проходит через пользовательскую обёртку ARM64EC `NtTerminateProcess` в завершаемом процессе, следовательно FEX `ProcessTerm` callback там не запускается.
- [x] Это подтверждает, что cross-process gap из комментария FEX 2612 реален именно в Wine 11.19 server termination path, а не только теоретически описан upstream.
- [ ] Возможный вариант дальнейшего исследования — Wine-side coordinated termination notification до SIGQUIT. Нельзя просто вызывать FEX cleanup callback из асинхронного signal handler: FEX cleanup использует mutexes, NtQuery/Nt* calls и освобождение shared state, что требует отдельного безопасного execution context и проверки гонок.
- [ ] До разработки патча определить, можно ли в Wine server protocol добавить предварительный client-side shutdown handshake, и что делать с зависшим/неотвечающим процессом. Не задерживать обязательное завершение процесса бесконечно ради callback.
