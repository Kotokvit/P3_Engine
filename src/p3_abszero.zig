//! Слой 0 — Координаты «Абсолютный Ноль» (канонический модуль P3_Engine, v4)
//!
//! Фундамент координат движка: мир живёт в разности чанков, абсолютные
//! координаты НЕ материализуются. Закрывает две системные проблемы геймдева:
//!   1) fp32 drift / origin rebasing — не существует: chunk_id — строго int64,
//!      локаль — строго u16 [0..65535], все переходы через границу чанка
//!      точны байт-в-байт (стык 15 -> 0 доказан тестом).
//!   2) Недетерминизм float — в этом модуле нет ни одного f32/f64 и ни одного
//!      деления в горячем пути: перспектива идёт через L2-таблицу обратных
//!      величин inv_lut (256 KiB, 65536 записей i32), 0 idiv, 0% float.
//!
//! Представление:
//!   global = chunk * CHUNK_SIZE + local,   local ∈ [0, CHUNK_SIZE)
//!   канонический путь: cam_rel = (b_chunk - a_chunk) * CHUNK_SIZE + (b_local - a_local)
//!   — только разности chunk_id, абсолютное значение не нужно никогда
//!     (галактика 1e21 м не влезает в i64 mm, а разности — влезают всегда).
//!
//! Перспектива (v4, near-plane корректность):
//!   inv_lut[dz] = floor((INV_SCALE << INV_SHIFT) / dz),  dz ∈ [NEAR_PLANE_MIN_DZ, 65535]
//!   px = (dx * inv_lut[dz]) >> INV_SHIFT
//!   При dz < 9 значение (1024 << 24) / dz >= 2^31 не влезает в i32 — в v3 это
//!   давало переворот знака. Такие объекты отсекаются near-plane'ом (dz<9 мм
//!   ближе плоскости отсечения — их режет клиппер). dz ∈ [1..8] в таблице
//!   отравлены minInt(i32): если ядро вдруг их прочитает — тест это увидит.
//!
//! Стык чанков: |q1·q2| = |q|² для антиподов (x ~ -x в P³) + тест прогулки
//! 15 -> 0 показывают: склейка бесшовна и без тора mod 16 (chunk_id не
//! оборачивается никогда — это int64).
//!
//! Проверено: Zig 0.14.1, `zig test src/p3_abszero.zig`.

const std = @import("std");

// ---------------------------------------------------------------------------
// Канонические константы слоя 0
// ---------------------------------------------------------------------------

/// Бит на локальную координату: 2^16 = 65536 шагов на чанк.
pub const CHUNK_BITS: u6 = 16;

/// Размер чанка в шагах (мм при шаге 1 мм): 65536 мм = 65.535 м на чанк.
pub const CHUNK_SIZE: i64 = 1 << CHUNK_BITS;

/// Near-plane граница LUT: dz < 9 -> объект отсекается клиппером.
/// Экономическое обоснование: (1024 << 24) / dz при dz <= 8 >= 2^31,
/// т.е. не представимо в i32 — таблица физически не определена там.
pub const NEAR_PLANE_MIN_DZ: i64 = 9;

/// Масштаб перспективы (тот же, что в ASM-ядре bench): scale_s = 1024.
pub const INV_SCALE: i64 = 1024;

/// Дробный сдвиг Q24-представления обратной величины.
pub const INV_SHIFT: u6 = 24;

/// Длина L2-таблицы: весь конечный u16-куб по dz. 65536 * 4 B = 256 KiB — L2.
pub const INV_LUT_LEN: usize = 1 << 16;

/// Компактный вертекс: 6 байт, точность 1 мм внутри чанка 65.535 м.
/// extern (C-раскладка): 3 x u16 = ровно 6 байт, выравнивание 2 — как P3CompactMM в bench.
pub const VertexU16 = extern struct { x: u16, y: u16, z: u16 };

comptime {
    std.debug.assert(@sizeOf(VertexU16) == 6);
}

// ---------------------------------------------------------------------------
// Абсолютный Ноль: (chunk_id int64, локаль u16)
// ---------------------------------------------------------------------------

/// Позиция в мире. Хранится ТОЛЬКО как (чанк, локаль) — без абсолютных координат.
pub const WorldPos = struct {
    chunk: [3]i64,
    local: [3]u16,

    /// Декодирование абсолютного значения допустимо только там, где глобус
    /// помещается в i64 (отладка, сериализация достижимых областей).
    /// Симуляция и рендер используют `camRelAxis` — только разности.
    pub fn fromGlobal(g: [3]i64) WorldPos {
        var out: WorldPos = undefined;
        inline for (0..3) |i| {
            const c = @divFloor(g[i], CHUNK_SIZE);
            out.chunk[i] = c;
            out.local[i] = @intCast(g[i] - c * CHUNK_SIZE);
        }
        return out;
    }

    pub fn toGlobal(self: WorldPos) [3]i64 {
        var out: [3]i64 = undefined;
        inline for (0..3) |i| out[i] = self.chunk[i] * CHUNK_SIZE + self.local[i];
        return out;
    }
};

/// Ядро «Абсолютный Ноль» для одной оси: разность двух позиций через любую
/// границу чанков. Чистый int64, без double, без ветвлений по знаку.
pub fn chunkDelta(c_a: i64, l_a: i64, c_b: i64, l_b: i64, chunk_size: i64) i64 {
    return (c_b - c_a) * chunk_size + (l_b - l_a);
}

/// Камера-относительная координата объекта по одной оси (obj - cam).
pub fn camRelAxis(obj: WorldPos, cam: WorldPos, axis: usize) i64 {
    return chunkDelta(cam.chunk[axis], cam.local[axis], obj.chunk[axis], obj.local[axis], CHUNK_SIZE);
}

/// encode/decode одной оси для произвольного размера чанка (тесты, мини-чанки).
pub const AxisCell = struct { c: i64, l: i64 };

pub fn encodeAxis(g: i64, chunk_size: i64) AxisCell {
    const c = @divFloor(g, chunk_size);
    return .{ .c = c, .l = g - c * chunk_size };
}

// ---------------------------------------------------------------------------
// L2-таблица обратных величин (0 idiv, честная per-object перспектива)
// ---------------------------------------------------------------------------

/// Заполнение inv_lut. Ячейки dz ∈ [1..8] отравлены minInt(i32) — канарейка:
/// ядро обязано их никогда не читать (near-plane), тест ловит обратное.
pub fn buildInvLut(lut: []i32) void {
    std.debug.assert(lut.len == INV_LUT_LEN);
    lut[0] = std.math.maxInt(i32);
    var dz: usize = 1;
    while (dz < INV_LUT_LEN) : (dz += 1) {
        lut[dz] = if (dz < NEAR_PLANE_MIN_DZ)
            std.math.minInt(i32) // poison
        else
            @intCast(@divTrunc(@as(i64, INV_SCALE) << INV_SHIFT, @as(i64, @intCast(dz))));
    }
}

/// Near-plane отсечка: возвращает true, если объект должен быть выброшен
/// до перспективы (dz ближе 9 мм при каноническом шаге 1 мм).
pub inline fn dzCulled(dz: i64) bool {
    return dz < NEAR_PLANE_MIN_DZ;
}

/// Проекция одной оси: (rel * inv) >> INV_SHIFT. rel — камера-относительное,
/// inv — запись inv_lut[dz]. Погрешность против точного деления <= 1 LSB.
pub inline fn projectAxis(rel: i64, inv: i32) i64 {
    return (rel * @as(i64, inv)) >> INV_SHIFT;
}

/// Чанк-видимость для фильтра: все оси |chunk - cam_chunk| <= radius.
/// Чистый int64 — тора mod 16 не существует, стык 15 -> 16 не оборачивается.
pub fn chunkVisible(chunk: [3]i64, cam_chunk: [3]i64, radius: i64) bool {
    inline for (0..3) |i| {
        const d = chunk[i] - cam_chunk[i];
        if (d > radius or -d > radius) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Антиподальная склейка P³ (x ~ -x): d_FS = 0 через |q1·q2| = |q|²
// ---------------------------------------------------------------------------

pub fn antipodalSeam(q1: [4]i64, q2: [4]i64) bool {
    var dot: i64 = 0;
    var norm: i64 = 0;
    inline for (0..4) |i| {
        dot += q1[i] * q2[i];
        norm += q1[i] * q1[i];
    }
    const abs_dot = if (dot < 0) -dot else dot;
    return abs_dot == norm;
}

// ---------------------------------------------------------------------------
// Тесты (zig test src/p3_abszero.zig)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "encode/decode: round-trip через стыки, включая отрицательные чанки" {
    var k: i64 = -48;
    while (k <= 48) : (k += 1) {
        const cell = encodeAxis(k, 16);
        try testing.expect(cell.l >= 0 and cell.l < 16);
        try testing.expectEqual(k, cell.c * 16 + cell.l);
    }
    var big: i64 = 65530;
    while (big <= 65542) : (big += 1) {
        const cell = encodeAxis(big, CHUNK_SIZE);
        try testing.expectEqual(big, cell.c * CHUNK_SIZE + cell.l);
        try testing.expect(cell.l >= 0 and cell.l < CHUNK_SIZE);
    }
}

test "стык 15 -> 0: локаль оборачивается, chunk_id НЕ оборачивается (нет тора)" {
    // k = 15: (чанк 0, локаль 15); k = 16: (чанк 1, локаль 0) — идёт ВПЕРЁД
    const a = encodeAxis(15, 16);
    const b = encodeAxis(16, 16);
    try testing.expectEqual(@as(i64, 0), a.c);
    try testing.expectEqual(@as(i64, 15), a.l);
    try testing.expectEqual(@as(i64, 1), b.c);
    try testing.expectEqual(@as(i64, 0), b.l);
    // последовательность чанков: ..., 14, 15, 16, 17 — никогда не 15, 0
    try testing.expectEqual(@as(i64, 16), encodeAxis(16 * 16 + 5, 16).c);
    try testing.expectEqual(@as(i64, 17), encodeAxis(17 * 16 + 0, 16).c);
}

test "chunk_delta == прямая разность с обеих сторон стыка (камера в чанке -1)" {
    const chunk_size: i64 = 16;
    const cam = encodeAxis(-2, chunk_size); // чанк -1, локаль 14
    var k: i64 = -48;
    while (k <= 48) : (k += 1) {
        const obj = encodeAxis(k, chunk_size);
        const rel = chunkDelta(cam.c, cam.l, obj.c, obj.l, chunk_size);
        try testing.expectEqual(k - (-2), rel);
    }
}

test "производственный стык 65535 -> 0: рендер не видит шва" {
    // O0: (ч0, l65534), dx=4 | O1: (ч1, l6), dx=12 ЧЕРЕЗ стык | референсы внутри чанка
    const cam = WorldPos.fromGlobal(.{ 65530, 0, 0 });
    const o0 = WorldPos.fromGlobal(.{ 65534, 0, 1000 });
    const o1 = WorldPos.fromGlobal(.{ 65542, 0, 1000 });
    try testing.expectEqual(@as(i64, 0), cam.chunk[0]);
    try testing.expectEqual(@as(i64, 65530), cam.local[0]);
    try testing.expectEqual(@as(i64, 1), o1.chunk[0]);
    try testing.expectEqual(@as(i64, 6), o1.local[0]);
    try testing.expectEqual(@as(i64, 4), camRelAxis(o0, cam, 0));
    try testing.expectEqual(@as(i64, 12), camRelAxis(o1, cam, 0));
    // по оси Z оба в чанке 0, dz = 1000
    try testing.expectEqual(@as(i64, 1000), camRelAxis(o1, cam, 2));
}

test "near-plane: dz 1..8 отсечены, dz >= 9 точен до 1 LSB" {
    const lut = try testing.allocator.alloc(i32, INV_LUT_LEN);
    defer testing.allocator.free(lut);
    buildInvLut(lut);

    try testing.expect(dzCulled(0));
    var dz: i64 = 1;
    while (dz < NEAR_PLANE_MIN_DZ) : (dz += 1) {
        try testing.expect(dzCulled(dz));
        try testing.expectEqual(@as(i32, std.math.minInt(i32)), lut[@intCast(dz)]);
    }
    dz = NEAR_PLANE_MIN_DZ;
    while (dz <= 64) : (dz += 1) {
        try testing.expect(!dzCulled(dz));
        const inv = lut[@intCast(dz)];
        const dx: i64 = 1000;
        const exact = @divTrunc(dx * INV_SCALE, dz);
        const got = projectAxis(dx, inv);
        const diff = if (got - exact < 0) exact - got else got - exact;
        try testing.expect(diff <= 1);
    }
}

test "inv_lut: 65535 записей, переполнение i32 отсутствует при dz >= 9" {
    const lut = try testing.allocator.alloc(i32, INV_LUT_LEN);
    defer testing.allocator.free(lut);
    buildInvLut(lut);
    try testing.expectEqual(@as(i32, 0x7FFFFFFF), lut[0]);
    // dz = 65535 (самая дальняя запись): floor((1024 << 24) / 65535) = 262148
    try testing.expectEqual(@as(i32, 262148), lut[65535]);
    // все записи dz >= 9 положительны (переворот знака v3 исключён)
    var dz: usize = NEAR_PLANE_MIN_DZ;
    while (dz < INV_LUT_LEN) : (dz += 1) try testing.expect(lut[dz] > 0);
}

test "чанк-фильтр: тора mod 16 нет — 16 сосед 15, а 0 — НЕТ" {
    try testing.expect(chunkVisible(.{ 14, 8, 8 }, .{ 15, 8, 8 }, 1));
    try testing.expect(chunkVisible(.{ 15, 8, 8 }, .{ 15, 8, 8 }, 1));
    try testing.expect(chunkVisible(.{ 16, 8, 8 }, .{ 15, 8, 8 }, 1)); // стык 15 -> 16 соседний!
    try testing.expect(!chunkVisible(.{ 0, 8, 8 }, .{ 15, 8, 8 }, 1)); // под тором был бы виден!
    try testing.expect(!chunkVisible(.{ 17, 8, 8 }, .{ 15, 8, 8 }, 1));
    try testing.expect(chunkVisible(.{ 1, 8, 8 }, .{ 0, 8, 8 }, 1));
    try testing.expect(!chunkVisible(.{ 15, 8, 8 }, .{ 0, 8, 8 }, 1)); // и симметрично
}

test "антиподальная склейка P3: |q1.q2| = |q|^2 -> d_FS = 0 (эквивалентные точки P3)" {
    // x ~ -x: антиподы — одна точка P3
    try testing.expect(antipodalSeam(.{ 1024, 0, 0, 1024 }, .{ -1024, 0, 0, -1024 }));
    try testing.expect(antipodalSeam(.{ 7, -3, 11, 5 }, .{ -7, 3, -11, -5 }));
    // та же точка (q ~ q) — тоже d_FS = 0
    try testing.expect(antipodalSeam(.{ 1024, 0, 0, 1024 }, .{ 1024, 0, 0, 1024 }));
    // разные точки: q2 = (1024,0,0,-1024) ортогональна q1 -> |dot| = 0 != |q|^2
    try testing.expect(!antipodalSeam(.{ 1024, 0, 0, 1024 }, .{ 1024, 0, 0, -1024 }));
}

test "VertexU16 весит ровно 6 байт" {
    try testing.expectEqual(@as(usize, 6), @sizeOf(VertexU16));
}
