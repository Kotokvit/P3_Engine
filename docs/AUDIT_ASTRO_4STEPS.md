# ТЕХНИЧЕСКИЙ АУДИТ P3_Engine (100 zig-файлов) — ПОДГОТОВКА 4-ШАГОВОГО АСТРОНОМО-ГЕОГРАФИЧЕСКОГО КАРКАСА

> **База аудита:** `main @ 350f0e5` («feat(astro): add drift-free P3 Astro Core (Step 1) and architecture docs»).
> **Методика:** программная матрица по всем 100 `.zig`-файлам (счётчики f32/f64/i64/u16, pub-API, импорты) + 92 автоматизированные проверки конкретных заявлений + ручная верификация ключевых модулей.
> **Теги:** `[OK]` — подтверждено кодом; `[NEW]` — новая находка аудита; `[FIX]` — исправлено в этой сессии; `[WIRE]` — подключено в этой сессии; `[GAP]` — отсутствует, нужно сделать.
> **Среда:** Zig 0.14.0 (закреплён в CI `.github/workflows/ci.yml`).

---

## 0. ИНВЕНТАРИЗАЦИЯ (сводка по 100 файлам)

Всего **100 `.zig`-файлов**: 92 в `src/`, 7 в `examples/`, `build.zig`. Из них:

| Группа | Файлы | Режим точности | Роль в каркасе |
|---|---|---|---|
| Проективное ядро | kernel, algebra, pga, crossratio, geodesic, causal, quaternion, safety, invariant, idempotent | **f64** | фундамент Шага 2 |
| Астро/масштаб/физика | **astro (новый)**, scale, physics, null_fluid, poler, road | **f64** (astro: +12×i64) | Шаги 1–3 |
| Инфраструктура | ecs, scene, io, jobs, serial, gpu, gpu_rt, rhi | f64-типы, f32-мост | стриминг каталогов |
| Рендер/математика f32 | math (240×f32), cordic (144×f32), sh, tensor, polyroot, dual_quat, quasirandom | **f32** | только локальные данные после релятивизации |
| Игровая графика | vehicle_physics, pbr, vision, skeletal, ui_* (14), o3de_* (12), procedural_mesh, obj_loader, texture | f32 | локальные R³-карты (Этап 2) |
| Приложения | main, game_main, examples/*, test_* | f32 | не входят в ядро |

---

## 1. КАРТА ГОТОВЫХ КИРПИЧЕЙ В ЯДРЕ

Все перечисленные ниже типы/функции **проверены в коде** `[OK]`:

### 1.1 Проективное ядро — `p3_kernel.zig` (для Шага 2 и далее)
- `HomVec4 = struct { x, y, z, w: f64 }` — однородные координаты на $\mathbb{P}^3/\mathbb{S}^3$ `[OK]`
- `PGL4` — матрица `[16]f64` **column-major** (`data[col * 4 + row]`) с `apply/mul/det/normalizeDet/inverse` и конструкторами `pglTranslate / pglRotateZ / pglScale / pglFromHomogeneous / pglInversion` `[OK]`
- Аффинные карты и `pickBestCard`/`toAffine` (бесшовное переключение при $W \to 0$; антиподальность $\mathbb{P}^3$) `[OK]`
- `fsDistance` — метрика Фубини–Штуди на $\mathbb{S}^3/\mathbb{RP}^3$; `cordicInvSqrt` (f64, Ньютон–Рафсон) `[OK]`

### 1.2 Проективная алгебра и прямые — `p3_algebra.zig`, `p3_pga.zig`
- `P3Point`, `P3Plane`, `P3Line` — плюккеров бивектор (`p01..p23`), `fromTwoPoints()`, `fromTwoPlanes()` — луч визирования как единый объект `[OK]`
- `p3_pga.zig`: `Multivector` (16 компонент, $Cl(3,0,1)$), `PgaPoint` `[OK]`
- `[NEW]` конфликт-дубль: `P3Point` (algebra) и `PgaPoint` (pga) — две обёртки над `HomVec4`; для Шага 2 использовать `P3Line` из `p3_algebra`.

### 1.3 Двойное отношение — `p3_crossratio.zig` (всё f64 `[OK]`)
- `crossRatio1D`, `crossRatioCollinear`, `verifyPGLInvariance`, `polarPlane`, `polePoint`, `isOnQuadric` — инвариантная астрометрия и калибровка на Шаге 2 `[OK]`

### 1.4 Геодезические — `p3_geodesic.zig` (всё f64 `[OK]`)
- `geodesicExact`, `geodesicScaled`, `parallelTransport`, `expMap`, `logMap`, `rk4Step`, `rk4Integrate`, `renormalizeOnS3`, `GeodesicState` — трассировка лучей/баллистика на $\mathbb{S}^3$ `[OK]`

### 1.5 Планетарный масштаб — `p3_scale.zig` (всё f64 `[OK]`)
- `PlanetScale`: `radius/mass/density/gravity`, `wFromDistance/distanceFromW`, `escapeVelocity`, `orbitalVelocity`, `fsDistanceMeters` `[OK]`
- `AstronomyTools`: `keplerPeriod`, `synodicPeriod`, `solarFlux`, `equilibriumTemperature`, `hillSphereRadius` `[OK]`

### 1.6 Каузальность и время — `p3_causal.zig` (f64 `[OK]`)
- `SpacetimePoint`, `CausalStructure` (`effectiveSpeed`, `classify`), `Worldline.interpolate` (SLERP на $\mathbb{S}^3$) — световые задержки и синхронизация эпох `[OK]`

### 1.7 Физика на FS-метрике — `p3_physics.zig` (f64 `[OK]`)
- `P3Body`, `p3Gravity`, `integrateStep`, `christoffelSymbols`, `geodesicAcceleration`, `riemannTensor`, `ricciTensor` `[OK]`

### 1.8 Оптика/границы — `p3_null_fluid.zig` (f64 `[OK]`)
- `PhaseBoundaryConfig`, `ProjectiveOptics`, `DrudeReflectorOptics`, `MediumZone`, `nullFluidDensityExact`, `circlePoint` `[OK]` (последняя — только долготное разбиение, см. п. 3)

### 1.9 ECS/сцена/IO/джобы/GPU — инфраструктура Шагов 2–4
- `p3_ecs.zig`: `Entity` на `HomVec4`+`PGL4`, `EntityId`; `p3_scene.zig`: `SceneNode` (иерархия звезда → планета → спутник → наблюдатель) `[OK]`
- `p3_io.zig`: `PackHeader` (magic `P3PACK`), `PackEntry`, `loadHomVec4Array` (читает массивы f64×4) `[OK]`
- `p3_jobs.zig`: `JobScheduler`, `computeFsDistanceBatch`, `computePglActionBatch`, `computeDehomogenizeBatch` `[OK]`
- `p3_gpu.zig`: готовые WGSL-шейдеры `wgsl_fs_distance_batch`, `wgsl_pgl_action_batch`, `wgsl_geodesic_rk4_step` `[OK]`
- Типовая безопасность: `p3_safety.zig` (`NonZeroHomVec4`), `p3_invariant.zig` (`comptimeNonSingular`, `comptimeNonZero`) `[OK]`

---

## 2. АУДИТ ДРЕЙФА (int64/fixed-point vs f32/f64)

### 2.1 Матрица зон (программный подсчёт по всем 100 файлам)

| Модуль | f32 | f64 | i64 | Вердикт |
|---|---|---|---|---|
| `p3_math.zig` | **240** | 0 | 0 | **КРИТИЧЕСКАЯ ЗОНА** — все примитивы f32 |
| `p3_cordic.zig` (до правки) | **144** | 0 | 0 | **КРИТИЧЕСКАЯ ЗОНА** — тригонометрия f32 `[FIX]` (добавлен f64-слой) |
| `p3_sh.zig` | 51 | 0 | 0 | базис $Y_l^m$ в f32 — для Шага 3 перевести в f64 |
| `p3_tensor.zig` | 42 | 0 | 0 | `Vec4=[4]f32`, `Mat4x4=[16]f32` — только локальные данные |
| `p3_kernel.zig` | 13 | 90 | 0 | ядро f64 `[OK]` |
| `p3_scale.zig` | 0 | 82 | 0 | f64 `[OK]` |
| `p3_null_fluid.zig` | 0 | 52 | 0 | f64 `[OK]` |
| **`p3_astro.zig`** | **0** | **52** | **12** | **бездрейфовое ядро** `[OK]` |
| `p3_physics.zig` | 0 | 30 | 0 | f64 `[OK]` |
| `p3_crossratio.zig` | 0 | 38 | 0 | f64 `[OK]` |
| `p3_geodesic.zig` | 0 | 19 | 0 | f64 `[OK]` |
| `p3_gpu.zig` (WGSL) | 77 | 7 | 0 | GPU-мост f32 — безопасен только при релятивизации на CPU |

### 2.2 Числовые оценки дрейфа
- f32 (24 бита мантиссы): на дистанции Земля–Луна ($3.84\cdot10^8$ м) шаг квантования ≈ **32 м**; на 1 а.е. ($1.5\cdot10^{11}$ м) ≈ **16 км**. Абсолютные координаты Шагов 2–4 в f32 запрещены; f32 допустим только для локальных UI/рендер-данных после вычитания камеры.
- f32-CORDIC (24 итерации): ошибка ~$10^{-4}$ rad ≈ **20″** — на дистанции 1 пк шум в 20 раз больше классического сигнала параллакса 1″. Диапазон шума 0.2″–20″ подтверждён тестами `expectApproxEqAbs(..., 1e-4)`. `[FIX]` → добавлен f64-CORDIC (см. 2.5).
- `p3_crossratio`, `p3_geodesic`, `p3_scale`, `p3_physics` — f64 безопасен при **релятивизации**: сначала `P3Vec3.deltaMeters(observer, target)` (i64-чанки), затем упаковка в `HomVec4`. Подавать галактические координаты $>9\cdot10^{15}$ м напрямую в f64-векторы нельзя.

### 2.3 Скрытый дрейф в самом `p3_astro.zig` `[OK]` (подтверждено чтением кода)
`KeplerOrbit.positionAt()` считает $x_{orb}, y_{orb}, p_x, p_y, p_z$ в f64 (метры) и только в конце вызывает `P3Vec3.fromMeters(px, py, pz)`. Для орбит Солнечной системы ($10^{12}$–$10^{13}$ м) f64 сохраняет метры, но при галактическом смещении ($10^{20}$ м) `fromMeters` от абсолютных f64-координат **потеряет метры** (там ulp f64 достигает $10^5$ м). Правило: суммирование «центр галактики + звезда + орбита» — только через сложение `P3Vec3` (чанк+локаль), never через f64. Это первое, что фиксирует Шаг 2 (`ObserverFrame.pos` хранится в `P3Vec3`, локальные координаты вычисляются через `deltaMeters`).

### 2.4 GPU и мост
WGSL-шейдеры и `p3_bridge.Mat4` — f32. Безопасно при единственном условии: `P3Vec3.deltaMeters(camera_pos, entity_pos)` выполняется на CPU в i64/f64 **до** загрузки буферов; в GPU уходят только релятивизованные локальные величины.

### 2.5 `[FIX]` Выполнено в этой сессии: f64-CORDIC в `p3_cordic.zig`
- `ITERS_F64 = 53`, `CIRCULAR_GAIN_F64 = 1.6467602581210656`, comptime-таблицы `ATAN_TABLE_F64` / `POW2_NEG_F64` полной f64-точности.
- API, зеркальный f32: `circularRotation64` → `SinCos64`, `circularVectoring64` → `Polar64`, `sin64`, `cos64`, `atan2_64`.
- Ошибка ≤ $10^{-13}$ rad (~0.02 мс дуги) — на 7 порядков лучше f32-версии; тесты: sin/cos vs `@sin/@cos` 1e-12, сетка 64 точек по $2\pi$, классический параллакс «1 пк / 1 а.е. = 1.000″».
- `[NEW]` Попутно найден и исправлен дефект **f32**-`circularVectoring`: для $x<0,\,y<0$ возвращался угол в диапазоне $(\pi, 3\pi/2)$ вместо канонического $[-\pi,\pi]$ (смещение +π независимо от знака $y$). Теперь обе версии каноничны: `angle_offset = (y_in > 0) ? +π : -π`. Внешние потребители CORDIC-atan2 отсутствуют (все модули используют `std.math.atan2`) — изменение бесконфликтное.

---

## 3. СТЫК С ГЕОГРАФИЕЙ И ГЕОЛОГИЕЙ (p3_geodesic + p3_null_fluid + p3_astro)

### 3.1 Что уже умеет `p3_geodesic.zig`
Аналитические большие круги на $\mathbb{S}^3$ (`geodesicExact/Scaled`), расстояние Фубини–Штуди вдоль геодезической, параллельный перенос, `expMap/logMap`, RK4-интегратор с ренормализацией `renormalizeOnS3()`. **Это инструмент трассировки кривых и переноса векторов, но не пространственная сетка.**

### 3.2 Что уже умеет `p3_null_fluid.zig`
Фазовые границы и дисперсионная оптика (`PhaseBoundaryConfig`, `nullFluidDensityExact`, `ProjectiveOptics`, `DrudeReflectorOptics`, `MediumZone`). Из сферической геометрии — только `circlePoint(k, n, theta_deg)`: равномерное разбиение **параллели** по долготе.

### 3.3 Чего не хватает для бесшовной карты планеты (Шаг 4) — все 4 пункта подтверждены `[GAP]`
1. **Безсингулярная сферическая сетка в int64.** Широтно-долготное разбиение (`circlePoint`) вырождается на полюсах. Нужна икосаэдрическая (геодезическая) или cubemap-сетка (6 граней + квадродерево), где узел/тайл задан в i64 (индекс грани/ячейки + локальные координаты, аналогично `P3Vec3`), с конверсиями `сетка ↔ P3Vec3 ↔ VertexU16`.
2. **Суточная/широтная инсоляция.** `PlanetBody.insolationAt(r)` и `equilibriumTempK(r)` дают только среднее по сфере; нет наклона оси, широты, суточного вращения, затенения. (Канонический кандидат на реализацию: разложение по базису `p3_sh` в f64.)
3. **Приливной тензор.** Ни в `p3_astro`, ни в `p3_physics` нет $\nabla \mathbf{g}$ поля звезды/спутника по нормали поверхности (вход для геологии: приливное нагревание, деформации коры).
4. **Геологические/поверхностные решатели.** `p3_null_fluid` — оптика/резонанс, не геофизика. Отсутствуют поля высот/коры, тектоника плит, термальная/водная эрозия и перенос осадков по ячейкам сферической сетки.

---

## 4. КРИТИЧЕСКИЕ ПРОБЕЛЫ И КОНФЛИКТЫ В ЯДРЕ

### 4.1 Изоляция `p3_astro.zig` `[FIX/WIRE]`
- `p3_astro` отсутствовал в `lib_modules` (`build.zig`) → **не компилировался** и не тестировался при `zig build test`. **Подключён** (Phase 11): теперь 4/4 его тестов идут в общем контуре.
- `p3_astro` отсутствовал в `root.zig` → **не экспортировался**. **Подключён** в оба пространства (`root.astro`, `p3.astro`) + прямые ре-экспорты `P3Vec3`, `KeplerOrbit`, `PlanetBody`.
- `p3_astro` не импортирует `p3_kernel/p3_scale/p3_cordic` и дублирует константы (`AU_M`, `G_CONST`, `M_SUN_KG`, `L_SUN_W`, `SIGMA_SB`) и расчёты (`synodicPeriodDays`, `surfaceGravity`, `escapeVelocityMs`, `insolationAt`, `equilibriumTempK`), уже реализованные в `p3_scale.AstronomyTools/PlanetScale`. `[GAP]` Оставлено осознанно: унификация констант — задача Шага 2 (единый `astro.consts` или переезд на `p3_scale`), чтобы не трогать канон 350f0e5 вне скоупа аудита.

### 4.2 Дубли типов (реальные определения, не алиасы) `[OK]`

| Тип | Определения | Конфликт |
|---|---|---|
| `HomVec4` | `p3_kernel` (struct, **f64**) vs `p3_cordic` (`[4]f32`) | **именное столкновение f64/f32** — в Шаге 2 использовать только `kernel.HomVec4` |
| `Vec3` | `p3_math`, `p3_bridge`, `p3_o3de_camera`, `p3_obj_loader` | 4 независимых f32-типа |
| `Mat4x4` | `p3_math` (`rows: [4]Vec4`, f32, row-major) vs `p3_tensor` (`[16]f32`) | конвенции хранения |
| `Mat4` | `p3_bridge` (row-major) vs `p3_o3de_camera` | дубль |
| `Quat`/`Quaternion` | `p3_quaternion.Quat` (**f64**) vs `p3_math.Quaternion` (f32) | для Шага 2 — только `p3_quaternion.Quat` |
| `P3Point`/`PgaPoint` | `p3_algebra` vs `p3_pga` | дубль-обёртки над `HomVec4` |

### 4.3 Разные матричные конвенции `[OK]`
`p3_kernel.PGL4` — **column-major** (`data[col*4+row]`); `p3_math.Mat4x4` и `p3_bridge.Mat4` — **row-major** (`rows[row]` / `m[row*4+col]`). Стык `p3_observer` ↔ рендер допускает конверсию только через `p3_bridge` (единая точка).

### 4.4 Две несвязанные камеры `[OK]`
`p3_renderer.P3Camera` (нативная проективная, f64, `HomVec4`+`PGL4`) vs `p3_o3de_camera.NativeCamera` (f32, yaw/pitch, `w_scale`). Для Шага 2 опираться на `P3Camera`/`PGL4`; `NativeCamera` — только O3DE-мост.

---

## 5. ТОЧНОЕ ТЗ НА ШАГ 2 — `p3_observer.zig`

Контракт спроектирован под **уже существующие** типы ядра, без переписывания на Шагах 3–4. Правила бездрейфовости: (а) позиции — только `p3_astro.P3Vec3` (i64 чанки); (б) вся тригонометрия — f64-CORDIC (готово, п. 2.5); (в) релятивизация `deltaMeters` до перехода в f64; (г) никакого f32/`p3_math` в наблюдателе.

### 5.1 Структуры

```zig
pub const ObserverFrame = struct {
    pos: p3_astro.P3Vec3,          // абсолютная позиция (чанки i64 + локаль, метры)
    orientation: p3_quaternion.Quat, // единичный кватернион f64 (без gimbal lock)
    epoch_j2000_days: f64,          // эпоха в земных сутках от J2000.0
    parent_body_id: p3_ecs.EntityId, // мост к p3_ecs/p3_scene (Шаги 3–4)
};

pub const LineOfSight = struct {
    origin: p3_astro.P3Vec3,        // старт луча (абсолютная)
    dir: [3]f64,                    // нормированное направление (из P3Vec3.deltaMeters)
    distance_m: f64,                // точная дистанция в метрах
    plucker_ray: p3_algebra.P3Line, // бивектор луча в локальных однородных координатах
    sky_hom: p3_kernel.HomVec4,     // проективная точка неба (W-независимая, pickBestCard)
    ndc_p2: ?[2]f64,                // проекция P3→P2 (null — за горизонтом/вне конуса)
};

pub const ParallaxWindow = struct {
    obs_a: ObserverFrame,
    obs_b: ObserverFrame,
    baseline_m: f64,                // P3Vec3.distanceMeters(obs_a.pos, obs_b.pos)
    parallax_arcsec: f64,           // p3_astro.parallaxArcsec(baseline_m, dist_m)
    is_resolvable: bool,            // parallax_arcsec >= min_angular_res_arcsec
    calibration_cr: ?f64,           // p3_crossratio.crossRatioCollinear по 4 опорным точкам
};

pub const PlanetCalendar = struct {
    orbit: p3_astro.KeplerOrbit,
    solar_day_sec: f64,             // длительность местных солнечных суток
    epoch_offset_days: f64,         // нуль-пункт местного летоисчисления от J2000
};
pub const LocalDateTime = struct {
    year_int: i64,
    day_of_year: f64,
    local_solar_time_01: f64,       // 0..1
    orbital_phase_rad: f64,
};
```

### 5.2 Обязательные функции

| Функция | Контракт |
|---|---|
| `computeLineOfSight(obs, target: P3Vec3) LineOfSight` | строго: `delta = P3Vec3.deltaMeters(obs.pos, target)` → потом f64; строит `dir`, `P3Line` ($[0,0,0,1]\wedge[\text{dir},0]$), `sky_hom` |
| `projectToSkyP2(los, obs, fov_rad, aspect) ?[2]f64` | переход в камеру через `obs.orientation.conjugate()`; локальная проекция через `p3_kernel.PGL4` (+ `pickBestCard`); никакого f32/`p3_math.Mat4x4` |
| `evaluateParallaxWindow(obs_a, obs_b, target, min_res_arcsec) ParallaxWindow` | база, угол параллакса, флаг разрешимости, опциональная CR-калибровка |
| `findNonZeroParallaxWindows(orbit, target, t_start_days, t_end_days, step_days, min_res_arcsec, allocator) ![]ParallaxWindow` | поиск орбитальных окон, где параллакс цели ≥ порога прибора |
| `syncPlanetCalendar(cal, t_j2000_days) LocalDateTime` | локальные сутки/фаза орбиты (вход для многопланетных календарей — Этерия, 67200 с/оборот и т.п. через `solar_day_sec`) |
| `synodicAlignmentDays(a, b: KeplerOrbit, t_j2000_days) f64` | ближайшее синодическое сближение (`p3_astro.synodicPeriodDays` + фазировка) |

### 5.3 Что уже готово для Шага 2 (не писать заново)
- f64-CORDIC: `sin64/cos64/atan2_64/circularRotation64/circularVectoring64` — **в ядре** (п. 2.5).
- Плюккеровы лучи: `p3_algebra.P3Line.fromTwoPoints` — **в ядре**.
- Проекция $P^3\to P^2$: `p3_kernel.PGL4` + `pickBestCard` — **в ядре**.
- Параллакс: `p3_astro.parallaxArcsec` — **в ядре**.
- Калибровка: `p3_crossratio.crossRatioCollinear/verifyPGLInvariance` — **в ядре**.
- Световые задержки: `p3_causal.CausalStructure/Worldline` — **в ядре**.

---

## 6. ВЫПОЛНЕНО В ЭТОЙ СЕССИИ (ветка `feat/astro-audit-step2-prep`)

| # | Изменение | Файл | Статус |
|---|---|---|---|
| 1 | Подключение `astro` в `lib_modules` (Phase 11) | `build.zig` | `[WIRE]` |
| 2 | Экспорт `root.astro` / `p3.astro` + ре-экспорт `P3Vec3`, `KeplerOrbit`, `PlanetBody` | `src/root.zig` | `[WIRE]` |
| 3 | f64-CORDIC (53 итерации): `ATAN_TABLE_F64`, `POW2_NEG_F64`, `circularRotation64`, `circularVectoring64`, `sin64`, `cos64`, `atan2_64`, `SinCos64`, `Polar64` + 3 теста | `src/p3_cordic.zig` | `[FIX]` |
| 4 | Канонизация диапазона atan2 → $[-\pi,\pi]$ в f32- и f64-версиях | `src/p3_cordic.zig` | `[FIX]` |
| 5 | Настоящий отчёт аудита | `docs/AUDIT_ASTRO_4STEPS.md` | `[NEW]` |

**Тесты (Zig 0.14.0):**
- `zig test src/p3_astro.zig` — **4/4** (до изменений и после).
- `zig test src/p3_cordic.zig` — **20/20** (17 прежних + 3 новых f64).
- `zig test src/root.zig` — **68/68** (включая импорт astro через root).
- `zig build test --summary all` — **EXIT 0**, все модули ядра зелёные (baseline до правок также был зелёным — изменения не сломали ничего).

---

## 7. ДОРОЖНАЯ КАРТА (Шаг 2 → Шаг 3 → Шаг 4)

1. **Шаг 2 — `p3_observer.zig`** по ТЗ п. 5: ~450–600 строк + тесты (LOS, окна параллакса на орбите Земли за 1000 дней, календарь Этерии: 67200 с/оборот ↔ `solar_day_sec`). Предварительно: унифицировать константы `astro`/`scale` (п. 4.1 `[GAP]`).
2. **Шаг 3 — `p3_planet_physics.zig`**: широтно-суточная инсоляция на базисе `p3_sh` (переведённом в f64), приливной тензор $\nabla\mathbf{g}$ через `p3_physics.christoffelSymbols`/`p3Gravity`, температурные пояса — вход для геологии.
3. **Шаг 4 — `p3_planet_grid.zig`**: икосаэдрическая/cubemap-сетка в i64 с конверсиями `P3Vec3 ↔ тайл ↔ VertexU16`, стык со стримингом Layer 1 (`.poler`/`P3CK`), поверх — эрозия/тектоника как клеточные решатели на ячейках сетки.

*Аудит проведён и верифицирован по состоянию `main @ 350f0e5`; все утверждения проверены программно (92 проверки) и вручную по коду.*
