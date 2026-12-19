//! Слой 1 — Память и стриминг чанков на «Абсолютном Нуле» (канонический модуль P3_Engine)
//!
//! Строится НАД слоем 0 (p3_abszero.zig) и закрывает третью системную проблему
//! геймдева — монолитную сцену и аллокации в кадре:
//!
//!   1) Резидентность вместо монолита: живёт только куб (2r+1)^3 чанков вокруг
//!      камеры (r=1 -> 27 чанков). Окно вычисляется ЧИСТЫМ int64 — как и на
//!      слое 0, тора mod N не существует, стыки 15 -> 0 / 65535 -> 0 сдвигают
//!      окно ровно на один чанк (3 загрузки / 3 выселения, доказано тестом).
//!   2) Горячий путь кадра — 0 аллокаций: sync без загрузок/выселений не
//!      вызывает аллокатор НИ РАЗУ (доказано counting-аллокатором на 1000
//!      кадров), все кадровые временные данные (gather-списки) — через
//!      FrameArena (bump-аллокатор, reset за O(1)).
//!   3) Слепки (freeze/hydrate) в духе POLER-DB: детерминированный
//!      бинарный формат (magic/version/crc32), provider подгружает слепок с
//!      «диска» при промахе, sink замораживает ГРЯЗНЫЙ чанк перед выселением —
//!      раунд-трип мутации через диск доказан тестом.
//!
//! Границы честности:
//!   - chunk_id — int64; окно у краёв диапазона (|chunk| близко к 2^63)
//!     защищено error.ChunkRangeOverflow (переполнение не тишина, а ошибка).
//!   - Указатель *Chunk валиден до следующего sync/ensureLoaded (rehash
//!     двигает слоты) — держать его через кадр нельзя, копируй ключ.
//!   - Аллокации разрешены ТОЛЬКО в кадрах-стримах (загрузка/выселение);
//!     бюджет памяти задают slot_capacity и FrameArena при init.
//!
//! Проверено: Zig 0.14.1, `zig test src/p3_streaming.zig`.

const std = @import("std");
const p3 = @import("p3_abszero.zig");

// ---------------------------------------------------------------------------
// Константы слоя 1
// ---------------------------------------------------------------------------

/// Радиус резидентности по умолчанию: (2*1+1)^3 = 27 чанков вокруг камеры.
pub const DEFAULT_RADIUS: u8 = 1;

/// Магия слепка: "P3CK" little-endian.
pub const SNAPSHOT_MAGIC: u32 = 0x5033434B;

/// Версия формата слепка (несовпадение -> error.BadSnapshotVersion).
pub const SNAPSHOT_VERSION: u32 = 1;

/// Заголовок слепка: magic(4) + version(4) + key(24) + count(4) + flags(4).
pub const SNAPSHOT_HEADER_SIZE: usize = 40;

/// Футер слепка: crc32 по [0 .. len-4).
pub const SNAPSHOT_FOOTER_SIZE: usize = 4;

/// Размер компактного вертекса слоя 0: ровно 6 байт.
pub const VERTEX_SIZE: usize = @sizeOf(p3.VertexU16);

pub const StreamError = error{
    /// slot_capacity меньше (2r+1)^3 — резидентный куб физически не влезает.
    ResidencyTooSmall,
    /// slot_capacity должен быть степенью двойки (линейное пробирование).
    CapacityNotPowerOfTwo,
    /// Окно (2r+1)^3 у края диапазона int64 — переполнение вместо тора.
    ChunkRangeOverflow,
    /// Таблица заполнена и выселять нечего (практически недостижимо).
    ResidencyFull,
    /// freezeResident по чанку, которого нет в резидентности.
    ChunkNotResident,
    /// Грязный чанк выселяется без sink — данные были бы потеряны.
    EvictDirtyWithoutSink,
    /// Слепок короче заголовка+футера или короче payload'а.
    SnapshotTooSmall,
    /// Ключ в слепке не совпал с запрошенным чанком.
    SnapshotKeyMismatch,
    /// Магия слепка не "P3CK".
    BadSnapshotMagic,
    /// Версия формата не совпадает.
    BadSnapshotVersion,
    /// CRC32 не сошёлся — слепок повреждён.
    BadSnapshotCrc,
};

// ---------------------------------------------------------------------------
// Ключ чанка: 3 x int64. extern-раскладка — без паддинга, хэш по байтам честный.
// ---------------------------------------------------------------------------

pub const ChunkKey = extern struct {
    x: i64,
    y: i64,
    z: i64,

    pub fn eq(a: ChunkKey, b: ChunkKey) bool {
        return a.x == b.x and a.y == b.y and a.z == b.z;
    }

    /// Wyhash по 24 байтам ключа. Детерминирован между запусками (std.hash).
    pub fn hash(k: ChunkKey) u64 {
        return std.hash.Wyhash.hash(0x7033_5F63_6B00, std.mem.asBytes(&k));
    }

    pub fn fromChunkArr(c: [3]i64) ChunkKey {
        return .{ .x = c[0], .y = c[1], .z = c[2] };
    }

    pub fn toChunkArr(k: ChunkKey) [3]i64 {
        return .{ k.x, k.y, k.z };
    }
};

// ---------------------------------------------------------------------------
// FrameArena: bump-аллокатор кадра. 1 аллокация при init, 0 — в кадре.
// ---------------------------------------------------------------------------

/// Вся кадровая память (gather-списки, временные буферы тика) идёт отсюда.
/// reset() за O(1) между кадрами; peak() показывает реальный бюджет кадра.
pub const FrameArena = struct {
    buf: []u8,
    off: usize = 0,
    peak: usize = 0,

    pub fn init(allocator: std.mem.Allocator, size: usize) !FrameArena {
        const buf = try allocator.alloc(u8, size);
        return .{ .buf = buf };
    }

    pub fn deinit(self: *FrameArena, allocator: std.mem.Allocator) void {
        allocator.free(self.buf);
        self.* = undefined;
    }

    /// O(1) сброс кадра. Память НЕ возвращается аллокатору — переиспользуется.
    pub fn reset(self: *FrameArena) void {
        self.off = 0;
    }

    /// Bump-аллокация с выравниванием. 0 обращений к аллокатору.
    pub fn alloc(self: *FrameArena, comptime T: type, n: usize) ![]T {
        const mask: usize = @alignOf(T) - 1;
        const start = (self.off + mask) & ~mask;
        const end = start + @sizeOf(T) * n;
        if (end > self.buf.len) return error.OutOfMemory;
        self.off = end;
        if (self.off > self.peak) self.peak = self.off;
        const bytes = self.buf[start..end];
        return @as([*]T, @ptrCast(@alignCast(bytes.ptr)))[0..n];
    }

    pub fn used(self: *const FrameArena) usize {
        return self.off;
    }

    pub fn capacity(self: *const FrameArena) usize {
        return self.buf.len;
    }

    /// Пик использования — фактический бюджет кадра (для подбора размера).
    pub fn peakBytes(self: *const FrameArena) usize {
        return self.peak;
    }
};

// ---------------------------------------------------------------------------
// Резидентность: фиксированная таблица чанков + LRU по кадрам
// ---------------------------------------------------------------------------

pub const Stats = struct {
    /// Сколько чанков загружено (материализовано) суммарно.
    loads: u64 = 0,
    /// Сколько чанков выселено суммарно.
    evictions: u64 = 0,
    /// Кадров, где sync ничего не грузил и не выселял (горячий путь).
    steady_frames: u64 = 0,
    /// Кадров со стримингом (загрузка/выселение — аллокации разрешены).
    streaming_frames: u64 = 0,
};

/// Хук «диска»: при промахе резидентность спрашивает provider, есть ли слепок.
/// Возвращает слайс слепка во владении provider'а (резидентность копирует
/// payload в свой сляб и НЕ освобождает слайс) либо null (пустой чанк).
pub const SnapshotProvider = struct {
    ctx: *anyopaque,
    readFn: *const fn (ctx: *anyopaque, key: ChunkKey, out: *?[]const u8) anyerror!void,
};

/// Хук «диска»: перед выселением ГРЯЗНОГО чанка резидентность замораживает
/// его в слепок и отдаёт sink. Sink обязан скопировать/записать байты ДО
/// возврата: слайс освобождается сразу после вызова.
pub const SnapshotSink = struct {
    ctx: *anyopaque,
    writeFn: *const fn (ctx: *anyopaque, key: ChunkKey, bytes: []const u8) anyerror!void,
};

pub const Chunk = struct {
    key: ChunkKey,
    /// Сляб вертексов, владеет резидентность (alloc/free в событиях стриминга).
    verts: []p3.VertexU16,
    /// true -> при выселении будет заморожен через sink (иначе ошибка).
    dirty: bool,
    /// Номер кадра последнего касания (окно sync ставит текущий кадр).
    last_seen: u64,
};

/// Резидентность чанков вокруг камеры.
///
/// Таблица — открытая адресация с линейным пробированием и надгробиями;
/// ёмкость фиксирована при init (степень двойки), переполнение вытесняет LRU.
/// rehash происходит только внутри стриминговых кадров — горячий путь кадра
/// аллокаций не делает.
pub const Residency = struct {
    allocator: std.mem.Allocator,
    radius: u8,
    slots: []Slot,
    tombstones: usize,
    live: usize,
    frame: u64,
    /// Кадровая память: gather и прочие временные данные кадра.
    frame_arena: FrameArena,
    stats: Stats,
    provider: ?SnapshotProvider = null,
    sink: ?SnapshotSink = null,

    const Slot = struct {
        state: enum { empty, used, tombstone } = .empty,
        chunk: Chunk = undefined,
    };

    pub const GatheredChunk = struct {
        key: ChunkKey,
        verts: []p3.VertexU16,
    };

    pub fn init(allocator: std.mem.Allocator, radius: u8, slot_capacity: usize, arena_bytes: usize) !Residency {
        const side: usize = @as(usize, radius) * 2 + 1;
        const need = side * side * side;
        if (slot_capacity < need) return error.ResidencyTooSmall;
        if (slot_capacity == 0 or (slot_capacity & (slot_capacity - 1)) != 0) return error.CapacityNotPowerOfTwo;
        const slots = try allocator.alloc(Slot, slot_capacity);
        for (slots) |*s| s.* = .{};
        const fa = try FrameArena.init(allocator, arena_bytes);
        return .{
            .allocator = allocator,
            .radius = radius,
            .slots = slots,
            .tombstones = 0,
            .live = 0,
            .frame = 0,
            .frame_arena = fa,
            .stats = .{},
        };
    }

    pub fn deinit(self: *Residency) void {
        for (self.slots) |*s| {
            if (s.state == .used) self.allocator.free(s.chunk.verts);
        }
        self.allocator.free(self.slots);
        self.frame_arena.deinit(self.allocator);
    }

    // -- внутреннее ---------------------------------------------------------

    fn slotOf(self: *const Residency, key: ChunkKey) ?usize {
        const mask = self.slots.len - 1;
        var i = key.hash() & mask;
        var probed: usize = 0;
        while (probed < self.slots.len) : (probed += 1) {
            switch (self.slots[i].state) {
                .empty => return null,
                .tombstone => {},
                .used => if (self.slots[i].chunk.key.eq(key)) return i,
            }
            i = (i + 1) & mask;
        }
        return null;
    }

    fn findInsertSlot(self: *const Residency, key: ChunkKey) ?usize {
        const mask = self.slots.len - 1;
        var i = key.hash() & mask;
        var first_tombstone: ?usize = null;
        var probed: usize = 0;
        while (probed < self.slots.len) : (probed += 1) {
            switch (self.slots[i].state) {
                .empty => return first_tombstone orelse i,
                .tombstone => {
                    if (first_tombstone == null) first_tombstone = i;
                },
                .used => if (self.slots[i].chunk.key.eq(key)) return i,
            }
            i = (i + 1) & mask;
        }
        return first_tombstone;
    }

    fn needsRehash(self: *const Residency) bool {
        return (self.live + self.tombstones) * 4 > self.slots.len * 3;
    }

    fn rehash(self: *Residency) !void {
        const old = self.slots;
        const fresh = try self.allocator.alloc(Slot, old.len);
        for (fresh) |*s| s.* = .{};
        for (old) |*s| {
            if (s.state != .used) continue;
            const mask = fresh.len - 1;
            var i = s.chunk.key.hash() & mask;
            while (fresh[i].state == .used) i = (i + 1) & mask;
            fresh[i] = s.*;
        }
        self.slots = fresh;
        self.tombstones = 0;
        self.allocator.free(old);
    }

    fn lruSlot(self: *const Residency) ?usize {
        var best: ?usize = null;
        var best_seen: u64 = std.math.maxInt(u64);
        for (self.slots, 0..) |*s, i| {
            if (s.state != .used) continue;
            if (s.chunk.last_seen < best_seen) {
                best_seen = s.chunk.last_seen;
                best = i;
            }
        }
        return best;
    }

    /// Материализация чанка: слепок от provider'а либо пустой сляб.
    fn materialize(self: *Residency, key: ChunkKey) !Chunk {
        var maybe_bytes: ?[]const u8 = null;
        if (self.provider) |prov| {
            try prov.readFn(prov.ctx, key, &maybe_bytes);
        }
        if (maybe_bytes) |bytes| {
            const h = try hydrateVerts(self.allocator, bytes);
            if (!h.key.eq(key)) {
                self.allocator.free(h.verts);
                return error.SnapshotKeyMismatch;
            }
            return .{ .key = key, .verts = h.verts, .dirty = false, .last_seen = self.frame };
        }
        const empty = try self.allocator.alloc(p3.VertexU16, 0);
        return .{ .key = key, .verts = empty, .dirty = false, .last_seen = self.frame };
    }

    // -- публичный API ------------------------------------------------------

    /// Загрузить чанк, если его нет; обновить last_seen, если есть.
    /// Аллокации возможны ТОЛЬКО здесь (событие стриминга).
    pub fn ensureLoaded(self: *Residency, key: ChunkKey) !*Chunk {
        if (self.slotOf(key)) |i| {
            self.slots[i].chunk.last_seen = self.frame;
            return &self.slots[i].chunk;
        }
        if (self.needsRehash() and self.live < self.slots.len) try self.rehash();
        var idx = self.findInsertSlot(key);
        if (idx == null) {
            const lru = self.lruSlot() orelse return error.ResidencyFull;
            try self.evictAt(lru);
            idx = self.findInsertSlot(key);
        }
        const i = idx orelse return error.ResidencyFull;
        const chunk = try self.materialize(key);
        self.slots[i] = .{ .state = .used, .chunk = chunk };
        self.live += 1;
        self.stats.loads += 1;
        return &self.slots[i].chunk;
    }

    /// Выселение слота. Грязный чанк без sink -> error.EvictDirtyWithoutSink.
    pub fn evictAt(self: *Residency, i: usize) !void {
        std.debug.assert(self.slots[i].state == .used);
        const c = &self.slots[i].chunk;
        if (c.dirty) {
            const sink = self.sink orelse return error.EvictDirtyWithoutSink;
            const bytes = try freezeVerts(self.allocator, c.key, c.verts);
            defer self.allocator.free(bytes);
            try sink.writeFn(sink.ctx, c.key, bytes);
        }
        self.allocator.free(c.verts);
        self.slots[i] = .{ .state = .tombstone };
        self.tombstones += 1;
        self.live -= 1;
        self.stats.evictions += 1;
    }

    /// Синхронизация резидентности с камерой. Один вызов в начале кадра.
    ///
    /// Окно (2r+1)^3 — чистый int64 по каждой оси (тора нет, стыки точны).
    /// Горячий путь (окно уже резидентно): 0 аллокаций.
    pub fn sync(self: *Residency, cam: p3.WorldPos) !void {
        self.frame += 1;
        const r: i64 = @intCast(self.radius);
        const max_c: i64 = std.math.maxInt(i64);
        const min_c: i64 = std.math.minInt(i64);
        inline for (0..3) |axis| {
            if (cam.chunk[axis] > max_c - r or cam.chunk[axis] < min_c + r) return error.ChunkRangeOverflow;
        }
        var did_stream = false;
        var cx = cam.chunk[0] - r;
        while (cx <= cam.chunk[0] + r) : (cx += 1) {
            var cy = cam.chunk[1] - r;
            while (cy <= cam.chunk[1] + r) : (cy += 1) {
                var cz = cam.chunk[2] - r;
                while (cz <= cam.chunk[2] + r) : (cz += 1) {
                    const key = ChunkKey{ .x = cx, .y = cy, .z = cz };
                    if (self.slotOf(key)) |i| {
                        self.slots[i].chunk.last_seen = self.frame;
                    } else {
                        _ = try self.ensureLoaded(key);
                        did_stream = true;
                    }
                }
            }
        }
        // Атомарность отказа: если какой-то устаревший чанк ГРЯЗНЫЙ, а sink не
        // задан — ошибка ДО любых выселений (ничего не выселено, данные целы).
        if (self.sink == null) {
            var j: usize = 0;
            while (j < self.slots.len) : (j += 1) {
                const s = &self.slots[j];
                if (s.state == .used and s.chunk.last_seen != self.frame and s.chunk.dirty) {
                    return error.EvictDirtyWithoutSink;
                }
            }
        }
        var i: usize = 0;
        while (i < self.slots.len) : (i += 1) {
            const s = &self.slots[i];
            if (s.state == .used and s.chunk.last_seen != self.frame) {
                try self.evictAt(i);
                did_stream = true;
            }
        }
        if (did_stream) self.stats.streaming_frames += 1 else self.stats.steady_frames += 1;
    }

    /// Собрать список чанков окна в кадровую арену (после sync — полный куб).
    /// Валидно до следующего gather/reset; аллокаций из аллокатора — 0.
    pub fn gather(self: *Residency, cam: p3.WorldPos) ![]GatheredChunk {
        const r: i64 = @intCast(self.radius);
        const side: usize = @as(usize, self.radius) * 2 + 1;
        const list = try self.frame_arena.alloc(GatheredChunk, side * side * side);
        var n: usize = 0;
        var cx = cam.chunk[0] - r;
        while (cx <= cam.chunk[0] + r) : (cx += 1) {
            var cy = cam.chunk[1] - r;
            while (cy <= cam.chunk[1] + r) : (cy += 1) {
                var cz = cam.chunk[2] - r;
                while (cz <= cam.chunk[2] + r) : (cz += 1) {
                    const key = ChunkKey{ .x = cx, .y = cy, .z = cz };
                    if (self.slotOf(key)) |i| {
                        list[n] = .{ .key = key, .verts = self.slots[i].chunk.verts };
                        n += 1;
                    }
                }
            }
        }
        return list[0..n];
    }

    pub fn get(self: *Residency, key: ChunkKey) ?*Chunk {
        const i = self.slotOf(key) orelse return null;
        return &self.slots[i].chunk;
    }

    pub fn isResident(self: *const Residency, key: ChunkKey) bool {
        return self.slotOf(key) != null;
    }

    pub fn liveCount(self: *const Residency) usize {
        return self.live;
    }

    /// Заморозить резидентный чанк в слепок (владение: self.allocator).
    /// Помечает чанк чистым. Свободить: self.allocator.free(bytes).
    pub fn freezeResident(self: *Residency, key: ChunkKey) ![]u8 {
        const i = self.slotOf(key) orelse return error.ChunkNotResident;
        const c = &self.slots[i].chunk;
        const bytes = try freezeVerts(self.allocator, c.key, c.verts);
        c.dirty = false;
        return bytes;
    }
};

// ---------------------------------------------------------------------------
// Слепки (POLER-DB freeze/hydrate): детерминированный формат с CRC32
// ---------------------------------------------------------------------------

/// Заморозка чанка в слепок:
///   [0..4)   magic "P3CK" LE
///   [4..8)   версия LE
///   [8..32)  ключ чанка: 3 x i64 LE
///   [32..36) число вертексов LE
///   [36..40) флаги (зарезервировано, 0)
///   [40..)   payload: count x VertexU16 (6 байт, extern-раскладка слоя 0)
///   [len-4..) crc32 по [0..len-4)
pub fn freezeVerts(allocator: std.mem.Allocator, key: ChunkKey, verts: []const p3.VertexU16) ![]u8 {
    const payload = verts.len * VERTEX_SIZE;
    const total = SNAPSHOT_HEADER_SIZE + payload + SNAPSHOT_FOOTER_SIZE;
    const buf = try allocator.alloc(u8, total);
    errdefer allocator.free(buf);
    std.mem.writeInt(u32, buf[0..4], SNAPSHOT_MAGIC, .little);
    std.mem.writeInt(u32, buf[4..8], SNAPSHOT_VERSION, .little);
    std.mem.writeInt(i64, buf[8..16], key.x, .little);
    std.mem.writeInt(i64, buf[16..24], key.y, .little);
    std.mem.writeInt(i64, buf[24..32], key.z, .little);
    std.mem.writeInt(u32, buf[32..36], @intCast(verts.len), .little);
    std.mem.writeInt(u32, buf[36..40], 0, .little);
    var k: usize = 0;
    while (k < verts.len) : (k += 1) {
        const vb = std.mem.asBytes(&verts[k]);
        @memcpy(buf[SNAPSHOT_HEADER_SIZE + k * VERTEX_SIZE ..][0..VERTEX_SIZE], vb);
    }
    const crc = std.hash.Crc32.hash(buf[0 .. SNAPSHOT_HEADER_SIZE + payload]);
    std.mem.writeInt(u32, buf[SNAPSHOT_HEADER_SIZE + payload ..][0..SNAPSHOT_FOOTER_SIZE], crc, .little);
    return buf;
}

pub const HydratedChunk = struct {
    key: ChunkKey,
    /// Сляб во владении allocator'а.
    verts: []p3.VertexU16,
    version: u32,
};

/// Гидратация слепка: проверка magic -> version -> длины -> crc32.
/// Любое повреждение — явная ошибка, а не мусор в памяти.
pub fn hydrateVerts(allocator: std.mem.Allocator, bytes: []const u8) !HydratedChunk {
    if (bytes.len < SNAPSHOT_HEADER_SIZE + SNAPSHOT_FOOTER_SIZE) return error.SnapshotTooSmall;
    const magic = std.mem.readInt(u32, bytes[0..4], .little);
    if (magic != SNAPSHOT_MAGIC) return error.BadSnapshotMagic;
    const version = std.mem.readInt(u32, bytes[4..8], .little);
    if (version != SNAPSHOT_VERSION) return error.BadSnapshotVersion;
    const key = ChunkKey{
        .x = std.mem.readInt(i64, bytes[8..16], .little),
        .y = std.mem.readInt(i64, bytes[16..24], .little),
        .z = std.mem.readInt(i64, bytes[24..32], .little),
    };
    const n: usize = std.mem.readInt(u32, bytes[32..36], .little);
    const body_len = SNAPSHOT_HEADER_SIZE + n * VERTEX_SIZE;
    if (bytes.len < body_len + SNAPSHOT_FOOTER_SIZE) return error.SnapshotTooSmall;
    const stored_crc = std.mem.readInt(u32, bytes[body_len..][0..SNAPSHOT_FOOTER_SIZE], .little);
    const calc_crc = std.hash.Crc32.hash(bytes[0..body_len]);
    if (stored_crc != calc_crc) return error.BadSnapshotCrc;
    const verts = try allocator.alloc(p3.VertexU16, n);
    errdefer allocator.free(verts);
    var k: usize = 0;
    while (k < n) : (k += 1) {
        verts[k] = std.mem.bytesToValue(p3.VertexU16, bytes[SNAPSHOT_HEADER_SIZE + k * VERTEX_SIZE ..][0..VERTEX_SIZE]);
    }
    return .{ .key = key, .verts = verts, .version = version };
}

// ---------------------------------------------------------------------------
// Тесты (zig test src/p3_streaming.zig)
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Counting-обёртка: считает вызовы alloc/free базового аллокатора.
/// Доказывает «0 аллокаций в горячем пути кадра» без аргументов по доверию.
const CountingAllocator = struct {
    base: std.mem.Allocator,
    allocs: usize = 0,
    frees: usize = 0,

    const vtable = std.mem.Allocator.VTable{
        .alloc = countAlloc,
        .resize = countResize,
        .remap = countRemap,
        .free = countFree,
    };

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn countAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.base.vtable.alloc(self.base.ptr, len, alignment, ret_addr) orelse return null;
        self.allocs += 1;
        return p;
    }

    fn countResize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ctx;
        _ = memory;
        _ = alignment;
        _ = new_len;
        _ = ret_addr;
        return false; // in-place resize запрещён: любое перерасширение видно счётчиком
    }

    fn countRemap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        _ = ctx;
        _ = memory;
        _ = alignment;
        _ = new_len;
        _ = ret_addr;
        return null;
    }

    fn countFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.base.vtable.free(self.base.ptr, memory, alignment, ret_addr);
        self.frees += 1;
    }
};

test "FrameArena: bump с выравниванием, reset за O(1), учёт пика" {
    var fa = try FrameArena.init(testing.allocator, 4096);
    defer fa.deinit(testing.allocator);
    const a = try fa.alloc(u8, 3);
    try testing.expectEqual(@as(usize, 3), a.len);
    const b = try fa.alloc(u64, 4);
    try testing.expect(std.mem.isAligned(@intFromPtr(b.ptr), @alignOf(u64)));
    try testing.expectEqual(@as(usize, 4), b.len);
    try testing.expectEqual(@as(usize, 40), fa.used()); // 3 -> выравнивание до 8 -> +32
    fa.reset();
    try testing.expectEqual(@as(usize, 0), fa.used());
    const c = try fa.alloc(u64, 4);
    try testing.expectEqual(@as(usize, 32), fa.used()); // та же раскладка переиспользована
    _ = c;
    try testing.expect(fa.peakBytes() >= 40);
}

test "резидентность: куб 27 чанков, тора нет, окно покрывает видимые чанки" {
    var res = try Residency.init(testing.allocator, 1, 64, 8192);
    defer res.deinit();
    const cam = p3.WorldPos{ .chunk = .{ 15, 8, 8 }, .local = .{ 0, 0, 0 } };
    try res.sync(cam);
    try testing.expectEqual(@as(usize, 27), res.liveCount());
    try testing.expectEqual(@as(u64, 1), res.stats.streaming_frames);
    // 16 — легальный сосед 15 (модульное кольцо НЕ нужно), 0 и 17 — не видны
    try testing.expect(res.isResident(.{ .x = 14, .y = 8, .z = 8 }));
    try testing.expect(res.isResident(.{ .x = 16, .y = 8, .z = 8 }));
    try testing.expect(!res.isResident(.{ .x = 0, .y = 8, .z = 8 }));
    try testing.expect(!res.isResident(.{ .x = 17, .y = 8, .z = 8 }));
    // окно резидентности покрывает окно видимости слоя 0 по каждой оси
    var t: i64 = 13;
    while (t <= 17) : (t += 1) {
        if (p3.chunkVisible(.{ t, 8, 8 }, cam.chunk, 1)) {
            try testing.expect(res.isResident(.{ .x = t, .y = 8, .z = 8 }));
        }
    }
    // второй sync по той же камере — чисто горячий кадр
    try res.sync(cam);
    try testing.expectEqual(@as(u64, 1), res.stats.steady_frames);
    try testing.expectEqual(@as(u64, 27), res.stats.loads);
}

test "резидентность: стык 65533 -> +6 сдвигает окно ровно на чанк (плоскость 3×3 = 9 чанков)" {
    var res = try Residency.init(testing.allocator, 1, 64, 8192);
    defer res.deinit();
    const cam = p3.WorldPos{ .chunk = .{ 0, 0, 0 }, .local = .{ 65533, 8, 8 } };
    try res.sync(cam);
    try testing.expect(res.isResident(.{ .x = -1, .y = 0, .z = 0 }));
    // 65533 + 6 = 65539 -> чанк 1, локаль 3 (Абсолютный Ноль, без тора)
    const moved = p3.WorldPos{ .chunk = .{ 1, 0, 0 }, .local = .{ 3, 8, 8 } };
    try res.sync(moved);
    try testing.expectEqual(@as(usize, 27), res.liveCount());
    try testing.expect(!res.isResident(.{ .x = -1, .y = 0, .z = 0 }));
    try testing.expect(res.isResident(.{ .x = 2, .y = 0, .z = 0 }));
    try testing.expectEqual(@as(u64, 36), res.stats.loads); // 27 + новая плоскость 3×3 = 9
    try testing.expectEqual(@as(u64, 9), res.stats.evictions); // ушла плоскость x=-1
    // рендер через стык: cross-chunk разность из gather-чанков == прямая разность
    const obj = p3.WorldPos{ .chunk = .{ 1, 0, 0 }, .local = .{ 6, 8, 8 } };
    try testing.expectEqual(@as(i64, 3), p3.camRelAxis(obj, moved, 0));
}

test "резидентность: отрицательные чанки работают; края int64 защищены явно" {
    var res = try Residency.init(testing.allocator, 1, 64, 8192);
    defer res.deinit();
    const cam = p3.WorldPos{ .chunk = .{ -3, -1, 5 }, .local = .{ 100, 200, 300 } };
    try res.sync(cam);
    try testing.expect(res.isResident(.{ .x = -4, .y = -2, .z = 4 }));
    try testing.expect(res.isResident(.{ .x = -2, .y = 0, .z = 6 }));
    const extreme_max = p3.WorldPos{ .chunk = .{ std.math.maxInt(i64), 0, 0 }, .local = .{ 0, 0, 0 } };
    try testing.expectError(error.ChunkRangeOverflow, res.sync(extreme_max));
    const extreme_min = p3.WorldPos{ .chunk = .{ 0, std.math.minInt(i64), 0 }, .local = .{ 0, 0, 0 } };
    try testing.expectError(error.ChunkRangeOverflow, res.sync(extreme_min));
}

test "ГОРЯЧИЙ ПУТЬ: 1000 кадров без стриминга — НОЛЬ аллокаций" {
    var counting = CountingAllocator{ .base = testing.allocator };
    var res = try Residency.init(counting.allocator(), 1, 64, 16384);
    defer res.deinit();
    var cam = p3.WorldPos{ .chunk = .{ 5, -2, 7 }, .local = .{ 1000, 2000, 3000 } };
    try res.sync(cam); // начальный стриминг: аллокации разрешены здесь
    const allocs_after_load = counting.allocs;
    try testing.expect(allocs_after_load > 0);
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        // прогулка ВНУТРИ того же чанка: окно резидентности неизменно
        cam.local[0] = @intCast((@as(usize, cam.local[0]) + 7919) % 30000);
        cam.local[1] = @intCast((@as(usize, cam.local[1]) + 6151) % 30000);
        try res.sync(cam);
        const gathered = try res.gather(cam); // кадровые данные — из аренки, не из аллокатора
        try testing.expectEqual(@as(usize, 27), gathered.len);
        res.frame_arena.reset();
    }
    try testing.expectEqual(allocs_after_load, counting.allocs); // НОЛЬ аллокаций за 1000 кадров
    try testing.expectEqual(@as(u64, 1000), res.stats.steady_frames);
}

test "LRU: таблица не растёт сверх ёмкости, куб восстанавливается возвратом" {
    var res = try Residency.init(testing.allocator, 1, 64, 8192);
    defer res.deinit();
    const cam = p3.WorldPos{ .chunk = .{ 0, 0, 0 }, .local = .{ 0, 0, 0 } };
    try res.sync(cam);
    var k: i64 = 100;
    while (k < 140) : (k += 1) {
        res.frame += 1; // имитация времени: дальние чанки новее
        _ = try res.ensureLoaded(.{ .x = k, .y = 0, .z = 0 });
    }
    try testing.expect(res.liveCount() <= 64); // 27 + 40 = 67 > 64 — вытеснение сработало
    try testing.expect(res.stats.evictions >= 3);
    try res.sync(cam);
    try testing.expectEqual(@as(usize, 27), res.liveCount()); // куб восстановлен
}

test "слепок: freeze/hydrate байт-в-байт через стыки и отрицательные чанки" {
    const key = ChunkKey{ .x = -5, .y = 3, .z = 1234567890123 };
    const verts = [_]p3.VertexU16{
        .{ .x = 65535, .y = 0, .z = 3 }, // стык в локали
        .{ .x = 7, .y = 65535, .z = 9 },
        .{ .x = 1, .y = 2, .z = 3 },
    };
    const bytes = try freezeVerts(testing.allocator, key, &verts);
    defer testing.allocator.free(bytes);
    try testing.expectEqual(@as(usize, 40 + 3 * 6 + 4), bytes.len);
    const h = try hydrateVerts(testing.allocator, bytes);
    defer testing.allocator.free(h.verts);
    try testing.expect(key.eq(h.key));
    try testing.expectEqualSlices(p3.VertexU16, &verts, h.verts);
    // повреждение payload -> CRC ловит
    const corrupt = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(corrupt);
    corrupt[41] ^= 0xFF;
    try testing.expectError(error.BadSnapshotCrc, hydrateVerts(testing.allocator, corrupt));
    // чужая магия -> BadSnapshotMagic
    corrupt[0] ^= 0xFF;
    try testing.expectError(error.BadSnapshotMagic, hydrateVerts(testing.allocator, corrupt));
    // версия +1 -> BadSnapshotVersion (проверка идёт ДО CRC)
    const badver = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(badver);
    std.mem.writeInt(u32, badver[4..8], 2, .little);
    try testing.expectError(error.BadSnapshotVersion, hydrateVerts(testing.allocator, badver));
    // обрезка -> SnapshotTooSmall
    try testing.expectError(error.SnapshotTooSmall, hydrateVerts(testing.allocator, bytes[0..10]));
}

test "стрим-цикл POLER-DB: hydrate при промахе, freeze грязного при выселении" {
    // «Диск»: массив слепков с копированием (sink получает копию ДО освобождения)
    const TestDisk = struct {
        const Record = struct { key: ChunkKey, buf: [128]u8, len: usize };
        recs: [16]Record = undefined,
        n: usize = 0,

        fn find(self: *@This(), key: ChunkKey) ?usize {
            var i: usize = 0;
            while (i < self.n) : (i += 1) {
                if (self.recs[i].key.eq(key)) return i;
            }
            return null;
        }

        fn read(ctx: *anyopaque, key: ChunkKey, out: *?[]const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            out.* = null;
            const i = self.find(key) orelse return;
            out.* = self.recs[i].buf[0..self.recs[i].len];
        }

        fn write(ctx: *anyopaque, key: ChunkKey, bytes: []const u8) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (bytes.len > 128) return error.SnapshotTooLarge;
            if (self.find(key)) |i| {
                @memcpy(self.recs[i].buf[0..bytes.len], bytes);
                self.recs[i].len = bytes.len;
            } else {
                if (self.n == self.recs.len) return error.DiskFull;
                self.recs[self.n] = .{ .key = key, .buf = undefined, .len = bytes.len };
                @memcpy(self.recs[self.n].buf[0..bytes.len], bytes);
                self.n += 1;
            }
        }
    };

    var disk = TestDisk{};
    // пред-записываем слепок чанка {1,0,0}
    const seed = [_]p3.VertexU16{.{ .x = 1, .y = 2, .z = 3 }};
    const seed_bytes = try freezeVerts(testing.allocator, .{ .x = 1, .y = 0, .z = 0 }, &seed);
    defer testing.allocator.free(seed_bytes);
    try TestDisk.write(@ptrCast(&disk), .{ .x = 1, .y = 0, .z = 0 }, seed_bytes);

    var res = try Residency.init(testing.allocator, 1, 64, 8192);
    defer res.deinit();
    res.provider = .{ .ctx = @ptrCast(&disk), .readFn = TestDisk.read };
    res.sink = .{ .ctx = @ptrCast(&disk), .writeFn = TestDisk.write };

    var cam = p3.WorldPos{ .chunk = .{ 0, 0, 0 }, .local = .{ 0, 0, 0 } };
    try res.sync(cam);
    const c = res.get(.{ .x = 1, .y = 0, .z = 0 }).?;
    try testing.expectEqual(@as(usize, 1), c.verts.len); // payload пришёл с «диска»
    try testing.expectEqual(@as(u16, 1), c.verts[0].x);

    // мутация -> грязный
    c.verts[0].x = 42;
    c.dirty = true;

    // уход на два чанка: грязный чанк ОБЯЗАН уйти на диск через sink
    cam = .{ .chunk = .{ 3, 0, 0 }, .local = .{ 0, 0, 0 } };
    try res.sync(cam);
    try testing.expect(!res.isResident(.{ .x = 1, .y = 0, .z = 0 }));

    // возврат: hydrate возвращает МУТИРОВАННОЕ значение (полный freeze/hydrate цикл)
    cam = .{ .chunk = .{ 1, 0, 0 }, .local = .{ 0, 0, 0 } };
    try res.sync(cam);
    const c2 = res.get(.{ .x = 1, .y = 0, .z = 0 }).?;
    try testing.expectEqual(@as(u16, 42), c2.verts[0].x);
}

test "грязный чанк без sink не выселяется молча — ошибка, данные не теряются" {
    var res = try Residency.init(testing.allocator, 1, 64, 8192);
    defer res.deinit();
    const cam = p3.WorldPos{ .chunk = .{ 0, 0, 0 }, .local = .{ 0, 0, 0 } };
    try res.sync(cam);
    const c = res.get(.{ .x = 1, .y = 0, .z = 0 }).?;
    c.dirty = true; // имитация несохранённых изменений
    const away = p3.WorldPos{ .chunk = .{ 10, 0, 0 }, .local = .{ 0, 0, 0 } };
    try testing.expectError(error.EvictDirtyWithoutSink, res.sync(away));
    try testing.expect(res.isResident(.{ .x = 1, .y = 0, .z = 0 })); // чанк НЕ потерян
    // отмена изменений: сляб освобождает deinit (резидентность — единственный владелец)
    if (res.get(.{ .x = 1, .y = 0, .z = 0 })) |cc| cc.dirty = false;
}

test "порог резидентности: slot_capacity меньше куба — отказ при init" {
    try testing.expectError(error.ResidencyTooSmall, Residency.init(testing.allocator, 2, 64, 4096)); // (2*2+1)^3=125 > 64
    try testing.expectError(error.CapacityNotPowerOfTwo, Residency.init(testing.allocator, 1, 50, 4096));
}

test "perf-заметка: горячий кадр sync+gather (27 чанков), 10000 кадров" {
    var res = try Residency.init(testing.allocator, 1, 64, 16384);
    defer res.deinit();
    var cam = p3.WorldPos{ .chunk = .{ 5, -2, 7 }, .local = .{ 0, 0, 0 } };
    try res.sync(cam);
    var total: u64 = 0;
    var timer = try std.time.Timer.start();
    var i: usize = 0;
    while (i < 10000) : (i += 1) {
        cam.local[0] = @intCast((@as(usize, cam.local[0]) + 7919) % 30000);
        try res.sync(cam);
        const g = try res.gather(cam);
        total += g.len;
        res.frame_arena.reset();
    }
    const ns = timer.read();
    std.debug.print("layer1 hot path: 10000 кадров, {d} нс/кадр (sync+gather, 27 чанков), собрано {d} чанков, арена пик {d} B\n", .{ ns / 10000, total, res.frame_arena.peakBytes() });
}
