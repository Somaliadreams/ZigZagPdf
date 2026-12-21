//! Declaraciones mínimas de Win32 que usa el visor (la std de Zig 0.15 casi no trae ninguna).
const std = @import("std");

pub const BOOL = i32;
pub const HANDLE = *anyopaque;
pub const HWND = *opaque {};
pub const HDC = *opaque {};
pub const HMENU = *opaque {};
pub const HINSTANCE = *opaque {};
pub const HGDIOBJ = *anyopaque;
pub const HBITMAP = *anyopaque;
pub const HFONT = *anyopaque;
pub const HBRUSH = *anyopaque;
pub const HCURSOR = *anyopaque;
pub const HICON = *anyopaque;
pub const HRGN = *anyopaque;
pub const WPARAM = usize;
pub const LPARAM = isize;
pub const LRESULT = isize;
pub const ATOM = u16;

pub const WNDPROC = *const fn (HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;

pub const POINT = extern struct { x: i32 = 0, y: i32 = 0 };
pub const RECT = extern struct { left: i32 = 0, top: i32 = 0, right: i32 = 0, bottom: i32 = 0 };

pub const MSG = extern struct {
    hwnd: ?HWND = null,
    message: u32 = 0,
    wParam: WPARAM = 0,
    lParam: LPARAM = 0,
    time: u32 = 0,
    pt: POINT = .{},
    lPrivate: u32 = 0,
};

pub const WNDCLASSEXW = extern struct {
    cbSize: u32 = @sizeOf(WNDCLASSEXW),
    style: u32 = 0,
    lpfnWndProc: WNDPROC,
    cbClsExtra: i32 = 0,
    cbWndExtra: i32 = 0,
    hInstance: ?HINSTANCE = null,
    hIcon: ?HICON = null,
    hCursor: ?HCURSOR = null,
    hbrBackground: ?HBRUSH = null,
    lpszMenuName: ?[*:0]const u16 = null,
    lpszClassName: [*:0]const u16,
    hIconSm: ?HICON = null,
};

pub const PAINTSTRUCT = extern struct {
    hdc: ?HDC = null,
    fErase: BOOL = 0,
    rcPaint: RECT = .{},
    fRestore: BOOL = 0,
    fIncUpdate: BOOL = 0,
    rgbReserved: [32]u8 = [_]u8{0} ** 32,
};

pub const SCROLLINFO = extern struct {
    cbSize: u32 = @sizeOf(SCROLLINFO),
    fMask: u32 = 0,
    nMin: i32 = 0,
    nMax: i32 = 0,
    nPage: u32 = 0,
    nPos: i32 = 0,
    nTrackPos: i32 = 0,
};

pub const BITMAPINFOHEADER = extern struct {
    biSize: u32 = @sizeOf(BITMAPINFOHEADER),
    biWidth: i32 = 0,
    biHeight: i32 = 0,
    biPlanes: u16 = 1,
    biBitCount: u16 = 32,
    biCompression: u32 = 0, // BI_RGB
    biSizeImage: u32 = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: u32 = 0,
    biClrImportant: u32 = 0,
};

pub const BITMAPINFO = extern struct {
    bmiHeader: BITMAPINFOHEADER = .{},
    bmiColors: [1]u32 = .{0},
};

pub const OPENFILENAMEW = extern struct {
    lStructSize: u32 = @sizeOf(OPENFILENAMEW),
    hwndOwner: ?HWND = null,
    hInstance: ?HINSTANCE = null,
    lpstrFilter: ?[*]const u16 = null,
    lpstrCustomFilter: ?[*]u16 = null,
    nMaxCustFilter: u32 = 0,
    nFilterIndex: u32 = 0,
    lpstrFile: [*]u16,
    nMaxFile: u32,
    lpstrFileTitle: ?[*]u16 = null,
    nMaxFileTitle: u32 = 0,
    lpstrInitialDir: ?[*:0]const u16 = null,
    lpstrTitle: ?[*:0]const u16 = null,
    Flags: u32 = 0,
    nFileOffset: u16 = 0,
    nFileExtension: u16 = 0,
    lpstrDefExt: ?[*:0]const u16 = null,
    lCustData: LPARAM = 0,
    lpfnHook: ?*anyopaque = null,
    lpTemplateName: ?[*:0]const u16 = null,
    pvReserved: ?*anyopaque = null,
    dwReserved: u32 = 0,
    FlagsEx: u32 = 0,
};

// Mensajes
pub const WM_CREATE = 0x0001;
pub const WM_DESTROY = 0x0002;
pub const WM_SIZE = 0x0005;
pub const WM_SETFOCUS = 0x0007;
pub const WM_KILLFOCUS = 0x0008;
pub const WM_PAINT = 0x000F;
pub const WM_CLOSE = 0x0010;
pub const WM_ERASEBKGND = 0x0014;
pub const WM_SETCURSOR = 0x0020;
pub const WM_SETFONT = 0x0030;
pub const WM_KEYDOWN = 0x0100;
pub const WM_KEYUP = 0x0101;
pub const WM_CHAR = 0x0102;
pub const WM_SYSKEYDOWN = 0x0104;
pub const WM_COMMAND = 0x0111;
pub const WM_TIMER = 0x0113;
pub const WM_HSCROLL = 0x0114;
pub const WM_VSCROLL = 0x0115;
pub const WM_CTLCOLOREDIT = 0x0133;
pub const WM_CTLCOLORLISTBOX = 0x0134;
pub const WM_MOUSEMOVE = 0x0200;
pub const WM_LBUTTONDOWN = 0x0201;
pub const WM_LBUTTONUP = 0x0202;
pub const WM_MBUTTONDOWN = 0x0207;
pub const WM_MOUSEWHEEL = 0x020A;
pub const WM_MOUSEHWHEEL = 0x020E;
pub const WM_CAPTURECHANGED = 0x0215;
pub const WM_DROPFILES = 0x0233;
pub const WM_DPICHANGED = 0x02E0;
pub const WM_APP = 0x8000;
pub const EM_SETSEL = 0x00B1;
pub const LB_ADDSTRING = 0x0180;
pub const LB_RESETCONTENT = 0x0184;
pub const LB_SETCURSEL = 0x0186;
pub const LB_GETCURSEL = 0x0188;
pub const LBN_SELCHANGE = 1;
pub const LBS_NOTIFY = 0x0001;
pub const LBS_NOINTEGRALHEIGHT = 0x0100;

// Estilos
pub const WS_OVERLAPPEDWINDOW = 0x00CF0000;
pub const WS_VISIBLE = 0x10000000;
pub const WS_CHILD = 0x40000000;
pub const WS_CLIPCHILDREN = 0x02000000;
pub const WS_VSCROLL = 0x00200000;
pub const WS_HSCROLL = 0x00100000;
pub const WS_BORDER = 0x00800000;
pub const WS_TABSTOP = 0x00010000;
pub const WS_EX_ACCEPTFILES = 0x00000010;
pub const WS_EX_CLIENTEDGE = 0x00000200;
pub const ES_AUTOHSCROLL = 0x0080;
pub const CS_HREDRAW = 0x0002;
pub const CS_VREDRAW = 0x0001;
pub const CS_DBLCLKS = 0x0008;
pub const CW_USEDEFAULT: i32 = @bitCast(@as(u32, 0x80000000));
pub const SW_SHOW = 5;
pub const SW_HIDE = 0;

// Barras de desplazamiento
pub const SB_HORZ = 0;
pub const SB_VERT = 1;
pub const SIF_RANGE = 0x1;
pub const SIF_PAGE = 0x2;
pub const SIF_POS = 0x4;
pub const SIF_DISABLENOSCROLL = 0x8;
pub const SIF_TRACKPOS = 0x10;
pub const SIF_ALL = 0x17;
pub const SB_LINEUP = 0;
pub const SB_LINEDOWN = 1;
pub const SB_PAGEUP = 2;
pub const SB_PAGEDOWN = 3;
pub const SB_THUMBPOSITION = 4;
pub const SB_THUMBTRACK = 5;
pub const SB_TOP = 6;
pub const SB_BOTTOM = 7;

// Teclas
pub const VK_BACK = 0x08;
pub const VK_TAB = 0x09;
pub const VK_RETURN = 0x0D;
pub const VK_SHIFT = 0x10;
pub const VK_CONTROL = 0x11;
pub const VK_ESCAPE = 0x1B;
pub const VK_SPACE = 0x20;
pub const VK_PRIOR = 0x21;
pub const VK_NEXT = 0x22;
pub const VK_END = 0x23;
pub const VK_HOME = 0x24;
pub const VK_LEFT = 0x25;
pub const VK_UP = 0x26;
pub const VK_RIGHT = 0x27;
pub const VK_DOWN = 0x28;
pub const VK_ADD = 0x6B;
pub const VK_SUBTRACT = 0x6D;
pub const VK_NUMPAD0 = 0x60;
pub const VK_F3 = 0x72;
pub const VK_F5 = 0x74;
pub const VK_F9 = 0x78;
pub const VK_F11 = 0x7A;
pub const VK_OEM_PLUS = 0xBB;
pub const VK_OEM_MINUS = 0xBD;

// Menús
pub const MF_STRING = 0x0;
pub const MF_POPUP = 0x10;
pub const MF_SEPARATOR = 0x800;
pub const MF_CHECKED = 0x8;
pub const MF_UNCHECKED = 0x0;
pub const MF_BYCOMMAND = 0x0;

// GDI
pub const SRCCOPY = 0x00CC0020;
pub const DIB_RGB_COLORS = 0;
pub const HALFTONE = 4;
pub const COLORONCOLOR = 3;
pub const TRANSPARENT = 1;
pub const DT_LEFT = 0x0;
pub const DT_RIGHT = 0x2;
pub const DT_CENTER = 0x1;
pub const DT_VCENTER = 0x4;
pub const DT_SINGLELINE = 0x20;
pub const DT_NOPREFIX = 0x800;
pub const DT_END_ELLIPSIS = 0x8000;
pub const FW_NORMAL = 400;
pub const FW_SEMIBOLD = 600;
pub const DEFAULT_CHARSET = 1;
pub const CLEARTYPE_QUALITY = 5;

pub const MB_OK = 0x0;
pub const MB_ICONERROR = 0x10;
pub const MB_ICONINFORMATION = 0x40;

pub const IDC_ARROW: usize = 32512;
pub const IDC_IBEAM: usize = 32513;
pub const IDC_WAIT: usize = 32514;
pub const IDC_SIZEALL: usize = 32646;
pub const IDC_HAND: usize = 32649;
pub const IDI_APPLICATION: usize = 32512;

pub const OFN_FILEMUSTEXIST = 0x1000;
pub const OFN_PATHMUSTEXIST = 0x800;
pub const OFN_EXPLORER = 0x80000;

pub const GWLP_WNDPROC: i32 = -4;
pub const SWP_NOZORDER = 0x4;
pub const SWP_NOACTIVATE = 0x10;
pub const SPI_GETWORKAREA = 0x0030;
pub const HTCLIENT = 1;
pub const MK_CONTROL = 0x8;
pub const MK_SHIFT = 0x4;

// user32
pub extern "user32" fn RegisterClassExW(*const WNDCLASSEXW) callconv(.winapi) ATOM;
pub extern "user32" fn CreateWindowExW(ex: u32, cls: [*:0]const u16, name: [*:0]const u16, style: u32, x: i32, y: i32, w: i32, h: i32, parent: ?HWND, menu: ?HMENU, inst: ?HINSTANCE, param: ?*anyopaque) callconv(.winapi) ?HWND;
pub extern "user32" fn DestroyWindow(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn DefWindowProcW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn CallWindowProcW(WNDPROC, HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn GetMessageW(*MSG, ?HWND, u32, u32) callconv(.winapi) BOOL;
pub extern "user32" fn TranslateMessage(*const MSG) callconv(.winapi) BOOL;
pub extern "user32" fn DispatchMessageW(*const MSG) callconv(.winapi) LRESULT;
pub extern "user32" fn PostQuitMessage(i32) callconv(.winapi) void;
pub extern "user32" fn PostMessageW(?HWND, u32, WPARAM, LPARAM) callconv(.winapi) BOOL;
pub extern "user32" fn SendMessageW(HWND, u32, WPARAM, LPARAM) callconv(.winapi) LRESULT;
pub extern "user32" fn BeginPaint(HWND, *PAINTSTRUCT) callconv(.winapi) ?HDC;
pub extern "user32" fn EndPaint(HWND, *const PAINTSTRUCT) callconv(.winapi) BOOL;
pub extern "user32" fn InvalidateRect(?HWND, ?*const RECT, BOOL) callconv(.winapi) BOOL;
pub extern "user32" fn UpdateWindow(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn ShowWindow(HWND, i32) callconv(.winapi) BOOL;
pub extern "user32" fn GetClientRect(HWND, *RECT) callconv(.winapi) BOOL;
pub extern "user32" fn GetWindowRect(HWND, *RECT) callconv(.winapi) BOOL;
pub extern "user32" fn SetWindowPos(HWND, ?HWND, i32, i32, i32, i32, u32) callconv(.winapi) BOOL;
pub extern "user32" fn MoveWindow(HWND, i32, i32, i32, i32, BOOL) callconv(.winapi) BOOL;
pub extern "user32" fn SetScrollInfo(HWND, i32, *const SCROLLINFO, BOOL) callconv(.winapi) i32;
pub extern "user32" fn GetScrollInfo(HWND, i32, *SCROLLINFO) callconv(.winapi) BOOL;
pub extern "user32" fn ShowScrollBar(HWND, i32, BOOL) callconv(.winapi) BOOL;
pub extern "user32" fn SetTimer(?HWND, usize, u32, ?*anyopaque) callconv(.winapi) usize;
pub extern "user32" fn KillTimer(?HWND, usize) callconv(.winapi) BOOL;
pub extern "user32" fn LoadCursorW(?HINSTANCE, usize) callconv(.winapi) ?HCURSOR;
pub extern "user32" fn LoadIconW(?HINSTANCE, usize) callconv(.winapi) ?HICON;
pub extern "user32" fn SetCursor(?HCURSOR) callconv(.winapi) ?HCURSOR;
pub extern "user32" fn MessageBoxW(?HWND, [*:0]const u16, [*:0]const u16, u32) callconv(.winapi) i32;
pub extern "user32" fn SetWindowTextW(HWND, [*:0]const u16) callconv(.winapi) BOOL;
pub extern "user32" fn GetWindowTextW(HWND, [*]u16, i32) callconv(.winapi) i32;
pub extern "user32" fn SetFocus(?HWND) callconv(.winapi) ?HWND;
pub extern "user32" fn GetFocus() callconv(.winapi) ?HWND;
pub extern "user32" fn GetKeyState(i32) callconv(.winapi) i16;
pub extern "user32" fn CreateMenu() callconv(.winapi) ?HMENU;
pub extern "user32" fn CreatePopupMenu() callconv(.winapi) ?HMENU;
pub extern "user32" fn AppendMenuW(HMENU, u32, usize, ?[*:0]const u16) callconv(.winapi) BOOL;
pub extern "user32" fn SetMenu(HWND, ?HMENU) callconv(.winapi) BOOL;
pub extern "user32" fn CheckMenuItem(HMENU, u32, u32) callconv(.winapi) u32;
pub extern "user32" fn GetDC(?HWND) callconv(.winapi) ?HDC;
pub extern "user32" fn ReleaseDC(?HWND, HDC) callconv(.winapi) i32;
pub extern "user32" fn ScreenToClient(HWND, *POINT) callconv(.winapi) BOOL;
pub extern "user32" fn PrintWindow(HWND, HDC, u32) callconv(.winapi) BOOL;
pub extern "user32" fn ClientToScreen(HWND, *POINT) callconv(.winapi) BOOL;
pub extern "user32" fn GetCursorPos(*POINT) callconv(.winapi) BOOL;
pub extern "user32" fn SetWindowLongPtrW(HWND, i32, isize) callconv(.winapi) isize;
pub extern "user32" fn SetCapture(HWND) callconv(.winapi) ?HWND;
pub extern "user32" fn ReleaseCapture() callconv(.winapi) BOOL;
pub extern "user32" fn IsWindowVisible(HWND) callconv(.winapi) BOOL;
pub extern "user32" fn FillRect(HDC, *const RECT, HBRUSH) callconv(.winapi) i32;
pub extern "user32" fn DrawTextW(HDC, [*]const u16, i32, *RECT, u32) callconv(.winapi) i32;
pub extern "user32" fn SystemParametersInfoW(u32, u32, ?*anyopaque, u32) callconv(.winapi) BOOL;
pub extern "user32" fn GetDpiForWindow(HWND) callconv(.winapi) u32;

// gdi32
pub extern "gdi32" fn CreateDIBSection(?HDC, *const BITMAPINFO, u32, *?*anyopaque, ?HANDLE, u32) callconv(.winapi) ?HBITMAP;
pub extern "gdi32" fn CreateCompatibleDC(?HDC) callconv(.winapi) ?HDC;
pub extern "gdi32" fn DeleteDC(HDC) callconv(.winapi) BOOL;
pub extern "gdi32" fn SelectObject(HDC, HGDIOBJ) callconv(.winapi) ?HGDIOBJ;
pub extern "gdi32" fn DeleteObject(HGDIOBJ) callconv(.winapi) BOOL;
pub extern "gdi32" fn BitBlt(HDC, i32, i32, i32, i32, ?HDC, i32, i32, u32) callconv(.winapi) BOOL;
pub extern "gdi32" fn StretchDIBits(HDC, i32, i32, i32, i32, i32, i32, i32, i32, *const anyopaque, *const BITMAPINFO, u32, u32) callconv(.winapi) i32;
pub extern "gdi32" fn SetStretchBltMode(HDC, i32) callconv(.winapi) i32;
pub extern "gdi32" fn SetBrushOrgEx(HDC, i32, i32, ?*POINT) callconv(.winapi) BOOL;
pub extern "gdi32" fn GdiFlush() callconv(.winapi) BOOL;
pub extern "gdi32" fn CreateFontW(h: i32, w: i32, esc: i32, orient: i32, weight: i32, italic: u32, underline: u32, strike: u32, charset: u32, outprec: u32, clipprec: u32, quality: u32, pitch: u32, face: [*:0]const u16) callconv(.winapi) ?HFONT;
pub extern "gdi32" fn SetTextColor(HDC, u32) callconv(.winapi) u32;
pub extern "gdi32" fn SetBkMode(HDC, i32) callconv(.winapi) i32;
pub extern "gdi32" fn CreateSolidBrush(u32) callconv(.winapi) ?HBRUSH;
pub extern "gdi32" fn IntersectClipRect(HDC, i32, i32, i32, i32) callconv(.winapi) i32;
pub extern "gdi32" fn SelectClipRgn(HDC, ?HRGN) callconv(.winapi) i32;

// kernel32
pub extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) ?HINSTANCE;
pub extern "kernel32" fn LoadLibraryW([*:0]const u16) callconv(.winapi) ?HINSTANCE;
pub extern "kernel32" fn GetProcAddress(HINSTANCE, [*:0]const u8) callconv(.winapi) ?*anyopaque;

// comdlg32
pub extern "comdlg32" fn GetOpenFileNameW(*OPENFILENAMEW) callconv(.winapi) BOOL;

pub inline fn L(comptime s: []const u8) [:0]const u16 {
    return comptime blk: {
        @setEvalBranchQuota(100000);
        break :blk std.unicode.utf8ToUtf16LeStringLiteral(s);
    };
}

pub inline fn loword(x: anytype) u16 {
    return @truncate(@as(usize, @bitCast(@as(isize, @intCast(x)))));
}
pub inline fn hiword(x: anytype) u16 {
    return @truncate(@as(usize, @bitCast(@as(isize, @intCast(x)))) >> 16);
}
/// Coordenadas con signo empaquetadas en lParam (GET_X_LPARAM / GET_Y_LPARAM).
pub inline fn xParam(lp: LPARAM) i32 {
    return @as(i16, @bitCast(loword(lp)));
}
pub inline fn yParam(lp: LPARAM) i32 {
    return @as(i16, @bitCast(hiword(lp)));
}
pub inline fn rgb(r: u8, g: u8, b: u8) u32 {
    return @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16);
}
pub inline fn keyDown(vk: i32) bool {
    return GetKeyState(vk) < 0;
}

// shell32 se carga en tiempo de ejecución para no tocar build.zig.
pub const Shell = struct {
    DragAcceptFiles: ?*const fn (HWND, BOOL) callconv(.winapi) void = null,
    DragQueryFileW: ?*const fn (HANDLE, u32, ?[*]u16, u32) callconv(.winapi) u32 = null,
    DragFinish: ?*const fn (HANDLE) callconv(.winapi) void = null,
    ShellExecuteW: ?*const fn (?HWND, ?[*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, i32) callconv(.winapi) ?HINSTANCE = null,

    pub fn load() Shell {
        var s: Shell = .{};
        const lib = LoadLibraryW(L("shell32.dll")) orelse return s;
        s.DragAcceptFiles = @ptrCast(GetProcAddress(lib, "DragAcceptFiles"));
        s.DragQueryFileW = @ptrCast(GetProcAddress(lib, "DragQueryFileW"));
        s.DragFinish = @ptrCast(GetProcAddress(lib, "DragFinish"));
        s.ShellExecuteW = @ptrCast(GetProcAddress(lib, "ShellExecuteW"));
        return s;
    }
};

/// Activa el modo DPI por monitor (v2) si el sistema lo tiene; si no, el de todo el sistema.
pub fn enableDpiAwareness() void {
    const u = GetModuleHandleW(L("user32.dll")) orelse return;
    if (GetProcAddress(u, "SetProcessDpiAwarenessContext")) |p| {
        const f: *const fn (isize) callconv(.winapi) BOOL = @ptrCast(p);
        if (f(-4) != 0) return; // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2
        if (f(-3) != 0) return;
    }
    if (GetProcAddress(u, "SetProcessDPIAware")) |p| {
        const f: *const fn () callconv(.winapi) BOOL = @ptrCast(p);
        _ = f();
    }
}

/// DPI de la ventana (96 si el sistema no tiene GetDpiForWindow).
pub fn dpiOf(h: HWND) u32 {
    const S = struct {
        var f: ?*const fn (HWND) callconv(.winapi) u32 = null;
        var tried = false;
    };
    if (!S.tried) {
        S.tried = true;
        if (GetModuleHandleW(L("user32.dll"))) |u| S.f = @ptrCast(GetProcAddress(u, "GetDpiForWindow"));
    }
    if (S.f) |f| {
        const d = f(h);
        if (d > 0) return d;
    }
    return 96;
}
