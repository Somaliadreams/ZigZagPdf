//! Contenidos grandes dibujados repartiendo el trabajo entre hilos (cstream, ppar) y en serie: tiene
//! que salir lo mismo. Cada caso es un fallo que hubo.
const std = @import("std");
const capi = @import("capi.zig");
const interp = @import("render/interp.zig");
const parallel = @import("parallel.zig");

const gpa = std.testing.allocator;
const Out = std.ArrayList(u8);

const Doc = struct {
    c: Out = .empty,
    /// con grupos repetidos: la segunda pasada los saca de la caché y sus bordes no son idénticos;
    /// devuelve esa pasada, sin compararla
    cached: bool = false,

    fn add(d: *Doc, comptime fmt: []const u8, args: anytype) !void {
        try d.c.print(gpa, fmt, args);
    }

    /// PDF de una página de 600x600 con el contenido `c`, los recursos y objetos (del 5 en adelante).
    fn pdf(d: *Doc, res: []const u8, cat: []const u8, extra: []const []const u8) !Out {
        var o: Out = .empty;
        errdefer o.deinit(gpa);
        var off: [32]usize = undefined;
        try o.appendSlice(gpa, "%PDF-1.7\n");
        off[0] = o.items.len;
        try o.print(gpa, "1 0 obj\n<</Type/Catalog/Pages 2 0 R {s}>>\nendobj\n", .{cat});
        off[1] = o.items.len;
        try o.appendSlice(gpa, "2 0 obj\n<</Type/Pages/Kids[3 0 R]/Count 1>>\nendobj\n");
        off[2] = o.items.len;
        try o.print(gpa, "3 0 obj\n<</Type/Page/Parent 2 0 R/MediaBox[0 0 600 600]/Contents 4 0 R/Resources<<{s}>>>>\nendobj\n", .{res});
        off[3] = o.items.len;
        try o.print(gpa, "4 0 obj\n<</Length {d}>>\nstream\n", .{d.c.items.len});
        try o.appendSlice(gpa, d.c.items);
        try o.appendSlice(gpa, "\nendstream\nendobj\n");
        for (extra, 4..) |e, i| {
            off[i] = o.items.len;
            try o.print(gpa, "{d} 0 obj\n{s}\nendobj\n", .{ i + 1, e });
        }
        const n = 4 + extra.len;
        const x = o.items.len;
        try o.print(gpa, "xref\n0 {d}\n0000000000 65535 f \n", .{n + 1});
        for (off[0..n]) |p| try o.print(gpa, "{d:0>10} 00000 n \n", .{p});
        try o.print(gpa, "trailer\n<</Size {d}/Root 1 0 R>>\nstartxref\n{d}\n%%EOF\n", .{ n + 1, x });
        return o;
    }

    fn check(d: *Doc, res: []const u8, cat: []const u8, extra: []const []const u8) ![]u8 {
        defer d.c.deinit(gpa);
        var p = try d.pdf(res, cat, extra);
        defer p.deinit(gpa);
        var err: [128]u8 = undefined;
        const h = capi.zpdf_open_memory(p.items.ptr, p.items.len, &err, err.len) orelse return error.OpenFailed;
        defer capi.zpdf_close(h);
        interp.readEnvOnce();
        const was = interp.env_noppar;
        defer interp.env_noppar = was;
        const L = 200;
        const want = try gpa.alloc(u8, L * L * 3);
        errdefer gpa.free(want);
        interp.env_noppar = true;
        try std.testing.expectEqual(@as(c_int, 0), capi.zpdf_render_page(h, 0, L, L, capi.FMT_RGB, want.ptr, 0));
        const got = try gpa.alloc(u8, L * L * 3);
        defer gpa.free(got);
        interp.env_noppar = false;
        // (qué se adelanta depende de los hilos: varias veces)
        for (0..3) |_| {
            try std.testing.expectEqual(@as(c_int, 0), capi.zpdf_render_page(h, 0, L, L, capi.FMT_RGB, got.ptr, 0));
            if (!d.cached) try std.testing.expect(std.mem.eql(u8, want, got));
        }
        if (d.cached) @memcpy(want, got);
        return want;
    }
};

const Pt = struct {
    x: f64,
    y: f64,
    fn at(i: usize) Pt {
        return .{ .x = @as(f64, @floatFromInt(i % 1170)) * 0.5 + 5, .y = @as(f64, @floatFromInt(i / 1170 % 640)) * 0.9 + 5 };
    }
};

fn tri(d: *Doc, i: usize) !void {
    const p = Pt.at(i);
    try d.add("{d:.2} {d:.2} m {d:.2} {d:.2} l {d:.2} {d:.2} l h f\n", .{ p.x, p.y, p.x + 0.3, p.y, p.x + 0.3, p.y + 0.3 });
}

test "contenido: relleno heredado del mismo color que el trazo" {
    var d = Doc{};
    try d.add("1 J 0.3 w 0 0 0 RG 0 0 0 rg\n", .{});
    for (0..150000) |i| {
        if (i % 30000 == 29999) try d.add("{s} rg\n", .{if (i / 30000 % 2 == 0) "1 0 0" else "0 0 0"});
        try tri(&d, i);
        const p = Pt.at(i);
        try d.add("{d:.2} {d:.2} m {d:.2} {d:.2} l S\n", .{ p.x, p.y + 0.4, p.x, p.y + 0.4 });
    }
    gpa.free(try d.check("", "", &.{}));
}

test "contenido: capa oculta que cruza bloques" {
    // con registros iguales (plantillas) y con huecos distintos en cada uno (tokens)
    for ([_]bool{ false, true }) |gaps| {
        var d = Doc{};
        try d.add("1 0 0 rg\n", .{});
        // (y contenido marcado sin capa, anidado y con cierres de más)
        for (0..100000) |i| {
            if (i < 5000 and i % 50 == 0) try d.add("EMC\n", .{});
            if (i == 5000 or i == 60000) try d.add("/Span <</Lang(es)>> BDC /OC /MC0 BDC\n", .{});
            if (i == 40000 or i == 90000) try d.add("EMC EMC\n", .{});
            const hidden = i >= 5000 and i < 40000 or i >= 60000 and i < 90000;
            if (i % 7 == 0) try d.add("/P BMC\n", .{});
            const sp = " " ** 40;
            if (gaps) try d.add("{s}0{s}g 1{s}0 0 rg\n", .{ sp[0 .. i * 7919 % 37], sp[0 .. 1 + i * 104729 % 31], sp[0 .. 1 + i * 1299709 % 29] });
            try tri(&d, if (hidden) i + 400000 else i % 5000);
            if (i % 7 == 0) try d.add("EMC\n", .{});
        }
        const img = try d.check("/Properties<</MC0 5 0 R>>", "/OCProperties<</OCGs[5 0 R]/D<</OFF[5 0 R]/Order[]>>>>", &.{"<</Type/OCG/Name(x)>>"});
        defer gpa.free(img);
        // lo de la capa cae en la mitad de arriba: en blanco
        for (img[0 .. 100 * 200 * 3]) |v| try std.testing.expectEqual(@as(u8, 255), v);
    }
}

test "contenido: desplazamiento de TJ antes de fijar la fuente" {
    // el primer registro de cada bloque se desplaza con el tamaño que dejó el anterior: 9 o 360 pt.
    // Con el tamaño supuesto, su letra cae en la columna que a esa altura está en blanco.
    var d = Doc{};
    for (0..120000) |i| {
        const p = Pt.at(i * 5);
        const size: u32 = if (i / 3000 % 2 == 0) 1 else 40;
        try d.add("BT 1 0 0 1 {d:.2} {d:.2} Tm [-9000] TJ /F1 6 Tf (W) Tj /F1 {d:0>2} Tf ET\n", .{ p.x * 0.3, p.y, size });
    }
    gpa.free(try d.check("/Font<</F1 5 0 R>>", "", &.{"<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>"}));
}

test "contenido: más fuentes de las que se preparan al empezar" {
    var d = Doc{};
    const f = [_][]const u8{"<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>"} ** 12;
    var res: Out = .empty;
    defer res.deinit(gpa);
    try res.appendSlice(gpa, "/Font<<");
    for (0..12) |i| try res.print(gpa, "/Fu{d:0>2} {d} 0 R", .{ i, i + 5 });
    try res.appendSlice(gpa, ">>");
    for (0..150000) |i| {
        const p = Pt.at(i);
        if (i % 12000 == 0) try d.add("/Fu{d:0>2} .4 Tf\n", .{11 - i / 12000 % 12});
        try d.add("BT {d:.2} {d:.2} Td (a{d}) Tj ET\n", .{ p.x, p.y, i % 10 });
    }
    gpa.free(try d.check(res.items, "", &f));
}

/// Color (RGB) en el punto (x, y) de una página de 600x600 dibujada a 200x200 px.
fn at(img: []const u8, x: usize, y: usize) []const u8 {
    return img[((599 - y) / 3 * 200 + x / 3) * 3 ..][0..3];
}

test "imagen: máscara pintada con un patrón" {
    // máscara de 2x1: solo se pinta la izquierda, con un mosaico de franjas rojas y azules
    var d = Doc{};
    try d.add("/Pattern cs /P0 scn 600 0 0 600 0 0 cm /I Do", .{});
    const img = try d.check("/Pattern<</P0 5 0 R>>/XObject<</I 6 0 R>>", "", &.{
        "<</PatternType 1/PaintType 1/TilingType 1/BBox[0 0 600 120]/XStep 600/YStep 120/Resources<<>>/Length 53>>\nstream\n1 0 0 rg 0 0 600 60 re f 0 0 1 rg 0 60 600 60 re f   \nendstream",
        "<</Subtype/Image/Width 2/Height 1/ImageMask true/Filter/ASCIIHexDecode/Length 3>>\nstream\n40>\nendstream",
    });
    defer gpa.free(img);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0 }, at(img, 100, 30));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255 }, at(img, 100, 90));
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, at(img, 500, 30));
}

test "imagen: su máscara sustituye a la del estado gráfico, y /Mask de grises es opacidad" {
    // la máscara suave de /G es negra (grupo vacío): sin máscara propia no se vería nada
    const gs = "<</SMask<</S/Luminosity/G 6 0 R>>>>";
    const group = "<</Subtype/Form/BBox[0 0 600 600]/Group<</S/Transparency/CS/DeviceGray>>/Length 3>>\nstream\nq Q\nendstream";
    for ([_][]const u8{ "/SMask", "/Mask", "/Nada" }) |key| {
        var d = Doc{};
        try d.add("/G gs 600 0 0 600 0 0 cm /I Do", .{});
        const im = try std.fmt.allocPrint(gpa, "<</Subtype/Image/Width 1/Height 1/ColorSpace/DeviceGray/BitsPerComponent 8{s} 8 0 R/Filter/ASCIIHexDecode/Length 3>>\nstream\n00>\nendstream", .{key});
        defer gpa.free(im);
        const img = try d.check("/ExtGState<</G 5 0 R>>/XObject<</I 7 0 R>>", "", &.{
            gs, group, im,
            // 1 = se pinta (izquierda)
            "<</Subtype/Image/Width 2/Height 1/ColorSpace/DeviceGray/BitsPerComponent 1/Filter/ASCIIHexDecode/Length 3>>\nstream\n80>\nendstream",
        });
        defer gpa.free(img);
        const left: u8 = if (key[1] == 'N') 255 else 0;
        try std.testing.expectEqualSlices(u8, &.{ left, left, left }, at(img, 30, 300));
        try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255 }, at(img, 570, 300));
    }
}

test "contenido: recortes anidados sin pintar nada, con el fondo aún pintándose" {
    var d = Doc{};
    defer d.c.deinit(gpa);
    try d.add("q 0 600 m 0 0.04 l 599.5 0.04 l 599.5 600 l h W n 28.99 570.3 m 87 570.3 l 87 512.6 l 28.99 512.6 l h W n Q", .{});
    var p = try d.pdf("", "", &.{});
    defer p.deinit(gpa);
    var err: [128]u8 = undefined;
    const h = capi.zpdf_open_memory(p.items.ptr, p.items.len, &err, err.len) orelse return error.OpenFailed;
    defer capi.zpdf_close(h);
    const L = 1000;
    const got = try gpa.alloc(u8, L * L * 3);
    defer gpa.free(got);
    // (depende de cuándo llegan los hilos: muchas veces)
    for (0..60) |_| {
        try std.testing.expectEqual(@as(c_int, 0), capi.zpdf_render_page(h, 0, L, L, capi.FMT_RGB, got.ptr, 0));
        try std.testing.expect(std.mem.allEqual(u8, got, 255));
    }
}

fn expectRgb(img: []const u8, x: usize, y: usize, want: [3]u8) !void {
    const p = img[(y * 200 + x) * 3 ..][0..3];
    for (p, want) |a, b| if (@abs(@as(i32, a) - b) > 2) {
        std.debug.print("({d},{d}): {any}, esperado {any}\n", .{ x, y, p[0..3].*, want });
        return error.TestExpectedEqual;
    };
}

test "contenido: relleno y trazo con transparencia son un solo objeto" {
    var d = Doc{};
    // el trazo de 60 pt va de 70 a 130 y el relleno de 100 a 200, con opacidades distintas (abajo a la
    // izquierda), con la misma (a la derecha), en Multiply (arriba) y con /AIS true (arriba a la derecha)
    try d.add("1 1 0 rg 0 0 600 600 re f 0 0 1 rg 1 0 0 RG 60 w\n", .{});
    try d.add("q /A gs 100 100 100 100 re B Q q /B gs 1 0 0 1 300 0 cm 100 100 100 100 re b* Q\n", .{});
    try d.add("q /C gs 0 1 1 RG 1 0 0 1 0 300 cm 100 100 100 100 re B Q q /D gs 1 0 0 1 300 300 cm 100 100 100 100 re B Q\n", .{});
    const img = try d.check("/ExtGState<</A<</ca .8/CA .4>>/B<</ca .4/CA .4>>/C<</BM/Multiply>>/D<</ca .8/CA .4/AIS true>>>>", "", &.{});
    defer gpa.free(img);
    try expectRgb(img, 38, 200 - 50, .{ 255, 153, 0 }); // el trazo, dentro del relleno
    try expectRgb(img, 28, 200 - 50, .{ 255, 153, 0 }); // y fuera
    try expectRgb(img, 50, 200 - 50, .{ 51, 51, 204 }); // solo el relleno
    try expectRgb(img, 138, 200 - 50, .{ 255, 153, 0 });
    try expectRgb(img, 150, 200 - 50, .{ 153, 153, 102 });
    try expectRgb(img, 38, 200 - 150, .{ 0, 255, 0 });
    try expectRgb(img, 28, 200 - 150, .{ 0, 255, 0 });
    try expectRgb(img, 50, 200 - 150, .{ 0, 0, 0 });
    // con /AIS true la opacidad es forma: el trazo no quita del todo el relleno
    try expectRgb(img, 138, 200 - 150, .{ 133, 31, 122 });
}

test "contenido: espacios de color con nombre de familia, CalRGB y la /BBox de un degradado" {
    var d = Doc{};
    try d.add("/Indexed cs 1 sc 0 0 300 300 re f /CalRGB cs .5 .5 .5 sc 300 0 300 300 re f\n", .{});
    try d.add("/Pattern cs /P scn 0 300 600 300 re f\n", .{});
    const img = try d.check("/ColorSpace<</Indexed[/Indexed/DeviceRGB 1<000000102030>]/CalRGB[/CalRGB<</WhitePoint[.9505 1 1.089]" ++
        "/Matrix[.4124 .2126 .0193 .3576 .7152 .1192 .1805 .0722 .9505]>>]>>/Pattern<</P<</PatternType 2/Shading<</ShadingType 2/ColorSpace/DeviceRGB" ++
        "/Coords[0 0 1 0]/Extend[true true]/BBox[150 0 450 600]/Function<</FunctionType 2/Domain[0 1]/C0[1 0 0]/C1[1 0 0]/N 1>>>>>>>>", "", &.{});
    defer gpa.free(img);
    try expectRgb(img, 50, 150, .{ 16, 32, 48 });
    try expectRgb(img, 150, 150, .{ 188, 188, 188 });
    try expectRgb(img, 40, 50, .{ 255, 255, 255 });
    try expectRgb(img, 100, 50, .{ 255, 0, 0 });
    try expectRgb(img, 160, 50, .{ 255, 255, 255 });
}

test "contenido: un grupo repetido toma el color, el grosor y los guiones de cada llamada" {
    var d = Doc{ .cached = true };
    // seis copias del mismo tamaño: con la segunda se guardaba su dibujo y las demás salían con sus colores
    const col = [_][]const u8{ "1 0 0", "0 1 0", "0 0 1", "0 0 1", "0 0 1", "1 1 0" };
    for (col, 0..) |k, i| try d.add("q {s} rg {s} RG {s} {d} w 1 0 0 1 {d} 0 cm /G Do Q\n", .{ k, col[5 - i], if (i == 5) "[30] 0 d" else "[] 0 d", if (i == 4) @as(u32, 40) else 10, i * 100 });
    // y anidado: el de fuera no usa ningún color, el de dentro sí
    for (col, 0..) |k, i| try d.add("q {s} rg 1 0 0 1 {d} 300 cm /H Do Q\n", .{ k, i * 100 });
    const form = "<</Type/XObject/Subtype/Form/BBox[0 0 100 300]/Group<</S/Transparency/I true>>";
    const g = "15 15 60 60 re f 0 150 m 90 150 l S";
    const h = "/G Do";
    var b1: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    const o5 = try std.fmt.bufPrint(&b1, "{s}/Resources<<>>/Length {d}>>\nstream\n{s}\nendstream", .{ form, g.len, g });
    const o6 = try std.fmt.bufPrint(&b2, "{s}/Resources<</XObject<</G 5 0 R>>>>/Length {d}>>\nstream\n{s}\nendstream", .{ form, h.len, h });
    const img = try d.check("/XObject<</G 5 0 R/H 6 0 R>>", "", &.{ o5, o6 });
    defer gpa.free(img);
    const rgb = [_][3]u8{ .{ 255, 0, 0 }, .{ 0, 255, 0 }, .{ 0, 0, 255 }, .{ 0, 0, 255 }, .{ 0, 0, 255 }, .{ 255, 255, 0 } };
    for (rgb, 0..) |k, i| {
        const x = i * 100 / 3;
        try expectRgb(img, x + 15, 200 - 15, k);
        try expectRgb(img, x + 15, 100 - 15, k);
        try expectRgb(img, x + 5, 200 - 50, rgb[5 - i]);
    }
    try expectRgb(img, 100 + 15, 200 - 55, .{ 255, 255, 255 }); // trazo de 10
    try expectRgb(img, 133 + 15, 200 - 55, .{ 0, 255, 0 }); // de 40
    try expectRgb(img, 166 + 15, 200 - 50, .{ 255, 255, 255 }); // hueco del guion
}

test "contenido: relleno y trazo con transparencia de un path gigante son un solo objeto" {
    for ([_][]const u8{ "b", "b*" }) |op| {
        var d = Doc{};
        try d.add("/G gs 1 0 0 rg 0 0 1 RG 60 w 150 150 m\n", .{});
        // un cuadrado de 300 con miles de puntos en cada lado (sale por bloques)
        const n = 12000;
        for (1..4 * n) |i| {
            const t = 300 * @as(f64, @floatFromInt(i % n)) / n;
            const p: [2]f64 = switch (i / n) {
                0 => .{ t, 0 },
                1 => .{ 300, t },
                2 => .{ 300 - t, 300 },
                else => .{ 0, 300 - t },
            };
            try d.add("{d:.3} {d:.3} l\n", .{ 150 + p[0], 150 + p[1] });
        }
        try d.add("{s}\n", .{op});
        const img = try d.check("/ExtGState<</G<</CA .4/ca .4>>>>", "", &.{});
        defer gpa.free(img);
        try expectRgb(img, 100, 100, .{ 255, 153, 153 }); // relleno
        try expectRgb(img, 45, 100, .{ 153, 153, 255 }); // trazo por fuera
        try expectRgb(img, 55, 100, .{ 153, 153, 255 }); // y por dentro: el relleno no se ve debajo
    }
}

test "contenido: mosaico con la celda mucho más ancha que el paso" {
    // solo pinta el final de una celda de 500, y el paso es 30: entre todas lo cubren entero
    for ([_][]const u8{ "/PaintType 1", "/PaintType 2" }, 0..) |pt, i| {
        for ([_]u32{ 30, 2 }) |step| {
            var d = Doc{};
            try d.add("{s} scn 60 60 480 480 re f\n", .{if (i == 0) "/Pattern cs /P" else "/U cs 0 0 1 /P"});
            const cel = if (i == 0) "0 0 1 rg 470 0 30 30 re f" else "470 0 30 30 re f";
            var b: [256]u8 = undefined;
            const o = try std.fmt.bufPrint(&b, "<</PatternType 1{s}/TilingType 1/BBox[0 0 500 30]/XStep {d}/YStep 30/Resources<<>>/Length {d}>>\nstream\n{s}\nendstream", .{ pt, step, cel.len, cel });
            const img = try d.check("/ColorSpace<</U[/Pattern/DeviceRGB]>>/Pattern<</P 5 0 R>>", "", &.{o});
            defer gpa.free(img);
            for (0..14) |k| try expectRgb(img, 30 + 10 * k, 100, .{ 0, 0, 255 });
        }
    }
}

test "imagen: /Predictor 2 con más /Colors que bytes tiene la fila" {
    var d = Doc{};
    try d.add("600 0 0 600 0 0 cm /I Do\n", .{});
    // (Flate sin comprimir de 8 bytes a 128)
    const z = "7801010800f7ff8080808080808080";
    var b: [400]u8 = undefined;
    const o = try std.fmt.bufPrint(&b, "<</Type/XObject/Subtype/Image/Width 1/Height 8/BitsPerComponent 8/ColorSpace/DeviceGray/Filter[/ASCIIHexDecode/FlateDecode]" ++
        "/DecodeParms[null<</Predictor 2/Colors 32/Columns 1/BitsPerComponent 8>>]/Length {d}>>\nstream\n{s}>\nendstream", .{ z.len + 1, z });
    gpa.free(try d.check("/XObject<</I 5 0 R>>", "", &.{o}));
}

test "contenido: un mosaico o un formulario dentro de sí mismo no se repite sin fin" {
    var t = try std.time.Timer.start();
    var d = Doc{};
    try d.add("/Pattern cs /P scn 0 0 300 600 re f 1 0 0 1 300 0 cm /X Do\n", .{});
    var b: [2][400]u8 = undefined;
    // el mosaico: un cuadrado azul y, encima, él mismo; el formulario se llama dos veces y pinta en verde
    const cel = "0 0 1 rg 0 0 50 50 re f /Pattern cs /P scn 0 0 30 30 re f 10 10 30 30 re f";
    const frm = "/X Do /X Do 0 1 0 rg 0 0 300 600 re f";
    const o5 = try std.fmt.bufPrint(&b[0], "<</PatternType 1/PaintType 1/TilingType 1/BBox[0 0 50 50]/XStep 50/YStep 50/Resources<</Pattern<</P 5 0 R>>>>/Length {d}>>\nstream\n{s}\nendstream", .{ cel.len, cel });
    const o6 = try std.fmt.bufPrint(&b[1], "<</Type/XObject/Subtype/Form/BBox[0 0 300 600]/Resources<</XObject<</X 6 0 R>>>>/Length {d}>>\nstream\n{s}\nendstream", .{ frm.len, frm });
    const img = try d.check("/Pattern<</P 5 0 R>>/XObject<</X 6 0 R>>", "", &.{ o5, o6 });
    defer gpa.free(img);
    try expectRgb(img, 50, 100, .{ 0, 0, 255 });
    try expectRgb(img, 150, 100, .{ 0, 255, 0 });
    try std.testing.expect(t.read() < 20 * std.time.ns_per_s);
}

test "contenido: la página es un grupo aislado: el papel no entra en las mezclas" {
    const gs = "/ExtGState<</D<</BM/Difference>>/L<</BM/Luminosity>>/S<</BM/Screen>>/M<</BM/Multiply>>/N<</BM/Normal>>>>";
    const form = "<</Type/XObject/Subtype/Form/BBox[0 0 600 600]/Group<</S/Transparency>>/Resources<<" ++ gs ++ ">>/Length 62>>\nstream\n/D gs .2 .8 0 rg 0 0 150 150 re f /S gs 0 0 0 rg 0 0 1 1 re f\nendstream";
    var d = Doc{};
    // sobre papel, el color tal cual; sobre algo pintado, la mezcla
    try d.add("/X Do /D gs .2 .8 0 rg 150 0 150 150 re f /L gs 300 0 150 150 re f /S gs 450 0 150 150 re f\n", .{});
    try d.add("/N gs 1 1 1 rg 0 300 600 300 re f /D gs .2 .8 0 rg 0 300 150 150 re f /M gs 150 300 150 150 re f /S gs 300 300 150 150 re f\n", .{});
    const img = try d.check(gs ++ "/XObject<</X 5 0 R>>", "", &.{form});
    defer gpa.free(img);
    for (0..4) |i| try expectRgb(img, 25 + 50 * i, 175, .{ 51, 204, 0 });
    try expectRgb(img, 25, 75, .{ 204, 51, 255 });
    try expectRgb(img, 75, 75, .{ 51, 204, 0 });
    try expectRgb(img, 125, 75, .{ 255, 255, 255 });
    try expectRgb(img, 175, 175 - 60, .{ 255, 255, 255 });
}

test "contenido: miles de trazos de milésimas de píxel suman su tinta" {
    // de 0,06 x 0,6 puntos (0,004 px2) y al 40 %: juntos cubren la zona
    var d = Doc{};
    try d.add("/G gs 0 0 0 RG .6 w\n", .{});
    for (0..200) |i| for (0..60) |j| {
        const x = 300 + @as(f64, @floatFromInt(i)) * 0.15;
        const y = 300 + @as(f64, @floatFromInt(j)) * 0.5;
        try d.add("{d:.3} {d:.3} m {d:.3} {d:.3} l S\n", .{ x, y, x + 0.06, y });
    };
    const img = try d.check("/ExtGState<</G<</CA .4>>>>", "", &.{});
    defer gpa.free(img);
    // tinta por px2: 0,06*0,6*0,4 / (0,15*0,5) = 0,192 -> 1 - e^-0,192 = 0,175
    try std.testing.expectApproxEqAbs(@as(f32, 210), @as(f32, @floatFromInt(img[((200 - 105) * 200 + 105) * 3])), 6);
}

test "contenido: el recorte a la página entera no recorta la fracción de píxel del redondeo" {
    // La página mide 598 de alto: 199,33 de los 200 píxeles. El formulario recorta a la página y pinta
    // más allá: la última fila (y la primera) sale entera, no mezclada con el papel.
    const o5 = "<</Type/XObject/Subtype/Form/BBox[0 0 600 598]/Length 28>>\nstream\n1 0 0 rg -9 -9 700 700 re f \nendstream";
    // (y uno que se queda corto sí recorta: el píxel 99 acaba a la mitad)
    const o6 = "<</Type/XObject/Subtype/Form/BBox[0 0 298.5 300]/Length 28>>\nstream\n0 0 1 rg -9 -9 700 700 re f \nendstream";
    var d = Doc{};
    try d.add("/X Do /Y Do\n", .{});
    const img = try d.check("/XObject<</X 5 0 R/Y 6 0 R>>>>/CropBox[0 0 600 598]/Nada<<", "", &.{ o5, o6 });
    defer gpa.free(img);
    try expectRgb(img, 150, 0, .{ 255, 0, 0 });
    try expectRgb(img, 150, 199, .{ 255, 0, 0 });
    try expectRgb(img, 98, 150, .{ 0, 0, 255 });
    try expectRgb(img, 100, 150, .{ 255, 0, 0 });
    const px = img[(150 * 200 + 99) * 3 ..][0..3];
    try std.testing.expect(px[0] > 100 and px[0] < 155 and px[2] > 100 and px[2] < 155);
}

test "contenido: un número de 19 cifras que no cabe en un entero no cambia de signo" {
    var d = Doc{};
    try d.add("9999999999999999999 0 0 rg 0 0 600 600 re f", .{});
    const img = try d.check("", "", &.{});
    defer gpa.free(img);
    try expectRgb(img, 100, 100, .{ 255, 0, 0 });
}

test "contenido: un mosaico sin otros dentro se dibuja una sola vez" {
    const cel = "0 0 1 rg 0 0 25 50 re f";
    const o5 = std.fmt.comptimePrint("<</PatternType 1/PaintType 1/TilingType 1/BBox[0 0 50 50]/XStep 50/YStep 50/Resources<<>>/Length {d}>>\nstream\n{s}\nendstream", .{ cel.len, cel });
    var d = Doc{};
    try d.add("/Pattern cs /P scn 0 0 600 600 re f", .{});
    const n0 = interp.copies_drawn.load(.monotonic);
    const img = try d.check("/Pattern<</P 5 0 R>>", "", &.{o5});
    defer gpa.free(img);
    // check dibuja la página 4 veces, de 144 celdas (en 16 pasadas eran 2.704 copias cada vez)
    const n = interp.copies_drawn.load(.monotonic) - n0;
    try std.testing.expect(n > 0 and n <= 4 * 300);
    try expectRgb(img, 4, 100, .{ 0, 0, 255 });
    try expectRgb(img, 12, 100, .{ 255, 255, 255 });
}

test "sombreado: una malla de parches sin bits de bandera acaba con sus datos" {
    // un parche que llena la página, en rojo, y otro cortado, que no se dibuja
    const hex = "00000055" ++ "00AA00FF" ++ "55FFAAFF" ++ "FFFFFFAA" ++ "FF55FF00" ++ "AA005500" ++ "FF0000" ** 4 ++ "0000005500>";
    const o5 = std.fmt.comptimePrint("<</ShadingType 6/ColorSpace/DeviceRGB/BitsPerCoordinate 8/BitsPerComponent 8/BitsPerFlag 0/Decode[0 600 0 600 0 1 0 1 0 1]/Filter/ASCIIHexDecode/Length {d}>>\nstream\n{s}\nendstream", .{ hex.len, hex });
    var d = Doc{};
    try d.add("/S sh", .{});
    const img = try d.check("/Shading<</S 5 0 R>>", "", &.{o5});
    defer gpa.free(img);
    try expectRgb(img, 100, 100, .{ 255, 0, 0 });
    try expectRgb(img, 20, 180, .{ 255, 0, 0 });
}

test "sombreado: función con menos salidas que componentes, las que faltan valen 0" {
    const ps = "{pop pop 1}";
    const f6 = std.fmt.comptimePrint("<</FunctionType 4/Domain[0 600 0 600]/Range[0 1]/Length {d}>>\nstream\n{s}\nendstream", .{ ps.len, ps });
    var d = Doc{};
    // el de la izquierda, con sh; el de la derecha, como patrón
    try d.add("q 0 0 300 600 re W n /S sh Q /Pattern cs /P scn 300 0 300 600 re f", .{});
    const img = try d.check("/Shading<</S 5 0 R>>/Pattern<</P 7 0 R>>", "", &.{
        "<</ShadingType 1/ColorSpace/DeviceRGB/Domain[0 600 0 600]/Function 6 0 R>>", f6, "<</PatternType 2/Shading 5 0 R>>",
    });
    defer gpa.free(img);
    try expectRgb(img, 50, 100, .{ 255, 0, 0 });
    try expectRgb(img, 150, 100, .{ 255, 0, 0 });
}

/// ¿Se abre el PDF de una página con `old` cambiado por `new` (a partir de la tabla xref, que no se mueve)?
fn openChanged(old: []const u8, new: []const u8, err: *[128]u8) !bool {
    var d = Doc{};
    defer d.c.deinit(gpa);
    var p = try d.pdf("", "", &.{});
    defer p.deinit(gpa);
    try std.testing.expect(std.mem.indexOf(u8, p.items, old) != null);
    const b = try std.mem.replaceOwned(u8, gpa, p.items, old, new);
    defer gpa.free(b);
    const h = capi.zpdf_open_memory(b.ptr, b.len, err, err.len) orelse return false;
    capi.zpdf_close(h);
    return true;
}

test "xref: subsección cuyo inicio más su cuenta se sale de un entero" {
    var err: [128]u8 = undefined;
    const ok = try openChanged("xref\n0 5\n", "xref\n9223372036854775807 1\n0000000000 65535 f \n0 5\n", &err);
    // la tabla no vale: se reconstruye recorriendo el fichero
    try std.testing.expect(ok);
}

test "cifrado: /O más corta de lo debido" {
    var err: [128]u8 = undefined;
    const enc = "/Root 1 0 R/ID[(a)(b)]/Encrypt<</Filter/Standard/V 2/R 3/Length 128/P -4/O(abc)/U(abcdefghijklmnopqrstuvwxyz012345)>>";
    try std.testing.expect(!try openChanged("/Root 1 0 R", enc, &err));
    try std.testing.expectEqualStrings("Encrypted", std.mem.sliceTo(&err, 0));
}

test "hilos: los recortes anidados salen iguales con cualquier número de hilos" {
    var d = Doc{};
    defer d.c.deinit(gpa);
    for (0..100) |i| {
        const f: f64 = @floatFromInt(i);
        const cx = 300 + 150 * @sin(f * 1.7);
        const cy = 300 + 150 * @cos(f * 2.3);
        try d.add("q\n", .{});
        for (0..12) |k| {
            const kf: f64 = @floatFromInt(k);
            for (0..4) |j| {
                const a = f * 0.37 + kf * 0.21 + @as(f64, @floatFromInt(j)) * std.math.pi / 2.0;
                try d.add("{d:.3} {d:.3} {s} ", .{ cx + (140 - 6 * kf) * @cos(a), cy + (140 - 6 * kf) * @sin(a), if (j == 0) "m" else "l" });
            }
            try d.add("h W n {d:.2} {d:.2} {d:.2} rg 0 0 600 600 re f\n", .{ @as(f64, @floatFromInt(i % 7)) / 7, kf / 12, @as(f64, @floatFromInt(i % 3)) / 3 });
        }
        try d.add("Q\n", .{});
    }
    var p = try d.pdf("", "", &.{});
    defer p.deinit(gpa);
    var err: [128]u8 = undefined;
    const h = capi.zpdf_open_memory(p.items.ptr, p.items.len, &err, err.len) orelse return error.OpenFailed;
    defer capi.zpdf_close(h);
    const L = 600;
    const img = try gpa.alloc(u8, 2 * L * L * 3);
    defer gpa.free(img);
    const all = parallel.limit;
    defer parallel.limit = all;
    for ([_]usize{ 1, 2, 3, all }, 0..) |n, i| {
        parallel.limit = n;
        const out = if (i == 0) img[0 .. L * L * 3] else img[L * L * 3 ..];
        try std.testing.expectEqual(@as(c_int, 0), capi.zpdf_render_page(h, 0, L, L, capi.FMT_RGB, out.ptr, 0));
        if (i > 0) try std.testing.expect(std.mem.eql(u8, img[0 .. L * L * 3], out));
    }
}

test "imagen: la caché acierta con cualquier espacio de color, y distingue los de otros recursos" {
    // de 1024x1024 a 1 bit, toda a unos
    const bits = [_]u8{0xFF} ** (1024 * 1024 / 8);
    const im = "<</Type/XObject/Subtype/Image/Width 1024/Height 1024/BitsPerComponent 1/ColorSpace{s}/Length 131072>>\nstream\n" ++ bits ++ "\nendstream";
    const own = try std.fmt.allocPrint(gpa, im, .{"[/Indexed/DeviceRGB 1<0000FF00FF00>]"});
    defer gpa.free(own);
    const named = try std.fmt.allocPrint(gpa, im, .{"/C"});
    defer gpa.free(named);
    // la segunda, dos veces en la página (/C: rojo) y dos en un formulario (/C: azul)
    const do = "q 90 0 0 90 200 200 cm /N Do Q q 90 0 0 90 300 200 cm /N Do Q";
    const frm = std.fmt.comptimePrint("<</Type/XObject/Subtype/Form/BBox[0 0 600 600]/Resources<</ColorSpace<</C[/Indexed/DeviceRGB 1<0000000000FF>]>>/XObject<</N 6 0 R>>>>/Length {d}>>\nstream\n{s}\nendstream", .{ do.len, do });
    var d = Doc{};
    defer d.c.deinit(gpa);
    for (0..5) |i| try d.add("q 90 0 0 90 {d} 0 cm /I Do Q\n", .{100 * i});
    try d.add("q 90 0 0 90 0 200 cm /N Do Q q 90 0 0 90 100 200 cm /N Do Q /F Do\n", .{});
    var p = try d.pdf("/ColorSpace<</C[/Indexed/DeviceRGB 1<000000FF0000>]>>/XObject<</I 5 0 R/N 6 0 R/F 7 0 R>>", "", &.{ own, named, frm });
    defer p.deinit(gpa);
    var err: [128]u8 = undefined;
    const h = capi.zpdf_open_memory(p.items.ptr, p.items.len, &err, err.len) orelse return error.OpenFailed;
    defer capi.zpdf_close(h);
    const img = try gpa.alloc(u8, 200 * 200 * 3);
    defer gpa.free(img);
    try std.testing.expectEqual(@as(c_int, 0), capi.zpdf_render_page(h, 0, 200, 200, capi.FMT_RGB, img.ptr, 0));
    // nueve imágenes, tres distintas
    try std.testing.expectEqual(@as(usize, 3), h.renderer.?.img_cache.map.count());
    for (0..5) |i| try expectRgb(img, 100 * i / 3 + 15, 185, .{ 0, 255, 0 });
    for (0..4) |i| try expectRgb(img, 100 * i / 3 + 15, 118, if (i < 2) .{ 255, 0, 0 } else .{ 0, 0, 255 });
}

test "contenido: una línea de ida y vuelta cerrada lleva uniones en las puntas, no remates" {
    var d = Doc{};
    // redondas: medio círculo de 30 más allá de cada punta; en bisel no sobresale nada, aunque el remate sea cuadrado
    try d.add("60 w 0 0 1 RG 1 j 0 J 200 450 m 400 450 l h S 2 j 2 J 200 150 m 400 150 l h S\n", .{});
    const img = try d.check("", "", &.{});
    defer gpa.free(img);
    try expectRgb(img, 59, 50, .{ 0, 0, 255 });
    try expectRgb(img, 140, 50, .{ 0, 0, 255 });
    try expectRgb(img, 58, 42, .{ 255, 255, 255 }); // (la esquina de un remate cuadrado)
    try expectRgb(img, 100, 150, .{ 0, 0, 255 });
    try expectRgb(img, 64, 150, .{ 255, 255, 255 });
    try expectRgb(img, 135, 150, .{ 255, 255, 255 });
}

test "contenido: de una lista de /BM vale el primer modo que se conozca" {
    var d = Doc{};
    try d.add("1 .5 .5 rg 0 0 600 600 re f .5 1 1 rg /A gs 0 0 200 600 re f /B gs 200 0 200 600 re f /C gs 400 0 200 600 re f\n", .{});
    const img = try d.check("/ExtGState<</A<</BM[/Inventado/Multiply]>>/B<</BM[/Compatible/Multiply]>>/C<</BM[/Otro/Inventado]>>>>", "", &.{});
    defer gpa.free(img);
    try expectRgb(img, 30, 100, .{ 128, 128, 128 });
    try expectRgb(img, 100, 100, .{ 128, 255, 255 });
    try expectRgb(img, 170, 100, .{ 128, 255, 255 });
}

test "contenido: con mezclas en los recursos la página sale igual, también con recortes anidados y tinta menuda" {
    // el modo no se usa: solo obliga a componer la página aparte, sobre transparente
    var imgs: [2][]u8 = undefined;
    for ([_][]const u8{ "/ExtGState<</D<</BM/Normal>>>>", "/ExtGState<</D<</BM/Difference>>>>" }, &imgs) |res, *im| {
        var d = Doc{};
        for (0..3000) |i| {
            const x = @as(f64, @floatFromInt((i * 37) % 600));
            const y = @as(f64, @floatFromInt((i * 61) % 600));
            try d.add(".{d} .4 .7 rg {d} {d} 13 16 re f .1 .{d} .2 RG .3 w {d} {d} m {d} {d} l S\n", .{ i % 9 + 1, x, y, i % 9 + 1, y, x, y + 9, x + 5 });
        }
        try d.add("q\n", .{});
        for (0..60) |i| {
            const a = @as(f64, @floatFromInt(i));
            try d.add("{d} {d} m {d} {d} {d} {d} {d} {d} c {d} {d} l h W n .{d} .{d} .5 rg 0 0 600 600 re f\n", .{ 60 + 3 * a, 50 + 2 * a, 100 + a, 700 - 6 * a, 500 - a, 690 - 5 * a, 560 - 3 * a, 90 + 3 * a, 300, 40 + 3 * a, i % 7 + 2, i % 5 + 3 });
        }
        try d.add("Q\n", .{});
        im.* = try d.check(res, "", &.{});
    }
    defer for (imgs) |i| gpa.free(i);
    var max: u8 = 0;
    for (imgs[0], imgs[1]) |a, b| max = @max(max, if (a > b) a - b else b - a);
    // (cada capa redondea a 8 bits en un lienzo y en el otro)
    try std.testing.expect(max <= 4);
}

test "contenido: recorte exterior no rectangular con 1600 q...W n...Q dentro reutiliza la máscara" {
    var d = Doc{};
    // recorte exterior triangular (no rectangular)
    try d.add("50 50 m 550 50 l 300 550 l h W n\n", .{});
    // 1600 recortes interiores no rectangulares dentro de q…Q
    for (0..1600) |i| {
        const x = @as(f64, @floatFromInt(120 + (i % 40) * 9));
        const y = @as(f64, @floatFromInt(80 + (i / 40) * 9));
        try d.add("q {d:.1} {d:.1} m {d:.1} {d:.1} l {d:.1} {d:.1} l h W n 1 0 0 rg {d:.1} {d:.1} 12 12 re f Q\n", .{
            x, y, x + 12, y, x + 6, y + 12, x, y,
        });
    }
    const t0 = std.time.nanoTimestamp();
    const img = try d.check("", "", &.{});
    defer gpa.free(img);
    const elapsed_ms = @divTrunc(std.time.nanoTimestamp() - t0, std.time.ns_per_ms);
    // antes de reutilizar ClipPend.full_clip tardaba ~16 s; ahora debe ir en milisegundos
    try std.testing.expect(elapsed_ms < 5000);
    // dentro del triángulo exterior hay rojo sólido (base de triángulo en x=300..312, y=143..155 -> píxel 102, 151);
    // fuera del triángulo exterior (esquina superior izquierda) sigue blanco
    try expectRgb(img, 102, 151, .{ 255, 0, 0 });
    try expectRgb(img, 10, 10, .{ 255, 255, 255 });
}

test "imagen: >16 MB con >1 MB de datos sobrantes en Flate se dibuja bien" {
    // Flujo zlib válido (Huffman fijo): 3 bytes [255, 0, 0] + 75000 copias de 258 bytes (dist=3)
    // = 19.350.003 bytes (> 2400*2400*3 = 17.280.000 por más de 2 MB).
    var z: Out = .empty;
    defer z.deinit(gpa);
    try z.appendSlice(gpa, &.{ 0x78, 0x01 }); // zlib header
    var bits: u64 = 0;
    var nbits: u6 = 0;
    const put = struct {
        fn f(out: *Out, b: *u64, nb: *u6, val: u64, n: u6) !void {
            b.* |= val << nb.*;
            nb.* += n;
            while (nb.* >= 8) {
                try out.append(gpa, @truncate(b.*));
                b.* >>= 8;
                nb.* -= 8;
            }
        }
    }.f;
    try put(&z, &bits, &nbits, 0b011, 3); // BFINAL=1, BTYPE=01 (fixed Huffman)
    try put(&z, &bits, &nbits, 0b111111111, 9); // literal 255
    try put(&z, &bits, &nbits, 0b00001100, 8); // literal 0
    try put(&z, &bits, &nbits, 0b00001100, 8); // literal 0
    for (0..75000) |_| {
        try put(&z, &bits, &nbits, 0b10100011, 8); // sym 285 (len=258)
        try put(&z, &bits, &nbits, 0b01000, 5); // dist code 2 (dist=3)
    }
    try put(&z, &bits, &nbits, 0, 7); // EOB 256
    if (nbits > 0) try z.append(gpa, @truncate(bits));
    try z.appendSlice(gpa, &.{ 0, 0, 0, 0 }); // adler32 placeholder

    var im: Out = .empty;
    defer im.deinit(gpa);
    try im.print(gpa, "<</Type/XObject/Subtype/Image/Width 2400/Height 2400/BitsPerComponent 8/ColorSpace/DeviceRGB/Filter/FlateDecode/Length {d}>>\nstream\n", .{z.items.len});
    try im.appendSlice(gpa, z.items);
    try im.appendSlice(gpa, "\nendstream");

    var d = Doc{};
    defer d.c.deinit(gpa);
    try d.add("600 0 0 600 0 0 cm /I Do\n", .{});
    var p = try d.pdf("/XObject<</I 5 0 R>>", "", &.{im.items});
    defer p.deinit(gpa);
    var err: [128]u8 = undefined;
    const h = capi.zpdf_open_memory(p.items.ptr, p.items.len, &err, err.len) orelse return error.OpenFailed;
    defer capi.zpdf_close(h);
    const L = 200;
    const img = try gpa.alloc(u8, L * L * 3);
    defer gpa.free(img);
    try std.testing.expectEqual(@as(c_int, 0), capi.zpdf_render_page(h, 0, L, L, capi.FMT_RGB, img.ptr, 0));
    try expectRgb(img, 100, 100, .{ 255, 0, 0 });
}

test "contenido: segundo dibujo de la misma página es idéntico bit a bit con caché de grupos" {
    const grp = "<</Type/XObject/Subtype/Form/BBox[0 0 100 100]/Group<</S/Transparency/I true>>/Length 44>>\nstream\n0.2 0.5 0.8 rg 10 10 m 90 25 l 50 90 l h f\nendstream";
    var d = Doc{};
    defer d.c.deinit(gpa);
    for (0..4) |i| {
        try d.add("q 1 0 0 1 {d} 100 cm /G Do Q\n", .{i * 120 + 20});
    }
    var p = try d.pdf("/XObject<</G 5 0 R>>", "", &.{grp});
    defer p.deinit(gpa);
    var err: [128]u8 = undefined;
    const h = capi.zpdf_open_memory(p.items.ptr, p.items.len, &err, err.len) orelse return error.OpenFailed;
    defer capi.zpdf_close(h);
    const L = 200;
    const a = try gpa.alloc(u8, L * L * 3);
    defer gpa.free(a);
    const b = try gpa.alloc(u8, L * L * 3);
    defer gpa.free(b);
    try std.testing.expectEqual(@as(c_int, 0), capi.zpdf_render_page(h, 0, L, L, capi.FMT_RGB, a.ptr, 0));
    try std.testing.expectEqual(@as(c_int, 0), capi.zpdf_render_page(h, 0, L, L, capi.FMT_RGB, b.ptr, 0));
    try std.testing.expect(std.mem.eql(u8, a, b));
}

test "contenido: mosaico dentro de otro con celda menor de 1 px sale rojo y no morado" {
    // P2 (obj 5): mitad izquierda roja, mitad derecha azul, periodo 1x1
    const p2_s = "1 0 0 rg 0 0 0.5 1 re f 0 0 1 rg 0.5 0 0.5 1 re f";
    const p2 = std.fmt.comptimePrint(
        "<</Type/Pattern/PatternType 1/PaintType 1/TilingType 1/BBox[0 0 1 1]/XStep 1/YStep 1/Length {d}>>\nstream\n{s}\nendstream",
        .{ p2_s.len, p2_s },
    );
    // P1 (obj 6): periodo 1x1 (a 200 px sobre 600 pt -> 0.33 px < 1 px!), pinta solo la mitad
    // izquierda [0, 0.5] con P2 (donde P2 es rojo) y nada/rojo en la otra mitad: resultado rojo
    const p1_s = "/Pattern cs /P2 scn 0 0 0.5 1 re f 1 0 0 rg 0.5 0 0.5 1 re f";
    const p1 = std.fmt.comptimePrint(
        "<</Type/Pattern/PatternType 1/PaintType 1/TilingType 1/BBox[0 0 1 1]/XStep 1/YStep 1/Resources<</Pattern<</P2 5 0 R>>>>/Length {d}>>\nstream\n{s}\nendstream",
        .{ p1_s.len, p1_s },
    );
    var d = Doc{};
    try d.add("/Pattern cs /P1 scn 0 0 600 600 re f\n", .{});
    const img = try d.check("/Pattern<</P1 6 0 R>>", "", &.{ p2, p1 });
    defer gpa.free(img);
    // debe ser rojo puro (255, 0, 0), no morado (~191, 0, 64)
    try expectRgb(img, 100, 100, .{ 255, 0, 0 });
}

test "contenido: rendijas finas como segundo recorte no desaparecen" {
    var d = Doc{};
    // primer recorte no rectangular (triángulo grande)
    try d.add("q 30 30 m 570 30 l 300 570 l h W n\n", .{});
    // segundo recorte: rendija fina no rectangular de 0.6 pt (0.2 px a 200/600) horizontal
    try d.add("q 100 150.3 m 500 150.3 l 500 150.9 l 100 150.9 l h W n 0 0 0 rg 0 0 600 600 re f Q\n", .{});
    // y una rendija diagonal fina (0.6 pt = 0.2 px de grosor, caja grande)
    try d.add("q 200 100 m 400 300 l 399.5 300.5 l 199.5 100.5 l h W n 0 0 0 rg 0 0 600 600 re f Q Q\n", .{});
    const img = try d.check("", "", &.{});
    defer gpa.free(img);
    // en y = 200 - 150/3 = 150, debe haber tinta (no todo blanco 255)
    var min_h: u8 = 255;
    for (148..153) |y| {
        const px = img[(y * 200 + 100) * 3];
        if (px < min_h) min_h = px;
    }
    try std.testing.expect(min_h < 245);
    // en la diagonal alrededor de (300, 200) -> píxel (100, 133), también debe haber tinta
    var min_d: u8 = 255;
    for (131..136) |y| {
        for (98..103) |x| {
            const px = img[(y * 200 + x) * 3];
            if (px < min_d) min_d = px;
        }
    }
    try std.testing.expect(min_d < 245);
}

test "contenido: tramas finas en un solo path salen negras y no grises" {
    var d = Doc{};
    // 10000 líneas paralelas horizontales en un solo path (20000 verbos >= THIN_PAR_MIN):
    // en 200/600 px/pt, 0.03 pt = 0.01 px de grosor, paso 0.03 pt = 0.01 px -> tinta exacta 1.0 (negro)
    try d.add("0 0 0 RG 0.03 w\n", .{});
    for (0..1000) |i| {
        for (0..10) |j| {
            const y = 100.0 + @as(f64, @floatFromInt(i * 10 + j)) * 0.03;
            try d.add("100 {d:.3} m 500 {d:.3} l\n", .{ y, y });
        }
    }
    try d.add("S\n", .{});
    const img = try d.check("", "", &.{});
    defer gpa.free(img);
    // y = 250 pt -> fila 200 - 83 = 117; con 1-exp(-1) saldría gris (~94); debe ser negro (<= 15)
    const p = img[(117 * 200 + 100) * 3];
    try std.testing.expect(p <= 15);
}

test "contenido: muchos grupos de transparencia (elisión directa y pool) salen exactos" {
    // 200 grupos distintos con BBox de página entera: 100 con ca=1 (elididos) y 100 con ca=0.5 (pool)
    const g1 = "<</Type/XObject/Subtype/Form/BBox[0 0 600 600]/Group<</S/Transparency/I true>>/Length 31>>\nstream\n1 0 0 rg 100 100 120 120 re f\nendstream";
    const g2 = "<</Type/XObject/Subtype/Form/BBox[0 0 600 600]/Group<</S/Transparency/I true>>/Length 31>>\nstream\n0 0 1 rg 350 100 120 120 re f\nendstream";
    var d = Doc{};
    try d.add("/G1 Do /A gs /G2 Do\n", .{});
    const img = try d.check("/ExtGState<</A<</ca 0.5>>>>/XObject<</G1 5 0 R/G2 6 0 R>>", "", &.{ g1, g2 });
    defer gpa.free(img);
    // G1 rojo sólido en (150, 150) -> píxel (50, 150)
    try expectRgb(img, 50, 150, .{ 255, 0, 0 });
    // G2 azul al 50% sobre blanco en (410, 150) -> píxel (136, 150) -> (128, 128, 255)
    try expectRgb(img, 136, 150, .{ 128, 128, 255 });
}

test "contenido: guiones cortos en muchos subpaths no salen demasiado claros" {
    // 1) Muchos subpaths cortos (longitud 1.0 pt <= primer guion 1.0 pt) con periodo 2.0 pt (< 1 px a 200/600):
    // cada subpath reinicia la fase del guion a 0, así que todos se pintan enteros (no al 50 %).
    var d = Doc{};
    try d.add("0 0 0 RG 3 w [1 1] 0 d\n", .{});
    for (0..200) |row| {
        const y = 150.0 + @as(f64, @floatFromInt(row)) * 1.5;
        for (0..100) |col| {
            const x = 150.0 + @as(f64, @floatFromInt(col)) * 1.0;
            try d.add("{d:.1} {d:.1} m {d:.1} {d:.1} l\n", .{ x, y, x + 1.0, y });
        }
    }
    try d.add("S\n", .{});
    const img = try d.check("", "", &.{});
    defer gpa.free(img);
    // zona interior completamente negra (<= 20), no gris al 50% (~128)
    try std.testing.expect(img[(100 * 200 + 66) * 3] <= 20);

    // 2) Trazos finos (< 1 px) con guiones subpíxel en coordenadas enteras: no deben desaparecer por center_mode
    var d2 = Doc{};
    try d2.add("0 0 0 RG 1.5 w [0.6 0.6] 0 d\n", .{}); // 1.5 pt = 0.5 px; periodo 1.2 pt = 0.4 px
    for (0..60) |i| {
        const y = 150.0 + @as(f64, @floatFromInt(i)) * 3.0; // exact integer device y
        try d2.add("60 {d:.1} m 540 {d:.1} l\n", .{ y, y });
    }
    try d2.add("S\n", .{});
    const img2 = try d2.check("", "", &.{});
    defer gpa.free(img2);
    // suma de tinta en la columna central x=100 sobre las 60 filas: ~25% por fila (0.5 px * 0.5 ink) -> media ~191, no 255!
    var sum: usize = 0;
    for (90..150) |y| sum += img2[(y * 200 + 100) * 3];
    const avg = sum / 60;
    try std.testing.expect(avg < 220 and avg > 150);
}

test "adversarial: mosaico directo en página aislada y grupo knockout no desaparece (dirty)" {
    // Mosaico rojo de 30x30 pt (10x10 px a 200/600) sobre página entera: entra en RedOut directo
    const pat = "<</Type/Pattern/PatternType 1/PaintType 1/TilingType 1/BBox[0 0 30 30]/XStep 30/YStep 30/Resources<<>>/Length 27>>\nstream\n1 0 0 rg 0 0 30 30 re f\nendstream";
    // 1) Página aislada (/BM /Screen en ExtGState activa top prestado del pool con top.dirty)
    var d1 = Doc{};
    try d1.add("/Pattern cs /P1 scn 0 0 600 600 re f\n", .{});
    const img1 = try d1.check("/ExtGState<</S<</BM/Screen>>>>/Pattern<</P1 5 0 R>>", "", &.{pat});
    defer gpa.free(img1);
    try expectRgb(img1, 100, 100, .{ 255, 0, 0 });

    // 2) Grupo knockout (/K true) pintando el mismo mosaico
    const ko_form = "<</Type/XObject/Subtype/Form/BBox[0 0 600 600]/Group<</S/Transparency/I true/K true>>/Resources<</Pattern<</P1 5 0 R>>>>/Length 37>>\nstream\n/Pattern cs /P1 scn 0 0 600 600 re f\nendstream";
    var d2 = Doc{};
    try d2.add("/G1 Do\n", .{});
    const img2 = try d2.check("/XObject<</G1 6 0 R>>", "", &.{ pat, ko_form });
    defer gpa.free(img2);
    try expectRgb(img2, 100, 100, .{ 255, 0, 0 });
}

test "adversarial: Lab con Range invertido y sombreado axial con Coords enormes no hacen panic" {
    const sh = "<</ShadingType 2/ColorSpace/DeviceRGB/Coords[0 0 1e200 1e200]/Function<</FunctionType 2/Domain[0 1]/C0[1 0 0]/C1[0 0 1]/N 1>>>>";
    var d = Doc{};
    try d.add("/CS1 cs 50 0 0 scn 0 0 300 600 re f /Sh1 sh\n", .{});
    const img = try d.check("/ColorSpace<</CS1[/Lab<</WhitePoint[0.9505 1 1.089]/Range[100 -100 100 -100]>>]>>/Shading<</Sh1 5 0 R>>", "", &.{sh});
    defer gpa.free(img);
    try std.testing.expectEqual(@as(usize, 200 * 200 * 3), img.len);
}

test "adversarial: árbol /Names /Dests cíclico no se cuelga en nav.links" {
    const pdf =
        \\%PDF-1.7
        \\1 0 obj << /Type /Catalog /Pages 2 0 R /Names << /Dests 5 0 R >> >> endobj
        \\2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj
        \\3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] /Annots [4 0 R] >> endobj
        \\4 0 obj << /Type /Annot /Subtype /Link /Rect [0 0 50 50] /Dest (m) >> endobj
        \\5 0 obj << /Limits [(a) (z)] /Kids [5 0 R 5 0 R] >> endobj
        \\%%EOF
    ;
    const doc = try @import("doc.zig").Doc.openMemory(gpa, pdf);
    defer doc.close();
    const nav = @import("textx/nav.zig");
    const ls = try nav.links(gpa, doc, 0);
    defer nav.freeLinks(gpa, ls);
    try std.testing.expectEqual(@as(usize, 0), ls.len);
}

test "adversarial: cadena inversa de funciones Tipo 3 respeta límite de profundidad" {
    const pdf =
        \\%PDF-1.7
        \\1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
        \\2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj
        \\3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >> endobj
        \\10 0 obj << /FunctionType 2 /Domain [0 1] /C0 [0] /C1 [1] /N 1 >> endobj
        \\11 0 obj << /FunctionType 3 /Domain [0 1] /Functions [10 0 R] /Bounds [] /Encode [0 1] >> endobj
        \\12 0 obj << /FunctionType 3 /Domain [0 1] /Functions [11 0 R] /Bounds [] /Encode [0 1] >> endobj
        \\13 0 obj << /FunctionType 3 /Domain [0 1] /Functions [12 0 R] /Bounds [] /Encode [0 1] >> endobj
        \\14 0 obj << /FunctionType 3 /Domain [0 1] /Functions [13 0 R] /Bounds [] /Encode [0 1] >> endobj
        \\15 0 obj << /FunctionType 3 /Domain [0 1] /Functions [14 0 R] /Bounds [] /Encode [0 1] >> endobj
        \\16 0 obj << /FunctionType 3 /Domain [0 1] /Functions [15 0 R] /Bounds [] /Encode [0 1] >> endobj
        \\17 0 obj << /FunctionType 3 /Domain [0 1] /Functions [16 0 R] /Bounds [] /Encode [0 1] >> endobj
        \\18 0 obj << /FunctionType 3 /Domain [0 1] /Functions [17 0 R] /Bounds [] /Encode [0 1] >> endobj
        \\19 0 obj << /FunctionType 3 /Domain [0 1] /Functions [18 0 R] /Bounds [] /Encode [0 1] >> endobj
        \\20 0 obj << /FunctionType 3 /Domain [0 1] /Functions [10 0 R 11 0 R 12 0 R 13 0 R 14 0 R 15 0 R 16 0 R 17 0 R 18 0 R 19 0 R] /Bounds [0.1 0.2 0.3 0.4 0.5 0.6 0.7 0.8 0.9] /Encode [0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1 0 1] >> endobj
        \\%%EOF
    ;
    const doc = try @import("doc.zig").Doc.openMemory(gpa, pdf);
    defer doc.close();
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const func = @import("render/function.zig");
    try std.testing.expectError(error.Bad, func.load(doc, ar.allocator(), .{ .ref = .{ .num = 20 } }));
}

test "adversarial: doc.decodeStreamRaw aplica max_out en ASCII85Decode y ASCIIHexDecode" {
    const docm = @import("doc.zig");
    // Stream con 100 'z' en ASCII85 -> 400 bytes; con max_out = 64 debe fallar con error.BadData
    const pdf =
        \\%PDF-1.7
        \\1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
        \\2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj
        \\3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >> endobj
        \\4 0 obj << /Filter /ASCII85Decode /Length 102 >>
        \\stream
        \\zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz~>
        \\endstream
        \\endobj
        \\5 0 obj << /Filter /ASCIIHexDecode /Length 201 >>
        \\stream
        \\41414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141414141>
        \\endstream
        \\endobj
        \\%%EOF
    ;
    const doc = try docm.Doc.openMemory(gpa, pdf);
    defer doc.close();
    const s4 = doc.resolve(.{ .ref = .{ .num = 4 } }).stream;
    try std.testing.expectError(error.BadData, doc.decodeStreamRaw(s4, gpa, 64));
    const s5 = doc.resolve(.{ .ref = .{ .num = 5 } }).stream;
    try std.testing.expectError(error.BadData, doc.decodeStreamRaw(s5, gpa, 32));
}

test "adversarial: grupo no aislado con mezcla (drawGroupBackdrop) y Form sin comprimir" {
    // Fondo verde, encima grupo no aislado con /BM /Multiply pintando rojo sobre azul -> resultado negro en el solape
    const form =
        "<</Type/XObject/Subtype/Form/BBox[0 0 600 600]/Group<</S/Transparency/I false>>" ++
        "/Resources<</ExtGState<</M<</BM/Multiply>>>>>>/Length 42>>\nstream\n" ++
        "/M gs 1 0 0 rg 100 100 400 400 re f       \nendstream";
    var d = Doc{};
    try d.add("0 1 0 rg 0 0 600 600 re f /G1 Do\n", .{});
    const img = try d.check("/XObject<</G1 5 0 R>>", "", &.{form});
    defer gpa.free(img);
    // Fuera del Form: verde puro; dentro: rojo * verde = negro
    try expectRgb(img, 10, 10, .{ 0, 255, 0 });
    try expectRgb(img, 100, 100, .{ 0, 0, 0 });
}

test "adversarial: DAG exponencial de patrones anidados termina acotado por patterns_left" {
    // 18 niveles binarios donde cada mosaico invoca dos veces al siguiente con distintas escalas/traslaciones:
    // sin presupuesto de patrones serían 2^18 construcciones.
    var objs: [18][]u8 = undefined;
    var n_init: usize = 0;
    defer for (objs[0..n_init]) |s| gpa.free(s);
    // Nivel hoja (obj 5)
    objs[0] = try gpa.dupe(u8, "<</Type/Pattern/PatternType 1/PaintType 1/TilingType 1/BBox[0 0 10 10]/XStep 10/YStep 10/Resources<<>>/Length 27>>\nstream\n1 0 0 rg 0 0 10 10 re f    \nendstream");
    n_init = 1;
    for (1..18) |k| {
        const child = 5 + k - 1;
        const body = "q 0.5 0 0 0.5 0 0 cm /Pattern cs /P scn 0 0 10 10 re f Q q 0.45 0 0 0.45 5 0 cm /Pattern cs /P scn 0 0 10 10 re f Q";
        objs[k] = try std.fmt.allocPrint(gpa, "<</Type/Pattern/PatternType 1/PaintType 1/TilingType 1/BBox[0 0 10 10]/XStep 10/YStep 10/Resources<</Pattern<</P {d} 0 R>>>>/Length {d}>>\nstream\n{s}\nendstream", .{ child, body.len, body });
        n_init = k + 1;
    }
    var ref_slices: [18][]const u8 = undefined;
    for (objs, 0..) |s, i| ref_slices[i] = s;
    var d = Doc{};
    try d.add("/Pattern cs /Ptop scn 0 0 600 600 re f\n", .{});
    const img = try d.check("/Pattern<</Ptop 22 0 R>>", "", &ref_slices);
    defer gpa.free(img);
    try std.testing.expectEqual(@as(usize, 200 * 200 * 3), img.len);
}

test "regresión: SMask de luminosidad con malla Tipo 4 y /TR multi-salida no deja página en blanco" {
    // Malla Tipo 4 (obj 5): 2 triángulos blancos que cubren [0,600]x[0,600] (24 bytes)
    const mesh =
        "<</ShadingType 4/ColorSpace/DeviceGray/BitsPerFlag 8/BitsPerCoordinate 8/BitsPerComponent 8" ++
        "/Decode[0 600 0 600 0 1]/Length 24>>\nstream\n" ++
        "\x00\x00\x00\xff\x00\xff\x00\xff\x00\xff\xff\xff" ++
        "\x00\x00\x00\xff\x00\xff\xff\xff\x00\x00\xff\xff" ++
        "\nendstream";
    // Grupo /G de la SMask (obj 6) que solo dibuja la malla
    const form =
        "<</Type/XObject/Subtype/Form/BBox[0 0 600 600]/Group<</S/Transparency/CS/DeviceRGB/I true>>" ++
        "/Resources<</Shading<</Sh 5 0 R>>>>/Length 6>>\nstream\n/Sh sh\nendstream";
    // /TR con 4 salidas (obj 7): identidad en la 1.ª salida, verifica que maskVal no desborda [1]f64
    const tr = "<</FunctionType 2/Domain[0 1]/C0[0 0 0 0]/C1[1 1 1 1]/N 1>>";
    var d = Doc{};
    try d.add("/GS1 gs 1 0 0 rg 0 0 600 600 re f\n", .{});
    const img = try d.check("/ExtGState<</GS1<</SMask<</Type/Mask/S/Luminosity/G 6 0 R/TR 7 0 R>>>>>>", "", &.{ mesh, form, tr });
    defer gpa.free(img);
    try expectRgb(img, 100, 100, .{ 255, 0, 0 });
}

test "conformidad y adversarial: OCMD /VE (/Not, /And, /Or) y DAG cíclico 8^16" {
    // obj 5 = OCG_ON, obj 6 = OCG_OFF, obj 7 = OCMD [/Not 5], obj 8 = OCMD [/And 5 [/Not 6]],
    // obj 9 = VE cíclica de 8 ramas a sí misma, obj 10 = OCMD con /VE 9 0 R
    const ocg_on = "<</Type/OCG/Name(On)>>";
    const ocg_off = "<</Type/OCG/Name(Off)>>";
    const ocmd_hide = "<</Type/OCMD/VE[/Not 5 0 R]>>";
    const ocmd_show = "<</Type/OCMD/VE[/And 5 0 R[/Not 6 0 R]]>>";
    const ve_cycle = "[/And 9 0 R 9 0 R 9 0 R 9 0 R 9 0 R 9 0 R 9 0 R 9 0 R]";
    const ocmd_cycle = "<</Type/OCMD/VE 9 0 R>>";
    var d = Doc{};
    // Fondo verde bajo ocmd_show (visible), encima cuadrado azul bajo ocmd_hide (oculto por /Not OCG_ON),
    // más bloque bajo ocmd_cycle (no debe colgarse).
    try d.add("/OC /P1 BDC 0 1 0 rg 0 0 600 600 re f EMC\n", .{});
    try d.add("/OC /P0 BDC 0 0 1 rg 0 0 600 600 re f EMC\n", .{});
    try d.add("/OC /P2 BDC 0 0 0 rg 0 0 10 10 re f EMC\n", .{});
    const img = try d.check(
        "/Properties<</P0 7 0 R/P1 8 0 R/P2 10 0 R>>",
        "/OCProperties<</OCGs[5 0 R 6 0 R]/D<</OFF[6 0 R]>>>>",
        &.{ ocg_on, ocg_off, ocmd_hide, ocmd_show, ve_cycle, ocmd_cycle },
    );
    defer gpa.free(img);
    try expectRgb(img, 100, 100, .{ 0, 255, 0 });
}

test "adversarial: pila q/Q por encima de MAX_Q_DEPTH mantiene el equilibrio sin OOM" {
    var d = Doc{};
    try d.add("1 0 0 rg\n", .{});
    for (0..5000) |_| try d.add("q ", .{});
    try d.add("0 1 0 rg\n", .{});
    for (0..5000) |_| try d.add("Q ", .{});
    try d.add("0 0 600 600 re f\n", .{});
    const img = try d.check("", "", &.{});
    defer gpa.free(img);
    try expectRgb(img, 100, 100, .{ 255, 0, 0 });
}

test "adversarial: DAG exponencial en fuentes Type 3 termina acotado por t3_left" {
    // 4 niveles de Type 3 donde cada glifo 'a' emite 60 glifos del nivel siguiente (60^4 = 12,96M)
    const cp0 = "<</Length 32>>\nstream\n10 0 d0 1 0 0 rg 0 0 10 10 re f \nendstream";
    const call = "10 0 d0 BT /F 1 Tf (" ++ ("a" ** 60) ++ ") Tj ET";
    const cp_call = try std.fmt.allocPrint(gpa, "<</Length {d}>>\nstream\n{s}\nendstream", .{ call.len, call });
    defer gpa.free(cp_call);
    // obj 5 = cp0, obj 6 = cp_call, obj 7 = F0, obj 8 = F1, obj 9 = F2, obj 10 = F3
    const f0 = "<</Type/Font/Subtype/Type3/FontBBox[0 0 10 10]/FontMatrix[0.1 0 0 0.1 0 0]/CharProcs<</a 5 0 R>>/Encoding<</Type/Encoding/Differences[97/a]>>/FirstChar 97/LastChar 97/Widths[10]>>";
    const f1 = "<</Type/Font/Subtype/Type3/FontBBox[0 0 10 10]/FontMatrix[0.1 0 0 0.1 0 0]/Resources<</Font<</F 7 0 R>>>>/CharProcs<</a 6 0 R>>/Encoding<</Type/Encoding/Differences[97/a]>>/FirstChar 97/LastChar 97/Widths[10]>>";
    const f2 = "<</Type/Font/Subtype/Type3/FontBBox[0 0 10 10]/FontMatrix[0.1 0 0 0.1 0 0]/Resources<</Font<</F 8 0 R>>>>/CharProcs<</a 6 0 R>>/Encoding<</Type/Encoding/Differences[97/a]>>/FirstChar 97/LastChar 97/Widths[10]>>";
    const f3 = "<</Type/Font/Subtype/Type3/FontBBox[0 0 10 10]/FontMatrix[0.1 0 0 0.1 0 0]/Resources<</Font<</F 9 0 R>>>>/CharProcs<</a 6 0 R>>/Encoding<</Type/Encoding/Differences[97/a]>>/FirstChar 97/LastChar 97/Widths[10]>>";
    var d = Doc{};
    try d.add("BT /F3 10 Tf 10 10 Td (" ++ ("a" ** 10) ++ ") Tj ET\n", .{});
    const img = try d.check("/Font<</F3 10 0 R>>", "", &.{ cp0, cp_call, f0, f1, f2, f3 });
    defer gpa.free(img);
    try std.testing.expectEqual(@as(usize, 200 * 200 * 3), img.len);
}

test "adversarial: Stroker.dashed con dash_phase Inf, pérdida de precisión y miter_limit 1e308 no se cuelga" {
    var d = Doc{};
    // 1) dash_phase desbordado a Inf -> @mod(Inf, total) = NaN
    try d.add("2 w [1 1] 1e309 d 0 0 m 600 600 l S\n", .{});
    // 2) dash_phase negativo diminuto -> @mod(-1e-20, 1e5) == 1e5, phase - 1e-15 == phase
    try d.add("[1e-15 1e5] -1e-20 d 0 0 m 600 600 l S\n", .{});
    // 3) miter_limit descomunal + muchos subpaths con guiones > 1 px (entra en Stroker.dashed): acotado por dash_left y ml<=1000
    try d.add("1e308 M [4 4] 0 d\n", .{});
    for (0..40) |_| try d.add("-1e9 100 m 1e9 100 l ", .{});
    try d.add("S\n", .{});
    const img = try d.check("", "", &.{});
    defer gpa.free(img);
    try std.testing.expectEqual(@as(usize, 200 * 200 * 3), img.len);
}

test "adversarial: DAG exponencial de /SMask (16 niveles binarios) termina acotado por smasks_left" {
    // 16 niveles: cada nivel k (obj 5+k) es un Form /G que pinta dos cuadrados con SMask al nivel k-1.
    // Sin smasks_left serían 2^16 = 65.536 makeSoftMask.
    var objs: [16][]u8 = undefined;
    var n_init: usize = 0;
    defer for (objs[0..n_init]) |s| gpa.free(s);
    objs[0] = try gpa.dupe(u8, "<</Type/XObject/Subtype/Form/BBox[0 0 600 600]/Group<</S/Transparency/CS/DeviceRGB/I true>>/Length 25>>\nstream\n1 1 1 rg 0 0 600 600 re f\nendstream");
    n_init = 1;
    for (1..16) |k| {
        const child = 5 + k - 1;
        const body = "q /M gs 1 1 1 rg 0 0 300 600 re f Q q /M gs 1 1 1 rg 300 0 300 600 re f Q";
        objs[k] = try std.fmt.allocPrint(
            gpa,
            "<</Type/XObject/Subtype/Form/BBox[0 0 600 600]/Group<</S/Transparency/CS/DeviceRGB/I true>>" ++
                "/Resources<</ExtGState<</M<</SMask<</Type/Mask/S/Luminosity/G {d} 0 R>>>>>>>>/Length {d}>>\nstream\n{s}\nendstream",
            .{ child, body.len, body },
        );
        n_init = k + 1;
    }
    var ref_slices: [16][]const u8 = undefined;
    for (objs, 0..) |s, i| ref_slices[i] = s;
    var d = Doc{};
    try d.add("/Top gs 1 0 0 rg 0 0 600 600 re f\n", .{});
    const img = try d.check("/ExtGState<</Top<</SMask<</Type/Mask/S/Luminosity/G 20 0 R>>>>>>", "", &ref_slices);
    defer gpa.free(img);
    try std.testing.expectEqual(@as(usize, 200 * 200 * 3), img.len);
}

test "adversarial: DAG exponencial de grupos no aislados con mezcla termina acotado por group_pix_left" {
    // 14 niveles binarios de grupos no aislados con /BM /Multiply y ca=0.5 (fuerzan borrowBackdropPix)
    var objs: [14][]u8 = undefined;
    var n_init: usize = 0;
    defer for (objs[0..n_init]) |s| gpa.free(s);
    objs[0] = try gpa.dupe(
        u8,
        "<</Type/XObject/Subtype/Form/BBox[0 0 600 600]/Group<</S/Transparency/I false>>" ++
            "/Resources<</ExtGState<</B<</BM/Multiply/ca 0.5>>>>>>/Length 31>>\nstream\n/B gs 1 0 0 rg 0 0 600 600 re f\nendstream",
    );
    n_init = 1;
    for (1..14) |k| {
        const child = 5 + k - 1;
        const body = "/B gs /C Do /C Do";
        objs[k] = try std.fmt.allocPrint(
            gpa,
            "<</Type/XObject/Subtype/Form/BBox[0 0 600 600]/Group<</S/Transparency/I false>>" ++
                "/Resources<</ExtGState<</B<</BM/Multiply/ca 0.5>>>>/XObject<</C {d} 0 R>>>>/Length {d}>>\nstream\n{s}\nendstream",
            .{ child, body.len, body },
        );
        n_init = k + 1;
    }
    var ref_slices: [14][]const u8 = undefined;
    for (objs, 0..) |s, i| ref_slices[i] = s;
    var d = Doc{};
    try d.add("/B0 gs /Top Do\n", .{});
    const img = try d.check("/ExtGState<</B0<</ca 0.5>>>>/XObject<</Top 18 0 R>>", "", &ref_slices);
    defer gpa.free(img);
    try std.testing.expectEqual(@as(usize, 200 * 200 * 3), img.len);
}

test "adversarial: imagen DeviceN con función Tipo 4 cara queda acotada por tint_budget" {
    // Función Tipo 4 (obj 5): 2 entradas -> 3 salidas, con 2.000 operaciones por píxel
    var prog: std.ArrayList(u8) = .empty;
    defer prog.deinit(gpa);
    try prog.appendSlice(gpa, "{ ");
    for (0..500) |_| try prog.appendSlice(gpa, "dup 0.5 mul add ");
    try prog.appendSlice(gpa, "0.5 }");
    const fn_obj = try std.fmt.allocPrint(
        gpa,
        "<</FunctionType 4/Domain[0 1 0 1]/Range[0 1 0 1 0 1]/Length {d}>>\nstream\n{s}\nendstream",
        .{ prog.items.len, prog.items },
    );
    defer gpa.free(fn_obj);
    // Imagen DeviceN 256x256 (obj 6): todos los píxeles distintos para forzar misses de caché
    const W = 256;
    const H = 256;
    const px = try gpa.alloc(u8, W * H * 2);
    defer gpa.free(px);
    for (0..H) |y| {
        for (0..W) |x| {
            px[(y * W + x) * 2] = @truncate(x);
            px[(y * W + x) * 2 + 1] = @truncate(y);
        }
    }
    const img_obj = try std.fmt.allocPrint(
        gpa,
        "<</Type/XObject/Subtype/Image/Width {d}/Height {d}/BitsPerComponent 8" ++
            "/ColorSpace[/DeviceN[/A/B]/DeviceRGB 5 0 R]/Length {d}>>\nstream\n{s}\nendstream",
        .{ W, H, px.len, px },
    );
    defer gpa.free(img_obj);
    var d = Doc{ .cached = true };
    try d.add("600 0 0 600 0 0 cm /Im Do\n", .{});
    const img = try d.check("/XObject<</Im 6 0 R>>", "", &.{ fn_obj, img_obj });
    defer gpa.free(img);
    try std.testing.expectEqual(@as(usize, 200 * 200 * 3), img.len);
}

test "adversarial: operadores y coordenadas extremas (J/j/Tr, re, cm+curvas, malla 1e20) no hacen panic en ReleaseSafe" {
    // Malla Tipo 4 (obj 5) con coordenadas hasta ±1e20
    const mesh =
        "<</ShadingType 4/ColorSpace/DeviceGray/BitsPerFlag 8/BitsPerCoordinate 8/BitsPerComponent 8" ++
        "/Decode[-1e20 1e20 -1e20 1e20 0 1]/Length 12>>\nstream\n" ++
        "\x00\x00\x00\xff\x00\xff\x00\xff\x00\x80\xff\xff" ++
        "\nendstream";
    var d = Doc{};
    // 1) J/j/Tr con floats fuera de i64 y desbordados a Inf
    try d.add("1e30 J 1e309 J -1e30 j 1e30 Tr 1e309 Tr\n", .{});
    // 2) Rectángulo alineado a ejes con coordenadas ±1e20
    try d.add("1 0 0 rg -1e20 0 2e20 600 re f\n", .{});
    // 3) Curva Bézier con coordenadas 1e300 (flattenCubicUser y cubicSegments)
    try d.add("1e300 0 m 1e300 1e300 -1e300 1e300 0 0 c S\n", .{});
    // 4) Matriz 1e200 * coordenadas 1e200 -> +Inf / NaN
    try d.add("q 1e200 0 0 1e200 0 0 cm 1e200 1e200 m 2e200 2e200 l 1e200 2e200 l B Q\n", .{});
    // 5) Malla con vértices ±1e20
    try d.add("/Sh sh\n", .{});
    const img = try d.check("/Shading<</Sh 5 0 R>>", "", &.{mesh});
    defer gpa.free(img);
    try std.testing.expectEqual(@as(usize, 200 * 200 * 3), img.len);
}

test "adversarial: rebuildXref deduplica y acota miles de /ObjStm falsos" {
    const docm = @import("doc.zig");
    var pdf: std.ArrayList(u8) = .empty;
    defer pdf.deinit(gpa);
    try pdf.appendSlice(gpa, "%PDF-1.7\n1 0 obj <</Type/Catalog/Pages 2 0 R>> endobj\n2 0 obj <</Type/Pages/Kids[3 0 R]/Count 1>> endobj\n3 0 obj <</Type/Page/Parent 2 0 R/MediaBox[0 0 100 100]>> endobj\n");
    for (0..5000) |_| {
        try pdf.appendSlice(gpa, "4 0 obj <</Type/ObjStm/N 1/First 0/Length 0>> stream\n\nendstream endobj\n");
    }
    try pdf.appendSlice(gpa, "trailer <</Root 1 0 R>>\n%%EOF\n");
    const doc = try docm.Doc.openMemory(gpa, pdf.items);
    defer doc.close();
    try std.testing.expectEqual(@as(usize, 1), doc.page_count);
}

test "adversarial: tiling pattern tras >MAX_Q_DEPTH q anidados no deja cvx colgando" {
    // 4110 q superan MAX_Q_DEPTH (4096): fillTilingDirect/drawTileCopies deben guardar y restaurar
    // c.gs incondicionalmente para que el puntero de pila `cst` en `c.gs.cvx` nunca escape.
    var d = Doc{};
    for (0..4110) |_| try d.add("q ", .{});
    try d.add("\n/Pattern cs /P scn 0 0 600 600 re f\n", .{});
    // Tras el patrón, pintar un rectángulo normal que lee c.gs.cvx (y cerrar con Q)
    try d.add("0 0 1 rg 200 200 200 200 re f\n", .{});
    for (0..10) |_| try d.add("Q ", .{});
    try d.add("\n", .{});
    const pat_body = "1 0 0 rg 0 0 50 50 re f";
    var pat_buf: [512]u8 = undefined;
    const pat = try std.fmt.bufPrint(
        &pat_buf,
        "<</Type/Pattern/PatternType 1/PaintType 1/TilingType 1/BBox[0 0 100 100]/XStep 100/YStep 100/Resources<<>>/Length {d}>>\nstream\n{s}\nendstream",
        .{ pat_body.len, pat_body },
    );
    const img = try d.check("/Pattern<</P 5 0 R>>", "", &.{pat});
    defer gpa.free(img);
    try expectRgb(img, 100, 100, .{ 0, 0, 255 });
}

test "adversarial: ppar con clip_pend y Tr 4 en el primer trozo no libera ni pisa la máscara" {
    // Recorte triangular (crea clip_pend que ppar materializa con rc=1) + texto en modo 4 Tr en el
    // primer trozo (que modifica/libera c.gs.clip en serie mientras otros hilos leen env2.clip_mask).
    var d = Doc{};
    try d.add("10 10 m 590 10 l 300 590 l h W n\n", .{});
    try d.add("BT /F1 180 Tf 4 Tr 120 120 Td (A) Tj ET\n", .{});
    try d.add("1 0 0 rg\n", .{});
    for (0..3000) |i| {
        const p = Pt.at(i);
        try d.add("{d:.2} {d:.2} 0.40 0.40 re f\n", .{ p.x, p.y });
    }
    const font = "<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>";
    const img = try d.check("/Font<</F1 5 0 R>>", "", &.{font});
    defer gpa.free(img);
    try std.testing.expectEqual(@as(usize, 200 * 200 * 3), img.len);
}

test "adversarial: ppar re f con operando nombre no pinta rectángulo fantasma" {
    // Plantilla repetida `100 100 /X 0.5 re f`: el ancho es un nombre, no número (serial lo toma como 0).
    // El atajo de runRecords debe comprobar `.kind == .num` y no hacer @bitCast del offset de bytes.
    var d = Doc{};
    try d.add("1 0 0 rg\n", .{});
    for (0..1200) |_| try d.add("100 100 /X 0.5 re f\n", .{});
    const img = try d.check("", "", &.{});
    defer gpa.free(img);
    try std.testing.expect(std.mem.allEqual(u8, img, 255));
}

test "contenido: operador s en segmentos diminutos coincide con serie" {
    var d = Doc{};
    try d.add("0 0 0 RG 0.5 w 1 J\n", .{});
    for (0..2500) |i| {
        const p = Pt.at(i);
        try d.add("{d:.2} {d:.2} m {d:.2} {d:.2} l s\n", .{ p.x, p.y, p.x + 0.4, p.y + 0.3 });
    }
    const img = try d.check("", "", &.{});
    defer gpa.free(img);
    try std.testing.expectEqual(@as(usize, 200 * 200 * 3), img.len);
}

test "adversarial: cadena de 15 Forms con 10 alias cada uno dentro de un grupo grande no cuelga resMayHaveBlend" {
    // 15 niveles (objs 5..19), cada nivel k tiene 10 nombres /A0../A9 apuntando al nivel k-1 (10^14 caminos).
    // El grupo raíz (obj 20) lleva /Filter/FlateDecode con stream comprimido > STREAM_MIN_RAW? No hace falta
    // 2 MB: un stream descomprimido con Flate que se llame desde un Form con /Group y /Filter/FlateDecode
    // o directamente stream_big (> 2 MB de ceros comprimidos? Mejor: un stream de 2.1 MB sin comprimir? No,
    // isStreamable pide FlateDecode >= 2 MB; usamos un payload con Flate de 2.1 MB de espacios? Aún más simple:
    // probamos el Form raíz con un stream Flate de ceros/espacios si supera CONTENT_MEM_CAP o llamamos directamente
    // a resMayHaveBlend a través de un Form grande en streaming).
    // Comprimir ~2.1 MB de espacios o usar un stream sin comprimir? En interp.zig isStreamable requiere
    // FlateDecode con raw.len >= 2 MiB; en cambio un stream Flate de ~4 KB que descomprime a > CONTENT_MEM_CAP
    // (o una cadena de 15 niveles dentro de un grupo con /Filter/FlateDecode vacío? No, usamos deflate stored
    // o simplemente 256 KB? Wait: CONTENT_MEM_CAP es 256 MiB, y zlib de 256 MiB de espacios ocupa ~260 KB!).
    var objs: [16][]u8 = undefined;
    var n_init: usize = 0;
    defer for (objs[0..n_init]) |s| gpa.free(s);
    objs[0] = try gpa.dupe(u8, "<</Type/XObject/Subtype/Form/BBox[0 0 100 100]/Resources<<>>/Length 0>>\nstream\n\nendstream");
    n_init = 1;
    for (1..15) |k| {
        const child = 5 + k - 1;
        var xos: std.ArrayList(u8) = .empty;
        defer xos.deinit(gpa);
        for (0..10) |a| try xos.print(gpa, "/A{d} {d} 0 R", .{ a, child });
        objs[k] = try std.fmt.allocPrint(
            gpa,
            "<</Type/XObject/Subtype/Form/BBox[0 0 100 100]/Resources<</XObject<<{s}>>>>/Length 0>>\nstream\n\nendstream",
            .{xos.items},
        );
        n_init = k + 1;
    }
    // obj 20: grupo de transparencia grande con /Filter/FlateDecode que falla/excede o tiene raw >= 2 MiB
    // (un bloque sin comprimir/ruido en Flate de 2 MiB + 16 bytes activa isStreamable -> resMayHaveBlend al instante)
    var raw_big = try gpa.alloc(u8, (2 << 20) + 16);
    defer gpa.free(raw_big);
    @memset(raw_big, 0);
    // Cabecera zlib mínima (inválida tras 2 bytes -> runStreamedMin acaba al instante tras pasar resMayHaveBlend!)
    raw_big[0] = 0x78;
    raw_big[1] = 0x01;
    var xos_top: std.ArrayList(u8) = .empty;
    defer xos_top.deinit(gpa);
    for (0..10) |a| try xos_top.print(gpa, "/A{d} 19 0 R", .{a});
    const hdr = try std.fmt.allocPrint(
        gpa,
        "<</Type/XObject/Subtype/Form/BBox[0 0 600 600]/Group<</S/Transparency/I false>>/Resources<</XObject<<{s}>>>>/Filter/FlateDecode/Length {d}>>\nstream\n",
        .{ xos_top.items, raw_big.len },
    );
    defer gpa.free(hdr);
    const tail = "\nendstream";
    var top_obj = try gpa.alloc(u8, hdr.len + raw_big.len + tail.len);
    @memcpy(top_obj[0..hdr.len], hdr);
    @memcpy(top_obj[hdr.len .. hdr.len + raw_big.len], raw_big);
    @memcpy(top_obj[hdr.len + raw_big.len ..], tail);
    objs[15] = top_obj;
    n_init = 16;
    var ref_slices: [16][]const u8 = undefined;
    for (objs, 0..) |s, i| ref_slices[i] = s;
    var d = Doc{};
    try d.add("/Top Do\n", .{});
    const img = try d.check("/XObject<</Top 20 0 R>>", "", &ref_slices);
    defer gpa.free(img);
    try std.testing.expectEqual(@as(usize, 200 * 200 * 3), img.len);
}

test "contenido: 500 líneas de 0,2 px cruzadas con otras 500 salen en gris y no en negro" {
    // 600 pt a 200 px (escala 1/3): 0.6 pt = 0.2 px de grosor.
    // 500 líneas horizontales + 500 verticales repartidas en 600 pt (paso 1.2 pt = 0.4 px):
    // cada dirección cubre el 50 %; la unión exacta es 75 % (gris ~64), no negro (0).
    var d = Doc{};
    try d.add("0 0 0 RG 0.6 w\n", .{});
    for (0..500) |i| {
        const c = (@as(f64, @floatFromInt(i)) + 0.5) * 1.2;
        try d.add("0 {d:.2} m 600 {d:.2} l\n", .{ c, c });
    }
    for (0..500) |i| {
        const c = (@as(f64, @floatFromInt(i)) + 0.5) * 1.2;
        try d.add("{d:.2} 0 m {d:.2} 600 l\n", .{ c, c });
    }
    try d.add("S\n", .{});
    const img = try d.check("", "", &.{});
    defer gpa.free(img);
    var sum: usize = 0;
    var cnt: usize = 0;
    for (40..160) |y| {
        for (40..160) |x| {
            sum += img[(y * 200 + x) * 3];
            cnt += 1;
        }
    }
    const avg = sum / cnt;
    try std.testing.expect(avg >= 55 and avg <= 90);
}

test "contenido: guiones de 0,4 px con >420000 segmentos seguidos salen en negro y no en gris" {
    // 600 pt a 200 px (escala 1/3): 1.2 pt = 0.4 px. Patrón [1.2 1.2] 0 d (periodo 0.8 px < 1 px).
    // 850 filas × 500 segmentos de longitud 1.2 pt = 425.000 segmentos (total_len > 200_000 * period),
    // cada uno más corto o igual al primer guion: deben salir en negro (<= 15), no en gris (~128).
    var d = Doc{};
    try d.add("0 0 0 RG 3 w [1.2 1.2] 0 d\n", .{});
    for (0..850) |row| {
        const y = 5.0 + @as(f64, @floatFromInt(row)) * 0.7;
        for (0..500) |col| {
            const x = @as(f64, @floatFromInt(col)) * 1.2;
            try d.add("{d:.1} {d:.1} m {d:.1} {d:.1} l\n", .{ x, y, x + 1.2, y });
        }
    }
    try d.add("S\n", .{});
    const img = try d.check("", "", &.{});
    defer gpa.free(img);
    try std.testing.expect(img[(100 * 200 + 100) * 3] <= 15);
}

test "contenido: B con /ca 0.5 y /CA 0.5 en path > 32768 puntos mezcla el solape como un objeto" {
    // Polígono cerrado [100,100]..[500,500] con 34.000 vértices (> bigpath.SPILL_PTS = 32768).
    // Relleno rojo y trazo azul ancho (60 pt = 20 px), ambos al 50 %: en el borde donde se pisan
    // solo debe verse el azul al 50 % sobre blanco (128, 128, 255), sin rojo por debajo.
    var d = Doc{};
    try d.add("/G gs 1 0 0 rg 0 0 1 RG 60 w\n", .{});
    const N = 8500;
    try d.add("100 100 m\n", .{});
    for (1..N + 1) |i| try d.add("{d:.3} 100 l\n", .{100.0 + 400.0 * @as(f64, @floatFromInt(i)) / N});
    for (1..N + 1) |i| try d.add("500 {d:.3} l\n", .{100.0 + 400.0 * @as(f64, @floatFromInt(i)) / N});
    for (1..N + 1) |i| try d.add("{d:.3} 500 l\n", .{500.0 - 400.0 * @as(f64, @floatFromInt(i)) / N});
    for (1..N) |i| try d.add("100 {d:.3} l\n", .{500.0 - 400.0 * @as(f64, @floatFromInt(i)) / N});
    try d.add("h B\n", .{});
    const img = try d.check("/ExtGState<</G<</ca 0.5/CA 0.5>>>>", "", &.{});
    defer gpa.free(img);
    // Interior (solo relleno rojo al 50 % sobre blanco): (255, 128, 128)
    try expectRgb(img, 100, 100, .{ 255, 128, 128 });
    // Borde izquierdo (x = 100 pt -> px 33, y = 300 pt -> px 100): solape trazo azul sobre relleno
    // rojo con knockout -> (128, 128, 255) (sin knockout daría ~(191, 64, 191))
    try expectRgb(img, 33, 100, .{ 128, 128, 255 });
}

test "contenido: mosaico con BBox mayor que XStep lejos del origen no pierde franjas" {
    // Celda desplazada [1000 0 1120 30] (anchura 120 = 4*XStep), con una franja roja al final
    // [1105 0 15 30]: a 200/600 px/pt, XStep = 10 px y la franja mide 5 px de cada 10.
    const pat_s = "1 0 0 rg 1105 0 15 30 re f";
    const pat = std.fmt.comptimePrint(
        "<</Type/Pattern/PatternType 1/PaintType 1/TilingType 1/BBox[1000 0 1120 30]/XStep 30/YStep 30/Resources<<>>/Length {d}>>\nstream\n{s}\nendstream",
        .{ pat_s.len, pat_s },
    );
    var d = Doc{};
    try d.add("/Pattern cs /P1 scn 0 0 600 600 re f\n", .{});
    const img = try d.check("/Pattern<</P1 5 0 R>>", "", &.{pat});
    defer gpa.free(img);
    // Aproximadamente la mitad de los píxeles de la fila central deben ser rojos
    var red_px: usize = 0;
    for (20..180) |x| {
        const off = (100 * 200 + x) * 3;
        if (img[off] > 200 and img[off + 1] < 50 and img[off + 2] < 50) red_px += 1;
    }
    try std.testing.expect(red_px >= 60 and red_px <= 100);
}

test "contenido: streaming de [/ASCIIHexDecode /FlateDecode] en Form supera CONTENT_MEM_CAP" {
    // Genera un flujo DEFLATE (Huffman fijo) que descomprime a ~260 MiB de espacios +
    // "1 0 0 rg 0 0 600 600 re f", lo codifica en ASCIIHex y lo mete en un Form XObject.
    // Sin streaming de ASCIIHex+Flate, getContentOrStream truncaría a 256 MiB y la página saldría blanca.
    const BitW = struct {
        out: *std.ArrayList(u8),
        alloc: std.mem.Allocator,
        acc: u64 = 0,
        nb: u6 = 0,
        fn put(w: *@This(), val: u32, bits: u6) !void {
            w.acc |= @as(u64, val) << w.nb;
            w.nb += bits;
            while (w.nb >= 8) {
                try w.out.append(w.alloc, @truncate(w.acc));
                w.acc >>= 8;
                w.nb -= 8;
            }
        }
        fn putRev(w: *@This(), code: u32, bits: u6) !void {
            var rev: u32 = 0;
            var k: u6 = 0;
            while (k < bits) : (k += 1) rev = (rev << 1) | ((code >> @intCast(k)) & 1);
            try w.put(rev, bits);
        }
        fn lit(w: *@This(), b: u8) !void {
            // Huffman fijo (RFC 1951 §3.2.6): 0..143 -> 00110000 + b (8 bits, MSB primero)
            try w.putRev(@as(u32, 0x30) + b, 8);
        }
        fn flush(w: *@This()) !void {
            if (w.nb > 0) try w.out.append(w.alloc, @truncate(w.acc));
        }
    };
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(gpa);
    try z.appendSlice(gpa, &.{ 0x78, 0x01 }); // cabecera zlib
    var bw = BitW{ .out = &z, .alloc = gpa };
    try bw.put(1, 1); // BFINAL = 1
    try bw.put(1, 2); // BTYPE = 01 (Huffman fijo)
    try bw.lit(' ');
    // 1.060.000 copias de longitud 258 a distancia 1 = 273.480.000 bytes (~260,8 MiB > 256 MiB)
    // Símbolo 285 (len=258): código fijo 0b11000101 (8 bits); distancia 1 (sym 0): 00000 (5 bits)
    for (0..1_060_000) |_| {
        try bw.putRev(0xC5, 8);
        try bw.put(0, 5);
    }
    const tail = "1 0 0 rg 0 0 600 600 re f\n";
    for (tail) |ch| try bw.lit(ch);
    try bw.putRev(0, 7); // fin de bloque (símbolo 256: 0000000)
    try bw.flush();
    try z.appendSlice(gpa, &.{ 0, 0, 0, 0 }); // adler32 (ignorado por el inflador)

    const hex_chars = "0123456789ABCDEF";
    var hex = try gpa.alloc(u8, z.items.len * 2 + 1);
    defer gpa.free(hex);
    for (z.items, 0..) |b, i| {
        hex[i * 2] = hex_chars[b >> 4];
        hex[i * 2 + 1] = hex_chars[b & 0xF];
    }
    hex[z.items.len * 2] = '>';

    const form = try std.fmt.allocPrint(
        gpa,
        "<</Type/XObject/Subtype/Form/BBox[0 0 600 600]/Filter[/ASCIIHexDecode/FlateDecode]/Length {d}>>\nstream\n{s}\nendstream",
        .{ hex.len, hex },
    );
    defer gpa.free(form);

    var d = Doc{};
    try d.add("/F1 Do\n", .{});
    const img = try d.check("/XObject<</F1 5 0 R>>", "", &.{form});
    defer gpa.free(img);
    try expectRgb(img, 100, 100, .{ 255, 0, 0 });
}

test "adversarial: Shading tipo 5 con 50k filas solapadas a pagina completa termina rapido y gana el ultimo" {
    // 50.000 filas (vpr=2, bpcoord=1, bpcomp=1 -> 10 bits/fila -> 62.500 bytes):
    // filas 0..49997 rojas (1,0,0), filas 49998..49999 azules (0,0,1) cubriendo todo [0..600]x[0..600].
    const nrows: usize = 50_000;
    const nbits = nrows * 10;
    const raw = try gpa.alloc(u8, (nbits + 7) / 8);
    defer gpa.free(raw);
    @memset(raw, 0);
    const setBit = struct {
        fn f(buf: []u8, pos: usize) void {
            buf[pos / 8] |= (@as(u8, 1) << @intCast(7 - (pos % 8)));
        }
    }.f;
    for (0..nrows) |row| {
        const ybit: u1 = @intCast(row & 1);
        const blue = row >= nrows - 2;
        const base = row * 10;
        // vértice 0: (x=0, y=ybit, color)
        if (ybit == 1) setBit(raw, base + 1);
        if (blue) setBit(raw, base + 4) else setBit(raw, base + 2);
        // vértice 1: (x=1, y=ybit, color)
        setBit(raw, base + 5);
        if (ybit == 1) setBit(raw, base + 6);
        if (blue) setBit(raw, base + 9) else setBit(raw, base + 7);
    }
    const sh_obj = try std.fmt.allocPrint(
        gpa,
        "<</ShadingType 5/ColorSpace/DeviceRGB/BitsPerCoordinate 1/BitsPerComponent 1/VerticesPerRow 2/Decode[0 600 0 600 0 1 0 1 0 1]/Length {d}>>\nstream\n{s}\nendstream",
        .{ raw.len, raw },
    );
    defer gpa.free(sh_obj);

    var d = Doc{};
    try d.add("/Sh1 sh\n", .{});
    const img = try d.check("/Shading<</Sh1 5 0 R>>", "", &.{sh_obj});
    defer gpa.free(img);
    // El último par de filas (azul) cubre toda la página y debe ganar sobre las 49.998 anteriores (rojas).
    try expectRgb(img, 100, 100, .{ 0, 0, 255 });
}

test "adversarial: cadena 4x RunLengthDecode en stream corta por tope sin explotar en RAM" {
    const docm = @import("doc.zig");
    // 2048 pares (0x81, 0x81): cada etapa RunLengthDecode expande x64 (2K -> 128K -> 8M -> 512M > tope)
    var rle: [4096]u8 = undefined;
    @memset(&rle, 0x81);
    const pdf = try std.fmt.allocPrint(
        gpa,
        "%PDF-1.7\n" ++
            "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n" ++
            "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n" ++
            "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >> endobj\n" ++
            "4 0 obj << /Filter [/RunLengthDecode /RunLengthDecode /RunLengthDecode /RunLengthDecode] /Length {d} >>\nstream\n{s}\nendstream\nendobj\n" ++
            "%%EOF\n",
        .{ rle.len, &rle },
    );
    defer gpa.free(pdf);
    const doc = try docm.Doc.openMemory(gpa, pdf);
    defer doc.close();
    const s4 = doc.resolve(.{ .ref = .{ .num = 4 } }).stream;
    try std.testing.expectError(error.BadData, doc.decodeStreamRaw(s4, gpa, 1 << 20));
}

test "adversarial: Shading tipo 6 (Coons) plano y curvo pintan con precision y memoria acotada" {
    // 1 parche plano rojo->azul en [0..600]x[0..600]: 12 puntos (u16) + 4 colores (u8) + 1 flag = 61 bytes
    var raw: [61]u8 = undefined;
    raw[0] = 0; // flag 0
    const pts = [12][2]u16{
        .{ 0, 0 },     .{ 0, 21845 }, .{ 0, 43690 }, .{ 0, 65535 },
        .{ 21845, 65535 }, .{ 43690, 65535 }, .{ 65535, 65535 }, .{ 65535, 43690 },
        .{ 65535, 21845 }, .{ 65535, 0 }, .{ 43690, 0 }, .{ 21845, 0 },
    };
    var o: usize = 1;
    for (pts) |pt| {
        std.mem.writeInt(u16, raw[o..][0..2], pt[0], .big);
        std.mem.writeInt(u16, raw[o + 2 ..][0..2], pt[1], .big);
        o += 4;
    }
    // colores: c0=(1,0,0), c1=(1,0,0), c2=(0,0,1), c3=(0,0,1)
    const cols = [4][3]u8{ .{ 255, 0, 0 }, .{ 255, 0, 0 }, .{ 0, 0, 255 }, .{ 0, 0, 255 } };
    for (cols) |c| {
        raw[o..][0..3].* = c;
        o += 3;
    }
    const sh_obj = try std.fmt.allocPrint(
        gpa,
        "<</ShadingType 6/ColorSpace/DeviceRGB/BitsPerCoordinate 16/BitsPerComponent 8/BitsPerFlag 8/Decode[0 600 0 600 0 1 0 1 0 1]/Length {d}>>\nstream\n{s}\nendstream",
        .{ raw.len, &raw },
    );
    defer gpa.free(sh_obj);

    var d = Doc{};
    try d.add("/Sh1 sh\n", .{});
    const img = try d.check("/Shading<</Sh1 5 0 R>>", "", &.{sh_obj});
    defer gpa.free(img);
    // Izquierda rojo, centro morado (~127,0,128), derecha azul (imagen 200x200)
    try expectRgb(img, 10, 100, .{ 242, 0, 13 });
    try expectRgb(img, 100, 100, .{ 127, 0, 128 });
    try expectRgb(img, 190, 100, .{ 12, 0, 243 });
}

test "adversarial: compositeTexture con CTM anisotrópica extrema no hace panic" {
    // Form XObject dibujado 2 veces para activar la caché de textura y compositeTexture,
    // con escala X ~ 1e-12 que produce map.a ~ 1e12 (antes hacía panic en @intFromFloat).
    const form = "<</Type/XObject/Subtype/Form/BBox[0 0 100 100]/Resources<<>>/Length 27>>\nstream\n1 0 0 rg 0 0 100 100 re f\nendstream";
    var d = Doc{};
    try d.add("q 100 0 0 100 0 0 cm /F1 Do Q\nq 1e-12 0 0 1 100 100 cm /F1 Do Q\n", .{});
    const img = try d.check("/XObject<</F1 5 0 R>>", "", &.{form});
    defer gpa.free(img);
    try std.testing.expectEqual(@as(usize, 200 * 200 * 3), img.len);
}

test "adversarial: stampTilingFast con traslación Y enorme (1e19) no desborda i64" {
    // Patrón de mosaico coloreado con Matrix [1 0 0 1 0 1e19]: antes @as(i64, @intFromFloat(fy0))
    // hacía panic en ReleaseSafe tanto en DirectJob como en Sh.row.
    const pat = "<</Type/Pattern/PatternType 1/PaintType 1/TilingType 1/BBox[0 0 30 30]/XStep 30/YStep 30/Matrix[1 0 0 1 0 1e19]/Resources<<>>/Length 27>>\nstream\n0 1 0 rg 0 0 30 30 re f\nendstream";
    var d1 = Doc{};
    try d1.add("/Pattern cs /P1 scn 0 0 600 600 re f\n", .{});
    const img1 = try d1.check("/Pattern<</P1 5 0 R>>", "", &.{pat});
    defer gpa.free(img1);
    try expectRgb(img1, 100, 100, .{ 0, 255, 0 });

    // También en camino no-directo (con transparencia ca=0.5 para entrar en Sh.row)
    var d2 = Doc{};
    try d2.add("/A gs /Pattern cs /P1 scn 0 0 600 600 re f\n", .{});
    const img2 = try d2.check("/ExtGState<</A<</ca 0.5>>>>/Pattern<</P1 5 0 R>>", "", &.{pat});
    defer gpa.free(img2);
    try expectRgb(img2, 100, 100, .{ 128, 255, 128 });
}

test "adversarial: guiones subpíxel tras close (h) + línea larga no evaden avg_ok" {
    var d = Doc{};
    try d.add("0 0 0 RG 2 w [0.002 0.002] 0 d 0 0 m 0.001 0 l h 10000 0 l S\n", .{});
    var t = try std.time.Timer.start();
    const img = try d.check("", "", &.{});
    defer gpa.free(img);
    try std.testing.expect(t.read() < 2 * std.time.ns_per_s);
}

test "adversarial: Shading tipo 6 plano con torsión bilineal de color interpola suave" {
    var raw: [61]u8 = undefined;
    raw[0] = 0;
    const pts = [12][2]u16{
        .{ 0, 0 },         .{ 0, 21845 },     .{ 0, 43690 },     .{ 0, 65535 },
        .{ 21845, 65535 }, .{ 43690, 65535 }, .{ 65535, 65535 }, .{ 65535, 43690 },
        .{ 65535, 21845 }, .{ 65535, 0 },     .{ 43690, 0 },     .{ 21845, 0 },
    };
    var o: usize = 1;
    for (pts) |pt| {
        std.mem.writeInt(u16, raw[o..][0..2], pt[0], .big);
        std.mem.writeInt(u16, raw[o + 2 ..][0..2], pt[1], .big);
        o += 4;
    }
    // 4 esquinas no afines: rojo, verde, azul, amarillo -> centro bilineal = (128, 128, 64)
    const cols = [4][3]u8{ .{ 255, 0, 0 }, .{ 0, 255, 0 }, .{ 0, 0, 255 }, .{ 255, 255, 0 } };
    for (cols) |c| {
        raw[o..][0..3].* = c;
        o += 3;
    }
    const sh_obj = try std.fmt.allocPrint(
        gpa,
        "<</ShadingType 6/ColorSpace/DeviceRGB/BitsPerCoordinate 16/BitsPerComponent 8/BitsPerFlag 8/Decode[0 600 0 600 0 1 0 1 0 1]/Length {d}>>\nstream\n{s}\nendstream",
        .{ raw.len, &raw },
    );
    defer gpa.free(sh_obj);

    var d = Doc{};
    try d.add("/Sh1 sh\n", .{});
    const img = try d.check("/Shading<</Sh1 5 0 R>>", "", &.{sh_obj});
    defer gpa.free(img);
    try expectRgb(img, 100, 100, .{ 128, 128, 64 });
}

test "adversarial: puntos alternando grosor no disparan beginSplatHi por cada punto" {
    // 1) Alternar puntos < 1 px (dotSplat) y > 1 px (flushSplats) muchas veces: debe ir rápido
    var d1 = Doc{};
    try d1.add("1 J 0 0 0 RG\n", .{});
    for (0..5000) |k| {
        const x = 50.0 + @as(f64, @floatFromInt(k % 100)) * 5.0;
        const y = 50.0 + @as(f64, @floatFromInt(k / 100)) * 10.0;
        const w: f64 = if (k % 2 == 0) 1.5 else 6.0; // a 200/600: 0.5 px (dotSplat) vs 2.0 px (flushSplats)
        try d1.add("{d:.1} w {d:.1} {d:.1} m {d:.1} {d:.1} l S\n", .{ w, x, y, x, y });
    }
    var t = try std.time.Timer.start();
    const img1 = try d1.check("", "", &.{});
    defer gpa.free(img1);
    try std.testing.expect(t.read() < 2 * std.time.ns_per_s);

    // 2) Lote pequeño (< 64) de puntos diminutos acumulados en el mismo píxel (compositeSmallHi):
    // 40 puntos rojos de diámetro 0.24 px (área ~ 0.045 px²) antes de un flush -> deben oscurecer claramente
    var d2 = Doc{};
    try d2.add("1 J 0.72 w 0.8 0 0 RG\n", .{}); // 0.72 * 200/600 = 0.24 px
    for (0..40) |_| try d2.add("301.5 301.5 m 301.5 301.5 l S\n", .{});
    try d2.add("6 w 10 10 m 20 10 l S\n", .{}); // fuerza flushSplats con qlen == 40
    const img2 = try d2.check("", "", &.{});
    defer gpa.free(img2);
    // píxel (100, 99) recibe 40 puntos rojos -> canal verde/azul baja claramente de 255 (< 120)
    try std.testing.expect(img2[(99 * 200 + 100) * 3 + 1] < 120);
}

test "adversarial: pageBlends con DAG exponencial de 16 fuentes Type3 x 10 termina al instante" {
    const docm = @import("doc.zig");
    const render = @import("render/render.zig");
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const w = buf.writer(gpa);
    try w.writeAll("%PDF-1.7\n");
    try w.writeAll("1 0 obj <</Type/Catalog/Pages 2 0 R>> endobj\n");
    try w.writeAll("2 0 obj <</Type/Pages/Kids[3 0 R]/Count 1>> endobj\n");
    try w.writeAll("3 0 obj <</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]/Resources<</Font<</F0 10 0 R>>>>/Contents 4 0 R>> endobj\n");
    try w.writeAll("4 0 obj <</Length 24>>\nstream\n0 1 0 rg 0 0 200 200 re f\nendstream\nendobj\n");
    // 16 fuentes Type3 en cadena: cada nivel i apunta 10 veces al nivel i+1 (10^15 caminos sin memoizar)
    for (0..16) |lvl| {
        const obj_num = 10 + lvl;
        try w.print("{d} 0 obj <</Type/Font/Subtype/Type3/FontBBox[0 0 100 100]/FontMatrix[0.01 0 0 0.01 0 0]/CharProcs<<>>/FirstChar 0/LastChar 0/Widths[500]", .{obj_num});
        if (lvl + 1 < 16) {
            try w.writeAll("/Resources<</Font<<");
            for (0..10) |k| try w.print("/T{d} {d} 0 R", .{ k, obj_num + 1 });
            try w.writeAll(">>>>");
        }
        try w.writeAll(">> endobj\n");
    }
    try w.writeAll("%%EOF\n");

    const doc = try docm.Doc.openMemory(gpa, buf.items);
    defer doc.close();
    var r = render.Renderer.init(gpa, doc);
    defer r.deinit();
    var timer = try std.time.Timer.start();
    var pix = try r.renderPage(try doc.getPage(0), 200, 200);
    defer pix.deinit(gpa);
    try std.testing.expect(timer.read() < 2 * std.time.ns_per_s);
    // La página pintó verde sin colgarse
    try std.testing.expectEqual(@as(u8, 0), pix.data[(100 * 200 + 100) * 4 + 0]);
    try std.testing.expectEqual(@as(u8, 255), pix.data[(100 * 200 + 100) * 4 + 1]);
}

test "adversarial: dos fuentes directas alternadas en Tf se cachean y no fugan" {
    const docm = @import("doc.zig");
    const render = @import("render/render.zig");
    var cont: std.ArrayList(u8) = .empty;
    defer cont.deinit(gpa);
    const cw = cont.writer(gpa);
    try cw.writeAll("BT ");
    for (0..4000) |i| {
        try cw.print("/F{d} 12 Tf ", .{(i & 1) + 1});
    }
    try cw.writeAll("ET 0 0 1 rg 0 0 200 200 re f\n");

    const pdf = try std.fmt.allocPrint(
        gpa,
        "%PDF-1.7\n" ++
            "1 0 obj <</Type/Catalog/Pages 2 0 R>> endobj\n" ++
            "2 0 obj <</Type/Pages/Kids[3 0 R]/Count 1>> endobj\n" ++
            "3 0 obj <</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]/Resources<</Font<<" ++
            "/F1 <</Type/Font/Subtype/Type1/BaseFont/Helvetica>> " ++
            "/F2 <</Type/Font/Subtype/Type1/BaseFont/Times-Roman>>" ++
            ">>>>/Contents 4 0 R>> endobj\n" ++
            "4 0 obj <</Length {d}>>\nstream\n{s}\nendstream\nendobj\n" ++
            "%%EOF\n",
        .{ cont.items.len, cont.items },
    );
    defer gpa.free(pdf);

    const doc = try docm.Doc.openMemory(gpa, pdf);
    defer doc.close();
    var r = render.Renderer.init(gpa, doc);
    defer r.deinit();
    var pix = try r.renderPage(try doc.getPage(0), 200, 200);
    defer pix.deinit(gpa);
    // Solo se debieron cargar 2 fuentes directas, no 4000
    try std.testing.expectEqual(@as(usize, 2), r.fonts_direct.items.len);
    try std.testing.expectEqual(@as(u8, 255), pix.data[(100 * 200 + 100) * 4 + 2]);
}

test "adversarial: imagen en linea BI sin EI y 5000 anotaciones terminan rapido" {
    const docm = @import("doc.zig");
    const render = @import("render/render.zig");
    var cont: std.ArrayList(u8) = .empty;
    defer cont.deinit(gpa);
    try cont.appendSlice(gpa, "1 0 0 rg 0 0 200 200 re f\n");
    for (0..2000) |_| try cont.appendSlice(gpa, "BI /W 1 /H 1 /BPC 8 /CS /G /F /A85 ID 0000 ");

    var annots: std.ArrayList(u8) = .empty;
    defer annots.deinit(gpa);
    for (0..5000) |_| try annots.appendSlice(gpa, "5 0 R ");

    const pdf = try std.fmt.allocPrint(
        gpa,
        "%PDF-1.7\n" ++
            "1 0 obj <</Type/Catalog/Pages 2 0 R>> endobj\n" ++
            "2 0 obj <</Type/Pages/Kids[3 0 R]/Count 1>> endobj\n" ++
            "3 0 obj <</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]/Contents 4 0 R/Annots[{s}]>> endobj\n" ++
            "4 0 obj <</Length {d}>>\nstream\n{s}\nendstream\nendobj\n" ++
            "5 0 obj <</Type/Annot/Subtype/Stamp/Rect[0 0 10 10]/AP<</N 6 0 R>>>> endobj\n" ++
            "6 0 obj <</Type/XObject/Subtype/Form/BBox[0 0 10 10]/Length 0>>\nstream\n\nendstream\nendobj\n" ++
            "%%EOF\n",
        .{ annots.items, cont.items.len, cont.items },
    );
    defer gpa.free(pdf);

    const doc = try docm.Doc.openMemory(gpa, pdf);
    defer doc.close();
    var r = render.Renderer.init(gpa, doc);
    defer r.deinit();
    var timer = try std.time.Timer.start();
    var pix = try r.renderPage(try doc.getPage(0), 200, 200);
    defer pix.deinit(gpa);
    try std.testing.expect(timer.read() < 2 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u8, 255), pix.data[(100 * 200 + 100) * 4 + 0]);
}

test "adversarial: gs_lista_larga cachea /D en ExtGState sin duplicar en arena" {
    const docm = @import("doc.zig");
    const render = @import("render/render.zig");
    var dash_arr: std.ArrayList(u8) = .empty;
    defer dash_arr.deinit(gpa);
    try dash_arr.append(gpa, '[');
    for (0..10_000) |_| try dash_arr.appendSlice(gpa, "1 ");
    try dash_arr.append(gpa, ']');

    var cont: std.ArrayList(u8) = .empty;
    defer cont.deinit(gpa);
    for (0..2000) |_| try cont.appendSlice(gpa, "/G gs ");
    try cont.appendSlice(gpa, "0 1 0 rg 0 0 200 200 re f\n");

    const pdf = try std.fmt.allocPrint(
        gpa,
        "%PDF-1.7\n" ++
            "1 0 obj <</Type/Catalog/Pages 2 0 R>> endobj\n" ++
            "2 0 obj <</Type/Pages/Kids[3 0 R]/Count 1>> endobj\n" ++
            "3 0 obj <</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]/Resources<</ExtGState<</G<</D[5 0 R 0]>>>>>>/Contents 4 0 R>> endobj\n" ++
            "4 0 obj <</Length {d}>>\nstream\n{s}\nendstream\nendobj\n" ++
            "5 0 obj {s} endobj\n" ++
            "%%EOF\n",
        .{ cont.items.len, cont.items, dash_arr.items },
    );
    defer gpa.free(pdf);

    const doc = try docm.Doc.openMemory(gpa, pdf);
    defer doc.close();
    var r = render.Renderer.init(gpa, doc);
    defer r.deinit();
    var timer = try std.time.Timer.start();
    var pix = try r.renderPage(try doc.getPage(0), 200, 200);
    defer pix.deinit(gpa);
    try std.testing.expect(timer.read() < 2 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 1), r.dash_cache.count());
    try std.testing.expectEqual(@as(u8, 255), pix.data[(100 * 200 + 100) * 4 + 1]);
}
