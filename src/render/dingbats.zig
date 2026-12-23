//! Dibujos propios para ZapfDingbats sin incrustar (la única de las 14 estándar que no tiene
//! equivalente en todos los sistemas). Son contornos sencillos hechos a mano para este motor con
//! figuras geométricas; no salen de ninguna fuente. Los códigos, nombres y avances son los de la
//! codificación propia de ZapfDingbats (ISO 32000, anexo D).
//!
//! Cada dibujo es un texto con órdenes y números, en milésimas de em y con el origen en el
//! centro de la caja (ancho/2, 346). En mayúscula pinta y en minúscula agujerea:
//!   D cx cy r        disco                    E cx cy rx ry    elipse
//!   O cx cy r g      anillo de grosor g       K h v t          cruz de brazos h, v y semigrosor t
//!   P x y ...        polígono                 S cx cy n R r a  estrella de n puntas desde el ángulo a
//!   M/L/C/Z          contorno con curvas      T g x y ...      línea de grosor g (uniones redondas)
//!   N n              cifra (1 a 10)           G cod a b c d e f  otro dibujo, transformado
//!   A grados         gira lo que sigue        R n cx cy ... ;  repite n veces alrededor de (cx, cy)
//! Los contornos se orientan solos, así que las figuras se unen al solaparse (regla nonzero);
//! un agujero ha de caer donde solo haya una capa.
const std = @import("std");
const geom = @import("geom.zig");
const Path = geom.Path;
const Matrix = geom.Matrix;
const Allocator = std.mem.Allocator;

const Glyph = struct { code: u8, name: []const u8, w: u16, s: []const u8 };

const estrella = "S 0 -38 5 392 150 90 ";
const petalo = "M 0 0 C -15 120 -78 200 -78 285 C -78 332 -45 359 0 359 C 45 359 78 332 78 285 C 78 200 15 120 0 0 Z ";
const gota = "M 0 100 C -15 200 -70 230 -70 295 C -70 335 -40 359 0 359 C 40 359 70 335 70 295 C 70 230 15 200 0 100 Z ";
const aro = "O 0 0 359 32 ";
const disco = "D 0 0 359 ";

const glyphs = [_]Glyph{
    .{ .code = 0x20, .name = "space", .w = 278, .s = "" },
    .{ .code = 0x21, .name = "a1", .w = 974, .s = "O -360 175 92 36 O -360 -160 92 36 P -315 115 -285 155 -60 45 445 15 445 -2 110 -45 -20 -50 P -285 -145 -310 -105 -40 10 40 -40 P 0 -40 60 -170 110 -170 160 -35" },
    .{ .code = 0x22, .name = "a2", .w = 961, .s = "O -354 165 92 36 O -354 -165 92 36 P -280 -150 -310 -105 -40 40 200 130 445 165 445 135 60 -20 P -280 150 -310 105 -40 -40 200 -130 445 -165 445 -135 60 20" },
    .{ .code = 0x23, .name = "a202", .w = 974, .s = "G 33 1 0 0 -1 0 0" },
    .{ .code = 0x24, .name = "a3", .w = 980, .s = "G 34 1 0 0 1.25 0 0 p 170 105 210 140 410 192 410 178 p 170 -105 210 -140 410 -192 410 -178" },
    .{ .code = 0x25, .name = "a4", .w = 719, .s = "P -325 95 -325 150 -240 225 240 225 325 150 325 95 180 95 180 150 -180 150 -180 95 P -110 130 110 130 130 60 225 -90 225 -196 -225 -196 -225 -90 -130 60 d 0 -40 85" },
    .{ .code = 0x26, .name = "a5", .w = 789, .s = "O 0 0 359 28 P -140 -230 -50 -220 -30 -120 -70 -90 30 90 80 80 160 150 110 230 40 220 -60 90 -130 -80" },
    .{ .code = 0x27, .name = "a119", .w = 790, .s = "O 0 0 359 28 D 0 0 90 R 3 0 0 P -65 290 65 290 35 120 -35 120 ;" },
    .{ .code = 0x28, .name = "a118", .w = 791, .s = "P 359 0 330 30 80 40 -90 345 -140 345 -60 40 -250 30 -310 130 -345 130 -320 0 -345 -130 -310 -130 -250 -30 -60 -40 -140 -345 -90 -345 80 -40 330 -30" },
    .{ .code = 0x29, .name = "a117", .w = 690, .s = "P -310 -210 310 -210 310 210 -310 210 p -288 -188 288 -188 288 188 -288 188 T 20 -290 190 0 -20 290 190 T 20 -290 -190 -60 20 T 20 290 -190 60 20 D 0 0 75" },
    .{ .code = 0x2A, .name = "a11", .w = 960, .s = "P -300 120 -180 190 -60 190 60 130 430 120 445 80 430 50 150 40 150 0 130 -60 100 -120 60 -180 -180 -190 -300 -150 P -445 110 -340 110 -340 -140 -445 -140" },
    .{ .code = 0x2B, .name = "a12", .w = 939, .s = "G 42 0.97 0 0 1 0 0 p -270 105 -170 165 -60 165 50 105 400 97 410 80 400 72 120 62 120 0 80 -100 45 -155 -170 -165 -270 -130 T 22 130 20 10 20 T 22 115 -60 10 -60 T 22 60 -120 0 -120" },
    .{ .code = 0x2C, .name = "a13", .w = 549, .s = "P -160 40 -200 350 -130 359 -40 60 70 345 140 330 90 40 200 20 230 -60 200 -250 100 -350 -100 -350 -220 -230 -240 -60 p -200 -70 -140 5 60 10 185 -20 195 -60 170 -235 85 -318 -85 -318 -188 -215 T 22 -60 0 -40 -110 60 -90 60 0 T 22 -180 -120 40 -160" },
    .{ .code = 0x2D, .name = "a14", .w = 855, .s = "P -385 -250 -310 -120 40 230 130 300 170 260 70 130 -240 -190 T 24 -180 -230 100 -230 290 -230 T 24 80 110 290 20 T 24 -20 -80 100 -80 P 290 -260 392 -230 392 60 290 40 p 320 -230 367 -210 367 35 320 15" },
    .{ .code = 0x2E, .name = "a15", .w = 911, .s = "G 47 0.78 -0.54 0.54 0.78 0 0" },
    .{ .code = 0x2F, .name = "a16", .w = 933, .s = "P -431 -150 -380 -190 200 -190 431 -10 431 10 200 190 -380 190 -431 150 p -290 -165 180 -165 170 -80 -290 -80 p -290 -52 180 -52 180 52 -290 52 p -290 80 170 80 180 165 -290 165 p 212 -148 345 -45 345 45 212 148 p -405 -140 -375 -165 -320 -165 -320 165 -375 165 -405 140 D -362 0 38" },
    .{ .code = 0x30, .name = "a105", .w = 911, .s = "G 47 0.78 0.54 -0.54 0.78 0 0" },
    .{ .code = 0x31, .name = "a17", .w = 945, .s = "P -437 -110 -400 -180 -170 -180 -130 -120 -80 -110 0 -200 90 -200 437 0 90 200 0 200 -80 110 -130 120 -170 180 -400 180 -437 110 p -409 -103 -384 -152 -186 -152 -145 -93 -68 -82 12 -172 83 -172 235 -84 235 84 83 172 12 172 -68 82 -145 93 -186 152 -384 152 -409 103 D 60 0 45 T 20 60 0 260 0" },
    .{ .code = 0x32, .name = "a18", .w = 974, .s = "P -452 -110 -415 -180 -170 -180 -130 -120 -80 -110 0 -240 90 -240 452 0 90 240 0 240 -80 110 -130 120 -170 180 -415 180 -452 110 d 110 0 58 p 175 9 400 9 400 -9 175 -9" },
    .{ .code = 0x33, .name = "a19", .w = 755, .s = "M -342 -60 C -300 -15 -260 5 -230 -5 C -205 -60 -190 -120 -178 -190 C -60 60 120 260 325 359 L 342 345 C 130 180 -30 -60 -150 -345 C -175 -359 -215 -359 -235 -345 C -260 -240 -290 -140 -342 -60 Z" },
    .{ .code = 0x34, .name = "a20", .w = 846, .s = "M -385 40 L -215 140 C -195 30 -165 -50 -130 -100 C 20 90 190 250 385 359 L 385 225 C 190 80 20 -120 -120 -359 L -240 -359 C -270 -210 -310 -80 -385 40 Z" },
    .{ .code = 0x35, .name = "a21", .w = 762, .s = "T 58 -322 -322 322 322 T 58 -322 322 322 -322" },
    .{ .code = 0x36, .name = "a22", .w = 761, .s = "P -346 -230 -230 -346 346 230 230 346 A 90 P -346 -230 -230 -346 346 230 230 346" },
    .{ .code = 0x37, .name = "a23", .w = 571, .s = "P -250 -330 -190 -359 30 -20 230 320 170 340 -20 60 P -150 330 -80 345 30 30 150 -250 90 -290 -30 0" },
    .{ .code = 0x38, .name = "a24", .w = 677, .s = "P -290 -300 -190 -350 60 -10 300 300 230 359 -30 70 P -190 340 -80 350 70 40 230 -250 110 -310 -60 -30" },
    .{ .code = 0x39, .name = "a25", .w = 763, .s = "K 346 346 130 k 318 318 102 K 285 285 48" },
    .{ .code = 0x3A, .name = "a26", .w = 760, .s = "K 345 345 115" },
    .{ .code = 0x3B, .name = "a27", .w = 759, .s = "R 4 0 0 P -32 58 32 58 32 344 -32 344 ;" },
    .{ .code = 0x3C, .name = "a28", .w = 754, .s = "R 4 0 0 P -110 110 110 110 110 342 -110 342 ;" },
    .{ .code = 0x3D, .name = "a6", .w = 494, .s = "P -45 -346 45 -346 45 346 -45 346 P -212 90 212 90 212 175 -212 175" },
    .{ .code = 0x3E, .name = "a7", .w = 552, .s = "P -105 -320 55 -346 85 -346 85 40 241 40 241 160 210 190 60 190 60 320 -105 320 -105 190 -241 190 -241 75 -105 75 p -80 -290 30 -290 30 100 200 100 200 165 30 165 30 295 -80 295 -80 165 -215 165 -215 100 -80 100" },
    .{ .code = 0x3F, .name = "a8", .w = 537, .s = "P -95 -346 95 -346 95 60 233 60 233 230 95 230 95 346 -95 346 -95 230 -233 230 -233 60 -95 60 p -69 -320 69 -320 69 86 207 86 207 204 69 204 69 320 -69 320 -69 204 -207 204 -207 86 -69 86 P -40 -295 40 -295 40 295 -40 295 P -182 115 182 115 182 178 -182 178" },
    .{ .code = 0x40, .name = "a9", .w = 577, .s = "R 4 0 0 M 0 0 C -20 100 -60 215 -190 253 L 190 253 C 60 215 20 100 0 0 Z ;" },
    .{ .code = 0x41, .name = "a10", .w = 692, .s = "T 38 0 325 282 -163 -282 -163 0 325 T 38 0 -325 282 163 -282 163 0 -325" },
    .{ .code = 0x42, .name = "a29", .w = 786, .s = "R 4 0 0 " ++ petalo ++ ";" },
    .{ .code = 0x43, .name = "a30", .w = 788, .s = "R 4 0 0 D 0 258 100 M -12 0 L 12 0 C 12 80 20 130 60 185 L -60 185 C -20 130 -12 80 -12 0 Z ; D 0 0 65" },
    .{ .code = 0x44, .name = "a31", .w = 788, .s = "R 4 0 0 D 0 228 131 P -20 0 20 0 75 125 -75 125 ;" },
    .{ .code = 0x45, .name = "a32", .w = 790, .s = "R 4 0 0 D 0 290 66 D -78 215 66 D 78 215 66 P -12 0 12 0 12 240 -12 240 ;" },
    .{ .code = 0x46, .name = "a33", .w = 793, .s = "M 0 359 C 60 180 180 60 361 0 C 180 -60 60 -180 0 -359 C -60 -180 -180 -60 -361 0 C -180 60 -60 180 0 359 Z" },
    .{ .code = 0x47, .name = "a34", .w = 794, .s = "G 70 1 0 0 1 0 0 m 0 270 C 30 130 130 30 270 0 C 130 -30 30 -130 0 -270 C -30 -130 -130 -30 -270 0 C -130 30 -30 130 0 270 z" },
    .{ .code = 0x48, .name = "a35", .w = 816, .s = estrella },
    .{ .code = 0x49, .name = "a36", .w = 823, .s = estrella ++ "s 0 -38 5 315 120 90" },
    .{ .code = 0x4A, .name = "a37", .w = 789, .s = disco ++ "s 0 -5 5 310 118 90" },
    .{ .code = 0x4B, .name = "a38", .w = 841, .s = estrella ++ "d 0 -38 104" },
    .{ .code = 0x4C, .name = "a39", .w = 823, .s = estrella ++ "s 0 -38 5 315 120 90 D 0 -38 112" },
    .{ .code = 0x4D, .name = "a40", .w = 833, .s = estrella ++ "s 0 -38 5 325 124 90 S 0 -38 5 255 97 90" },
    .{ .code = 0x4E, .name = "a41", .w = 816, .s = estrella ++ "s 0 -38 5 340 130 90 S 0 -38 5 310 118 90 s 0 -38 5 215 82 90" },
    .{ .code = 0x4F, .name = "a42", .w = 831, .s = "R 5 0 -38 P 0 -38 0 354 88 83 T 16 0 340 -84 83 0 -38 ;" },
    .{ .code = 0x50, .name = "a43", .w = 923, .s = "S -40 -38 5 385 147 90 s -40 -38 5 320 122 90 P -40 347 50 335 115 100 46 81 P 46 81 115 110 326 81 P 326 81 410 45 240 -130 100 -83 P 100 -83 230 -125 290 -320 186 -349" },
    .{ .code = 0x51, .name = "a44", .w = 744, .s = "R 3 0 0 P -65 -346 65 -346 65 346 -65 346 ;" },
    .{ .code = 0x52, .name = "a45", .w = 723, .s = "R 6 0 0 P -50 112 50 112 50 346 -50 346 ;" },
    .{ .code = 0x53, .name = "a46", .w = 749, .s = "R 8 0 0 P -4 0 4 0 16 346 -16 346 ;" },
    .{ .code = 0x54, .name = "a47", .w = 790, .s = "S 0 0 8 359 62 90" },
    .{ .code = 0x55, .name = "a48", .w = 792, .s = "R 8 0 0 P 0 0 0 359 52 125 T 12 0 345 -48 125 0 0 ;" },
    .{ .code = 0x56, .name = "a49", .w = 695, .s = "S 0 0 6 359 90 90" },
    .{ .code = 0x57, .name = "a50", .w = 776, .s = "S 0 0 8 359 140 90" },
    .{ .code = 0x58, .name = "a51", .w = 768, .s = "S 0 0 8 359 195 90" },
    .{ .code = 0x59, .name = "a52", .w = 792, .s = "S 0 0 12 359 225 90" },
    .{ .code = 0x5A, .name = "a53", .w = 759, .s = "R 16 0 0 P -10 0 10 0 14 346 -14 346 ; D 0 0 75" },
    .{ .code = 0x5B, .name = "a54", .w = 707, .s = "R 6 0 0 " ++ gota ++ "; D 0 0 82" },
    .{ .code = 0x5C, .name = "a55", .w = 708, .s = "R 6 0 0 " ++ gota ++ "; O 0 0 105 34" },
    .{ .code = 0x5D, .name = "a56", .w = 682, .s = "R 6 0 0 " ++ petalo ++ ";" },
    .{ .code = 0x5E, .name = "a57", .w = 701, .s = "R 3 0 0 A 60 " ++ petalo ++ "A 60 " ++ petalo ++ "e 0 270 52 64 ;" },
    .{ .code = 0x5F, .name = "a58", .w = 826, .s = "R 5 0 -25 D 0 222 136 ;" },
    .{ .code = 0x60, .name = "a59", .w = 815, .s = "R 5 0 -25 O 0 215 132 24 ; S 0 -25 10 160 85 90" },
    .{ .code = 0x61, .name = "a60", .w = 789, .s = "R 8 0 0 O 0 262 97 22 D 0 235 48 P -8 130 8 130 30 230 -30 230 ; O 0 0 145 40" },
    .{ .code = 0x62, .name = "a61", .w = 789, .s = disco ++ "d 0 0 180 R 8 0 0 p -62 212 62 212 0 325 ;" },
    .{ .code = 0x63, .name = "a62", .w = 707, .s = "R 8 0 0 M 0 40 C -10 200 -80 240 -62 310 C -48 350 -15 359 0 359 Z T 12 0 40 40 230 50 320 0 352 ;" },
    .{ .code = 0x64, .name = "a63", .w = 687, .s = "R 6 0 0 T 26 0 0 0 333 T 24 0 190 -85 270 T 24 0 190 85 270 ;" },
    .{ .code = 0x65, .name = "a64", .w = 696, .s = "R 6 0 0 T 28 0 0 0 332 T 22 0 215 -95 270 T 22 0 215 95 270 T 20 0 170 147 85 ;" },
    .{ .code = 0x66, .name = "a65", .w = 689, .s = "R 6 0 0 T 20 0 0 0 336 T 62 -85 285 0 200 85 285 ;" },
    .{ .code = 0x67, .name = "a66", .w = 786, .s = "R 4 0 0 " ++ gota ++ "A 45 P -8 120 8 120 20 359 -20 359 ; D 0 0 62" },
    .{ .code = 0x68, .name = "a67", .w = 787, .s = "R 4 0 0 M 0 85 C -20 135 -90 185 -90 265 C -90 320 -45 359 0 359 C 45 359 90 320 90 265 C 90 185 20 135 0 85 Z A 45 T 20 0 130 0 345 ; D 0 0 82" },
    .{ .code = 0x69, .name = "a68", .w = 713, .s = "R 6 0 0 D 0 272 87 T 20 0 0 0 200 ;" },
    .{ .code = 0x6A, .name = "a69", .w = 791, .s = "R 8 0 0 D 0 320 38 P 0 125 38 315 -38 315 ; D 0 0 95" },
    .{ .code = 0x6B, .name = "a70", .w = 785, .s = "R 8 0 0 D 0 305 52 P -18 0 18 0 52 300 -52 300 ; D 0 0 90" },
    .{ .code = 0x6C, .name = "a71", .w = 791, .s = disco },
    .{ .code = 0x6D, .name = "a72", .w = 873, .s = "E 0 0 401 359 e -48 0 322 325" },
    .{ .code = 0x6E, .name = "a73", .w = 761, .s = "P -346 -346 346 -346 346 346 -346 346" },
    .{ .code = 0x6F, .name = "a74", .w = 762, .s = "P -346 -240 -240 -240 -240 -346 346 -346 346 240 240 240 240 346 -346 346 p -315 -210 209 -210 209 315 -315 315" },
    .{ .code = 0x70, .name = "a203", .w = 762, .s = "G 111 1 0 0 -1 0 0" },
    .{ .code = 0x71, .name = "a75", .w = 759, .s = "P -345 -240 -240 -346 345 -346 345 240 240 346 -345 346 p -318 -218 216 -218 216 318 -318 318" },
    .{ .code = 0x72, .name = "a204", .w = 759, .s = "G 113 1 0 0 -1 0 0" },
    .{ .code = 0x73, .name = "a76", .w = 892, .s = "P -411 -346 411 -346 0 359" },
    .{ .code = 0x74, .name = "a77", .w = 892, .s = "P -411 346 411 346 0 -359" },
    .{ .code = 0x75, .name = "a78", .w = 788, .s = "P 0 359 359 0 0 -359 -359 0" },
    .{ .code = 0x76, .name = "a79", .w = 784, .s = "R 4 0 0 P 0 42 158 200 0 357 -158 200 ;" },
    .{ .code = 0x77, .name = "a81", .w = 438, .s = "M -184 359 C 20 359 184 198 184 0 C 184 -198 20 -359 -184 -359 Z" },
    .{ .code = 0x78, .name = "a82", .w = 138, .s = "P -34 -346 34 -346 34 346 -34 346" },
    .{ .code = 0x79, .name = "a83", .w = 277, .s = "P -103 -346 103 -346 103 346 -103 346" },
    .{ .code = 0x7A, .name = "a84", .w = 415, .s = "P -172 -346 172 -346 172 346 -172 346" },
    .{ .code = 0x7B, .name = "a97", .w = 392, .s = "D 8 70 153 M -145 70 C -145 230 -60 340 150 359 L 155 335 C 20 300 -50 230 -50 130 Z" },
    .{ .code = 0x7C, .name = "a98", .w = 392, .s = "G 123 -1 0 0 -1 0 276" },
    .{ .code = 0x7D, .name = "a99", .w = 668, .s = "G 123 1 0 0 1 -142 0 G 123 1 0 0 1 142 0" },
    .{ .code = 0x7E, .name = "a100", .w = 668, .s = "G 124 1 0 0 1 -142 0 G 124 1 0 0 1 142 0" },
    .{ .code = 0x80, .name = "a89", .w = 390, .s = "M 160 359 C -10 300 -160 160 -160 0 C -160 -160 -10 -300 160 -359 L 160 -340 C 30 -270 -60 -140 -60 0 C -60 140 30 270 160 340 Z" },
    .{ .code = 0x81, .name = "a90", .w = 390, .s = "G 128 -1 0 0 1 0 0" },
    .{ .code = 0x82, .name = "a93", .w = 317, .s = "M 0 346 C -80 240 -123 120 -123 0 C -123 -120 -80 -240 0 -346 L 123 -346 C 70 -240 45 -120 45 0 C 45 120 70 240 123 346 Z" },
    .{ .code = 0x83, .name = "a94", .w = 317, .s = "G 130 -1 0 0 1 0 0" },
    .{ .code = 0x84, .name = "a91", .w = 276, .s = "P 0 346 -103 0 0 -346 103 -346 0 0 103 346" },
    .{ .code = 0x85, .name = "a92", .w = 276, .s = "G 132 -1 0 0 1 0 0" },
    .{ .code = 0x86, .name = "a205", .w = 509, .s = "P 20 346 -219 0 20 -346 219 -346 -20 0 219 346" },
    .{ .code = 0x87, .name = "a85", .w = 509, .s = "G 134 -1 0 0 1 0 0" },
    .{ .code = 0x88, .name = "a206", .w = 410, .s = "P -60 346 -170 0 -60 -346 170 -346 60 0 170 346" },
    .{ .code = 0x89, .name = "a86", .w = 410, .s = "G 136 -1 0 0 1 0 0" },
    .{ .code = 0x8A, .name = "a87", .w = 234, .s = "P 82 359 -82 270 -82 -270 82 -359 82 -335 -40 -255 -40 255 82 335" },
    .{ .code = 0x8B, .name = "a88", .w = 234, .s = "G 138 -1 0 0 1 0 0" },
    .{ .code = 0x8C, .name = "a95", .w = 334, .s = "M 132 346 C -20 346 -80 340 -80 260 L -80 90 C -80 30 -95 5 -132 0 C -95 -5 -80 -30 -80 -90 L -80 -260 C -80 -340 -20 -346 132 -346 L 132 -320 C 60 -320 50 -310 50 -240 L 50 -70 C 50 -20 20 0 -20 0 C 20 0 50 20 50 70 L 50 240 C 50 310 60 320 132 320 Z" },
    .{ .code = 0x8D, .name = "a96", .w = 334, .s = "G 140 -1 0 0 1 0 0" },
    .{ .code = 0xA1, .name = "a101", .w = 732, .s = "M 110 330 C -200 360 -331 270 -331 130 C -331 0 -200 -90 -20 -60 L -20 290 L 20 290 L 20 -60 L 110 -60 Z T 42 130 440 130 -250 100 -400 -20 -470 -150 -470 -220 -400 D -190 -330 75 P 110 335 331 345 331 320 110 285" },
    .{ .code = 0xA2, .name = "a102", .w = 544, .s = "D 0 -218 141 M 0 -60 C -20 30 -218 80 -218 220 C -218 320 -170 359 -100 359 L 100 359 C 170 359 218 320 218 220 C 218 80 20 30 0 -60 Z" },
    .{ .code = 0xA3, .name = "a103", .w = 544, .s = "D 0 -218 141 M 0 -60 C -20 30 -237 110 -237 235 C -237 310 -190 359 -120 359 C -50 359 -15 320 0 280 C 15 320 50 359 120 359 C 190 359 237 310 237 235 C 237 110 20 30 0 -60 Z" },
    .{ .code = 0xA4, .name = "a104", .w = 910, .s = "M 0 -310 C -60 -130 -420 -60 -420 120 C -420 240 -330 310 -210 310 C -100 310 -30 250 0 180 C 30 250 100 310 210 310 C 330 310 420 240 420 120 C 420 -60 60 -130 0 -310 Z" },
    .{ .code = 0xA5, .name = "a106", .w = 667, .s = "M 298 25 C 150 40 60 359 -120 359 C -230 359 -298 290 -298 200 C -298 100 -240 40 -170 0 C -240 -40 -298 -100 -298 -200 C -298 -290 -230 -359 -120 -359 C 60 -359 150 -40 298 -25 Z" },
    .{ .code = 0xA6, .name = "a107", .w = 760, .s = "M 60 -359 C -80 -330 -250 -200 -250 -20 C -250 70 -190 110 -130 110 C -60 110 -20 70 0 20 C 20 90 80 130 150 130 C 230 130 290 70 290 -20 C 290 -150 180 -180 130 -240 C 160 -290 230 -290 250 -230 C 260 -320 160 -375 60 -359 Z T 26 0 20 60 170 0 290 -110 230 -230 230 -310 180 D -300 210 48 T 26 60 170 160 230 270 240 D 290 290 55" },
    .{ .code = 0xA7, .name = "a108", .w = 760, .s = "G 166 0 -0.85 1 0 0 0" },
    .{ .code = 0xA8, .name = "a112", .w = 776, .s = "D 0 194 165 D -188 -60 165 D 188 -60 165 D 0 20 90 M -15 0 C -15 -200 -60 -310 -160 -330 L -160 -346 L 160 -346 L 160 -330 C 60 -310 15 -200 15 0 Z" },
    .{ .code = 0xA9, .name = "a111", .w = 595, .s = "M 0 359 C 60 240 180 90 262 0 C 180 -90 60 -240 0 -359 C -60 -240 -180 -90 -262 0 C -180 90 -60 240 0 359 Z" },
    .{ .code = 0xAA, .name = "a110", .w = 694, .s = "M 0 -359 C -40 -180 -312 20 -312 190 C -312 290 -250 359 -160 359 C -80 359 -20 300 0 210 C 20 300 80 359 160 359 C 250 359 312 290 312 190 C 312 20 40 -180 0 -359 Z" },
    .{ .code = 0xAB, .name = "a109", .w = 626, .s = "M 0 359 C 30 230 278 90 278 -70 C 278 -160 220 -215 145 -215 C 80 -215 30 -180 15 -130 C 20 -240 60 -320 150 -330 L 150 -346 L -150 -346 L -150 -330 C -60 -320 -20 -240 -15 -130 C -30 -180 -80 -215 -145 -215 C -220 -215 -278 -160 -278 -70 C -278 90 -30 230 0 359 Z" },
    .{ .code = 0xD4, .name = "a160", .w = 894, .s = "P -412 60 150 60 -40 290 120 290 412 0 120 -290 -40 -290 150 -60 -412 -60" },
    .{ .code = 0xD5, .name = "a161", .w = 838, .s = "T 22 -373 0 300 0 M 384 0 C 280 40 180 110 130 195 C 175 100 175 -100 130 -195 C 180 -110 280 -40 384 0 Z" },
    .{ .code = 0xD6, .name = "a163", .w = 1016, .s = "G 213 1 0 0 1 89 0 G 213 -1 0 0 1 -89 0" },
    .{ .code = 0xD7, .name = "a164", .w = 458, .s = "G 214 0 1 -1 0 0 0" },
    .{ .code = 0xD8, .name = "a196", .w = 748, .s = "G 217 0.7 -0.52 0.52 0.7 0 0" },
    .{ .code = 0xD9, .name = "a165", .w = 924, .s = "P -427 85 200 35 50 200 427 0 50 -200 200 -35 -427 -85" },
    .{ .code = 0xDA, .name = "a192", .w = 748, .s = "G 217 0.7 0.52 -0.52 0.7 0 0" },
    .{ .code = 0xDB, .name = "a166", .w = 918, .s = "P -424 15 -40 25 -170 180 424 0 -170 -180 -40 -25 -424 -15" },
    .{ .code = 0xDC, .name = "a167", .w = 927, .s = "D -353 0 75 P -353 -75 250 -75 250 75 -353 75 T 170 110 235 343 0 110 -235 P 100 -100 250 -100 343 0 250 100 100 100" },
    .{ .code = 0xDD, .name = "a168", .w = 928, .s = "P -429 -14 250 -14 250 14 -429 14 P 210 215 429 0 210 -215" },
    .{ .code = 0xDE, .name = "a169", .w = 928, .s = "P -429 -55 250 -55 250 55 -429 55 P 210 215 429 0 210 -215" },
    .{ .code = 0xDF, .name = "a170", .w = 834, .s = "P 150 190 382 0 150 -190 150 -80 -105 -80 -105 80 150 80 P -382 -80 -360 -80 -360 80 -382 80 P -305 -80 -260 -80 -260 80 -305 80 P -215 -80 -150 -80 -150 80 -215 80" },
    .{ .code = 0xE0, .name = "a171", .w = 873, .s = "P -25 -145 170 -145 170 145 -25 145 M 150 255 C 200 120 300 40 401 0 C 300 -40 200 -120 150 -255 Z P -401 -145 -387 -145 -387 145 -401 145 P -310 -145 -280 -145 -280 145 -310 145 P -215 -145 -170 -145 -170 145 -215 145 P -120 -145 -65 -145 -65 145 -120 145" },
    .{ .code = 0xE1, .name = "a172", .w = 828, .s = "P -379 145 130 145 130 240 379 0 130 -240 130 -145 -379 -145" },
    .{ .code = 0xE2, .name = "a173", .w = 924, .s = "P -427 250 427 -20 -427 -270 -160 -10 p -350 205 300 0 -140 12" },
    .{ .code = 0xE3, .name = "a162", .w = 924, .s = "G 226 1 0 0 -1 0 0" },
    .{ .code = 0xE4, .name = "a174", .w = 917, .s = "P -423 340 423 0 -423 -340 -230 0" },
    .{ .code = 0xE5, .name = "a175", .w = 930, .s = "M -430 250 L -395 250 C -390 160 -360 130 -280 130 L 80 130 L 80 215 L 430 -20 L 80 -260 L 80 -170 L -280 -170 C -380 -170 -430 -130 -430 0 Z" },
    .{ .code = 0xE6, .name = "a176", .w = 931, .s = "G 229 1 0 0 -1 0 0" },
    .{ .code = 0xE7, .name = "a177", .w = 463, .s = "P -196 300 -60 300 -60 440 196 0 -60 -440 -60 -300 -196 -300" },
    .{ .code = 0xE8, .name = "a178", .w = 883, .s = "M -406 180 L 0 180 L 0 285 C 100 130 250 40 406 0 C 250 -40 100 -130 0 -285 L 0 -180 L -406 -180 Z" },
    .{ .code = 0xE9, .name = "a179", .w = 836, .s = "P -383 145 0 145 0 300 100 300 383 0 100 -300 0 -300 0 -145 -383 -145 p -358 120 26 120 26 255 270 0 26 -255 26 -120 -358 -120" },
    .{ .code = 0xEA, .name = "a193", .w = 836, .s = "P -383 145 0 145 0 300 100 300 383 0 100 -300 0 -300 0 -145 -383 -145 p -275 120 105 120 105 260 350 0 105 -260 105 -120 -275 -120" },
    .{ .code = 0xEB, .name = "a180", .w = 867, .s = "P -398 -50 -230 150 180 150 240 225 398 60 398 -50 -10 -235 -10 -170 -398 -170 p -350 -45 -218 126 190 126 240 188 350 55 -20 -90 -20 -45" },
    .{ .code = 0xEC, .name = "a199", .w = 867, .s = "G 235 1 0 0 -1 0 0" },
    .{ .code = 0xED, .name = "a181", .w = 696, .s = "P -312 200 -30 200 -30 295 312 -10 20 -300 -50 -230 -50 -170 -312 -170 p -285 175 -5 175 -5 235 215 5 -5 -210 -5 -105 -285 -105" },
    .{ .code = 0xEE, .name = "a200", .w = 696, .s = "G 237 1 0 0 -1 0 0" },
    .{ .code = 0xEF, .name = "a182", .w = 874, .s = "P -402 170 120 170 120 260 402 0 120 -260 120 -170 -402 -170 -340 0 p -368 145 145 145 145 200 345 15 145 -165 145 -115 -370 -115 -315 0" },
    .{ .code = 0xF1, .name = "a201", .w = 874, .s = "G 239 1 0 0 -1 0 0" },
    .{ .code = 0xF2, .name = "a183", .w = 760, .s = "D 0 0 345 p -300 140 60 140 60 290 325 0 60 -290 60 -140 -300 -140" },
    .{ .code = 0xF3, .name = "a184", .w = 946, .s = "T 22 -330 0 340 0 T 18 -428 160 -330 0 -428 -160 T 18 -358 160 -260 0 -358 -160 T 18 -288 160 -190 0 -288 -160 T 18 -218 160 -120 0 -218 -160 T 18 -148 160 -50 0 -148 -160 T 16 -428 165 -140 165 T 16 -428 -165 -140 -165 M 438 0 C 340 40 280 100 255 165 C 295 60 295 -60 255 -165 C 280 -100 340 -40 438 0 Z" },
    .{ .code = 0xF4, .name = "a197", .w = 771, .s = "G 245 0.75 -0.62 0.62 0.75 0 0" },
    .{ .code = 0xF5, .name = "a185", .w = 865, .s = "P -397 140 -110 140 0 14 -300 14 P -397 -140 -110 -140 0 -14 -300 -14 T 26 -100 0 330 0 M 397 0 C 310 40 250 90 225 145 C 260 50 260 -50 225 -145 C 250 -90 310 -40 397 0 Z" },
    .{ .code = 0xF6, .name = "a194", .w = 771, .s = "G 245 0.75 0.62 -0.62 0.75 0 0" },
    .{ .code = 0xF7, .name = "a198", .w = 888, .s = "G 248 0.72 -0.67 0.67 0.72 0 0" },
    .{ .code = 0xF8, .name = "a186", .w = 967, .s = "M -448 205 L -130 205 C -110 100 -60 25 20 22 L 270 22 C 270 100 250 150 215 215 C 280 100 360 40 448 0 C 360 -40 280 -100 215 -215 C 250 -150 270 -100 270 -22 L 20 -22 C -60 -25 -110 -100 -130 -205 L -448 -205 L -400 -40 L -300 0 L -400 40 Z" },
    .{ .code = 0xF9, .name = "a195", .w = 888, .s = "G 248 0.72 0.67 -0.67 0.72 0 0" },
    .{ .code = 0xFA, .name = "a187", .w = 831, .s = "M 330 0 C 100 20 -100 110 -260 110 C -340 110 -380 70 -380 0 C -380 -70 -340 -110 -260 -110 C -100 -110 100 -20 330 0 Z D 170 160 68 P 380 0 225 200 110 125 D 170 -160 68 P 380 0 225 -200 110 -125" },
    .{ .code = 0xFB, .name = "a188", .w = 873, .s = "M -401 0 C -390 40 -330 40 -300 90 C -260 170 -120 180 -40 90 C 10 30 60 14 110 14 L 230 14 C 230 60 200 95 160 105 C 170 160 200 200 235 230 C 250 120 310 50 401 0 C 310 -50 250 -120 235 -230 C 200 -200 170 -160 160 -105 C 200 -95 230 -60 230 -14 L 110 -14 C 60 -14 10 -30 -40 -90 C -120 -180 -260 -170 -300 -90 C -330 -40 -390 -40 -401 0 Z" },
    .{ .code = 0xFC, .name = "a189", .w = 927, .s = "P -429 175 -120 175 20 65 170 65 190 185 429 0 190 -185 170 -65 20 -65 -120 -175 -429 -175 -385 0" },
    .{ .code = 0xFD, .name = "a190", .w = 970, .s = "P -450 270 -60 270 80 70 170 70 190 210 450 0 190 -210 170 -70 80 -70 -60 -270 -450 -270 -400 0" },
    .{ .code = 0xFE, .name = "a191", .w = 918, .s = "P -424 53 270 53 270 87 -424 87 P -424 -87 270 -87 270 -53 -424 -53 T 38 10 235 230 0 10 -235 T 38 160 235 395 0 160 -235" },
};

/// Cifras en una caja de 60 × 100 (de abajo a la izquierda), del mismo grueso.
const digits = [10][]const u8{
    "E 30 50 28 51 e 30 50 13 37",
    "P 24 0 40 0 40 100 29 100 23 88 8 82 8 70 24 74",
    "M 3 0 L 57 0 L 57 14 L 24 14 C 30 26 56 40 56 70 C 56 90 45 101 30 101 C 14 101 4 90 3 70 L 18 70 C 18 81 23 88 30 88 C 37 88 41 81 41 70 C 41 48 5 40 3 0 Z",
    "M 3 28 C 4 9 14 -1 30 -1 C 47 -1 57 10 57 28 C 57 41 51 49 43 52 C 50 56 54 63 54 73 C 54 90 45 101 30 101 C 14 101 5 91 5 74 L 19 74 C 19 83 23 88 30 88 C 36 88 40 82 40 73 C 40 63 35 58 24 58 L 24 46 C 37 46 42 40 42 28 C 42 18 37 12 30 12 C 22 12 18 18 17 28 Z",
    "P 36 0 50 0 50 23 59 23 59 36 50 36 50 100 35 100 2 37 2 23 36 23 p 36 36 36 74 15 36",
    "M 3 26 C 4 9 14 -1 30 -1 C 47 -1 57 12 57 33 C 57 53 46 66 31 66 C 26 66 22 64 19 61 L 21 86 L 53 86 L 53 100 L 10 100 L 5 46 L 18 45 C 21 50 25 53 30 53 C 38 53 42 45 42 33 C 42 20 38 12 30 12 C 22 12 18 18 17 26 Z",
    "M 55 76 L 41 75 C 40 83 36 88 31 88 C 22 88 18 76 18 58 C 22 63 27 65 33 65 C 48 65 57 52 57 33 C 57 12 47 -1 31 -1 C 12 -1 3 16 3 48 C 3 82 13 101 32 101 C 46 101 54 92 55 76 Z e 31 32 12 20",
    "P 3 100 57 100 57 88 34 0 18 0 41 86 3 86",
    "M 30 101 C 45 101 54 91 54 76 C 54 65 50 57 43 53 C 52 49 57 41 57 29 C 57 11 46 -1 30 -1 C 14 -1 3 11 3 29 C 3 41 8 49 17 53 C 10 57 6 65 6 76 C 6 91 15 101 30 101 Z e 30 74 10 14 e 30 29 12 17",
    "", // el 6 girado
};

/// Avance del código en ZapfDingbats (0 si no tiene dibujo).
pub fn advance(code: u32) f64 {
    if (circled(code) != null) return 788;
    return if (find(code)) |g| @floatFromInt(g.w) else 0;
}

/// Código del nombre de glifo aN de ZapfDingbats; null si no es suyo.
pub fn codeOf(name: []const u8) ?u8 {
    if (name.len < 2 or name.len > 5) return null;
    for (glyphs) |g| if (std.mem.eql(u8, g.name, name)) return g.code;
    if (name[0] != 'a') return null;
    const n = std.fmt.parseInt(u32, name[1..], 10) catch return null;
    return if (n >= 120 and n < 160) @intCast(n - 120 + 0xAC) else null;
}

/// Carácter Unicode de un código de ZapfDingbats (0 si no tiene): el bloque 2700 sigue su orden,
/// menos los que ya estaban en otros bloques.
pub fn unicodeOf(code: u32) u21 {
    const fuera = [_][2]u21{
        .{ 0x25, 0x260E }, .{ 0x2A, 0x261B }, .{ 0x2B, 0x261E }, .{ 0x48, 0x2605 }, .{ 0x6C, 0x25CF },
        .{ 0x6E, 0x25A0 }, .{ 0x73, 0x25B2 }, .{ 0x74, 0x25BC }, .{ 0x75, 0x25C6 }, .{ 0x77, 0x25D7 },
        .{ 0xA8, 0x2663 }, .{ 0xA9, 0x2666 }, .{ 0xAA, 0x2665 }, .{ 0xAB, 0x2660 }, .{ 0xD5, 0x2192 },
        .{ 0xD6, 0x2194 }, .{ 0xD7, 0x2195 },
    };
    for (fuera) |f| if (f[0] == code) return f[1];
    return switch (code) {
        0x20 => 0x20,
        0x21...0x7E => @intCast(code + 0x26E0),
        0xA1...0xA7, 0xB6...0xD4, 0xD8...0xEF, 0xF1...0xFE => @intCast(code + 0x26C0),
        0xAC...0xB5 => @intCast(0x2460 + code - 0xAC),
        else => 0,
    };
}

/// Números en un círculo (a120 a a159): {grupo, cifra}.
fn circled(code: u32) ?[2]u32 {
    if (code < 0xAC or code >= 0xD4) return null;
    return .{ (code - 0xAC) / 10, (code - 0xAC) % 10 + 1 };
}

fn find(code: u32) ?*const Glyph {
    var lo: usize = 0;
    var hi: usize = glyphs.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (glyphs[mid].code < code) lo = mid + 1 else hi = mid;
    }
    return if (lo < glyphs.len and glyphs[lo].code == code) &glyphs[lo] else null;
}

/// Añade a `p` el dibujo del código, en milésimas de em.
pub fn outline(gpa: Allocator, code: u32, p: *Path) Allocator.Error!void {
    const m = Matrix.translate(advance(code) / 2, 346);
    var d = Dib{ .gpa = gpa, .p = p };
    if (circled(code)) |cd| {
        // con y sin fondo negro; las dos primeras series, más grandes (en la fuente son romanas)
        const neg = cd[0] % 2 == 1;
        try d.run(if (neg) disco else aro, m, false);
        const k: f64 = if (cd[0] < 2) 4.7 else 4.4;
        try d.number(cd[1], m, k, neg);
        return;
    }
    const g = find(code) orelse return;
    try d.run(g.s, m, false);
}

const Dib = struct {
    gpa: Allocator,
    p: *Path,
    /// contorno en curso: arranque y tramos (tres puntos cada uno; las rectas con c1 = c2 = fin)
    start: [2]f64 = .{ 0, 0 },
    seg: [64][3][2]f64 = undefined,
    line: [64]bool = undefined,
    n: usize = 0,

    const kappa = 0.5522847498;

    fn number(d: *Dib, v: u32, m: Matrix, k: f64, hole: bool) Allocator.Error!void {
        if (v < 10) {
            const dx: f64 = if (v == 1) -26 else -30;
            return d.digit(v, (Matrix{ .a = k, .d = k, .e = dx * k, .f = -50 * k }).mul(m), hole);
        }
        const kx = k * 0.86;
        try d.digit(1, (Matrix{ .a = kx, .d = k, .e = -56 * kx, .f = -50 * k }).mul(m), hole);
        try d.digit(0, (Matrix{ .a = kx, .d = k, .e = -8 * kx, .f = -50 * k }).mul(m), hole);
    }

    fn digit(d: *Dib, v: u32, m: Matrix, hole: bool) Allocator.Error!void {
        if (v == 9) return d.run(digits[6], (Matrix{ .a = -1, .d = -1, .e = 60, .f = 100 }).mul(m), hole);
        try d.run(digits[v], m, hole);
    }

    /// Ejecuta las órdenes de `s`; `inv` cambia tinta por agujeros.
    fn run(d: *Dib, s: []const u8, m0: Matrix, inv: bool) Allocator.Error!void {
        var m = m0;
        var it = std.mem.tokenizeScalar(u8, s, ' ');
        while (it.next()) |op| {
            const hole = (op[0] >= 'a') != inv;
            var a: [48]f64 = undefined;
            var n: usize = 0;
            while (it.peek()) |t| {
                if (t[0] > '9') break; // orden (letra o ';', que van tras las cifras)
                if (n < a.len) {
                    a[n] = std.fmt.parseFloat(f64, t) catch 0;
                    n += 1;
                }
                _ = it.next();
            }
            const v = a[0..n];
            switch (op[0]) {
                'D', 'd' => if (n == 3) try d.ellipse(m, v[0], v[1], v[2], v[2], hole),
                'E', 'e' => if (n == 4) try d.ellipse(m, v[0], v[1], v[2], v[3], hole),
                'O' => if (n == 4) {
                    try d.ellipse(m, v[0], v[1], v[2], v[2], hole);
                    try d.ellipse(m, v[0], v[1], v[2] - v[3], v[2] - v[3], !hole);
                },
                'P', 'p' => try d.poly(m, v, hole),
                'K', 'k' => if (n == 3) {
                    const h = v[0];
                    const w = v[1];
                    const t = v[2];
                    try d.poly(m, &.{ t, t, h, t, h, -t, t, -t, t, -w, -t, -w, -t, -t, -h, -t, -h, t, -t, t, -t, w, t, w }, hole);
                },
                'S', 's' => if (n == 6) {
                    var q: [48]f64 = undefined;
                    const np: usize = @intFromFloat(@min(v[2], 12));
                    for (0..np * 2) |k| {
                        const ang = std.math.degreesToRadians(v[5]) + std.math.pi * @as(f64, @floatFromInt(k)) / v[2];
                        const r = if (k % 2 == 0) v[3] else v[4];
                        q[k * 2] = v[0] + r * @cos(ang);
                        q[k * 2 + 1] = v[1] + r * @sin(ang);
                    }
                    try d.poly(m, q[0 .. np * 4], hole);
                },
                'T' => {
                    var k: usize = 1;
                    while (k + 4 <= n) : (k += 2) {
                        const dx = v[k + 2] - v[k];
                        const dy = v[k + 3] - v[k + 1];
                        const l = @sqrt(dx * dx + dy * dy);
                        if (!(l > 0)) continue;
                        const ux = -dy / l * v[0] / 2;
                        const uy = dx / l * v[0] / 2;
                        try d.poly(m, &.{ v[k] + ux, v[k + 1] + uy, v[k] - ux, v[k + 1] - uy, v[k + 2] - ux, v[k + 3] - uy, v[k + 2] + ux, v[k + 3] + uy }, hole);
                        try d.ellipse(m, v[k + 2], v[k + 3], v[0] / 2, v[0] / 2, hole);
                        if (k == 1) try d.ellipse(m, v[1], v[2], v[0] / 2, v[0] / 2, hole);
                    }
                },
                'M', 'm' => if (n == 2) {
                    d.n = 0;
                    d.start = m.apply(v[0], v[1]);
                },
                'L' => if (n == 2) d.lineTo(m.apply(v[0], v[1])),
                'C' => if (n == 6) d.add(.{ m.apply(v[0], v[1]), m.apply(v[2], v[3]), m.apply(v[4], v[5]) }, false),
                'Z', 'z' => try d.flush(hole),
                'A' => if (n == 1) {
                    m = rot(v[0], 0, 0).mul(m);
                },
                'G' => if (n == 7) {
                    const g = find(@intFromFloat(v[0])) orelse continue;
                    try d.run(g.s, Matrix.fromArray(v[1..7].*).mul(m), inv);
                },
                'R' => if (n == 3) {
                    const rest = it.rest();
                    const end = std.mem.indexOfScalar(u8, rest, ';') orelse rest.len;
                    const times: usize = @intFromFloat(@min(v[0], 16));
                    for (0..times) |k| {
                        try d.run(rest[0..end], rot(360 * @as(f64, @floatFromInt(k)) / v[0], v[1], v[2]).mul(m), inv);
                    }
                    it.index += end + @intFromBool(end < rest.len);
                },
                else => {},
            }
        }
    }

    fn rot(deg: f64, cx: f64, cy: f64) Matrix {
        const r = std.math.degreesToRadians(deg);
        const c = @cos(r);
        const s = @sin(r);
        return .{ .a = c, .b = s, .c = -s, .d = c, .e = cx - c * cx + s * cy, .f = cy - s * cx - c * cy };
    }

    fn add(d: *Dib, q: [3][2]f64, straight: bool) void {
        if (d.n == d.seg.len) return;
        d.seg[d.n] = q;
        d.line[d.n] = straight;
        d.n += 1;
    }

    fn lineTo(d: *Dib, q: [2]f64) void {
        d.add(.{ q, q, q }, true);
    }

    fn poly(d: *Dib, m: Matrix, v: []const f64, hole: bool) Allocator.Error!void {
        if (v.len < 6) return;
        d.n = 0;
        d.start = m.apply(v[0], v[1]);
        var k: usize = 2;
        while (k + 2 <= v.len) : (k += 2) d.lineTo(m.apply(v[k], v[k + 1]));
        try d.flush(hole);
    }

    fn ellipse(d: *Dib, m: Matrix, cx: f64, cy: f64, rx: f64, ry: f64, hole: bool) Allocator.Error!void {
        const kx = rx * kappa;
        const ky = ry * kappa;
        d.n = 0;
        d.start = m.apply(cx + rx, cy);
        d.add(.{ m.apply(cx + rx, cy + ky), m.apply(cx + kx, cy + ry), m.apply(cx, cy + ry) }, false);
        d.add(.{ m.apply(cx - kx, cy + ry), m.apply(cx - rx, cy + ky), m.apply(cx - rx, cy) }, false);
        d.add(.{ m.apply(cx - rx, cy - ky), m.apply(cx - kx, cy - ry), m.apply(cx, cy - ry) }, false);
        d.add(.{ m.apply(cx + kx, cy - ry), m.apply(cx + rx, cy - ky), m.apply(cx + rx, cy) }, false);
        try d.flush(hole);
    }

    /// Emite el contorno en curso: en positivo la tinta, en negativo los agujeros.
    fn flush(d: *Dib, hole: bool) Allocator.Error!void {
        const n = d.n;
        d.n = 0;
        if (n == 0) return;
        var area: f64 = 0;
        var q = d.start;
        for (d.seg[0..n]) |sg| for (sg) |e| {
            area += q[0] * e[1] - e[0] * q[1];
            q = e;
        };
        area += q[0] * d.start[1] - d.start[0] * q[1];
        const p = d.p;
        if ((area < 0) == hole) {
            try p.moveTo(d.gpa, d.start[0], d.start[1]);
            for (d.seg[0..n], d.line[0..n]) |sg, ln| {
                if (ln) try p.lineTo(d.gpa, sg[2][0], sg[2][1]) else try p.curveTo(d.gpa, sg[0][0], sg[0][1], sg[1][0], sg[1][1], sg[2][0], sg[2][1]);
            }
        } else {
            const e = d.seg[n - 1][2];
            try p.moveTo(d.gpa, e[0], e[1]);
            var k = n;
            while (k > 0) {
                k -= 1;
                const to = if (k > 0) d.seg[k - 1][2] else d.start;
                const sg = d.seg[k];
                if (d.line[k]) try p.lineTo(d.gpa, to[0], to[1]) else try p.curveTo(d.gpa, sg[1][0], sg[1][1], sg[0][0], sg[0][1], to[0], to[1]);
            }
        }
        try p.close(d.gpa);
    }
};

test "dingbats: Unicode" {
    const t = std.testing;
    for ([_][2]u32{ .{ 0x21, 0x2701 }, .{ 0x34, 0x2714 }, .{ 0x6C, 0x25CF }, .{ 0x7E, 0x275E }, .{ 0xA1, 0x2761 }, .{ 0xAC, 0x2460 }, .{ 0xB6, 0x2776 }, .{ 0xD4, 0x2794 }, .{ 0xD5, 0x2192 }, .{ 0xFE, 0x27BE }, .{ 0xF0, 0 }, .{ 0x80, 0 } }) |e| try t.expectEqual(e[1], unicodeOf(e[0]));
}

test "dingbats: todos los códigos dan un contorno dentro de su caja" {
    const gpa = std.testing.allocator;
    var prev: u32 = 0;
    for (glyphs) |g| {
        try std.testing.expect(g.code > prev);
        prev = g.code;
        try std.testing.expectEqual(@as(?u8, g.code), codeOf(g.name));
    }
    try std.testing.expectEqual(@as(?u8, 0x34), codeOf("a20"));
    try std.testing.expectEqual(@as(?u8, 0xD3), codeOf("a159"));
    try std.testing.expectEqual(@as(?u8, null), codeOf("four"));
    for (0..256) |code| {
        const w = advance(@intCast(code));
        var p = Path{};
        defer p.deinit(gpa);
        try outline(gpa, @intCast(code), &p);
        if (w == 0 or code == 0x20) {
            try std.testing.expect(p.isEmpty());
            continue;
        }
        try std.testing.expect(!p.isEmpty());
        const b = p.bounds();
        try std.testing.expect(b.x0 > -60 and b.x1 < w + 60 and b.y0 > -170 and b.y1 < 820);
    }
}
