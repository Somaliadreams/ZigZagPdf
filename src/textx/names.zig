//! Nombres de glifo -> Unicode (complemento de render/encodings.zig), anchos aproximados de las
//! 14 fuentes estándar y la codificación incorporada de los programas Type1.
const std = @import("std");
const enc = @import("../render/encodings.zig");
const syn = @import("../syntax.zig");

/// Nombres frecuentes que no están en la tabla del render (griego, matemáticas, TeX, tipografía).
const extra = std.StaticStringMap(u21).initComptime(.{
    .{ "alpha", 0x3B1 },          .{ "beta", 0x3B2 },           .{ "gamma", 0x3B3 },           .{ "delta", 0x3B4 },
    .{ "epsilon", 0x3B5 },        .{ "zeta", 0x3B6 },           .{ "eta", 0x3B7 },             .{ "theta", 0x3B8 },
    .{ "iota", 0x3B9 },           .{ "kappa", 0x3BA },          .{ "lambda", 0x3BB },          .{ "mu", 0x3BC },
    .{ "nu", 0x3BD },             .{ "xi", 0x3BE },             .{ "omicron", 0x3BF },         .{ "pi", 0x3C0 },
    .{ "rho", 0x3C1 },            .{ "sigma1", 0x3C2 },         .{ "sigma", 0x3C3 },           .{ "tau", 0x3C4 },
    .{ "upsilon", 0x3C5 },        .{ "phi", 0x3C6 },            .{ "chi", 0x3C7 },             .{ "psi", 0x3C8 },
    .{ "omega", 0x3C9 },          .{ "theta1", 0x3D1 },         .{ "phi1", 0x3D5 },            .{ "omega1", 0x3D6 },
    .{ "epsilon1", 0x3F5 },       .{ "Alpha", 0x391 },          .{ "Beta", 0x392 },            .{ "Gamma", 0x393 },
    .{ "Delta", 0x394 },          .{ "Epsilon", 0x395 },        .{ "Zeta", 0x396 },            .{ "Eta", 0x397 },
    .{ "Theta", 0x398 },          .{ "Iota", 0x399 },           .{ "Kappa", 0x39A },           .{ "Lambda", 0x39B },
    .{ "Mu", 0x39C },             .{ "Nu", 0x39D },             .{ "Xi", 0x39E },              .{ "Omicron", 0x39F },
    .{ "Pi", 0x3A0 },             .{ "Rho", 0x3A1 },            .{ "Sigma", 0x3A3 },           .{ "Tau", 0x3A4 },
    .{ "Upsilon", 0x3A5 },        .{ "Phi", 0x3A6 },            .{ "Chi", 0x3A7 },             .{ "Psi", 0x3A8 },
    .{ "Omega", 0x3A9 },          .{ "minus", 0x2212 },         .{ "multiply", 0xD7 },         .{ "divide", 0xF7 },
    .{ "plusminus", 0xB1 },       .{ "lessequal", 0x2264 },     .{ "greaterequal", 0x2265 },   .{ "notequal", 0x2260 },
    .{ "infinity", 0x221E },      .{ "arrowright", 0x2192 },    .{ "arrowleft", 0x2190 },      .{ "arrowup", 0x2191 },
    .{ "arrowdown", 0x2193 },     .{ "arrowboth", 0x2194 },     .{ "arrowdblright", 0x21D2 },  .{ "arrowdblleft", 0x21D0 },
    .{ "arrowdblboth", 0x21D4 },  .{ "element", 0x2208 },       .{ "notelement", 0x2209 },     .{ "summation", 0x2211 },
    .{ "product", 0x220F },       .{ "radical", 0x221A },       .{ "partialdiff", 0x2202 },    .{ "integral", 0x222B },
    .{ "approxequal", 0x2248 },   .{ "similar", 0x223C },       .{ "equivalence", 0x2261 },    .{ "proportional", 0x221D },
    .{ "universal", 0x2200 },     .{ "existential", 0x2203 },   .{ "emptyset", 0x2205 },       .{ "gradient", 0x2207 },
    .{ "intersection", 0x2229 },  .{ "union", 0x222A },         .{ "propersubset", 0x2282 },   .{ "propersuperset", 0x2283 },
    .{ "reflexsubset", 0x2286 },  .{ "reflexsuperset", 0x2287 }, .{ "logicaland", 0x2227 },    .{ "logicalor", 0x2228 },
    .{ "angle", 0x2220 },         .{ "perpendicular", 0x22A5 }, .{ "dotmath", 0x22C5 },        .{ "circlemultiply", 0x2297 },
    .{ "circleplus", 0x2295 },    .{ "angleleft", 0x2329 },     .{ "angleright", 0x232A },     .{ "bullet", 0x2022 },
    .{ "openbullet", 0x25E6 },    .{ "ellipsis", 0x2026 },      .{ "endash", 0x2013 },         .{ "emdash", 0x2014 },
    .{ "quoteleft", 0x2018 },     .{ "quoteright", 0x2019 },    .{ "quotedblleft", 0x201C },   .{ "quotedblright", 0x201D },
    .{ "quotesinglbase", 0x201A }, .{ "quotedblbase", 0x201E }, .{ "dagger", 0x2020 },         .{ "daggerdbl", 0x2021 },
    .{ "perthousand", 0x2030 },   .{ "trademark", 0x2122 },     .{ "Euro", 0x20AC },           .{ "euro", 0x20AC },
    .{ "fraction", 0x2044 },      .{ "minute", 0x2032 },        .{ "second", 0x2033 },         .{ "aleph", 0x2135 },
    .{ "weierstrass", 0x2118 },   .{ "Ifraktur", 0x2111 },      .{ "Rfraktur", 0x211C },       .{ "degree", 0xB0 },
    .{ "periodcentered", 0xB7 },  .{ "middot", 0xB7 },          .{ "lozenge", 0x25CA },        .{ "spade", 0x2660 },
    .{ "club", 0x2663 },          .{ "heart", 0x2665 },         .{ "diamond", 0x2666 },        .{ "checkmark", 0x2713 },
    .{ "visiblespace", 0x2423 },  .{ "dotlessj", 0x237 },       .{ "nbspace", 0xA0 },          .{ "nonbreakingspace", 0xA0 },
    .{ "sfthyphen", 0xAD },       .{ "softhyphen", 0xAD },      .{ "hyphenminus", 0x2D },      .{ "dollaroldstyle", 0x24 },
    .{ "zerooldstyle", 0x30 },    .{ "oneoldstyle", 0x31 },     .{ "twooldstyle", 0x32 },      .{ "threeoldstyle", 0x33 },
    .{ "fouroldstyle", 0x34 },    .{ "fiveoldstyle", 0x35 },    .{ "sixoldstyle", 0x36 },      .{ "sevenoldstyle", 0x37 },
    .{ "eightoldstyle", 0x38 },   .{ "nineoldstyle", 0x39 },    .{ "Lslash", 0x141 },          .{ "lslash", 0x142 },
    .{ "OE", 0x152 },             .{ "oe", 0x153 },             .{ "Scaron", 0x160 },          .{ "scaron", 0x161 },
    .{ "Zcaron", 0x17D },         .{ "Ydieresis", 0x178 },      .{ "dotlessi", 0x131 },        .{ "germandbls", 0xDF },
    .{ "circumflex", 0x2C6 },     .{ "tilde", 0x2DC },          .{ "caron", 0x2C7 },           .{ "breve", 0x2D8 },
    .{ "dotaccent", 0x2D9 },      .{ "ring", 0x2DA },           .{ "ogonek", 0x2DB },          .{ "hungarumlaut", 0x2DD },
    .{ "arrowhookleft", 0x21A9 }, .{ "arrowhookright", 0x21AA }, .{ "mapsto", 0x21A6 },        .{ "backslash", 0x5C },
    .{ "bar", 0x7C },             .{ "braceleft", 0x7B },       .{ "braceright", 0x7D },       .{ "bracketleft", 0x5B },
    .{ "bracketright", 0x5D },    .{ "asciitilde", 0x7E },      .{ "asciicircum", 0x5E },      .{ "underscore", 0x5F },
    .{ "quotesingle", 0x27 },     .{ "grave", 0x60 },           .{ "anoteleia", 0x387 },       .{ "tonos", 0x384 },
    .{ "square", 0x25A1 },        .{ "filledbox", 0x25A0 },     .{ "triangle", 0x25B3 },       .{ "star", 0x22C6 },
    .{ "asteriskmath", 0x2217 },  .{ "circle", 0x25CB },        .{ "prime", 0x2032 },          .{ "suchthat", 0x220B },
    .{ "ff", 0xFB00 },            .{ "fi", 0xFB01 },            .{ "fl", 0xFB02 },             .{ "ffi", 0xFB03 },
    .{ "ffl", 0xFB04 },           .{ "st", 0xFB06 },            .{ "longs", 0x17F },           .{ "Omegagreek", 0x3A9 },
    .{ "Deltagreek", 0x394 },     .{ "mugreek", 0x3BC },        .{ "ampersand", 0x26 },        .{ "copyright", 0xA9 },
    .{ "registered", 0xAE },      .{ "section", 0xA7 },         .{ "paragraph", 0xB6 },        .{ "space", 0x20 },
});

fn hexCp(s: []const u8) ?u21 {
    const v = std.fmt.parseInt(u32, s, 16) catch return null;
    if (v > 0x10FFFF or (v >= 0xD800 and v < 0xE000)) return null;
    return @intCast(v);
}

/// Unicode (posiblemente varios code points) de un nombre de glifo. Vacío si no se sabe.
pub fn glyphUnicode(n_in: []const u8, out: *[4]u21) []const u21 {
    var n = n_in;
    if (n.len == 0 or std.mem.eql(u8, n, ".notdef")) return out[0..0];
    // uniXXXXYYYY...: varios code points de 4 cifras
    if (n.len >= 11 and std.mem.startsWith(u8, n, "uni") and (n.len - 3) % 4 == 0) {
        var k: usize = 0;
        var i: usize = 3;
        while (i + 4 <= n.len and k < out.len) : (i += 4) {
            out[k] = hexCp(n[i .. i + 4]) orelse return out[0..0];
            k += 1;
        }
        return out[0..k];
    }
    const u = enc.nameToUnicode(n);
    if (u != 0 and u <= 0x10FFFF) {
        out[0] = @intCast(u);
        return out[0..1];
    }
    // sufijo (.sc, .alt, .oldstyle...)
    if (std.mem.indexOfScalar(u8, n, '.')) |dot| {
        if (dot > 0) n = n[0..dot];
    }
    if (extra.get(n)) |x| {
        out[0] = x;
        return out[0..1];
    }
    // ligaduras con guion bajo: f_f_i
    if (std.mem.indexOfScalar(u8, n, '_') != null) {
        var k: usize = 0;
        var it = std.mem.splitScalar(u8, n, '_');
        while (it.next()) |part| {
            if (k >= out.len) break;
            var one: [4]u21 = undefined;
            const pu = glyphUnicode(part, &one);
            if (pu.len == 0) return out[0..0];
            for (pu) |c| {
                if (k < out.len) {
                    out[k] = c;
                    k += 1;
                }
            }
        }
        return out[0..k];
    }
    // nombre de una sola letra/dígito ASCII
    if (n.len == 1 and n[0] > 32 and n[0] < 127) {
        out[0] = n[0];
        return out[0..1];
    }
    // uXXXX[XX] con sufijo quitado o uniXXXX con sufijo
    if (n.len >= 7 and std.mem.startsWith(u8, n, "uni")) {
        if (hexCp(n[3..7])) |c| {
            out[0] = c;
            return out[0..1];
        }
    }
    if (n.len >= 5 and n.len <= 7 and n[0] == 'u') {
        if (hexCp(n[1..])) |c| {
            out[0] = c;
            return out[0..1];
        }
    }
    return out[0..0];
}

// ---------------------------------------------------------------- 14 fuentes estándar

pub const StdFont = enum { courier, helvetica, helvetica_bold, times, times_bold, symbol, dingbats };

pub fn standardFont(base_in: []const u8) ?StdFont {
    var base = base_in;
    // prefijo de subconjunto ABCDEF+
    if (base.len > 7 and base[6] == '+') base = base[7..];
    const has = struct {
        fn f(s: []const u8, x: []const u8) bool {
            return std.mem.indexOf(u8, s, x) != null;
        }
    }.f;
    if (has(base, "Courier")) return .courier;
    if (has(base, "Helvetica") or has(base, "Arial")) return if (has(base, "Bold")) .helvetica_bold else .helvetica;
    if (has(base, "Times")) return if (has(base, "Bold")) .times_bold else .times;
    if (std.mem.eql(u8, base, "Symbol")) return .symbol;
    if (has(base, "Dingbats")) return .dingbats;
    return null;
}

// Anchos de los códigos ASCII 32..126 (codificación estándar), en milésimas de em.
const helv_w = [95]u16{
    278, 278, 355, 556, 556, 889, 667, 222, 333, 333, 389, 584, 278, 333, 278, 278,
    556, 556, 556, 556, 556, 556, 556, 556, 556, 556, 278, 278, 584, 584, 584, 556,
    1015, 667, 667, 722, 722, 667, 611, 778, 722, 278, 500, 667, 556, 833, 722, 778,
    667, 778, 722, 667, 611, 722, 667, 944, 667, 667, 611, 278, 278, 278, 469, 556,
    222, 556, 556, 500, 556, 556, 278, 556, 556, 222, 222, 500, 222, 833, 556, 556,
    556, 556, 333, 500, 278, 556, 500, 722, 500, 500, 500, 334, 260, 334, 584,
};
const helvb_w = [95]u16{
    278, 333, 474, 556, 556, 889, 722, 278, 333, 333, 389, 584, 278, 333, 278, 278,
    556, 556, 556, 556, 556, 556, 556, 556, 556, 556, 333, 333, 584, 584, 584, 611,
    975, 722, 722, 722, 722, 667, 611, 778, 722, 278, 556, 722, 611, 833, 722, 778,
    667, 778, 722, 667, 611, 722, 667, 944, 667, 667, 611, 333, 278, 333, 584, 556,
    278, 556, 611, 556, 611, 556, 333, 611, 611, 278, 278, 556, 278, 889, 611, 611,
    611, 611, 389, 556, 333, 611, 556, 778, 556, 556, 500, 389, 280, 389, 584,
};
const times_w = [95]u16{
    250, 333, 408, 500, 500, 833, 778, 333, 333, 333, 500, 564, 250, 333, 250, 278,
    500, 500, 500, 500, 500, 500, 500, 500, 500, 500, 278, 278, 564, 564, 564, 444,
    921, 722, 667, 667, 722, 611, 556, 722, 722, 333, 389, 722, 611, 889, 722, 722,
    556, 722, 667, 556, 611, 722, 722, 944, 722, 722, 611, 333, 278, 333, 469, 500,
    333, 444, 500, 444, 500, 444, 333, 500, 500, 278, 278, 500, 278, 778, 500, 500,
    500, 500, 333, 389, 278, 500, 500, 722, 500, 500, 444, 480, 200, 480, 541,
};
const timesb_w = [95]u16{
    250, 333, 555, 500, 500, 1000, 833, 333, 333, 333, 500, 570, 250, 333, 250, 278,
    500, 500, 500, 500, 500, 500, 500, 500, 500, 500, 333, 333, 570, 570, 570, 500,
    930, 722, 667, 722, 722, 667, 611, 778, 778, 389, 500, 778, 667, 944, 722, 778,
    611, 778, 722, 556, 667, 722, 722, 1000, 722, 722, 667, 333, 278, 333, 581, 500,
    333, 500, 556, 444, 556, 444, 333, 500, 556, 278, 333, 556, 278, 833, 556, 500,
    556, 556, 444, 389, 333, 556, 500, 722, 500, 500, 444, 394, 220, 394, 520,
};

pub fn std14Width(f: StdFont, name: []const u8) f64 {
    const tab: *const [95]u16 = switch (f) {
        .courier => return 600,
        .helvetica => &helv_w,
        .helvetica_bold => &helvb_w,
        .times => &times_w,
        .times_bold => &timesb_w,
        .symbol, .dingbats => return 600,
    };
    var code: usize = 32;
    while (code < 127) : (code += 1) {
        if (enc.standard[code]) |n| {
            if (std.mem.eql(u8, n, name)) return @floatFromInt(tab[code - 32]);
        }
    }
    // fuera de ASCII: según la letra base del nombre (Aacute -> A)
    if (name.len > 1 and name[0] >= 'A' and name[0] <= 'z') {
        const b = name[0];
        if ((b >= 'A' and b <= 'Z') or (b >= 'a' and b <= 'z')) return @floatFromInt(tab[b - 32]);
    }
    return if (f == .times or f == .times_bold) 500 else 556;
}

// ---------------------------------------------------------------- Type1 incrustado

/// Codificación incorporada del programa Type1 (parte en claro). true si había una propia.
pub fn type1Encoding(alloc: std.mem.Allocator, data: []const u8, out: *[256]?[]const u8) bool {
    const k = std.mem.indexOf(u8, data, "/Encoding") orelse return false;
    var lex = syn.Lexer.init(data);
    lex.pos = k + 9;
    const first = lex.next();
    if (first == .keyword and std.mem.eql(u8, first.keyword, "StandardEncoding")) {
        out.* = enc.standard;
        return true;
    }
    var found = false;
    var steps: usize = 0;
    var st: u8 = 0; // 0 nada, 1 visto dup, 2 visto código
    var code: i64 = 0;
    var name: []const u8 = "";
    while (steps < 20000) : (steps += 1) {
        const t = lex.next();
        switch (t) {
            .eof => break,
            .keyword => |kw| {
                if (std.mem.eql(u8, kw, "dup")) {
                    st = 1;
                } else if (std.mem.eql(u8, kw, "put") and st == 3) {
                    if (code >= 0 and code < 256) {
                        out[@intCast(code)] = alloc.dupe(u8, name) catch null;
                        found = true;
                    }
                    st = 0;
                } else if (std.mem.eql(u8, kw, "readonly") or std.mem.eql(u8, kw, "def") or std.mem.eql(u8, kw, "eexec")) {
                    if (found or std.mem.eql(u8, kw, "eexec")) break;
                    st = 0;
                } else st = 0;
            },
            .int => |i| {
                if (st == 1) {
                    code = i;
                    st = 2;
                } else st = 0;
            },
            .name => |n| {
                if (st == 2) {
                    name = n;
                    st = 3;
                } else st = 0;
            },
            else => st = 0,
        }
    }
    return found;
}
