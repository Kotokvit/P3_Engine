//! P3 Astro Core — Шаг 1: Бездрейфовое орбитальное ядро (Zig 0.14.0)
//!
//! Объединяет:
//! - Абсолютную систему координат P3 (int64 чанк + локаль внутри чанка, 0 потерь точности)
//! - Точную орбитальную механику Кеплера (решение M = E - e*sin(E) методом Ньютона)
//! - Синодические периоды, углы параллакса и базовую физику планет (g, инсоляция, T_eq)
//!
//! Все внутренние расстояния хранятся в метрах как (chunk_i64 * CHUNK_SIZE_M + local_m),
//! где CHUNK_SIZE_M = 1_000_000_000 м (1 млн км на чанк).

const std = @import("std");
const math = std.math;

/// Размер одного космического чанка в метрах (1 000 000 км = 10^9 м).
pub const CHUNK_SIZE_M: i64 = 1_000_000_000;

/// Астрономические константы (СИ-2019 / IAU 2012/2015).
pub const AU_M: f64 = 149_597_870_700.0;
pub const G_CONST: f64 = 6.67430e-11;
pub const M_SUN_KG: f64 = 1.98847e30;
pub const L_SUN_W: f64 = 3.828e26;
pub const SIGMA_SB: f64 = 5.670374419e-8;
pub const DAY_SEC: f64 = 86_400.0;
pub const JULIAN_YEAR_DAYS: f64 = 365.25;

/// Бездрейфовая координата P3 в метрах (Absolute Zero: int64 чанк + остаток в метрах).
pub const P3Vec3 = struct {
    cx: i64,
    cy: i64,
    cz: i64,
    lx: i64,
    ly: i64,
    lz: i64,

    pub fn fromMeters(x: f64, y: f64, z: f64) P3Vec3 {
        const rx = splitCoord(x);
        const ry = splitCoord(y);
        const rz = splitCoord(z);
        return .{
            .cx = rx.chunk,
            .cy = ry.chunk,
            .cz = rz.chunk,
            .lx = rx.local,
            .ly = ry.local,
            .lz = rz.local,
        };
    }

    fn splitCoord(meters: f64) struct { chunk: i64, local: i64 } {
        const ch_f = @floor(meters / @as(f64, @floatFromInt(CHUNK_SIZE_M)));
        const chunk: i64 = @intFromFloat(ch_f);
        const rem_f = meters - ch_f * @as(f64, @floatFromInt(CHUNK_SIZE_M));
        const local: i64 = @intFromFloat(@round(rem_f));
        return .{ .chunk = chunk, .local = local };
    }

    /// Точная разность (b - a) в метрах без катастрофической потери знаков (Absolute Zero).
    pub fn deltaMeters(a: P3Vec3, b: P3Vec3) [3]f64 {
        const ch_f: f64 = @floatFromInt(CHUNK_SIZE_M);
        const dx = @as(f64, @floatFromInt(b.cx - a.cx)) * ch_f + @as(f64, @floatFromInt(b.lx - a.lx));
        const dy = @as(f64, @floatFromInt(b.cy - a.cy)) * ch_f + @as(f64, @floatFromInt(b.ly - a.ly));
        const dz = @as(f64, @floatFromInt(b.cz - a.cz)) * ch_f + @as(f64, @floatFromInt(b.lz - a.lz));
        return .{ dx, dy, dz };
    }

    pub fn distanceMeters(a: P3Vec3, b: P3Vec3) f64 {
        const d = deltaMeters(a, b);
        return @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    }
};

/// 6 классических кеплеровых элементов орбиты (эпоха J2000.0).
pub const KeplerOrbit = struct {
    name: []const u8,
    a_au: f64,       // большая полуось, а.е.
    e: f64,          // эксцентриситет [0..1)
    i_deg: f64,      // наклонение, град
    omega_asc_deg: f64, // долгота восходящего узла Ω, град
    arg_peri_deg: f64,  // аргумент перицентра ω, град
    m0_deg: f64,     // средняя аномалия на эпоху J2000, град
    mu_star: f64 = G_CONST * M_SUN_KG, // гравитационный параметр центральной звезды

    /// Сидерический период обращения в земных сутках (3-й закон Кеплера).
    pub fn periodDays(self: KeplerOrbit) f64 {
        const a_m = self.a_au * AU_M;
        const t_sec = 2.0 * math.pi * @sqrt((a_m * a_m * a_m) / self.mu_star);
        return t_sec / DAY_SEC;
    }

    /// Решение уравнения Кеплера M = E - e * sin(E) методом Ньютона–Рафсона.
    pub fn solveKepler(m_rad: f64, e: f64) f64 {
        const m_norm = @mod(m_rad, 2.0 * math.pi);
        var E: f64 = if (e < 0.8) m_norm else math.pi;
        var iter: usize = 0;
        while (iter < 32) : (iter += 1) {
            const f = E - e * @sin(E) - m_norm;
            const fp = 1.0 - e * @cos(E);
            const dE = f / fp;
            E -= dE;
            if (@abs(dE) < 1e-13) break;
        }
        return E;
    }

    /// Гелиоцентрическая позиция тела в момент t_days_j2000 (в чанковых координатах P3).
    pub fn positionAt(self: KeplerOrbit, t_days_j2000: f64) P3Vec3 {
        const period_d = self.periodDays();
        const n_rad_per_day = (2.0 * math.pi) / period_d;
        const m_rad = (self.m0_deg * math.pi / 180.0) + n_rad_per_day * t_days_j2000;
        const E = solveKepler(m_rad, self.e);

        const a_m = self.a_au * AU_M;
        const x_orb = a_m * (@cos(E) - self.e);
        const y_orb = a_m * @sqrt(1.0 - self.e * self.e) * @sin(E);

        const inc = self.i_deg * math.pi / 180.0;
        const om = self.omega_asc_deg * math.pi / 180.0;
        const w = self.arg_peri_deg * math.pi / 180.0;

        const cw = @cos(w);
        const sw = @sin(w);
        const co = @cos(om);
        const so = @sin(om);
        const ci = @cos(inc);
        const si = @sin(inc);

        const px = (co * cw - so * sw * ci) * x_orb + (-co * sw - so * cw * ci) * y_orb;
        const py = (so * cw + co * sw * ci) * x_orb + (-so * sw + co * cw * ci) * y_orb;
        const pz = (sw * si) * x_orb + (cw * si) * y_orb;

        return P3Vec3.fromMeters(px, py, pz);
    }
};

/// Синодический период между двумя орбитами (в земных сутках).
pub fn synodicPeriodDays(a: KeplerOrbit, b: KeplerOrbit) f64 {
    const t1 = a.periodDays();
    const t2 = b.periodDays();
    return 1.0 / @abs((1.0 / t1) - (1.0 / t2));
}

/// Угловой параллакс цели на дистанции dist_m с базы baseline_m (в угловых секундах).
pub fn parallaxArcsec(baseline_m: f64, dist_m: f64) f64 {
    const rad = baseline_m / dist_m;
    return rad * (180.0 / math.pi) * 3600.0;
}

/// Физический паспорт планеты (мостик к географии/геологии: Шаг 3).
pub const PlanetBody = struct {
    mass_kg: f64,
    radius_m: f64,
    bond_albedo: f64,
    star_luminosity_w: f64 = L_SUN_W,

    pub fn surfaceGravity(self: PlanetBody) f64 {
        return (G_CONST * self.mass_kg) / (self.radius_m * self.radius_m);
    }

    pub fn escapeVelocityMs(self: PlanetBody) f64 {
        return @sqrt((2.0 * G_CONST * self.mass_kg) / self.radius_m);
    }

    /// Инсоляция на расстоянии r_m от звезды (Вт/м^2).
    pub fn insolationAt(self: PlanetBody, r_m: f64) f64 {
        return self.star_luminosity_w / (4.0 * math.pi * r_m * r_m);
    }

    /// Равновесная температура (без парникового эффекта), К.
    pub fn equilibriumTempK(self: PlanetBody, r_m: f64) f64 {
        const s = self.insolationAt(r_m);
        return math.pow(f64, (s * (1.0 - self.bond_albedo)) / (4.0 * SIGMA_SB), 0.25);
    }
};

// =====================================================================
// Эталонные тела (Солнечная система + Этерия)
// =====================================================================

pub const EARTH_ORBIT = KeplerOrbit{
    .name = "Earth",
    .a_au = 1.000001018,
    .e = 0.0167086,
    .i_deg = 0.00005,
    .omega_asc_deg = -11.26064,
    .arg_peri_deg = 114.20783,
    .m0_deg = 358.617,
};

pub const MARS_ORBIT = KeplerOrbit{
    .name = "Mars",
    .a_au = 1.523679,
    .e = 0.0934,
    .i_deg = 1.850,
    .omega_asc_deg = 49.558,
    .arg_peri_deg = 286.502,
    .m0_deg = 19.412,
};

pub const JUPITER_ORBIT = KeplerOrbit{
    .name = "Jupiter",
    .a_au = 5.2044,
    .e = 0.0489,
    .i_deg = 1.303,
    .omega_asc_deg = 100.464,
    .arg_peri_deg = 273.867,
    .m0_deg = 20.020,
};

pub const ETERYYA_ORBIT = KeplerOrbit{
    .name = "Eteryya",
    .a_au = 2.3,
    .e = 0.0,
    .i_deg = 0.0,
    .omega_asc_deg = 0.0,
    .arg_peri_deg = 0.0,
    .m0_deg = 0.0,
};

// =====================================================================
// Верификационные тесты (zig test)
// =====================================================================

test "1. Сидерические и синодические периоды Солнечной системы" {
    const t_earth = EARTH_ORBIT.periodDays();
    try std.testing.expectApproxEqAbs(365.256, t_earth, 0.05);

    const syn_mars = synodicPeriodDays(EARTH_ORBIT, MARS_ORBIT);
    try std.testing.expectApproxEqAbs(779.9, syn_mars, 0.5);

    const syn_jup = synodicPeriodDays(EARTH_ORBIT, JUPITER_ORBIT);
    try std.testing.expectApproxEqAbs(398.9, syn_jup, 0.5);
}

test "2. Этерия (a = 2.3 а.е.): орбита, синод и температура без Фредерита" {
    const t_orb_years = ETERYYA_ORBIT.periodDays() / JULIAN_YEAR_DAYS;
    try std.testing.expectApproxEqAbs(3.4881, t_orb_years, 0.002);

    const syn_et_years = synodicPeriodDays(EARTH_ORBIT, ETERYYA_ORBIT) / JULIAN_YEAR_DAYS;
    try std.testing.expectApproxEqAbs(1.4019, syn_et_years, 0.002);

    // Без реактора Фредерита и парникового эффекта равновесная T_eq на 2.3 а.е. (альбедо 0.30) ~ 167.9 K (-105.3 C)
    const et_body = PlanetBody{
        .mass_kg = 5.972e24,
        .radius_m = 6_371_000.0,
        .bond_albedo = 0.30,
    };
    const t_eq_c = et_body.equilibriumTempK(2.3 * AU_M) - 273.15;
    try std.testing.expect(t_eq_c < -100.0 and t_eq_c > -110.0);
}

test "3. Бездрейфовая разность P3Vec3 на галактическом масштабе (100000 св. лет)" {
    const ly_m: f64 = 9.4607304725808e15;
    const base = 100_000.0 * ly_m; // ~9.46e20 м — float32 и float64 здесь давно теряют метры
    const ch_base: i64 = @intFromFloat(@floor(base / @as(f64, @floatFromInt(CHUNK_SIZE_M))));

    const a = P3Vec3{ .cx = ch_base, .cy = 0, .cz = 0, .lx = 100, .ly = 0, .lz = 0 };
    const b = P3Vec3{ .cx = ch_base, .cy = 0, .cz = 0, .lx = 105, .ly = 0, .lz = 0 };
    const dist = P3Vec3.distanceMeters(a, b);
    try std.testing.expectApproxEqAbs(5.0, dist, 1e-9);
}

test "4. Позиции Земля-Марс в эпоху J2000 и спустя 1000 дней" {
    const p_earth_0 = EARTH_ORBIT.positionAt(0.0);
    const p_mars_0 = MARS_ORBIT.positionAt(0.0);
    const dist_0_au = P3Vec3.distanceMeters(p_earth_0, p_mars_0) / AU_M;
    try std.testing.expect(dist_0_au > 0.4 and dist_0_au < 2.7);

    const p_earth_1000 = EARTH_ORBIT.positionAt(1000.0);
    const r_earth_au = P3Vec3.distanceMeters(P3Vec3.fromMeters(0, 0, 0), p_earth_1000) / AU_M;
    try std.testing.expectApproxEqAbs(1.0, r_earth_au, 0.02);
}
