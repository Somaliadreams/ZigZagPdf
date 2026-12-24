//! Manejador de seguridad estándar: RC4 (40-128 bits), AES-128 (AESV2) y AES-256 (AESV3, R5/R6).
//! Solo con contraseña de usuario vacía o la indicada en ZPDF_PASSWORD.
const std = @import("std");
const syn = @import("syntax.zig");
const Md5 = std.crypto.hash.Md5;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha384 = std.crypto.hash.sha2.Sha384;
const Sha512 = std.crypto.hash.sha2.Sha512;
const Aes128 = std.crypto.core.aes.Aes128;
const Aes256 = std.crypto.core.aes.Aes256;

const PAD = [32]u8{ 0x28, 0xBF, 0x4E, 0x5E, 0x4E, 0x75, 0x8A, 0x41, 0x64, 0x00, 0x4E, 0x56, 0xFF, 0xFA, 0x01, 0x08, 0x2E, 0x2E, 0x00, 0xB6, 0xD0, 0x68, 0x3E, 0x80, 0x2F, 0x0C, 0xA9, 0xFE, 0x64, 0x53, 0x69, 0x7A };

pub const Method = enum { none, rc4, aesv2, aesv3 };

const Rc4 = struct {
    s: [256]u8,
    i: u8 = 0,
    j: u8 = 0,
    fn init(key: []const u8) Rc4 {
        var r = Rc4{ .s = undefined };
        for (0..256) |k| r.s[k] = @intCast(k);
        var j: u8 = 0;
        for (0..256) |k| {
            j = j +% r.s[k] +% key[k % key.len];
            std.mem.swap(u8, &r.s[k], &r.s[j]);
        }
        return r;
    }
    fn apply(r: *Rc4, data: []u8) void {
        for (data) |*b| {
            r.i +%= 1;
            r.j +%= r.s[r.i];
            std.mem.swap(u8, &r.s[r.i], &r.s[r.j]);
            b.* ^= r.s[r.s[r.i] +% r.s[r.j]];
        }
    }
};

pub const Crypt = struct {
    key: [32]u8 = undefined,
    key_len: usize = 5,
    r: i64 = 2,
    stm: Method = .rc4,
    str: Method = .rc4,
    /// adjuntos (/EFF); sin él, como los demás streams
    eff: Method = .rc4,
    /// filtros de /CF, para los streams que nombran el suyo con /Filter /Crypt
    named: [8]Named = undefined,
    nnamed: usize = 0,
    encrypt_metadata: bool = true,
    encrypt_obj: u32 = 0,
    /// La contraseña vacía no vale, pero /StmF y /StrF son /Identity: el documento va sin cifrar
    /// y solo quedan cerrados los streams con filtro propio (los adjuntos).
    locked: bool = false,

    const Named = struct { name: []const u8, method: Method };

    pub fn deinit(self: *Crypt, gpa: std.mem.Allocator) void {
        for (self.named[0..self.nnamed]) |n| gpa.free(n.name);
        gpa.destroy(self);
    }

    pub fn init(gpa: std.mem.Allocator, doc: anytype, ed: syn.Dict, id0: []const u8) !*Crypt {
        const filter = doc.resolve(ed.get("Filter") orelse syn.Obj.null);
        if (!filter.isName("Standard")) return error.Unsupported;
        const c = try gpa.create(Crypt);
        c.* = .{};
        errdefer c.deinit(gpa);
        const v = doc.resolve(ed.get("V") orelse syn.Obj{ .int = 0 }).asInt() orelse 0;
        c.r = doc.resolve(ed.get("R") orelse syn.Obj{ .int = 2 }).asInt() orelse 2;
        var length = doc.resolve(ed.get("Length") orelse syn.Obj{ .int = 40 }).asInt() orelse 40;
        if (length < 40 or length > 256) length = 40;
        if (ed.get("EncryptMetadata")) |em| c.encrypt_metadata = doc.resolve(em).getBool() orelse true;
        c.stm = .rc4;
        c.str = .rc4;
        var only_files = false;
        if (v >= 4) {
            const cf = doc.resolve(ed.get("CF") orelse syn.Obj.null).getDict();
            const stmf = doc.resolve(ed.get("StmF") orelse syn.Obj.null).getName() orelse "Identity";
            const strf = doc.resolve(ed.get("StrF") orelse syn.Obj.null).getName() orelse "Identity";
            only_files = std.mem.eql(u8, stmf, "Identity") and std.mem.eql(u8, strf, "Identity");
            if (cf) |d| for (d.entries) |e| {
                if (c.nnamed == c.named.len) break;
                var other = length; // (la longitud de la clave la dan los que se usan)
                // (nombre propio: el diccionario puede venir de un object stream que se suelta al acabar)
                c.named[c.nnamed] = .{ .name = try gpa.dupe(u8, e.key), .method = methodFor(doc, cf, e.key, &other) };
                c.nnamed += 1;
            };
            c.eff = methodFor(doc, cf, doc.resolve(ed.get("EFF") orelse syn.Obj.null).getName() orelse stmf, &length);
            c.stm = methodFor(doc, cf, stmf, &length);
            c.str = methodFor(doc, cf, strf, &length);
        }
        c.authenticate(doc, ed, id0, length) catch |err| {
            if (!only_files) return err;
            c.locked = true;
        };
        return c;
    }

    /// Comprueba la contraseña y calcula la clave del fichero.
    fn authenticate(c: *Crypt, doc: anytype, ed: syn.Dict, id0: []const u8, length: i64) !void {
        const O = doc.resolve(ed.get("O") orelse syn.Obj.null).getString() orelse return error.Unsupported;
        const U = doc.resolve(ed.get("U") orelse syn.Obj.null).getString() orelse return error.Unsupported;
        const P: i64 = doc.resolve(ed.get("P") orelse syn.Obj{ .int = 0 }).asInt() orelse 0;
        const pw = password();
        if (c.r >= 5) {
            const OE = doc.resolve(ed.get("OE") orelse syn.Obj.null).getString() orelse "";
            const UE = doc.resolve(ed.get("UE") orelse syn.Obj.null).getString() orelse "";
            if (U.len < 48 or O.len < 48) return error.Unsupported;
            c.key_len = 32;
            if (eqHash(c.r, pw, U[32..40], "", U[0..32])) {
                var ik: [32]u8 = undefined;
                hash2B(c.r, pw, U[40..48], "", &ik);
                if (UE.len < 32) return error.Unsupported;
                aes256CbcNoIvDecrypt(&ik, UE[0..32], c.key[0..32]);
            } else if (eqHash(c.r, pw, O[32..40], U[0..48], O[0..32])) {
                var ik: [32]u8 = undefined;
                hash2B(c.r, pw, O[40..48], U[0..48], &ik);
                if (OE.len < 32) return error.Unsupported;
                aes256CbcNoIvDecrypt(&ik, OE[0..32], c.key[0..32]);
            } else return error.BadPassword;
            return;
        }
        c.key_len = @intCast(std.math.clamp(@divTrunc(length, 8), 5, 16));
        if (c.r == 2) c.key_len = 5;
        // Contraseña de usuario
        if (c.computeKey(pw, O, P, id0) and c.checkUser(U, id0)) return;
        // Contraseña de propietario: recupera la de usuario
        var okey: [16]u8 = undefined;
        var h: [16]u8 = undefined;
        var padded: [32]u8 = undefined;
        padPw(pw, &padded);
        Md5.hash(&padded, &h, .{});
        if (c.r >= 3) {
            for (0..50) |_| Md5.hash(h[0..c.key_len], &h, .{});
        }
        @memcpy(okey[0..c.key_len], h[0..c.key_len]);
        var upw = [_]u8{0} ** 32;
        const no = @min(32, O.len);
        @memcpy(upw[0..no], O[0..no]);
        if (c.r == 2) {
            var rc = Rc4.init(okey[0..c.key_len]);
            rc.apply(&upw);
        } else {
            var i: i32 = 19;
            while (i >= 0) : (i -= 1) {
                var k2: [16]u8 = undefined;
                for (0..c.key_len) |k| k2[k] = okey[k] ^ @as(u8, @intCast(i));
                var rc = Rc4.init(k2[0..c.key_len]);
                rc.apply(&upw);
            }
        }
        if (c.computeKey(&upw, O, P, id0) and c.checkUser(U, id0)) return;
        return error.BadPassword;
    }

    fn methodFor(doc: anytype, cf: ?syn.Dict, name: []const u8, length: *i64) Method {
        if (std.mem.eql(u8, name, "Identity")) return .none;
        const d = cf orelse return .rc4;
        const f = doc.resolve(d.get(name) orelse return .rc4).getDict() orelse return .rc4;
        const cfm = doc.resolve(f.get("CFM") orelse syn.Obj.null).getName() orelse "None";
        if (f.get("Length")) |l| {
            if (doc.resolve(l).asInt()) |lv| length.* = if (lv <= 32) @max(lv, 0) * 8 else lv;
        }
        if (std.mem.eql(u8, cfm, "AESV2")) return .aesv2;
        if (std.mem.eql(u8, cfm, "AESV3")) return .aesv3;
        if (std.mem.eql(u8, cfm, "V2")) return .rc4;
        return .none;
    }

    fn password() []const u8 {
        const S = struct {
            var buf: [128]u8 = undefined;
            var len: usize = 0;
            var once = std.once(load);
            fn load() void {
                const v = std.process.getEnvVarOwned(@import("heap.zig").page, "ZPDF_PASSWORD") catch return;
                len = @min(v.len, buf.len);
                @memcpy(buf[0..len], v[0..len]);
            }
        };
        S.once.call();
        return S.buf[0..S.len];
    }

    fn padPw(pw: []const u8, out: *[32]u8) void {
        const n = @min(pw.len, 32);
        @memcpy(out[0..n], pw[0..n]);
        @memcpy(out[n..32], PAD[0 .. 32 - n]);
    }

    fn computeKey(self: *Crypt, pw: []const u8, O: []const u8, P: i64, id0: []const u8) bool {
        var padded: [32]u8 = undefined;
        padPw(pw, &padded);
        var h = Md5.init(.{});
        h.update(&padded);
        h.update(O[0..@min(32, O.len)]);
        const p32: u32 = @truncate(@as(u64, @bitCast(P)));
        var pb: [4]u8 = undefined;
        std.mem.writeInt(u32, &pb, p32, .little);
        h.update(&pb);
        h.update(id0);
        if (self.r >= 4 and !self.encrypt_metadata) h.update(&[_]u8{ 0xFF, 0xFF, 0xFF, 0xFF });
        var d: [16]u8 = undefined;
        h.final(&d);
        if (self.r >= 3) {
            for (0..50) |_| Md5.hash(d[0..self.key_len], &d, .{});
        }
        @memcpy(self.key[0..self.key_len], d[0..self.key_len]);
        return true;
    }

    fn checkUser(self: *Crypt, U: []const u8, id0: []const u8) bool {
        const key = self.key[0..self.key_len];
        if (self.r == 2) {
            var x = PAD;
            var rc = Rc4.init(key);
            rc.apply(&x);
            return U.len >= 32 and std.mem.eql(u8, &x, U[0..32]);
        }
        var h = Md5.init(.{});
        h.update(&PAD);
        h.update(id0);
        var x: [16]u8 = undefined;
        h.final(&x);
        for (0..20) |i| {
            var k2: [16]u8 = undefined;
            for (0..key.len) |k| k2[k] = key[k] ^ @as(u8, @intCast(i));
            var rc = Rc4.init(k2[0..key.len]);
            rc.apply(&x);
        }
        return U.len >= 16 and std.mem.eql(u8, &x, U[0..16]);
    }

    fn objKey(self: *const Crypt, ref: syn.Ref, aes: bool, out: *[16]u8) usize {
        var h = Md5.init(.{});
        h.update(self.key[0..self.key_len]);
        const b = [5]u8{ @truncate(ref.num), @truncate(ref.num >> 8), @truncate(ref.num >> 16), @truncate(ref.gen), @truncate(ref.gen >> 8) };
        h.update(&b);
        if (aes) h.update("sAlT");
        var d: [16]u8 = undefined;
        h.final(&d);
        out.* = d;
        return @min(self.key_len + 5, 16);
    }

    /// Descifra en el sitio; devuelve el trozo válido (AES quita IV y relleno).
    fn decryptInPlace(self: *const Crypt, m: Method, ref: syn.Ref, data: []u8) []u8 {
        switch (m) {
            .none => return data,
            .rc4 => {
                var k: [16]u8 = undefined;
                const n = self.objKey(ref, false, &k);
                var rc = Rc4.init(k[0..n]);
                rc.apply(data);
                return data;
            },
            .aesv2 => {
                var k: [16]u8 = undefined;
                _ = self.objKey(ref, true, &k);
                return aesCbcDecrypt(Aes128, k, data);
            },
            .aesv3 => {
                var k: [32]u8 = undefined;
                @memcpy(&k, self.key[0..32]);
                return aesCbcDecrypt(Aes256, k, data);
            },
        }
    }

    pub fn decryptStringCb(ctx: *const anyopaque, ref: syn.Ref, data: []u8) []u8 {
        const self: *const Crypt = @ptrCast(@alignCast(ctx));
        return self.decryptInPlace(self.str, ref, data);
    }

    pub fn needsStreamDecrypt(self: *const Crypt, s: *const syn.Stream) bool {
        return self.streamMethod(s) != .none;
    }

    /// Cifrado de un stream (sin resolver referencias: se llama desde varios hilos).
    fn streamMethod(self: *const Crypt, s: *const syn.Stream) Method {
        if (s.ref.num == 0) return .none;
        var m = self.stm;
        if (s.dict.get("Type")) |t| {
            if (t.isName("XRef")) return .none;
            if (t.isName("Metadata") and !self.encrypt_metadata) return .none;
            if (t.isName("EmbeddedFile")) m = self.eff;
        }
        // /Filter /Crypt: el que diga su /Name; sin él, /Identity
        if (s.dict.get("Filter")) |f| {
            const parms = s.dict.get("DecodeParms") orelse syn.Obj.null;
            if (f.isName("Crypt")) return self.namedMethod(parms);
            if (f.getArray()) |a| {
                if (a.len > 0 and a[0].isName("Crypt")) {
                    const pa = parms.getArray() orelse return self.namedMethod(parms);
                    return self.namedMethod(if (pa.len > 0) pa[0] else syn.Obj.null);
                }
            }
        }
        return m;
    }

    fn namedMethod(self: *const Crypt, parms: syn.Obj) Method {
        const d = parms.getDict() orelse return .none;
        const name = (d.get("Name") orelse return .none).getName() orelse return .none;
        for (self.named[0..self.nnamed]) |n| {
            if (std.mem.eql(u8, n.name, name)) return n.method;
        }
        return .none;
    }

    pub fn decryptStream(self: *const Crypt, alloc: std.mem.Allocator, s: *const syn.Stream) ![]u8 {
        // (sin la contraseña no hay clave)
        if (self.locked) return error.Encrypted;
        const buf = try alloc.dupe(u8, s.raw);
        const r = self.decryptInPlace(self.streamMethod(s), s.ref, buf);
        if (r.ptr != buf.ptr) std.mem.copyForwards(u8, buf[0..r.len], r);
        if (r.len == buf.len) return buf;
        if (alloc.resize(buf, r.len)) return buf[0..r.len];
        const e = try alloc.dupe(u8, buf[0..r.len]);
        alloc.free(buf);
        return e;
    }
};

fn aesCbcDecrypt(comptime A: type, key: [A.key_bits / 8]u8, data: []u8) []u8 {
    if (data.len < 32 or data.len % 16 != 0) {
        if (data.len < 16) return data[0..0];
    }
    const ctx = A.initDec(key);
    var prev: [16]u8 = data[0..16].*;
    const nblocks = (data.len - 16) / 16;
    var i: usize = 0;
    while (i < nblocks) : (i += 1) {
        const src: *const [16]u8 = data[16 + i * 16 ..][0..16];
        const cur = src.*;
        var dst: [16]u8 = undefined;
        ctx.decrypt(&dst, &cur);
        for (0..16) |k| dst[k] ^= prev[k];
        @memcpy(data[i * 16 ..][0..16], &dst);
        prev = cur;
    }
    var n = nblocks * 16;
    if (n > 0) {
        const pad = data[n - 1];
        if (pad >= 1 and pad <= 16 and pad <= n) n -= pad;
    }
    return data[0..n];
}

fn aes256CbcNoIvDecrypt(key: *const [32]u8, in: []const u8, out: []u8) void {
    const ctx = Aes256.initDec(key.*);
    var prev = [_]u8{0} ** 16;
    var i: usize = 0;
    while (i + 16 <= in.len) : (i += 16) {
        const cur: [16]u8 = in[i..][0..16].*;
        var dst: [16]u8 = undefined;
        ctx.decrypt(&dst, &cur);
        for (0..16) |k| dst[k] ^= prev[k];
        @memcpy(out[i..][0..16], &dst);
        prev = cur;
    }
}

fn eqHash(r: i64, pw: []const u8, salt: []const u8, udata: []const u8, expect: []const u8) bool {
    var h: [32]u8 = undefined;
    hash2B(r, pw, salt, udata, &h);
    return std.mem.eql(u8, &h, expect);
}

/// Algoritmo 2.B de ISO 32000-2 (R6); con R5, SHA-256 simple.
fn hash2B(r: i64, pw_in: []const u8, salt: []const u8, udata: []const u8, out: *[32]u8) void {
    const pw = pw_in[0..@min(pw_in.len, 127)];
    var k: [64]u8 = undefined;
    var klen: usize = 32;
    {
        var h = Sha256.init(.{});
        h.update(pw);
        h.update(salt);
        h.update(udata);
        h.final(k[0..32]);
    }
    if (r == 5) {
        @memcpy(out, k[0..32]);
        return;
    }
    var buf: [64 * (127 + 64 + 48)]u8 = undefined;
    var round: u32 = 0;
    while (true) {
        const unit = pw.len + klen + udata.len;
        var n: usize = 0;
        for (0..64) |_| {
            @memcpy(buf[n..][0..pw.len], pw);
            n += pw.len;
            @memcpy(buf[n..][0..klen], k[0..klen]);
            n += klen;
            @memcpy(buf[n..][0..udata.len], udata);
            n += udata.len;
        }
        _ = unit;
        // AES-128-CBC con clave K[0..16] e IV K[16..32], sin relleno
        const ctx = Aes128.initEnc(k[0..16].*);
        var iv: [16]u8 = k[16..32].*;
        var i: usize = 0;
        while (i < n) : (i += 16) {
            var blk: [16]u8 = buf[i..][0..16].*;
            for (0..16) |q| blk[q] ^= iv[q];
            var dst: [16]u8 = undefined;
            ctx.encrypt(&dst, &blk);
            @memcpy(buf[i..][0..16], &dst);
            iv = dst;
        }
        const e = buf[0..n];
        var sum: u32 = 0;
        for (e[0..16]) |b| sum += b;
        switch (sum % 3) {
            0 => {
                Sha256.hash(e, k[0..32], .{});
                klen = 32;
            },
            1 => {
                Sha384.hash(e, k[0..48], .{});
                klen = 48;
            },
            else => {
                Sha512.hash(e, k[0..64], .{});
                klen = 64;
            },
        }
        round += 1;
        if (round >= 64 and e[n - 1] <= round - 32) break;
        if (round > 2000) break;
    }
    @memcpy(out, k[0..32]);
}
