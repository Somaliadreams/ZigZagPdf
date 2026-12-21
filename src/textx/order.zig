//! Orden de lectura de las líneas. Por defecto se respeta el orden del contenido (casi siempre
//! es el bueno y es el que usan otros lectores). Solo si ese orden salta hacia arriba demasiadas
//! veces (más que los cambios de columna normales) se reordena geométricamente con cortes X-Y: primero
//! columnas (huecos verticales limpios), después bandas horizontales.
const std = @import("std");
const Rect = @import("extract.zig").Rect;
const Allocator = std.mem.Allocator;

/// `cont`: el trozo sigue a otro en la misma línea base tras un hueco grande.
pub const LineInfo = struct { rect: Rect, horizontal: bool, size: f64, cont: bool = false };

/// Permutación de líneas en orden de lectura (la posee el llamante), o null si el orden del
/// contenido ya vale.
pub fn readingOrder(gpa: Allocator, ls: []const LineInfo) !?[]u32 {
    if (ls.len < 4 or !disordered(ls)) return null;
    const perm = try gpa.alloc(u32, ls.len);
    errdefer gpa.free(perm);
    // horizontales reordenadas; el resto (giradas) al final en su orden
    var hz: std.ArrayList(u32) = .empty;
    defer hz.deinit(gpa);
    var rest: std.ArrayList(u32) = .empty;
    defer rest.deinit(gpa);
    for (ls, 0..) |l, i| {
        if (l.horizontal) try hz.append(gpa, @intCast(i)) else try rest.append(gpa, @intCast(i));
    }
    var out: std.ArrayList(u32) = .empty;
    defer out.deinit(gpa);
    try xyCut(gpa, ls, hz.items, &out, 0);
    try out.appendSlice(gpa, rest.items);
    @memcpy(perm, out.items[0..perm.len]);
    return perm;
}

/// ¿El orden del contenido sube a menudo dentro de una misma columna?
fn disordered(ls: []const LineInfo) bool {
    var bad: usize = 0;
    var n: usize = 0;
    var i: usize = 1;
    while (i < ls.len) : (i += 1) {
        const a = ls[i - 1];
        const b = ls[i];
        if (!a.horizontal or !b.horizontal) continue;
        n += 1;
        // subir más de una línea: cambio de columna (normal unas pocas veces) o desorden
        if (b.rect.y0 > a.rect.y1 + 0.3 * @max(a.size, b.size)) bad += 1;
        // columnas dibujadas línea a línea alternando: trozo ancho a la derecha y vuelta a
        // otro ancho a la izquierda (en una tabla los trozos suelen ser estrechos)
        const wide = 12 * @max(a.size, b.size);
        if (a.cont and !b.cont and b.rect.x1 <= a.rect.x0 and a.rect.x1 - a.rect.x0 > wide and b.rect.x1 - b.rect.x0 > wide) bad += 1;
    }
    return n >= 8 and bad * 4 > n and bad >= 4;
}

fn lessTop(ls: []const LineInfo, a: u32, b: u32) bool {
    const ra = ls[a].rect;
    const rb = ls[b].rect;
    const tol = 0.4 * @min(ls[a].size, ls[b].size);
    if (@abs(ra.y1 - rb.y1) > tol) return ra.y1 > rb.y1;
    return ra.x0 < rb.x0;
}

fn xyCut(gpa: Allocator, ls: []const LineInfo, idx: []u32, out: *std.ArrayList(u32), depth: u32) !void {
    if (idx.len <= 1 or depth > 40) {
        std.mem.sort(u32, idx, ls, lessTop);
        try out.appendSlice(gpa, idx);
        return;
    }
    // 1. columnas: ordenar por x0 y buscar un hueco vertical que nadie cruce
    std.mem.sort(u32, idx, ls, struct {
        fn lt(l: []const LineInfo, a: u32, b: u32) bool {
            return l[a].rect.x0 < l[b].rect.x0;
        }
    }.lt);
    var best_gap: f64 = 0;
    var best_at: usize = 0;
    var reach = ls[idx[0]].rect.x1;
    var k: usize = 1;
    while (k < idx.len) : (k += 1) {
        const r = ls[idx[k]].rect;
        const g = r.x0 - reach;
        if (g > best_gap) {
            best_gap = g;
            best_at = k;
        }
        reach = @max(reach, r.x1);
    }
    if (best_gap > 6) {
        try xyCut(gpa, ls, idx[0..best_at], out, depth + 1);
        try xyCut(gpa, ls, idx[best_at..], out, depth + 1);
        return;
    }
    // 2. bandas: ordenar de arriba abajo y cortar por el mayor hueco horizontal
    std.mem.sort(u32, idx, ls, struct {
        fn lt(l: []const LineInfo, a: u32, b: u32) bool {
            return l[a].rect.y1 > l[b].rect.y1;
        }
    }.lt);
    best_gap = 0;
    best_at = 0;
    var low = ls[idx[0]].rect.y0;
    k = 1;
    while (k < idx.len) : (k += 1) {
        const r = ls[idx[k]].rect;
        const g = low - r.y1;
        if (g > best_gap) {
            best_gap = g;
            best_at = k;
        }
        low = @min(low, r.y0);
    }
    if (best_gap > 0.5 * ls[idx[0]].size and best_at > 0) {
        try xyCut(gpa, ls, idx[0..best_at], out, depth + 1);
        try xyCut(gpa, ls, idx[best_at..], out, depth + 1);
        return;
    }
    std.mem.sort(u32, idx, ls, lessTop);
    try out.appendSlice(gpa, idx);
}
