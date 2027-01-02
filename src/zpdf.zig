//! zpdf: motor PDF en Zig, sin dependencias.
pub const syntax = @import("syntax.zig");
pub const inflate = @import("inflate.zig");
pub const pinflate = @import("pinflate.zig");
pub const filters = @import("filters.zig");
pub const doc = @import("doc.zig");
pub const crypt = @import("crypt.zig");
pub const platform = @import("platform.zig");
pub const parallel = @import("parallel.zig");
pub const heap = @import("heap.zig");
pub const textx = @import("textx.zig");

pub const Doc = doc.Doc;
pub const version = "0.2.12";

test {
    _ = syntax;
    _ = inflate;
    _ = pinflate;
    _ = @import("symflate.zig");
    _ = filters;
}
pub const geom = @import("render/geom.zig");
pub const raster = @import("render/raster.zig");
pub const canvas = @import("render/canvas.zig");
pub const ps = @import("render/ps.zig");
pub const psc = @import("render/psc.zig");
pub const jit = @import("render/jit.zig");
pub const function = @import("render/function.zig");
pub const render = @import("render/render.zig");
pub const recorte = @import("render/recorte.zig");
test {
    _ = geom;
    _ = raster;
    _ = canvas;
    _ = ps;
    _ = psc;
    _ = jit;
    _ = function;
    _ = render;
    _ = recorte;
    _ = @import("render/predefined_cmap.zig");
}
