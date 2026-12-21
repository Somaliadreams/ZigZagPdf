//! Búsqueda de texto en una página ya extraída. El texto se "pliega" (minúsculas, ligaduras
//! separadas, espacios unificados) y cada code point plegado recuerda de qué carácter viene,
//! así una coincidencia se traduce en rectángulos (uno por línea que toca).
const std = @import("std");
const ex = @import("extract.zig");

const PageText = ex.PageText;
const Rect = ex.Rect;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    case_insensitive: bool = true,
};

pub const Hit = struct {
    page_index: usize,
    /// Caracteres [first_char, last_char] de PageText.chars.
    first_char: u32,
    last_char: u32,
    /// Un rectángulo por línea tocada, en el espacio de usuario de la página.
    rects: []Rect,
};

pub fn freeHits(gpa: Allocator, hits: []Hit) void {
    for (hits) |h| gpa.free(h.rects);
    gpa.free(hits);
}

const NONE: u32 = std.math.maxInt(u32);

/// Minúsculas simples (latín, griego, cirílico); suficiente para buscar sin distinguir.
pub fn lower(c: u21) u21 {
    if (c < 0x80) return if (c >= 'A' and c <= 'Z') c + 32 else c;
    if (c >= 0xC0 and c <= 0xDE and c != 0xD7) return c + 32;
    if (c >= 0x100 and c <= 0x17F) {
        // pares mayúscula/minúscula alternos (con el desfase de 0x139..0x148 y 0x179..0x17E)
        if ((c >= 0x139 and c <= 0x148) or (c >= 0x179 and c <= 0x17E)) return if (c % 2 == 1) c + 1 else c;
        if (c == 0x130) return 'i';
        if (c == 0x178) return 0xFF;
        return if (c % 2 == 0) c + 1 else c;
    }
    if (c >= 0x391 and c <= 0x3AB and c != 0x3A2) return c + 32;
    if (c >= 0x410 and c <= 0x42F) return c + 32;
    if (c >= 0x400 and c <= 0x40F) return c + 80;
    return c;
}

/// Pliega un code point en 0..3 code points (ligaduras, comillas y guiones tipográficos).
fn foldCp(c: u21, ci: bool, out: *[3]u21) []const u21 {
    switch (c) {
        0xFB00 => {
            out.* = .{ 'f', 'f', 0 };
            return out[0..2];
        },
        0xFB01 => {
            out.* = .{ 'f', 'i', 0 };
            return out[0..2];
        },
        0xFB02 => {
            out.* = .{ 'f', 'l', 0 };
            return out[0..2];
        },
        0xFB03 => {
            out.* = .{ 'f', 'f', 'i' };
            return out[0..3];
        },
        0xFB04 => {
            out.* = .{ 'f', 'f', 'l' };
            return out[0..3];
        },
        0xFB05, 0xFB06 => {
            out.* = .{ 's', 't', 0 };
            return out[0..2];
        },
        0x2018, 0x2019, 0x201B, 0x2032 => out[0] = '\'',
        0x201C, 0x201D, 0x201F, 0x2033 => out[0] = '"',
        0x2010, 0x2011, 0x2012, 0x2013, 0x2212 => out[0] = '-',
        0xA0, 0x2000...0x200A, 0x3000, '\t', '\n', '\r' => out[0] = ' ',
        0xAD, 0x200B...0x200D => return out[0..0],
        else => out[0] = if (ci) lower(c) else c,
    }
    return out[0..1];
}

/// Construye (una vez) el texto plegado de la página.
fn ensureFold(pt: *PageText, ci: bool) !void {
    if (pt.fold != null and pt.fold_ci == ci) return;
    const al = pt.arena.allocator();
    var fold: std.ArrayList(u21) = .empty;
    var map: std.ArrayList(u32) = .empty;
    try fold.ensureTotalCapacity(al, pt.cps.len + pt.words.len + 1);
    try map.ensureTotalCapacity(al, pt.cps.len + pt.words.len + 1);
    var buf: [3]u21 = undefined;
    for (pt.lines) |l| {
        var wi = l.first_word;
        while (wi < l.first_word + l.word_count) : (wi += 1) {
            const w = pt.words[wi];
            if (fold.items.len > 0 and fold.items[fold.items.len - 1] != ' ') {
                try fold.append(al, ' ');
                try map.append(al, NONE);
            }
            var ci_ = w.first;
            while (ci_ < w.first + w.count) : (ci_ += 1) {
                for (pt.charCps(ci_)) |c| {
                    for (foldCp(c, ci, &buf)) |fc| {
                        if (fc == ' ' and fold.items.len > 0 and fold.items[fold.items.len - 1] == ' ') continue;
                        try fold.append(al, fc);
                        try map.append(al, ci_);
                    }
                }
            }
        }
    }
    pt.fold = fold.items;
    pt.fold_char = map.items;
    pt.fold_ci = ci;
}

/// Plegado de la consulta (UTF-8): espacios colapsados y recortados.
pub fn foldQuery(gpa: Allocator, query: []const u8, ci: bool) ![]u21 {
    var out: std.ArrayList(u21) = .empty;
    errdefer out.deinit(gpa);
    var it = (std.unicode.Utf8View.init(query) catch return error.BadQuery).iterator();
    var buf: [3]u21 = undefined;
    while (it.nextCodepoint()) |c| {
        for (foldCp(c, ci, &buf)) |fc| {
            if (fc == ' ' and (out.items.len == 0 or out.items[out.items.len - 1] == ' ')) continue;
            try out.append(gpa, fc);
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
    return out.toOwnedSlice(gpa);
}

/// Busca la consulta ya plegada en la página. Los resultados se añaden a `hits`.
pub fn searchFolded(gpa: Allocator, pt: *PageText, page_index: usize, q: []const u21, opts: Options, hits: *std.ArrayList(Hit)) !void {
    if (q.len == 0) return;
    // el plegado depende de case_insensitive: rehacer si cambia
    try ensureFold(pt, opts.case_insensitive);
    const fold = pt.fold.?;
    const map = pt.fold_char.?;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u21, fold, pos, q)) |at| {
        pos = at + q.len;
        var first: u32 = NONE;
        var last: u32 = 0;
        for (map[at .. at + q.len]) |ci| {
            if (ci == NONE) continue;
            if (first == NONE) first = ci;
            last = ci;
        }
        if (first == NONE) continue;
        const rects = try pt.rangeRects(gpa, first, last);
        errdefer gpa.free(rects);
        try hits.append(gpa, .{ .page_index = page_index, .first_char = first, .last_char = last, .rects = rects });
    }
}
