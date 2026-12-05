#!/usr/bin/env luajit
--[[
  fshot.lua - Screen and window capture to PNG without external tools (LuaJIT + FFI).

  Features:
    - Full virtual desktop capture across monitors, including negative coordinates.
    - Region capture in physical pixels (--region X,Y,W,H).
    - Interactive capture (--select) over a frozen, dimmed desktop: drag a region or
      click the highlighted window under the cursor; Esc or right-click cancels.
    - Global hotkey (--hotkey, default Ctrl+Alt+A) that opens the selector from
      any app, including over RDP from a Mac (Control+Option+A). A tray icon
      shows each result as a notification and offers Capture, Open captures
      folder, and Quit (--no-tray to omit it).
    - Annotation editor (--edit) with rectangle, ellipse, arrow, text, highlight,
      pixelating redaction, crop, and move tools, palette, line width, undo/redo,
      and save/copy actions. Move selects a shape to drag, resize, delete, or
      nudge with the arrow keys.
    - Window capture by title or process substring (--window TEXT), or of the
      foreground window (--active-window), using PrintWindow so occluded windows are
      rendered, with a screen-blit fallback when that fails.
    - PNG encoding in-process: zlib when a zlib library is available, otherwise valid
      stored-deflate blocks, so there is never an external dependency. Predictive
      row filtering is used only when it actually beats unfiltered deflate.
    - Optional clipboard copy: native CF_DIB + "PNG" formats on Windows; wl-copy or
      xclip on Linux when installed. --clip-path copies the saved path, or a
      percent-encoded markdown image link, as Unicode text instead.
    - --stdout streams the PNG instead of writing a file, and --exec runs a command
      afterwards with FSHOT_FILE set to the saved path.
    - Configurable output directory and filename template via
      ~/.config/fshot/config.lua; FSHOT_DIR and --out override it.
    - Built-in self-test suite (--test) that validates the PNG encoder without a display.

  Usage:
    fshot [--full | --region X,Y,W,H | --window TEXT | --active-window | --select]
          [options]
    fshot --hotkey [COMBO] [options]
    fshot --list-windows
    fshot --test

  Options:
    --full               Capture the whole virtual desktop (default).
    --region X,Y,W,H     Capture a rectangle in physical pixels.
    --window TEXT        Capture the best visible window matching TEXT by title or
                         process name (Windows only).
    --active-window, -a  Capture the foreground window (Windows only).
    --list-windows       Print visible top-level windows and exit (Windows only).
    --hotkey [COMBO]     Keep running and open the selector whenever COMBO is
                         pressed (default ctrl+alt+a; Windows only).
    --no-tray            With --hotkey, run without the tray icon.
    --delay MS           Wait MS milliseconds before capturing (to open menus).
    --out PATH           Output file (default: shot-YYYYmmdd-HHMMSS.png inside the
                         configured directory); a path ending in a separator writes
                         the default name inside that directory.
    --clip               Also copy the image to the system clipboard.
    --clip-path [MODE]   Also copy the saved path as text (plain), or as a
                         percent-encoded markdown image link (md).
    --stdout             Write the PNG to standard output instead of a file.
    --exec CMD           Run CMD after saving, with FSHOT_FILE set to the path.
    --no-clip            In --edit, do not copy on Enter or Save.
    --no-file            Do not write a file; requires --clip or --stdout.
    --edit               Open the annotation editor before saving (Windows only).
    --tool NAME          Annotation tool: rect, oval, arrow, text, highlight,
                         redact, crop, or move.
    --color NAME|#RRGGBB Annotation color (default red, #E53935).
    --width N            Annotation line width in image pixels (default 4).
    --no-compress        Store uncompressed deflate blocks even when zlib is available.
    --json               Print a machine-readable summary.
    -h, --help           Show this help message.

  Exit codes:
    0  Success
    1  Capture, config, encode, write, or clipboard failure
    2  Usage error

  Platform notes:
    - Windows: capture, window matching, and clipboard copy are implemented natively.
    - Linux: full-desktop and region capture use X11 (TrueColor 24/32bpp). Wayland is
      not supported directly; use grim/slurp. Clipboard copy needs wl-copy or xclip.
]]

local ffi = require("ffi")
local bit = require("bit")

local OS = ffi.os
local IS_WINDOWS = (OS == "Windows")
local IS_LINUX = (OS == "Linux")

--------------------------------------------------------------------------------
-- FFI Declarations
--------------------------------------------------------------------------------

ffi.cdef[[
    typedef unsigned char Bytef;
    typedef unsigned int uInt;
    typedef unsigned long uLong;
    typedef unsigned long uLongf;
    uLong compressBound(uLong sourceLen);
    int compress2(Bytef* dest, uLongf* destLen, const Bytef* source, uLong sourceLen, int level);
    int uncompress(Bytef* dest, uLongf* destLen, const Bytef* source, uLong sourceLen);
    uLong crc32(uLong crc, const Bytef* buf, uInt len);
    uLong adler32(uLong adler, const Bytef* buf, uInt len);
]]

if IS_WINDOWS then
    ffi.cdef[[
        typedef void* HANDLE;
        typedef void* HWND;
        typedef void* HDC;
        typedef void* HBITMAP;
        typedef void* HGDIOBJ;
        typedef void* HGLOBAL;
        typedef unsigned long DWORD;
        typedef int BOOL;
        typedef unsigned int UINT;
        typedef long LONG;
        typedef unsigned short WORD;
        typedef unsigned char BYTE;
        typedef intptr_t LPARAM;
        typedef intptr_t LRESULT;

        typedef struct {
            LONG left;
            LONG top;
            LONG right;
            LONG bottom;
        } RECT;

        typedef struct {
            LONG biSize;
            LONG biWidth;
            LONG biHeight;
            WORD biPlanes;
            WORD biBitCount;
            DWORD biCompression;
            DWORD biSizeImage;
            LONG biXPelsPerMeter;
            LONG biYPelsPerMeter;
            DWORD biClrUsed;
            DWORD biClrImportant;
        } BITMAPINFOHEADER;

        typedef struct {
            BITMAPINFOHEADER bmiHeader;
            DWORD bmiColors[3];
        } BITMAPINFO;

        typedef int (*WNDENUMPROC)(HWND, LPARAM);
        typedef void* HMONITOR;

        typedef struct {
            DWORD cbSize;
            RECT rcMonitor;
            RECT rcWork;
            DWORD dwFlags;
        } MONITORINFO;

        HDC GetDC(HWND hWnd);
        int ReleaseDC(HWND hWnd, HDC hDC);
        HDC CreateCompatibleDC(HDC hdc);
        HBITMAP CreateCompatibleBitmap(HDC hdc, int cx, int cy);
        HGDIOBJ SelectObject(HDC hdc, HGDIOBJ h);
        BOOL DeleteObject(HGDIOBJ h);
        BOOL DeleteDC(HDC hdc);
        BOOL BitBlt(HDC hdcDest, int x, int y, int cx, int cy, HDC hdcSrc,
                    int x1, int y1, DWORD rop);
        int GetDIBits(HDC hdc, HBITMAP hbm, UINT start, UINT cLines, void* lpvBits,
                      BITMAPINFO* lpbmi, UINT usage);
        int GetSystemMetrics(int nIndex);
        short GetKeyState(int nVirtKey);
        BOOL PrintWindow(HWND hwnd, HDC hdcBlt, UINT nFlags);
        BOOL GetWindowRect(HWND hWnd, RECT* lpRect);
        BOOL GetClientRect(HWND hWnd, RECT* lpRect);
        BOOL AdjustWindowRect(RECT* lpRect, DWORD dwStyle, BOOL bMenu);
        HMONITOR MonitorFromRect(const RECT* lprc, DWORD dwFlags);
        BOOL GetMonitorInfoW(HMONITOR hMonitor, MONITORINFO* lpmi);
        BOOL IsWindowVisible(HWND hWnd);
        BOOL IsIconic(HWND hWnd);
        LONG GetWindowLongW(HWND hWnd, int nIndex);
        int GetClassNameW(HWND hWnd, wchar_t* lpClassName, int nMaxCount);
        int GetWindowTextW(HWND hWnd, wchar_t* lpString, int nMaxCount);
        int GetWindowTextLengthW(HWND hWnd);
        DWORD GetWindowThreadProcessId(HWND hWnd, DWORD* lpdwProcessId);
        BOOL EnumWindows(WNDENUMPROC lpEnumFunc, LPARAM lParam);
        BOOL SetProcessDPIAware(void);
        BOOL SetProcessDpiAwarenessContext(void* value);
        HWND GetForegroundWindow(void);
        DWORD GetFullPathNameW(const wchar_t* lpFileName, DWORD nBufferLength,
                               wchar_t* lpBuffer, wchar_t** lpFilePart);
        BOOL CreateDirectoryW(const wchar_t* lpPathName, void* lpSecurityAttributes);

        BOOL OpenClipboard(HWND hWndNewOwner);
        BOOL CloseClipboard(void);
        BOOL EmptyClipboard(void);
        HANDLE SetClipboardData(UINT uFormat, HANDLE hMem);
        UINT RegisterClipboardFormatW(const wchar_t* lpszFormat);

        long DwmGetWindowAttribute(HWND hwnd, DWORD dwAttribute, void* pvAttribute,
                                   DWORD cbAttribute);

        HANDLE GlobalAlloc(UINT uFlags, size_t dwBytes);
        void* GlobalLock(HANDLE hMem);
        BOOL GlobalUnlock(HANDLE hMem);
        HANDLE GlobalFree(HANDLE hMem);
        HANDLE OpenProcess(DWORD dwDesiredAccess, BOOL bInheritHandle, DWORD dwProcessId);
        BOOL CloseHandle(HANDLE hObject);
        DWORD QueryFullProcessImageNameA(HANDLE hProcess, DWORD dwFlags, char* lpExeName,
                                         DWORD* lpdwSize);
        DWORD GetLastError(void);
        DWORD FormatMessageW(DWORD dwFlags, const void* lpSource, DWORD dwMessageId,
                             DWORD dwLanguageId, wchar_t* lpBuffer, DWORD nSize,
                             void* Arguments);
        void Sleep(DWORD dwMilliseconds);
        unsigned long long GetTickCount64(void);
        int MultiByteToWideChar(UINT CodePage, DWORD dwFlags, const char* lpMultiByteStr,
                                int cbMultiByte, wchar_t* lpWideCharStr, int cchWideChar);
        int WideCharToMultiByte(UINT CodePage, DWORD dwFlags, const wchar_t* lpWideCharStr,
                                int cchWideChar, char* lpMultiByteStr, int cbMultiByte,
                                const char* lpDefaultChar, BOOL* lpUsedDefaultChar);
        BOOL SetEnvironmentVariableW(const wchar_t* name, const wchar_t* value);
        HANDLE GetStdHandle(DWORD std_handle);
        BOOL WriteFile(HANDLE file, const void* buffer, DWORD bytes_to_write,
                       DWORD* bytes_written, void* overlapped);
    ]]

    ffi.cdef[[
        typedef unsigned short ATOM;
        typedef void* HINSTANCE;
        typedef void* HICON;
        typedef void* HCURSOR;
        typedef void* HBRUSH;
        typedef void* HFONT;
        typedef void* HPEN;
        typedef void* HMENU;
        typedef uintptr_t WPARAM;

        typedef struct {
            LONG x;
            LONG y;
        } POINT;

        typedef LRESULT (*WNDPROC)(HWND, UINT, WPARAM, LPARAM);

        typedef struct {
            UINT style;
            WNDPROC lpfnWndProc;
            int cbClsExtra;
            int cbWndExtra;
            HINSTANCE hInstance;
            HICON hIcon;
            HCURSOR hCursor;
            HBRUSH hbrBackground;
            const wchar_t* lpszMenuName;
            const wchar_t* lpszClassName;
        } WNDCLASSW;

        typedef struct {
            HWND hwnd;
            UINT message;
            WPARAM wParam;
            LPARAM lParam;
            DWORD time;
            POINT pt;
        } MSG;

        typedef struct {
            HDC hdc;
            BOOL fErase;
            RECT rcPaint;
            BOOL fRestore;
            BOOL fIncUpdate;
            BYTE rgbReserved[32];
        } PAINTSTRUCT;

        typedef struct {
            BYTE BlendOp;
            BYTE BlendFlags;
            BYTE SourceConstantAlpha;
            BYTE AlphaFormat;
        } BLENDFUNCTION;

        ATOM RegisterClassW(const WNDCLASSW* lpWndClass);
        BOOL UnregisterClassW(const wchar_t* lpClassName, HINSTANCE hInstance);
        BOOL RegisterHotKey(HWND hWnd, int id, UINT fsModifiers, UINT vk);
        BOOL UnregisterHotKey(HWND hWnd, int id);
        HWND CreateWindowExW(DWORD dwExStyle, const wchar_t* lpClassName,
                             const wchar_t* lpWindowName, DWORD dwStyle, int X, int Y,
                             int nWidth, int nHeight, HWND hWndParent, HMENU hMenu,
                             HINSTANCE hInstance, void* lpParam);
        LRESULT DefWindowProcW(HWND hWnd, UINT Msg, WPARAM wParam, LPARAM lParam);
        BOOL DestroyWindow(HWND hWnd);
        BOOL ShowWindow(HWND hWnd, int nCmdShow);
        BOOL UpdateWindow(HWND hWnd);
        BOOL SetForegroundWindow(HWND hWnd);
        BOOL SetLayeredWindowAttributes(HWND hWnd, DWORD colorKey, BYTE alpha,
                                        DWORD flags);
        BOOL GetMessageW(MSG* lpMsg, HWND hWnd, UINT wMsgFilterMin, UINT wMsgFilterMax);
        BOOL TranslateMessage(const MSG* lpMsg);
        LRESULT DispatchMessageW(const MSG* lpMsg);
        void PostQuitMessage(int nExitCode);
        HWND SetCapture(HWND hWnd);
        BOOL ReleaseCapture(void);
        HCURSOR SetCursor(HCURSOR hCursor);
        HCURSOR LoadCursorW(HINSTANCE hInstance, const wchar_t* lpCursorName);
        HDC BeginPaint(HWND hWnd, PAINTSTRUCT* lpPaint);
        BOOL EndPaint(HWND hWnd, const PAINTSTRUCT* lpPaint);
        BOOL InvalidateRect(HWND hWnd, const RECT* lpRect, BOOL bErase);
        int GetDeviceCaps(HDC hdc, int index);

        HBRUSH CreateSolidBrush(DWORD color);
        HPEN CreatePen(int iStyle, int cWidth, DWORD color);
        BOOL MoveToEx(HDC hdc, int x, int y, POINT* previous);
        BOOL LineTo(HDC hdc, int x, int y);
        BOOL GetCursorPos(POINT* point);
        BOOL ScreenToClient(HWND hWnd, POINT* point);
        HGDIOBJ GetStockObject(int i);
        int FillRect(HDC hDC, const RECT* lprc, HBRUSH hbr);
        int FrameRect(HDC hDC, const RECT* lprc, HBRUSH hbr);
        int Rectangle(HDC hdc, int left, int top, int right, int bottom);
        int SetBkMode(HDC hdc, int mode);
        DWORD SetTextColor(HDC hdc, DWORD color);
        HFONT CreateFontW(int cHeight, int cWidth, int cEscapement, int cOrientation,
                          int cWeight, DWORD bItalic, DWORD bUnderline, DWORD bStrikeOut,
                          DWORD iCharSet, DWORD iOutPrecision, DWORD iClipPrecision,
                          DWORD iQuality, DWORD iPitchAndFamily, const wchar_t* pszFaceName);
        int DrawTextW(HDC hdc, const wchar_t* lpchText, int cchText, RECT* lprc, UINT format);
        HBITMAP CreateDIBSection(HDC hdc, const BITMAPINFO* pbmi, UINT usage,
                                 void** ppvBits, HANDLE hSection, DWORD offset);
        BOOL AlphaBlend(HDC hdcDest, int xoriginDest, int yoriginDest, int wDest, int hDest,
                        HDC hdcSrc, int xoriginSrc, int yoriginSrc, int wSrc, int hSrc,
                        BLENDFUNCTION ftn);
        int SetStretchBltMode(HDC hdc, int mode);
        BOOL Ellipse(HDC hdc, int left, int top, int right, int bottom);
        BOOL SetBrushOrgEx(HDC hdc, int x, int y, POINT* lppt);
        BOOL StretchBlt(HDC hdcDest, int xDest, int yDest, int wDest, int hDest,
                        HDC hdcSrc, int xSrc, int ySrc, int wSrc, int hSrc,
                        DWORD rop);
    ]]

    -- Tray icon, popup menu, and shell open (used by --hotkey).
    ffi.cdef[[
        typedef struct {
            DWORD Data1;
            WORD Data2;
            WORD Data3;
            BYTE Data4[8];
        } GUID;

        typedef struct {
            DWORD cbSize;
            HWND hWnd;
            UINT uID;
            UINT uFlags;
            UINT uCallbackMessage;
            HICON hIcon;
            wchar_t szTip[128];
            DWORD dwState;
            DWORD dwStateMask;
            wchar_t szInfo[256];
            UINT uTimeoutOrVersion;
            wchar_t szInfoTitle[64];
            DWORD dwInfoFlags;
            GUID guidItem;
            HICON hBalloonIcon;
        } NOTIFYICONDATAW;

        typedef struct {
            BOOL fIcon;
            DWORD xHotspot;
            DWORD yHotspot;
            HBITMAP hbmMask;
            HBITMAP hbmColor;
        } ICONINFO;

        BOOL Shell_NotifyIconW(DWORD dwMessage, NOTIFYICONDATAW* lpData);
        HINSTANCE ShellExecuteW(HWND hwnd, const wchar_t* lpOperation,
                                const wchar_t* lpFile, const wchar_t* lpParameters,
                                const wchar_t* lpDirectory, int nShowCmd);

        HICON CreateIconIndirect(ICONINFO* piconinfo);
        BOOL DestroyIcon(HICON hIcon);
        HBITMAP CreateBitmap(int nWidth, int nHeight, UINT nPlanes, UINT nBitCount,
                             const void* lpBits);

        HMENU CreatePopupMenu(void);
        BOOL AppendMenuW(HMENU hMenu, UINT uFlags, uintptr_t uIDNewItem,
                         const wchar_t* lpNewItem);
        BOOL TrackPopupMenu(HMENU hMenu, UINT uFlags, int x, int y, int nReserved,
                            HWND hWnd, const RECT* prcRect);
        BOOL DestroyMenu(HMENU hMenu);
        BOOL PostMessageW(HWND hWnd, UINT Msg, WPARAM wParam, LPARAM lParam);
        UINT RegisterWindowMessageW(const wchar_t* lpString);
        DWORD GetFileAttributesW(const wchar_t* lpFileName);
    ]]
else
    ffi.cdef[[
        typedef struct _XDisplay Display;

        typedef struct {
            int width;
            int height;
            int xoffset;
            int format;
            char* data;
            int byte_order;
            int bitmap_unit;
            int bitmap_bit_order;
            int bitmap_pad;
            int depth;
            int bytes_per_line;
            int bits_per_pixel;
            unsigned long red_mask;
            unsigned long green_mask;
            unsigned long blue_mask;
        } XImage;

        Display* XOpenDisplay(const char* display_name);
        int XCloseDisplay(Display* display);
        unsigned long XDefaultRootWindow(Display* display);
        XImage* XGetImage(Display* display, unsigned long drawable, int x, int y,
                          unsigned int width, unsigned int height,
                          unsigned long plane_mask, int format);
        int XDestroyImage(XImage* ximage);
        int XGetGeometry(Display* display, unsigned long drawable,
                         unsigned long* root_return, int* x_return, int* y_return,
                         unsigned int* width_return, unsigned int* height_return,
                         unsigned int* border_width_return, unsigned int* depth_return);

        struct timespec {
            long tv_sec;
            long tv_nsec;
        };
        int clock_gettime(int clock_id, struct timespec* tp);
        int usleep(unsigned int usec);
        char* getcwd(char* buffer, size_t size);
        int mkdir(const char* pathname, unsigned int mode);
        char* strerror(int errnum);
    ]]
end

local function load_first_library(names)
    for _, name in ipairs(names) do
        local loaded, library = pcall(ffi.load, name)
        if loaded and library then
            return library
        end
    end
    return nil
end

local zlib = load_first_library({ "z", "zlib1", "zlib" })

local user32, gdi32, kernel32, dwmapi, msimg32, x11

if IS_WINDOWS then
    user32 = ffi.load("user32")
    gdi32 = ffi.load("gdi32")
    kernel32 = ffi.load("kernel32")
    dwmapi = load_first_library({ "dwmapi" })
    msimg32 = load_first_library({ "msimg32" })
elseif IS_LINUX then
    x11 = load_first_library({ "X11" })
end

--------------------------------------------------------------------------------
-- Constants
--------------------------------------------------------------------------------

local SRCCOPY = 0x00CC0020
local DIB_RGB_COLORS = 0
local BI_RGB = 0
local PW_RENDERFULLCONTENT = 2
local DWMWA_EXTENDED_FRAME_BOUNDS = 9
local CF_DIB = 8
local CF_UNICODETEXT = 13
local GMEM_MOVEABLE = 0x0002
local ERROR_ALREADY_EXISTS = 183
local EEXIST = 17
local PROCESS_QUERY_LIMITED_INFORMATION = 0x1000
local FORMAT_MESSAGE_FROM_SYSTEM = 0x00001000
local CP_UTF8 = 65001

local SM_XVIRTUALSCREEN = 76
local SM_YVIRTUALSCREEN = 77
local SM_CXVIRTUALSCREEN = 78
local SM_CYVIRTUALSCREEN = 79

local WS_POPUP = 0x80000000
local WS_OVERLAPPEDWINDOW = 0x00CF0000
local WS_EX_TOPMOST = 0x00000008
local WS_EX_TOOLWINDOW = 0x00000080
local WS_EX_LAYERED = 0x00080000
local WS_EX_TRANSPARENT = 0x00000020
local WS_EX_NOACTIVATE = 0x08000000
local GWL_EXSTYLE = -20
local LWA_ALPHA = 0x00000002
local SW_SHOW = 5
local NULL_BRUSH = 5
local DEFAULT_GUI_FONT = 17
local COLORONCOLOR = 3
local HALFTONE = 4
local MONITOR_DEFAULTTONEAREST = 2
local LOGPIXELSY = 90
local IDC_ARROW = 32512
local IDC_CROSS = 32515
local ERROR_CLASS_ALREADY_EXISTS = 1410

local WM_DESTROY = 0x0002
local WM_SIZE = 0x0005
local WM_CLOSE = 0x0010
local WM_PAINT = 0x000F
local WM_ERASEBKGND = 0x0014
local WM_SETCURSOR = 0x0020
local WM_KEYDOWN = 0x0100
local WM_MOUSEMOVE = 0x0200
local WM_LBUTTONDOWN = 0x0201
local WM_LBUTTONUP = 0x0202
local WM_RBUTTONUP = 0x0205
local VK_RETURN = 0x0D
local VK_ESCAPE = 0x1B
local VK_CONTROL = 0x11
local VK_1 = 0x31
local VK_6 = 0x36
local VK_R = 0x52
local VK_C = 0x43
local VK_S = 0x53
local VK_Y = 0x59
local VK_Z = 0x5A
local VK_OEM_4 = 0xDB
local VK_OEM_6 = 0xDD
local VK_T = 0x54
local VK_ADD = 0x6B
local VK_SUBTRACT = 0x6D
local VK_M = 0x4D

-- Global hotkey support (--hotkey). Its functions are added in the Hotkey
-- Parsing and Global Hotkey Mode sections; everything lives in this one
-- table because the main chunk is at Lua's 200-local limit. MOD_NOREPEAT
-- stops a held combo from queueing a burst of WM_HOTKEY messages.
local hotkey_support = {}
hotkey_support.WIN32 = {
    WM_HOTKEY = 0x0312,
    VK_SNAPSHOT = 0x2C,
    VK_F1 = 0x70,
    MOD_ALT = 0x0001,
    MOD_CONTROL = 0x0002,
    MOD_SHIFT = 0x0004,
    MOD_WIN = 0x0008,
    MOD_NOREPEAT = 0x4000,
    ERROR_HOTKEY_ALREADY_REGISTERED = 1409,

    -- Tray icon (Shell_NotifyIconW), its menu, and ShellExecuteW.
    WM_NULL = 0x0000,
    WM_COMMAND = 0x0111,
    WM_APP = 0x8000,
    NIM_ADD = 0,
    NIM_MODIFY = 1,
    NIM_DELETE = 2,
    NIF_MESSAGE = 0x01,
    NIF_ICON = 0x02,
    NIF_TIP = 0x04,
    NIF_INFO = 0x10,
    NIIF_INFO = 1,
    NIIF_ERROR = 3,
    NIN_BALLOONUSERCLICK = 0x0405,
    MF_STRING = 0x0000,
    MF_SEPARATOR = 0x0800,
    TPM_RIGHTBUTTON = 0x0002,
    SM_CXSMICON = 49,
    SW_SHOWNORMAL = 1,
    INVALID_FILE_ATTRIBUTES = 0xFFFFFFFF,
    -- ShellExecuteW returns a value above 32 on success.
    SHELL_EXECUTE_MIN_SUCCESS = 33,
}

-- Readable reasons for ShellExecuteW's legacy SE_ERR_* return codes.
hotkey_support.SHELL_EXECUTE_ERRORS = {
    [2] = "file not found",
    [3] = "path not found",
    [5] = "access denied",
    [8] = "out of memory",
    [26] = "sharing violation",
    [31] = "no application is associated with this file type",
}

local DT_LEFT = 0x00000000
local DT_CENTER = 0x00000001
local DT_VCENTER = 0x00000004
local DT_SINGLELINE = 0x00000020
local DT_CALCRECT = 0x00000400
local DT_END_ELLIPSIS = 0x00008000

local ZPIXMAP = 2
local LSB_FIRST = 0

local PNG_SIGNATURE = "\x89PNG\r\n\x1a\n"
local DEFLATE_BLOCK_MAX = 65535

local PNG_FILTER_NONE = 0
local PNG_FILTER_SUB = 1
local PNG_FILTER_UP = 2
local PNG_FILTER_AVERAGE = 3
local PNG_FILTER_PAETH = 4

local USAGE = [[
Usage:
  fshot [--full | --region X,Y,W,H | --window TEXT | --active-window | --select] [options]
  fshot --hotkey [COMBO] [options]
  fshot --list-windows
  fshot --test

Capture:
  --full               Capture the whole virtual desktop (default).
  --region X,Y,W,H     Capture a rectangle in physical pixels (negative origins allowed).
  --window TEXT        Capture the best visible window matching TEXT (Windows only).
  --active-window, -a  Capture the foreground window (Windows only).
  --select, -s         Drag a region, or click the highlighted window (Windows only).
  --list-windows       List visible top-level windows (Windows only).
  --delay MS           Wait before capturing, so menus can be opened.

Hotkey (Windows only):
  --hotkey [COMBO]     Keep running and open the region selector whenever
                       COMBO is pressed in any app; each capture honors
                       --out, --clip, --edit, and --exec like --select. COMBO is
                       modifiers (ctrl, alt/option, shift, win) plus A-Z,
                       0-9, F1-F24, or PrintScreen; separate several combos
                       with commas. Default: ctrl+alt+a, typed on a Mac over
                       RDP as Control+Option+A.
                       A tray icon reports each capture as a notification
                       (click it to open the image); click the icon to
                       capture, right-click for Open captures folder and
                       Quit. Ctrl+C also stops, but leaves a stale icon
                       until the pointer passes over it.
  --no-tray            Run --hotkey without the tray icon or notifications.

Output:
  --out PATH           Output file, or a directory ending in / or \.
  --clip               Also copy the image to the system clipboard.
  --clip-path [MODE]   Also copy the saved path as text; MODE is plain (default)
                       or md for a percent-encoded markdown image link.
  --stdout             Write the PNG to standard output instead of a file; the
                       summary goes to stderr so the stream stays clean.
  --exec CMD           Run CMD through the shell after saving, with FSHOT_FILE
                       set to the saved path. A failing command exits 1.
  --no-clip            In --edit, do not copy on Enter or Save.
  --no-file            Do not write a file; requires --clip or --stdout.
  --no-compress        Use stored deflate blocks instead of zlib compression.
  --json               Print a machine-readable summary (not with --stdout).

Configuration:
  ~/.config/fshot/config.lua may return a table with:
    output_dir  default directory for new captures
    filename    os.date format for the file stem (no path separators)
    hotkey      combo used by --hotkey without an argument
  FSHOT_DIR overrides output_dir. Without any configuration, captures are
  written to D:\screenshots when a D: drive exists, else ~/Pictures/shots
  (created on demand); use --out . to save into the current directory.

Editor (--edit, Windows only):
  --tool NAME          Annotation tool: rect, oval, arrow, text, highlight,
                       redact, crop, or move.
  --color NAME|#RRGGBB Annotation color (default red, #E53935).
  --width N            Line width in image pixels (default 4).

  The editor opens with the capture fitted to the monitor. Drag to draw the
  active tool, T cycles tools (R rectangles, E ovals), 1-6 pick a color,
  [ and ] change width, Ctrl+Z/Ctrl+Y undo and redo, C copies without closing,
  Enter saves and copies, and Esc discards (a second Esc confirms when shapes
  exist). Redact pixelates the region so text underneath cannot be recovered.
  Text places a label: click, type, then Enter commits it; Esc drops it. Crop
  dims everything outside the dragged region and saves only that region. Move
  selects the shape under the cursor: drag it or a corner handle, press Delete
  to remove it, or nudge it with the arrow keys (Shift for 10 px). M toggles a
  4x loupe with an X,Y readout; the selector shows the same loupe by default.

Other:
  -h, --help           Show this help message.
  --test               Run the automated self-test suite.

Examples:
  fshot
  fshot --region 0,0,1280,720 --out tmp/shot.png
  fshot --window firefox --clip
  fshot --active-window --clip-path
  fshot --select --clip
  fshot --select --edit
  fshot --hotkey --clip
  fshot --hotkey ctrl+shift+printscreen,ctrl+alt+a
  fshot --window firefox --stdout > shot.png
  fshot --select --exec 'frsync %FSHOT_FILE%'
  fshot --delay 1500 --window "Save As"
  fshot --out . --clip          # keep the old current-directory behavior
]]

--------------------------------------------------------------------------------
-- Small Helpers
--------------------------------------------------------------------------------

local function to_unsigned(value)
    if value < 0 then
        return value + 4294967296
    end
    return value
end

local function now_ms()
    if IS_WINDOWS then
        return tonumber(kernel32.GetTickCount64())
    end
    local time_spec = ffi.new("struct timespec")
    ffi.C.clock_gettime(1, time_spec)
    return tonumber(time_spec.tv_sec) * 1000 + math.floor(tonumber(time_spec.tv_nsec) / 1000000)
end

local function sleep_ms(milliseconds)
    if milliseconds <= 0 then
        return
    end
    if IS_WINDOWS then
        kernel32.Sleep(milliseconds)
    else
        ffi.C.usleep(milliseconds * 1000)
    end
end

local function format_bytes(size)
    if size >= 1024 * 1024 then
        return string.format("%.1f MB", size / (1024 * 1024))
    end
    if size >= 1024 then
        return string.format("%.1f KB", size / 1024)
    end
    return string.format("%d B", size)
end

local function normalize_selection(anchor_x, anchor_y, cursor_x, cursor_y)
    local left = math.min(anchor_x, cursor_x)
    local top = math.min(anchor_y, cursor_y)
    local right = math.max(anchor_x, cursor_x)
    local bottom = math.max(anchor_y, cursor_y)

    return {
        x = left,
        y = top,
        width = right - left + 1,
        height = bottom - top + 1,
    }
end

local function crop_bgra(pixels, source_width, rectangle)
    local row_size = rectangle.width * 4
    local cropped = ffi.new("uint8_t[?]", row_size * rectangle.height)

    for row = 0, rectangle.height - 1 do
        local source = ((rectangle.y + row) * source_width + rectangle.x) * 4
        ffi.copy(cropped + row * row_size, pixels + source, row_size)
    end

    return cropped
end

local function read_u32_be(buffer, offset)
    return buffer[offset] * 16777216
        + buffer[offset + 1] * 65536
        + buffer[offset + 2] * 256
        + buffer[offset + 3]
end

local function write_u32_be(buffer, offset, value)
    buffer[offset] = bit.band(bit.rshift(value, 24), 0xFF)
    buffer[offset + 1] = bit.band(bit.rshift(value, 16), 0xFF)
    buffer[offset + 2] = bit.band(bit.rshift(value, 8), 0xFF)
    buffer[offset + 3] = bit.band(value, 0xFF)
end

local function wide_to_utf8(wide_text)
    if not IS_WINDOWS then
        return ""
    end

    local length = kernel32.WideCharToMultiByte(CP_UTF8, 0, wide_text, -1, nil, 0, nil, nil)
    if length <= 0 then
        return ""
    end

    local buffer = ffi.new("char[?]", length)
    kernel32.WideCharToMultiByte(CP_UTF8, 0, wide_text, -1, buffer, length, nil, nil)
    return ffi.string(buffer)
end

local function utf8_to_wide(text)
    if not IS_WINDOWS then
        return nil
    end

    local length = kernel32.MultiByteToWideChar(CP_UTF8, 0, text, #text, nil, 0)
    local buffer = ffi.new("wchar_t[?]", length + 1)
    kernel32.MultiByteToWideChar(CP_UTF8, 0, text, #text, buffer, length)
    buffer[length] = 0
    return buffer
end

local function home_directory()
    return os.getenv("HOME") or os.getenv("USERPROFILE") or "."
end

local function join_path(directory, name)
    if directory == "" then
        return name
    end

    -- Keep Windows paths looking native; elsewhere a forward slash is correct.
    local separator = IS_WINDOWS and "\\" or "/"

    local base = directory:gsub("[/\\]+$", "")
    if IS_WINDOWS then
        base = base:gsub("/", "\\")
    end

    return base .. separator .. name:gsub("[/\\]", separator)
end

-- Percent-encode the characters that would break a markdown link target.
local function escape_markdown_target(path)
    local normalized = path:gsub("\\", "/")
    normalized = normalized:gsub("([%%%s%(%)])", function(character)
        return string.format("%%%02X", character:byte())
    end)
    return "![](" .. normalized .. ")"
end

local function absolute_path(path)
    if path == "" then
        return path
    end

    if IS_WINDOWS then
        local wide_path = utf8_to_wide(path)
        if not wide_path then
            return path
        end

        local capacity = 32768 -- Win32 extended-path limit.
        local buffer = ffi.new("wchar_t[?]", capacity)
        local length = kernel32.GetFullPathNameW(wide_path, capacity, buffer, nil)
        if length == 0 or length >= capacity then
            return path
        end
        return wide_to_utf8(buffer)
    end

    if path:sub(1, 1) == "/" then
        return path
    end

    local buffer = ffi.new("char[?]", 4096)
    if ffi.C.getcwd(buffer, 4096) == nil then
        return path
    end

    return ffi.string(buffer) .. "/" .. path
end

local function format_clip_path(path, mode)
    local absolute = absolute_path(path)
    if mode == "md" then
        return escape_markdown_target(absolute)
    end

    return absolute
end

--------------------------------------------------------------------------------
-- Checksums
--------------------------------------------------------------------------------

local CRC_TABLE = ffi.new("uint32_t[256]")
for index = 0, 255 do
    local value = index
    for _ = 1, 8 do
        if bit.band(value, 1) ~= 0 then
            value = bit.bxor(0xEDB88320, bit.rshift(value, 1))
        else
            value = bit.rshift(value, 1)
        end
    end
    CRC_TABLE[index] = value
end

local function crc32_lua(pointer, length)
    local bytes = ffi.cast("const uint8_t*", pointer)
    local crc = -1
    for index = 0, length - 1 do
        local entry = bit.band(bit.bxor(crc, bytes[index]), 0xFF)
        crc = bit.bxor(CRC_TABLE[entry], bit.rshift(crc, 8))
    end
    return to_unsigned(bit.bxor(crc, -1))
end

local function adler32_lua(pointer, length)
    local bytes = ffi.cast("const uint8_t*", pointer)
    local first = 1
    local second = 0
    local index = 0
    while index < length do
        -- 5552 is the largest block that cannot overflow a 32-bit accumulator.
        local block_end = math.min(index + 5552, length)
        while index < block_end do
            first = first + bytes[index]
            second = second + first
            index = index + 1
        end
        first = first % 65521
        second = second % 65521
    end
    return second * 65536 + first
end

local function crc32_memory(pointer, length)
    if zlib then
        return tonumber(zlib.crc32(0, ffi.cast("const Bytef*", pointer), length)) % 4294967296
    end
    return crc32_lua(pointer, length)
end

local function adler32_memory(pointer, length)
    if zlib then
        return tonumber(zlib.adler32(1, ffi.cast("const Bytef*", pointer), length))
    end
    return adler32_lua(pointer, length)
end

--------------------------------------------------------------------------------
-- PNG Encoder
--------------------------------------------------------------------------------

local function paeth_predictor(left, up, up_left)
    local estimate = left + up - up_left
    local distance_left = math.abs(estimate - left)
    local distance_up = math.abs(estimate - up)
    local distance_up_left = math.abs(estimate - up_left)

    if distance_left <= distance_up and distance_left <= distance_up_left then
        return left
    end
    if distance_up <= distance_up_left then
        return up
    end
    return up_left
end

-- PNG's filter heuristic treats bytes as signed and sums their magnitudes.
local function filter_magnitude(value)
    if value >= 128 then
        return 256 - value
    end
    return value
end

-- filter_mode is "auto" for the per-row heuristic or a fixed PNG filter
-- constant. Auto can lose to None on flat UI, so encode_png tries both.
local function build_scanlines(width, height, pixels, filter_mode)
    local source_stride = width * 4
    local pixel_row_size = width * 3
    local row_size = 1 + pixel_row_size
    local raw = ffi.new("uint8_t[?]", row_size * height)
    local line = ffi.new("uint8_t[?]", pixel_row_size)
    local previous = ffi.new("uint8_t[?]", pixel_row_size)
    local position = 0

    for row = 0, height - 1 do
        local source = row * source_stride

        -- Unpack BGRA into the RGB bytes this row filters.
        for index = 0, width - 1 do
            line[index * 3] = pixels[source + 2]
            line[index * 3 + 1] = pixels[source + 1]
            line[index * 3 + 2] = pixels[source]
            source = source + 4
        end

        local filter = filter_mode
        if filter_mode == "auto" then
            -- Score None, Sub, Up, and Paeth; the cheapest wins for this row.
            local score_none = 0
            local score_sub = 0
            local score_up = 0
            local score_paeth = 0
            for index = 0, pixel_row_size - 1 do
                local value = line[index]
                local left = index >= 3 and line[index - 3] or 0
                local up = previous[index]
                local up_left = index >= 3 and previous[index - 3] or 0

                score_none = score_none + filter_magnitude(value)
                score_sub = score_sub + filter_magnitude((value - left) % 256)
                score_up = score_up + filter_magnitude((value - up) % 256)
                score_paeth = score_paeth + filter_magnitude(
                    (value - paeth_predictor(left, up, up_left)) % 256)
            end

            filter = PNG_FILTER_NONE
            local best_score = score_none
            if score_sub < best_score then
                filter = PNG_FILTER_SUB
                best_score = score_sub
            end
            if score_up < best_score then
                filter = PNG_FILTER_UP
                best_score = score_up
            end
            if score_paeth < best_score then
                filter = PNG_FILTER_PAETH
            end
        end

        raw[position] = filter
        position = position + 1

        for index = 0, pixel_row_size - 1 do
            local value = line[index]
            local left = index >= 3 and line[index - 3] or 0
            local up = previous[index]
            local up_left = index >= 3 and previous[index - 3] or 0

            if filter == PNG_FILTER_SUB then
                value = (value - left) % 256
            elseif filter == PNG_FILTER_UP then
                value = (value - up) % 256
            elseif filter == PNG_FILTER_PAETH then
                value = (value - paeth_predictor(left, up, up_left)) % 256
            end

            raw[position] = value
            position = position + 1
        end

        ffi.copy(previous, line, pixel_row_size)
    end

    return raw
end

local function wrap_stored_deflate(raw, raw_size)
    local block_count = math.max(1, math.ceil(raw_size / DEFLATE_BLOCK_MAX))
    local size = 2 + 4 + raw_size + block_count * 5
    local output = ffi.new("uint8_t[?]", size)

    output[0] = 0x78
    output[1] = 0x01

    local source_offset = 0
    local destination = 2
    for block = 1, block_count do
        local length = math.min(DEFLATE_BLOCK_MAX, raw_size - source_offset)
        local is_final = (block == block_count) and 1 or 0
        local complement = bit.band(bit.bnot(length), 0xFFFF)

        output[destination] = is_final
        output[destination + 1] = bit.band(length, 0xFF)
        output[destination + 2] = bit.band(bit.rshift(length, 8), 0xFF)
        output[destination + 3] = bit.band(complement, 0xFF)
        output[destination + 4] = bit.band(bit.rshift(complement, 8), 0xFF)
        ffi.copy(output + destination + 5, raw + source_offset, length)

        source_offset = source_offset + length
        destination = destination + 5 + length
    end

    local checksum = adler32_memory(raw, raw_size)
    output[destination] = math.floor(checksum / 16777216) % 256
    output[destination + 1] = math.floor(checksum / 65536) % 256
    output[destination + 2] = math.floor(checksum / 256) % 256
    output[destination + 3] = checksum % 256

    return output, size
end

local function compress_with_zlib(raw, raw_size)
    local bound = tonumber(zlib.compressBound(raw_size))
    local output = ffi.new("uint8_t[?]", bound)
    local output_size = ffi.new("uLongf[1]", bound)

    local code = zlib.compress2(output, output_size, raw, raw_size, 6)
    if code ~= 0 then
        return nil, string.format("zlib compress2 failed with code %d", code)
    end

    return output, tonumber(output_size[0])
end

local function write_chunk(png, offset, chunk_type, data, data_length)
    write_u32_be(png, offset, data_length)
    ffi.copy(png + offset + 4, chunk_type, 4)
    if data_length > 0 then
        ffi.copy(png + offset + 8, data, data_length)
    end

    -- The CRC covers the chunk type and its data, which are adjacent in the buffer.
    local checksum = crc32_memory(png + offset + 4, data_length + 4)
    write_u32_be(png, offset + 8 + data_length, checksum)

    return offset + 12 + data_length
end

local function assemble_png(image, idat, idat_size, compressed)
    local header = ffi.new("uint8_t[13]")
    write_u32_be(header, 0, image.width)
    write_u32_be(header, 4, image.height)
    header[8] = 8  -- bit depth
    header[9] = 2  -- color type 2: truecolor RGB
    header[10] = 0 -- compression method
    header[11] = 0 -- filter method
    header[12] = 0 -- no interlace

    local total = 8 + (12 + 13) + (12 + idat_size) + 12
    local png = ffi.new("uint8_t[?]", total)
    ffi.copy(png, PNG_SIGNATURE, 8)

    local offset = write_chunk(png, 8, "IHDR", header, 13)
    offset = write_chunk(png, offset, "IDAT", idat, idat_size)
    offset = write_chunk(png, offset, "IEND", nil, 0)
    assert(offset == total, "PNG size accounting mismatch")

    return png, total, compressed
end

local function encode_png(image, allow_compression)
    if allow_compression and zlib then
        -- Per-row filtering wins on gradients and photographs but can lose to
        -- unfiltered flat UI, so the stream is chosen by measurement. Ranking
        -- a few row slices at the cheapest zlib level keeps that choice without
        -- compressing both full streams, which doubled 4K encode time.
        local function sample_size(scanlines, offset, size)
            local bound = tonumber(zlib.compressBound(size))
            local output = ffi.new("uint8_t[?]", bound)
            local output_size = ffi.new("uLongf[1]", bound)
            local source = ffi.cast("const uint8_t*", scanlines) + offset
            if zlib.compress2(output, output_size, source, size, 1) ~= 0 then
                return 0
            end
            return tonumber(output_size[0])
        end

        local unfiltered = build_scanlines(image.width, image.height, image.pixels,
            PNG_FILTER_NONE)
        local adaptive = build_scanlines(image.width, image.height, image.pixels, "auto")

        local sample_rows = math.min(32, image.height)
        local row_size = image.width * 3 + 1
        local sample_bytes = sample_rows * row_size
        local unfiltered_total = 0
        local adaptive_total = 0
        for slice = 0, 2 do
            local start_row = math.floor((image.height - sample_rows) * slice / 2)
            local offset = start_row * row_size
            unfiltered_total = unfiltered_total
                + sample_size(unfiltered, offset, sample_bytes)
            adaptive_total = adaptive_total
                + sample_size(adaptive, offset, sample_bytes)
        end

        local chosen = unfiltered
        if adaptive_total < unfiltered_total then
            chosen = adaptive
        end

        local idat, idat_size = compress_with_zlib(chosen, ffi.sizeof(chosen))
        if not idat then
            return nil, idat_size
        end
        return assemble_png(image, idat, idat_size, true)
    end

    local raw = build_scanlines(image.width, image.height, image.pixels, PNG_FILTER_NONE)
    local idat, idat_size = wrap_stored_deflate(raw, ffi.sizeof(raw))
    return assemble_png(image, idat, idat_size, false)
end

local function inspect_png(png, size)
    local info = { chunks = {} }

    for index = 1, 8 do
        if png[index - 1] ~= PNG_SIGNATURE:byte(index) then
            return nil, "PNG signature mismatch"
        end
    end

    local offset = 8
    local idat_parts = {}
    local idat_size = 0
    local saw_end = false

    while offset + 12 <= size do
        local length = read_u32_be(png, offset)
        if offset + 12 + length > size then
            return nil, string.format("chunk at offset %d overruns the file", offset)
        end

        local chunk_type = ffi.string(png + offset + 4, 4)
        local data_offset = offset + 8
        local stored_crc = read_u32_be(png, data_offset + length)
        local computed_crc = crc32_memory(png + offset + 4, length + 4)

        table.insert(info.chunks, {
            type = chunk_type,
            length = length,
            crc_ok = (stored_crc == computed_crc),
        })

        if chunk_type == "IHDR" then
            if length ~= 13 then
                return nil, "IHDR length is not 13"
            end
            info.width = read_u32_be(png, data_offset)
            info.height = read_u32_be(png, data_offset + 4)
            info.depth = png[data_offset + 8]
            info.color_type = png[data_offset + 9]
        elseif chunk_type == "IDAT" then
            table.insert(idat_parts, { offset = data_offset, length = length })
            idat_size = idat_size + length
        elseif chunk_type == "IEND" then
            saw_end = true
            break
        end

        offset = data_offset + length + 4
    end

    if not info.width then
        return nil, "missing IHDR chunk"
    end
    if not saw_end then
        return nil, "missing IEND chunk"
    end

    local idat = ffi.new("uint8_t[?]", math.max(idat_size, 1))
    local position = 0
    for _, part in ipairs(idat_parts) do
        ffi.copy(idat + position, png + part.offset, part.length)
        position = position + part.length
    end

    info.idat = idat
    info.idat_size = idat_size
    return info
end

local function inflate_stored(compressed, compressed_size, expected_size)
    local bytes = ffi.cast("const uint8_t*", compressed)
    if compressed_size < 6 or bytes[0] ~= 0x78 then
        return nil, "missing zlib header"
    end
    if (bytes[0] * 256 + bytes[1]) % 31 ~= 0 then
        return nil, "invalid zlib header check bits"
    end

    local raw = ffi.new("uint8_t[?]", expected_size)
    local source = 2
    local destination = 0

    while true do
        if source >= compressed_size then
            return nil, "truncated deflate stream"
        end

        local header = bytes[source]
        local is_final = bit.band(header, 1)
        local block_type = bit.band(bit.rshift(header, 1), 3)
        source = source + 1

        if block_type ~= 0 then
            return nil, string.format("deflate block type %d is not stored", block_type)
        end

        local length = bytes[source] + bytes[source + 1] * 256
        local complement = bytes[source + 2] + bytes[source + 3] * 256
        source = source + 4

        if bit.band(bit.bxor(length, complement), 0xFFFF) ~= 0xFFFF then
            return nil, "stored block length check failed"
        end
        if destination + length > expected_size then
            return nil, "stored block overruns the expected image size"
        end
        if source + length > compressed_size then
            return nil, "stored block overruns the compressed data"
        end

        ffi.copy(raw + destination, compressed + source, length)
        source = source + length
        destination = destination + length

        if is_final == 1 then
            break
        end
    end

    if destination ~= expected_size then
        return nil, string.format("stored stream produced %d bytes, expected %d",
            destination, expected_size)
    end

    local stored_checksum = read_u32_be(bytes, source)
    local computed_checksum = adler32_memory(raw, expected_size)
    if stored_checksum ~= computed_checksum then
        return nil, string.format("adler32 mismatch: stored %d, computed %d",
            stored_checksum, computed_checksum)
    end

    return raw
end

local function inflate_with_zlib(compressed, compressed_size, expected_size)
    if not zlib then
        return nil, "zlib is not available"
    end

    local raw = ffi.new("uint8_t[?]", expected_size)
    local raw_size = ffi.new("uLongf[1]", expected_size)
    local code = zlib.uncompress(raw, raw_size, compressed, compressed_size)
    if code ~= 0 then
        return nil, string.format("zlib uncompress failed with code %d", code)
    end
    if tonumber(raw_size[0]) ~= expected_size then
        return nil, string.format("zlib produced %d bytes, expected %d",
            tonumber(raw_size[0]), expected_size)
    end

    return raw
end

local function decode_scanlines(raw, width, height)
    local pixel_row_size = width * 3
    local row_size = 1 + pixel_row_size
    local previous = ffi.new("uint8_t[?]", pixel_row_size)
    local current = ffi.new("uint8_t[?]", pixel_row_size)
    local pixels = {}

    for row = 0, height - 1 do
        local base = row * row_size
        local filter = raw[base]
        if filter ~= PNG_FILTER_NONE and filter ~= PNG_FILTER_UP
            and filter ~= PNG_FILTER_SUB and filter ~= PNG_FILTER_AVERAGE
            and filter ~= PNG_FILTER_PAETH then
            return nil, string.format("row %d uses unknown filter %d", row, filter)
        end

        for index = 0, pixel_row_size - 1 do
            local value = raw[base + 1 + index]
            local left = index >= 3 and current[index - 3] or 0
            local up = previous[index]
            local up_left = index >= 3 and previous[index - 3] or 0

            if filter == PNG_FILTER_UP then
                value = value + up
            elseif filter == PNG_FILTER_SUB then
                value = value + left
            elseif filter == PNG_FILTER_AVERAGE then
                value = value + math.floor((left + up) / 2)
            elseif filter == PNG_FILTER_PAETH then
                value = value + paeth_predictor(left, up, up_left)
            end

            current[index] = value % 256
        end

        for column = 0, width - 1 do
            local offset = column * 3
            table.insert(pixels, { r = current[offset], g = current[offset + 1],
                b = current[offset + 2] })
        end

        ffi.copy(previous, current, pixel_row_size)
    end

    return pixels
end

--------------------------------------------------------------------------------
-- Windows Capture
--------------------------------------------------------------------------------

local function win_error_message(code)
    code = code or tonumber(kernel32.GetLastError())
    local buffer = ffi.new("wchar_t[512]")
    local length = kernel32.FormatMessageW(FORMAT_MESSAGE_FROM_SYSTEM, nil, code, 0,
        buffer, 512, nil)
    if length > 0 then
        local text = wide_to_utf8(buffer)
        text = text:gsub("[\r\n]+$", "")
        text = text:gsub("%s+$", "")
        if text ~= "" then
            return string.format("Win32 error %d: %s", code, text)
        end
    end
    return string.format("Win32 error %d", code)
end

local function read_dib_pixels(hdc, bitmap, width, height)
    local info = ffi.new("BITMAPINFO")
    info.bmiHeader.biSize = ffi.sizeof("BITMAPINFOHEADER")
    info.bmiHeader.biWidth = width
    info.bmiHeader.biHeight = -height -- negative: top-down rows
    info.bmiHeader.biPlanes = 1
    info.bmiHeader.biBitCount = 32
    info.bmiHeader.biCompression = BI_RGB
    info.bmiHeader.biSizeImage = width * height * 4

    local pixels = ffi.new("uint8_t[?]", width * height * 4)
    local rows = gdi32.GetDIBits(hdc, bitmap, 0, height, pixels, info, DIB_RGB_COLORS)
    if rows ~= height then
        return nil, string.format("GetDIBits returned %d of %d scanlines: %s",
            rows, height, win_error_message())
    end

    return pixels
end

local function win_screen_bounds()
    local x = user32.GetSystemMetrics(SM_XVIRTUALSCREEN)
    local y = user32.GetSystemMetrics(SM_YVIRTUALSCREEN)
    local width = user32.GetSystemMetrics(SM_CXVIRTUALSCREEN)
    local height = user32.GetSystemMetrics(SM_CYVIRTUALSCREEN)

    if width <= 0 or height <= 0 then
        return nil, "Windows reports no desktop surface (is this an interactive session?)"
    end

    return { x = x, y = y, width = width, height = height }
end

local function win_capture_rect(x, y, width, height)
    local screen_dc = user32.GetDC(nil)
    if screen_dc == nil then
        return nil, "GetDC(NULL) failed: " .. win_error_message()
    end

    local memory_dc = gdi32.CreateCompatibleDC(screen_dc)
    if memory_dc == nil then
        user32.ReleaseDC(nil, screen_dc)
        return nil, "CreateCompatibleDC failed: " .. win_error_message()
    end

    local bitmap = gdi32.CreateCompatibleBitmap(screen_dc, width, height)
    if bitmap == nil then
        gdi32.DeleteDC(memory_dc)
        user32.ReleaseDC(nil, screen_dc)
        return nil, string.format("CreateCompatibleBitmap(%dx%d) failed: %s",
            width, height, win_error_message())
    end

    local previous = gdi32.SelectObject(memory_dc, bitmap)
    local blitted = gdi32.BitBlt(memory_dc, 0, 0, width, height, screen_dc, x, y, SRCCOPY)
    local blit_error = (blitted == 0) and win_error_message() or nil
    gdi32.SelectObject(memory_dc, previous)

    local pixels, pixel_error
    if blitted ~= 0 then
        pixels, pixel_error = read_dib_pixels(screen_dc, bitmap, width, height)
    end

    gdi32.DeleteObject(bitmap)
    gdi32.DeleteDC(memory_dc)
    user32.ReleaseDC(nil, screen_dc)

    if blitted == 0 then
        return nil, string.format("BitBlt of %dx%d at %d,%d failed: %s",
            width, height, x, y, blit_error)
    end
    if not pixels then
        return nil, pixel_error
    end

    return {
        width = width,
        height = height,
        pixels = pixels,
        x = x,
        y = y,
        source = "screen",
    }
end

local function win_window_process_name(hwnd)
    local process_id = ffi.new("DWORD[1]")
    user32.GetWindowThreadProcessId(hwnd, process_id)
    if process_id[0] == 0 then
        return "?"
    end

    local handle = kernel32.OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, process_id[0])
    if handle == nil then
        return "?"
    end

    local buffer = ffi.new("char[1024]")
    local size = ffi.new("DWORD[1]", 1024)
    local name = "?"
    if kernel32.QueryFullProcessImageNameA(handle, 0, buffer, size) ~= 0 then
        local path = ffi.string(buffer)
        name = path:match("([^\\/]+)$") or path
    end
    kernel32.CloseHandle(handle)

    return name
end

local function win_list_windows()
    local windows = {}

    local callback = ffi.cast("WNDENUMPROC", function(hwnd, _)
        if user32.IsWindowVisible(hwnd) == 0 then
            return 1
        end

        local title_length = user32.GetWindowTextLengthW(hwnd)
        if title_length <= 0 then
            return 1
        end

        local title_buffer = ffi.new("wchar_t[?]", title_length + 1)
        user32.GetWindowTextW(hwnd, title_buffer, title_length + 1)
        local title = wide_to_utf8(title_buffer)
        if title == "" then
            return 1
        end

        local bounds = ffi.new("RECT")
        user32.GetWindowRect(hwnd, bounds)

        table.insert(windows, {
            handle = hwnd,
            id = string.format("0x%X", tonumber(ffi.cast("uintptr_t", hwnd))),
            title = title,
            process = win_window_process_name(hwnd),
            width = tonumber(bounds.right - bounds.left),
            height = tonumber(bounds.bottom - bounds.top),
        })

        return 1
    end)

    local enumerated = user32.EnumWindows(callback, 0)
    if enumerated == 0 and #windows == 0 then
        return nil, "EnumWindows failed: " .. win_error_message()
    end

    return windows
end

local function win_capture_window(window)
    if user32.IsIconic(window.handle) ~= 0 then
        return nil, string.format("window %q is minimized; restore it before capturing",
            window.title)
    end

    local bounds = ffi.new("RECT")
    local have_bounds = false
    if dwmapi then
        have_bounds = dwmapi.DwmGetWindowAttribute(window.handle,
            DWMWA_EXTENDED_FRAME_BOUNDS, bounds, ffi.sizeof("RECT")) == 0
    end
    if not have_bounds then
        if user32.GetWindowRect(window.handle, bounds) == 0 then
            return nil, string.format("GetWindowRect failed for %q: %s",
                window.title, win_error_message())
        end
    end

    local x = tonumber(bounds.left)
    local y = tonumber(bounds.top)
    local width = tonumber(bounds.right - bounds.left)
    local height = tonumber(bounds.bottom - bounds.top)
    if width <= 0 or height <= 0 then
        return nil, string.format("window %q has an empty frame (%dx%d); it may be hidden",
            window.title, width, height)
    end

    local screen_dc = user32.GetDC(nil)
    if screen_dc == nil then
        return nil, "GetDC(NULL) failed: " .. win_error_message()
    end

    local memory_dc = gdi32.CreateCompatibleDC(screen_dc)
    if memory_dc == nil then
        user32.ReleaseDC(nil, screen_dc)
        return nil, "CreateCompatibleDC failed: " .. win_error_message()
    end

    local bitmap = gdi32.CreateCompatibleBitmap(screen_dc, width, height)
    if bitmap == nil then
        gdi32.DeleteDC(memory_dc)
        user32.ReleaseDC(nil, screen_dc)
        return nil, string.format("CreateCompatibleBitmap(%dx%d) failed: %s",
            width, height, win_error_message())
    end

    local previous = gdi32.SelectObject(memory_dc, bitmap)
    local warnings = {}
    local rendered = user32.PrintWindow(window.handle, memory_dc, PW_RENDERFULLCONTENT)

    if rendered == 0 then
        local last_error = tonumber(kernel32.GetLastError())
        local reason = (last_error ~= 0) and win_error_message(last_error)
            or "PrintWindow returned 0 without an error code"
        local blitted = gdi32.BitBlt(memory_dc, 0, 0, width, height, screen_dc, x, y, SRCCOPY)
        if blitted == 0 then
            gdi32.SelectObject(memory_dc, previous)
            gdi32.DeleteObject(bitmap)
            gdi32.DeleteDC(memory_dc)
            user32.ReleaseDC(nil, screen_dc)
            return nil, string.format("PrintWindow failed for %q (%s) and the screen fallback failed: %s",
                window.title, reason, win_error_message())
        end
        table.insert(warnings, string.format(
            "PrintWindow failed for %q (%s); captured on-screen pixels instead, "
            .. "which may include overlapping windows", window.title, reason))
    end

    gdi32.SelectObject(memory_dc, previous)
    local pixels, pixel_error = read_dib_pixels(screen_dc, bitmap, width, height)

    gdi32.DeleteObject(bitmap)
    gdi32.DeleteDC(memory_dc)
    user32.ReleaseDC(nil, screen_dc)

    if not pixels then
        return nil, pixel_error
    end

    return {
        width = width,
        height = height,
        pixels = pixels,
        x = x,
        y = y,
        source = "window",
        warnings = warnings,
    }
end

-- Build the same window record win_capture_window() consumes, but for whatever
-- window currently owns the foreground. Capture itself resolves the frame and
-- handles minimized or unrenderable windows with its usual diagnostics.
local function win_active_window()
    local handle = user32.GetForegroundWindow()
    if handle == nil then
        return nil, "no foreground window: the desktop or a secure screen has focus"
    end

    local title_length = user32.GetWindowTextLengthW(handle)
    local title_buffer = ffi.new("wchar_t[?]", title_length + 1)
    if title_length > 0 then
        user32.GetWindowTextW(handle, title_buffer, title_length + 1)
    end

    local title = wide_to_utf8(title_buffer)
    if title == "" then
        title = "(untitled window)"
    end

    return {
        handle = handle,
        id = string.format("0x%X", tonumber(ffi.cast("uintptr_t", handle))),
        title = title,
        process = win_window_process_name(handle),
        width = 0,
        height = 0,
    }
end

--------------------------------------------------------------------------------
-- Windows Region Selector
--------------------------------------------------------------------------------

-- Magnifier loupe shared by the selector and the editor: a 4x view of the
-- image under the cursor with a crosshair and a coordinate readout. Grouped in
-- one table to keep the main chunk's local slots in budget.
local loupe = {}

-- Sample rectangle centred on the cursor, clamped to the image. Sampling a
-- smaller area than requested only happens next to an edge or on a tiny image.
function loupe.source_rect(cursor_x, cursor_y, image_width, image_height,
                           sample_width, sample_height)
    local width = math.min(math.max(1, sample_width), math.max(1, image_width))
    local height = math.min(math.max(1, sample_height), math.max(1, image_height))

    local left = math.floor(cursor_x - width / 2)
    local top = math.floor(cursor_y - height / 2)
    left = math.max(0, math.min(image_width - width, left))
    top = math.max(0, math.min(image_height - height, top))
    return left, top, width, height
end

-- Panel position in view space: offset from the cursor, flipped to the other
-- side when it would leave the view, then clamped.
function loupe.panel_origin(cursor_x, cursor_y, view_width, view_height,
                            panel_width, panel_height, offset)
    local max_left = math.max(0, view_width - panel_width)
    local max_top = math.max(0, view_height - panel_height)

    local left = cursor_x + offset
    local top = cursor_y + offset
    if left + panel_width > view_width then
        -- Flip to the other side; fall back to the far edge when that side is
        -- too small either.
        left = cursor_x - offset - panel_width
        if left < 0 then
            left = max_left
        end
    end
    if top + panel_height > view_height then
        top = cursor_y - offset - panel_height
        if top < 0 then
            top = max_top
        end
    end

    left = math.max(0, math.min(max_left, left))
    top = math.max(0, math.min(max_top, top))
    return left, top
end

function loupe.readout(x, y)
    return string.format("X %d   Y %d", math.floor(x + 0.5), math.floor(y + 0.5))
end

function loupe.draw(dc, source_dc, options)
    local sample_left, sample_top, sample_width, sample_height = loupe.source_rect(
        options.cursor_x, options.cursor_y, options.image_width, options.image_height,
        options.sample_width, options.sample_height)

    local zoom = options.zoom or 4
    local scale = options.scale or 1
    local panel_width = math.max(1, math.floor(sample_width * zoom * scale + 0.5))
    local panel_height = math.max(1, math.floor(sample_height * zoom * scale + 0.5))
    local offset = math.max(8, math.floor(18 * scale))

    -- Measure the readout first: it sits under the panel and therefore takes
    -- part in the placement decision.
    local label = nil
    local text_width, text_height = 0, 0
    local padding = math.max(3, math.floor(5 * scale))
    local strip_height = 0
    if options.text ~= nil and options.text ~= "" and options.font ~= nil then
        label = utf8_to_wide(options.text)
        local measure = ffi.new("RECT")
        user32.DrawTextW(dc, label, -1, measure,
            bit.bor(DT_CALCRECT, DT_SINGLELINE, DT_LEFT))
        text_width = measure.right - measure.left
        text_height = measure.bottom - measure.top
        strip_height = text_height + padding * 2
    end

    local strip_width = math.max(panel_width, text_width + padding * 2)
    local unit_width = strip_width
    -- +1 leaves the panel's bottom border row free between panel and readout.
    local unit_height = panel_height + strip_height + 1

    local panel_left, panel_top = loupe.panel_origin(options.cursor_view_x,
        options.cursor_view_y, options.view_width, options.view_height,
        unit_width, unit_height, offset)

    gdi32.SetStretchBltMode(dc, COLORONCOLOR)
    gdi32.StretchBlt(dc, panel_left, panel_top, panel_width, panel_height,
        source_dc, sample_left, sample_top, sample_width, sample_height, SRCCOPY)

    -- Crosshair on the target pixel, outlined so it shows on any content.
    local cross_x = panel_left + math.floor(
        (options.cursor_x - sample_left) / sample_width * panel_width)
    local cross_y = panel_top + math.floor(
        (options.cursor_y - sample_top) / sample_height * panel_height)

    local outline_pen = gdi32.CreatePen(0, 3, 0x00000000)
    local cross_pen = gdi32.CreatePen(0, 1, 0x00FFFFFF)
    if outline_pen ~= nil then
        local previous = gdi32.SelectObject(dc, outline_pen)
        gdi32.MoveToEx(dc, cross_x, panel_top, nil)
        gdi32.LineTo(dc, cross_x, panel_top + panel_height)
        gdi32.MoveToEx(dc, panel_left, cross_y, nil)
        gdi32.LineTo(dc, panel_left + panel_width, cross_y)
        gdi32.SelectObject(dc, previous)
    end
    if cross_pen ~= nil then
        local previous = gdi32.SelectObject(dc, cross_pen)
        gdi32.MoveToEx(dc, cross_x, panel_top, nil)
        gdi32.LineTo(dc, cross_x, panel_top + panel_height)
        gdi32.MoveToEx(dc, panel_left, cross_y, nil)
        gdi32.LineTo(dc, panel_left + panel_width, cross_y)
        gdi32.SelectObject(dc, previous)
    end

    local border_brush = gdi32.CreateSolidBrush(0x00FFFFFF)
    if border_brush ~= nil then
        local frame = ffi.new("RECT")
        frame.left = panel_left - 1
        frame.top = panel_top - 1
        frame.right = panel_left + panel_width + 1
        frame.bottom = panel_top + panel_height + 1
        user32.FrameRect(dc, frame, border_brush)
        gdi32.DeleteObject(border_brush)
    end

    -- The readout sits directly under the panel so it never hides the sampled
    -- pixels.
    if label ~= nil then
        local strip = ffi.new("RECT")
        strip.left = panel_left
        strip.top = panel_top + panel_height + 1
        strip.right = panel_left + strip_width
        strip.bottom = strip.top + strip_height
        user32.FillRect(dc, strip, options.label_brush)

        local previous_font = gdi32.SelectObject(dc, options.font)
        gdi32.SetBkMode(dc, 1) -- TRANSPARENT
        gdi32.SetTextColor(dc, 0x00FFFFFF)

        local text_rect = ffi.new("RECT")
        text_rect.left = strip.left + padding
        text_rect.top = strip.top + padding
        text_rect.right = strip.right - padding
        text_rect.bottom = strip.bottom - padding
        user32.DrawTextW(dc, label, -1, text_rect,
            bit.bor(DT_LEFT, DT_SINGLELINE, DT_VCENTER))

        gdi32.SelectObject(dc, previous_font)
    end

    if outline_pen ~= nil then
        gdi32.DeleteObject(outline_pen)
    end
    if cross_pen ~= nil then
        gdi32.DeleteObject(cross_pen)
    end

    return panel_left, panel_top, panel_width, panel_height
end

-- WNDPROC callback bookkeeping for the selector and editor windows.
-- `window_procs.active` is the module-level anchor for the active callback:
-- RegisterClassW stores only a raw pointer, and LuaJIT may collect a
-- callback cdata once its local is no longer referenced, which would panic
-- on the next delivered message.
local window_procs = {
    active = nil,
}

-- Unregisters a window class and frees its WNDPROC callback once no window
-- of the class is left. Without this, a second selector or editor in the
-- same process (--hotkey) gets ERROR_CLASS_ALREADY_EXISTS and its messages
-- still go to the first run's closure and stale state, and every run leaks
-- one of LuaJIT's limited callback slots.
function window_procs.release_class(class_name, wnd_proc_pointer)
    user32.UnregisterClassW(class_name, nil)

    if window_procs.active == wnd_proc_pointer then
        window_procs.active = nil
    end
    wnd_proc_pointer:free()
end

local function win_select_region()
    local bounds, bounds_error = win_screen_bounds()
    if not bounds then
        return nil, bounds_error
    end

    local frozen, capture_error = win_capture_rect(bounds.x, bounds.y,
        bounds.width, bounds.height)
    if not frozen then
        return nil, capture_error
    end

    local width = bounds.width
    local height = bounds.height

    local screen_dc = user32.GetDC(nil)
    if screen_dc == nil then
        return nil, "GetDC(NULL) failed: " .. win_error_message()
    end

    local frozen_bitmap, frozen_dc, previous_frozen
    local back_bitmap, back_dc, previous_back
    local dim_bitmap, dim_dc
    local border_pen, handle_brush, handle_frame_brush, label_brush, hint_brush
    local font, owns_font

    local function release_gdi()
        if back_dc ~= nil and previous_back ~= nil then
            gdi32.SelectObject(back_dc, previous_back)
        end
        if back_dc ~= nil then
            gdi32.DeleteDC(back_dc)
        end
        if back_bitmap ~= nil then
            gdi32.DeleteObject(back_bitmap)
        end
        if frozen_dc ~= nil and previous_frozen ~= nil then
            gdi32.SelectObject(frozen_dc, previous_frozen)
        end
        if dim_dc ~= nil then
            gdi32.DeleteDC(dim_dc)
        end
        if dim_bitmap ~= nil then
            gdi32.DeleteObject(dim_bitmap)
        end
        if frozen_dc ~= nil then
            gdi32.DeleteDC(frozen_dc)
        end
        if frozen_bitmap ~= nil then
            gdi32.DeleteObject(frozen_bitmap)
        end
        if border_pen ~= nil then
            gdi32.DeleteObject(border_pen)
        end
        if handle_brush ~= nil then
            gdi32.DeleteObject(handle_brush)
        end
        if handle_frame_brush ~= nil then
            gdi32.DeleteObject(handle_frame_brush)
        end
        if label_brush ~= nil then
            gdi32.DeleteObject(label_brush)
        end
        if hint_brush ~= nil then
            gdi32.DeleteObject(hint_brush)
        end
        if owns_font and font ~= nil then
            gdi32.DeleteObject(font)
        end
        user32.ReleaseDC(nil, screen_dc)
    end

    local section_info = ffi.new("BITMAPINFO")
    section_info.bmiHeader.biSize = ffi.sizeof("BITMAPINFOHEADER")
    section_info.bmiHeader.biWidth = width
    section_info.bmiHeader.biHeight = -height
    section_info.bmiHeader.biPlanes = 1
    section_info.bmiHeader.biBitCount = 32
    section_info.bmiHeader.biCompression = BI_RGB

    local section_bits = ffi.new("void*[1]")
    frozen_bitmap = gdi32.CreateDIBSection(screen_dc, section_info, DIB_RGB_COLORS,
        section_bits, nil, 0)
    if frozen_bitmap == nil then
        local reason = win_error_message()
        release_gdi()
        return nil, "cannot create the frozen-frame bitmap: " .. reason
    end
    ffi.copy(section_bits[0], frozen.pixels, width * height * 4)

    frozen_dc = gdi32.CreateCompatibleDC(screen_dc)
    if frozen_dc == nil then
        local reason = win_error_message()
        release_gdi()
        return nil, "CreateCompatibleDC failed for the frozen frame: " .. reason
    end
    previous_frozen = gdi32.SelectObject(frozen_dc, frozen_bitmap)

    -- Offscreen frame buffer: every repaint composes a complete frame here and
    -- then presents it with a single BitBlt, so dragging never shows a partial
    -- dim/selection state.
    back_bitmap = gdi32.CreateDIBSection(screen_dc, section_info, DIB_RGB_COLORS,
        ffi.new("void*[1]"), nil, 0)
    if back_bitmap == nil then
        local reason = win_error_message()
        release_gdi()
        return nil, "cannot create the offscreen frame buffer: " .. reason
    end
    back_dc = gdi32.CreateCompatibleDC(screen_dc)
    if back_dc == nil then
        local reason = win_error_message()
        release_gdi()
        return nil, "CreateCompatibleDC failed for the frame buffer: " .. reason
    end
    previous_back = gdi32.SelectObject(back_dc, back_bitmap)

    local dim_info = ffi.new("BITMAPINFO")
    dim_info.bmiHeader.biSize = ffi.sizeof("BITMAPINFOHEADER")
    dim_info.bmiHeader.biWidth = 1
    dim_info.bmiHeader.biHeight = -1
    dim_info.bmiHeader.biPlanes = 1
    dim_info.bmiHeader.biBitCount = 32
    dim_info.bmiHeader.biCompression = BI_RGB

    local dim_bits = ffi.new("void*[1]")
    dim_bitmap = gdi32.CreateDIBSection(screen_dc, dim_info, DIB_RGB_COLORS,
        dim_bits, nil, 0)
    if dim_bitmap ~= nil then
        local dim_pixel = ffi.cast("uint8_t*", dim_bits[0])
        dim_pixel[0] = 0 -- blue
        dim_pixel[1] = 0 -- green
        dim_pixel[2] = 0 -- red
        dim_pixel[3] = 110

        dim_dc = gdi32.CreateCompatibleDC(screen_dc)
        if dim_dc ~= nil then
            gdi32.SelectObject(dim_dc, dim_bitmap)
        end
    end

    local dpi = tonumber(gdi32.GetDeviceCaps(screen_dc, LOGPIXELSY))
    if dpi <= 0 then
        dpi = 96
    end
    local scale = dpi / 96

    local font_face = utf8_to_wide("Segoe UI")
    font = gdi32.CreateFontW(-math.max(12, math.floor(15 * scale)), 0, 0, 0, 400,
        0, 0, 0, 1, 0, 0, 4, 0, font_face)
    if font ~= nil then
        owns_font = true
    else
        font = gdi32.GetStockObject(DEFAULT_GUI_FONT)
    end

    border_pen = gdi32.CreatePen(0, math.max(1, math.floor(2 * scale)), 0x0000A0FF)
    handle_brush = gdi32.CreateSolidBrush(0x00FFFFFF)
    handle_frame_brush = gdi32.CreateSolidBrush(0x00000000)
    label_brush = gdi32.CreateSolidBrush(0x00141414)
    hint_brush = gdi32.CreateSolidBrush(0x001C1C1C)

    local handle_size = math.max(4, math.floor(6 * scale))
    local hint_height = math.max(24, math.floor(30 * scale))
    local cross_cursor = user32.LoadCursorW(nil, ffi.cast("const wchar_t*", IDC_CROSS))

    local state = {
        width = width,
        height = height,
        dragging = false,
        anchor_x = 0,
        anchor_y = 0,
        cursor_x = 0,
        cursor_y = 0,
        pointer_seen = false,
        selection = nil,
        hover = nil,
        loupe = true,
        cancel_reason = nil,
        destroyed = false,
    }

    local overlay_hwnd = nil
    local probe_x, probe_y = 0, 0
    local probe_result = nil

    -- Top-level enumeration is the only reliable hit test here: WindowFromPoint
    -- would return this full-screen overlay instead of the window beneath it.
    local window_probe = ffi.cast("WNDENUMPROC", function(candidate, _)
        if candidate == overlay_hwnd then
            return 1
        end
        if user32.IsWindowVisible(candidate) == 0 then
            return 1
        end
        if user32.IsIconic(candidate) ~= 0 then
            return 1
        end
        if user32.GetWindowTextLengthW(candidate) <= 0 then
            return 1
        end

        local extended_style = tonumber(user32.GetWindowLongW(candidate, GWL_EXSTYLE))
        if bit.band(extended_style, WS_EX_TRANSPARENT) ~= 0
            or bit.band(extended_style, WS_EX_NOACTIVATE) ~= 0 then
            return 1
        end

        -- Shell and IME surfaces ("Windows Input Experience") are top-level
        -- CoreWindows that cover the desktop but cannot be captured meaningfully.
        local class_buffer = ffi.new("wchar_t[?]", 128)
        if user32.GetClassNameW(candidate, class_buffer, 128) > 0
            and wide_to_utf8(class_buffer) == "Windows.UI.Core.CoreWindow" then
            return 1
        end

        local candidate_rect = ffi.new("RECT")
        local have_rect = false
        if dwmapi then
            have_rect = dwmapi.DwmGetWindowAttribute(candidate,
                DWMWA_EXTENDED_FRAME_BOUNDS, candidate_rect,
                ffi.sizeof("RECT")) == 0
        end
        if not have_rect and user32.GetWindowRect(candidate, candidate_rect) == 0 then
            return 1
        end

        local left = tonumber(candidate_rect.left)
        local top = tonumber(candidate_rect.top)
        local right = tonumber(candidate_rect.right)
        local bottom = tonumber(candidate_rect.bottom)
        if probe_x < left or probe_x >= right or probe_y < top or probe_y >= bottom then
            return 1
        end

        local local_left = math.max(0, left - bounds.x)
        local local_top = math.max(0, top - bounds.y)
        local local_right = math.min(width, right - bounds.x)
        local local_bottom = math.min(height, bottom - bounds.y)
        if local_right - local_left < 2 or local_bottom - local_top < 2 then
            return 1
        end

        probe_result = {
            x = local_left,
            y = local_top,
            width = local_right - local_left,
            height = local_bottom - local_top,
        }
        return 0
    end)

    local function update_hover(cursor_x, cursor_y)
        probe_x = bounds.x + cursor_x
        probe_y = bounds.y + cursor_y
        probe_result = nil
        user32.EnumWindows(window_probe, 0)
        state.hover = probe_result
    end

    local function mouse_point(lparam)
        local packed = tonumber(lparam) or 0
        local x = bit.band(packed, 0xFFFF)
        local y = bit.band(bit.rshift(packed, 16), 0xFFFF)
        if x >= 32768 then
            x = x - 65536
        end
        if y >= 32768 then
            y = y - 65536
        end
        x = math.max(0, math.min(width - 1, x))
        y = math.max(0, math.min(height - 1, y))
        return x, y
    end

    local function draw_handles(dc, rectangle)
        local positions = {
            { rectangle.x, rectangle.y },
            { rectangle.x + rectangle.width - handle_size, rectangle.y },
            { rectangle.x, rectangle.y + rectangle.height - handle_size },
            { rectangle.x + rectangle.width - handle_size,
              rectangle.y + rectangle.height - handle_size },
        }

        for _, position in ipairs(positions) do
            local handle_rect = ffi.new("RECT")
            handle_rect.left = position[1]
            handle_rect.top = position[2]
            handle_rect.right = position[1] + handle_size
            handle_rect.bottom = position[2] + handle_size
            user32.FillRect(dc, handle_rect, handle_brush)
            user32.FrameRect(dc, handle_rect, handle_frame_brush)
        end
    end

    local function compose()
        local dc = back_dc
        gdi32.BitBlt(dc, 0, 0, width, height, frozen_dc, 0, 0, SRCCOPY)

        local rectangle
        local show_handles = false
        if state.dragging then
            rectangle = normalize_selection(state.anchor_x, state.anchor_y,
                state.cursor_x, state.cursor_y)
            show_handles = true
            if rectangle.width <= 2 and rectangle.height <= 2 and state.hover then
                rectangle = state.hover
            end
        elseif state.selection then
            rectangle = state.selection
            show_handles = true
        elseif state.hover then
            rectangle = state.hover
        end

        if rectangle then
            if msimg32 and dim_dc then
                local blend = ffi.new("BLENDFUNCTION")
                blend.BlendOp = 0
                blend.BlendFlags = 0
                blend.SourceConstantAlpha = 255
                blend.AlphaFormat = 1
                msimg32.AlphaBlend(dc, 0, 0, width, height, dim_dc, 0, 0, 1, 1, blend)
            end

            -- Keep the selected area at full brightness.
            gdi32.BitBlt(dc, rectangle.x, rectangle.y, rectangle.width, rectangle.height,
                frozen_dc, rectangle.x, rectangle.y, SRCCOPY)

            local old_pen = gdi32.SelectObject(dc, border_pen)
            local old_brush = gdi32.SelectObject(dc, gdi32.GetStockObject(NULL_BRUSH))
            gdi32.Rectangle(dc, rectangle.x, rectangle.y,
                rectangle.x + rectangle.width, rectangle.y + rectangle.height)
            gdi32.SelectObject(dc, old_pen)
            gdi32.SelectObject(dc, old_brush)

            if show_handles then
                draw_handles(dc, rectangle)
            end

            local label = utf8_to_wide(string.format("%d x %d",
                rectangle.width, rectangle.height))
            local measure = ffi.new("RECT")
            user32.DrawTextW(dc, label, -1, measure,
                bit.bor(DT_CALCRECT, DT_SINGLELINE, DT_LEFT))

            local text_width = measure.right - measure.left
            local text_height = measure.bottom - measure.top
            local padding = math.max(4, math.floor(6 * scale))
            local label_left = rectangle.x
            local label_top = rectangle.y - text_height - padding * 2 - 2
            if label_top < hint_height then
                label_top = rectangle.y + 2
            end
            if label_left + text_width + padding * 2 > width then
                label_left = width - text_width - padding * 2
            end
            if label_left < 0 then
                label_left = 0
            end

            local label_rect = ffi.new("RECT")
            label_rect.left = label_left
            label_rect.top = label_top
            label_rect.right = label_left + text_width + padding * 2
            label_rect.bottom = label_top + text_height + padding * 2
            user32.FillRect(dc, label_rect, label_brush)

            gdi32.SetBkMode(dc, 1) -- TRANSPARENT
            gdi32.SetTextColor(dc, 0x00FFFFFF)
            gdi32.SelectObject(dc, font)
            local text_rect = ffi.new("RECT")
            text_rect.left = label_rect.left + padding
            text_rect.top = label_rect.top + padding
            text_rect.right = label_rect.right - padding
            text_rect.bottom = label_rect.bottom - padding
            user32.DrawTextW(dc, label, -1, text_rect,
                bit.bor(DT_LEFT, DT_SINGLELINE, DT_VCENTER))
        end

        if state.loupe and state.pointer_seen then
            loupe.draw(dc, frozen_dc, {
                cursor_x = state.cursor_x,
                cursor_y = state.cursor_y,
                cursor_view_x = state.cursor_x,
                cursor_view_y = state.cursor_y,
                view_width = width,
                view_height = height,
                image_width = width,
                image_height = height,
                sample_width = 40,
                sample_height = 30,
                zoom = 4,
                scale = 1,
                font = font,
                label_brush = label_brush,
                text = loupe.readout(state.cursor_x, state.cursor_y),
            })
        end

        local hint_rect = ffi.new("RECT")
        hint_rect.left = 0
        hint_rect.top = 0
        hint_rect.right = width
        hint_rect.bottom = hint_height
        user32.FillRect(dc, hint_rect, hint_brush)

        gdi32.SetBkMode(dc, 1)
        gdi32.SetTextColor(dc, 0x00FFFFFF)
        gdi32.SelectObject(dc, font)
        local hint = utf8_to_wide(
            "Drag to select a region, or click a window      M loupe      Esc or right-click to cancel")
        user32.DrawTextW(dc, hint, -1, hint_rect,
            bit.bor(DT_CENTER, DT_VCENTER, DT_SINGLELINE))
    end

    local function paint(hwnd)
        local paint_struct = ffi.new("PAINTSTRUCT")
        local dc = user32.BeginPaint(hwnd, paint_struct)
        compose()
        gdi32.BitBlt(dc, 0, 0, width, height, back_dc, 0, 0, SRCCOPY)
        user32.EndPaint(hwnd, paint_struct)
    end

    local function handle_message(hwnd, message, wparam, lparam)
        if message == WM_PAINT then
            paint(hwnd)
            return 0
        elseif message == WM_ERASEBKGND then
            return 1
        elseif message == WM_SETCURSOR then
            if cross_cursor ~= nil then
                user32.SetCursor(cross_cursor)
            end
            return 1
        elseif message == WM_LBUTTONDOWN then
            state.anchor_x, state.anchor_y = mouse_point(lparam)
            state.cursor_x, state.cursor_y = state.anchor_x, state.anchor_y
            state.pointer_seen = true
            update_hover(state.anchor_x, state.anchor_y)
            state.dragging = true
            user32.SetCapture(hwnd)
            user32.InvalidateRect(hwnd, nil, 0)
            return 0
        elseif message == WM_MOUSEMOVE then
            state.pointer_seen = true
            if state.dragging then
                local next_x, next_y = mouse_point(lparam)
                if next_x ~= state.cursor_x or next_y ~= state.cursor_y then
                    state.cursor_x, state.cursor_y = next_x, next_y
                    user32.InvalidateRect(hwnd, nil, 0)
                end
            else
                local next_x, next_y = mouse_point(lparam)
                local previous_hover = state.hover
                local previous_x, previous_y = state.cursor_x, state.cursor_y
                state.cursor_x, state.cursor_y = next_x, next_y
                update_hover(next_x, next_y)
                local changed = (previous_hover == nil) ~= (state.hover == nil)
                    or (previous_hover ~= nil and state.hover ~= nil
                        and (previous_hover.x ~= state.hover.x
                            or previous_hover.y ~= state.hover.y
                            or previous_hover.width ~= state.hover.width
                            or previous_hover.height ~= state.hover.height))
                local moved = previous_x ~= next_x or previous_y ~= next_y
                if changed or (state.loupe and moved) then
                    user32.InvalidateRect(hwnd, nil, 0)
                end
            end
            return 0
        elseif message == WM_LBUTTONUP then
            if state.dragging then
                state.dragging = false
                user32.ReleaseCapture()
                state.cursor_x, state.cursor_y = mouse_point(lparam)

                local rectangle = normalize_selection(state.anchor_x, state.anchor_y,
                    state.cursor_x, state.cursor_y)
                if rectangle.width >= 2 and rectangle.height >= 2 then
                    state.selection = rectangle
                elseif state.hover then
                    -- A click without a drag means "take the window under the
                    -- cursor", the same gesture as most screenshot tools.
                    state.selection = state.hover
                else
                    state.cancel_reason = string.format(
                        "selection is too small (%dx%d); drag at least 2x2 pixels",
                        rectangle.width, rectangle.height)
                end

                user32.DestroyWindow(hwnd)
            end
            return 0
        elseif message == WM_RBUTTONUP then
            state.cancel_reason = "selection cancelled"
            user32.DestroyWindow(hwnd)
            return 0
        elseif message == WM_KEYDOWN then
            local key = tonumber(wparam)
            if key == VK_ESCAPE then
                state.cancel_reason = "selection cancelled"
                user32.DestroyWindow(hwnd)
                return 0
            end
            if key == VK_M then
                state.loupe = not state.loupe
                user32.InvalidateRect(hwnd, nil, 0)
                return 0
            end
        elseif message == WM_DESTROY then
            state.destroyed = true
            user32.PostQuitMessage(0)
            return 0
        end

        return user32.DefWindowProcW(hwnd, message, wparam, lparam)
    end

    local function wnd_proc(hwnd, message, wparam, lparam)
        local ok, result = pcall(handle_message, hwnd, message, wparam, lparam)
        if ok then
            return result
        end

        -- Never let a Lua error escape a Win32 callback: report it through the
        -- normal cancellation path so the user sees why the selection ended.
        state.cancel_reason = "selector error: " .. tostring(result)
        if not state.destroyed then
            user32.DestroyWindow(hwnd)
        end
        return 0
    end

    local class_name = utf8_to_wide("FShotRegionSelect")
    local window_title = utf8_to_wide("fshot region select")
    local wnd_proc_pointer = ffi.cast("WNDPROC", wnd_proc)
    window_procs.active = wnd_proc_pointer

    local window_class = ffi.new("WNDCLASSW")
    window_class.style = 0x0003 -- CS_HREDRAW | CS_VREDRAW
    window_class.lpfnWndProc = wnd_proc_pointer
    window_class.hCursor = cross_cursor
    window_class.hbrBackground = hint_brush
    window_class.lpszClassName = class_name

    local atom = user32.RegisterClassW(window_class)
    if atom == 0 then
        local code = tonumber(kernel32.GetLastError())
        if code ~= ERROR_CLASS_ALREADY_EXISTS then
            release_gdi()
            window_procs.release_class(class_name, wnd_proc_pointer)
            return nil, "RegisterClassW failed: " .. win_error_message(code)
        end
    end

    local hwnd = user32.CreateWindowExW(
        bit.bor(WS_EX_TOPMOST, WS_EX_TOOLWINDOW, WS_EX_LAYERED),
        class_name, window_title, WS_POPUP, bounds.x, bounds.y, width, height,
        nil, nil, nil, nil)
    if hwnd == nil then
        local reason = win_error_message()
        release_gdi()
        window_procs.release_class(class_name, wnd_proc_pointer)
        return nil, "CreateWindowExW failed: " .. reason
    end
    overlay_hwnd = hwnd

    -- Highlight the window under the pointer before the first frame is shown.
    local cursor_position = ffi.new("POINT")
    if user32.GetCursorPos(cursor_position) ~= 0 then
        local cursor_x = tonumber(cursor_position.x) - bounds.x
        local cursor_y = tonumber(cursor_position.y) - bounds.y
        if cursor_x >= 0 and cursor_x < width and cursor_y >= 0 and cursor_y < height then
            state.cursor_x, state.cursor_y = cursor_x, cursor_y
            state.pointer_seen = true
            update_hover(cursor_x, cursor_y)
        end
    end

    -- Start fully transparent: paint the complete first frame while hidden from
    -- the compositor, then reveal it in one step. Without this, the window shows
    -- an unpainted surface for a frame before WM_PAINT runs.
    local layered = user32.SetLayeredWindowAttributes(hwnd, 0, 0, LWA_ALPHA) ~= 0

    user32.ShowWindow(hwnd, SW_SHOW)
    pcall(function()
        user32.SetForegroundWindow(hwnd)
    end)

    -- Force the first composed frame while the window is still transparent.
    user32.InvalidateRect(hwnd, nil, 0)
    user32.UpdateWindow(hwnd)

    if layered then
        user32.SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA)
    end

    local loop_error = nil
    local message = ffi.new("MSG")
    while true do
        local result = user32.GetMessageW(message, nil, 0, 0)
        if result == 0 then
            break
        end
        if result == -1 then
            loop_error = "window message loop failed: " .. win_error_message()
            break
        end
        user32.TranslateMessage(message)
        user32.DispatchMessageW(message)
    end

    if not state.destroyed then
        user32.DestroyWindow(hwnd)
    end
    window_procs.release_class(class_name, wnd_proc_pointer)

    local selection = state.selection
    local cancel_reason = state.cancel_reason
    release_gdi()

    if not selection then
        return nil, loop_error or cancel_reason or "selection cancelled"
    end

    return {
        width = selection.width,
        height = selection.height,
        pixels = crop_bgra(frozen.pixels, width, selection),
        x = bounds.x + selection.x,
        y = bounds.y + selection.y,
        source = "select",
    }
end

--------------------------------------------------------------------------------
-- Windows Annotation Editor
--------------------------------------------------------------------------------

-- Clipboard and output helpers live with the command-line code below; the
-- forward declarations keep them visible to the editor's nested closures.
local win_copy_to_clipboard, resolve_output_path, write_binary_file, copy_saved_path
local write_stdout_binary, run_exec_hook

local EDITOR_PALETTE = {
    { name = "red", hex = "#E53935" },
    { name = "orange", hex = "#FB8C00" },
    { name = "yellow", hex = "#FDD835" },
    { name = "green", hex = "#43A047" },
    { name = "blue", hex = "#1E88E5" },
    { name = "black", hex = "#000000" },
}

local EDITOR_WIDTHS = { 2, 4, 6, 8, 12 }

-- Compact labels keep every tool beside the palette on narrow captures; the
-- window is widened to the toolbar's natural width when needed.
local EDITOR_TOOLS = {
    { id = "rect", label = "Rect", width = 46 },
    { id = "ellipse", label = "Oval", width = 44 },
    { id = "arrow", label = "Arrow", width = 50 },
    { id = "text", label = "Text", width = 44 },
    { id = "highlight", label = "Mark", width = 46 },
    { id = "redact", label = "Redact", width = 54 },
    { id = "crop", label = "Crop", width = 44 },
    { id = "move", label = "Move", width = 46 },
}

local EDITOR_TOOL_IDS = {}
for _, tool in ipairs(EDITOR_TOOLS) do
    EDITOR_TOOL_IDS[tool.id] = tool
end

local function tool_label(tool_id)
    local tool = EDITOR_TOOL_IDS[tool_id]
    return tool and tool.label or "Rect"
end


-- Annotations keep both drag endpoints: rectangles and redactions use the
-- normalized box, arrows need to know which end is the tip.
local function annotation_bounds(annotation)
    local left = math.min(annotation.x1, annotation.x2)
    local top = math.min(annotation.y1, annotation.y2)
    local right = math.max(annotation.x1, annotation.x2)
    local bottom = math.max(annotation.y1, annotation.y2)
    return left, top, right, bottom
end

local function annotation_size(annotation)
    local left, top, right, bottom = annotation_bounds(annotation)
    return right - left + 1, bottom - top + 1
end

-- Pure helpers for labels, crops, and hooks. They live in one table so the
-- main chunk stays under LuaJIT's 200-local limit; each entry is independent and
-- safe to unit test.
local editor_support = {}

-- Used by --tool diagnostics and the self-tests, so the list cannot drift from
-- the toolbar.
function editor_support.tool_names()
    local names = {}
    for _, tool in ipairs(EDITOR_TOOLS) do
        names[#names + 1] = tool.id
    end
    return table.concat(names, ", ")
end

-- Label height follows the line width so [ and ] also scale text.
function editor_support.text_height(line_width)
    return math.max(12, math.min(96, math.floor(line_width * 5 + 0.5)))
end

-- A single WM_CHAR code unit; surrogate pairs are rare in labels and are
-- dropped rather than mis-encoded.
function editor_support.utf16_to_utf8(code)
    if not IS_WINDOWS then
        return ""
    end
    if code < 32 or (code >= 0xD800 and code <= 0xDFFF) then
        return ""
    end

    local wide = ffi.new("wchar_t[2]")
    wide[0] = code
    wide[1] = 0
    return wide_to_utf8(wide)
end

-- Backspace must remove a whole code point, not one continuation byte.
function editor_support.remove_last_char(text)
    if text == "" then
        return text
    end

    local index = #text
    while index > 1 do
        local byte = text:byte(index)
        if byte < 0x80 or byte >= 0xC0 then
            break
        end
        index = index - 1
    end
    return text:sub(1, index - 1)
end

-- WM_CHAR code for Backspace. Kept on editor_support rather than as a file
-- local because the main chunk is close to LuaJIT's 200-local limit.
editor_support.BACKSPACE_CODE = 0x08

-- Applies one WM_CHAR code to a label buffer: Backspace removes the last code
-- point, printable characters append, and other control codes are ignored.
function editor_support.apply_text_code(buffer, code)
    if code == editor_support.BACKSPACE_CODE then
        return editor_support.remove_last_char(buffer)
    end

    if code >= 32 and code ~= 127 then
        return buffer .. editor_support.utf16_to_utf8(code)
    end

    return buffer
end

-- The last crop annotation wins; everything before it is just history.
function editor_support.crop_bounds(annotations, width, height)
    local crop = nil
    for _, annotation in ipairs(annotations) do
        if annotation.tool == "crop" then
            crop = annotation
        end
    end
    if crop == nil then
        return nil
    end

    local left, top, right, bottom = annotation_bounds(crop)
    left = math.max(0, math.floor(left))
    top = math.max(0, math.floor(top))
    right = math.min(width, math.ceil(right))
    bottom = math.min(height, math.ceil(bottom))
    if right - left < 1 or bottom - top < 1 then
        return nil
    end
    return left, top, right - left, bottom - top
end

-- Copy a sub-rectangle out of a top-down BGRA buffer. Bounds are clamped, so a
-- crop dragged past the edge still yields the visible part.
function editor_support.crop_pixels(pixels, width, height, left, top,
                                    crop_width, crop_height)
    left = math.max(0, math.floor(left))
    top = math.max(0, math.floor(top))
    crop_width = math.min(math.floor(crop_width), width - left)
    crop_height = math.min(math.floor(crop_height), height - top)
    if crop_width < 1 or crop_height < 1 then
        return nil, "crop region is outside the image"
    end

    local source = ffi.cast("uint8_t*", pixels)
    local cropped = ffi.new("uint8_t[?]", crop_width * crop_height * 4)
    for row = 0, crop_height - 1 do
        ffi.copy(cropped + row * crop_width * 4,
            source + ((top + row) * width + left) * 4, crop_width * 4)
    end
    return cropped
end

-- Bounds used for hit testing. Labels are measured approximately because the
-- exact GDI extent only exists while a device context is around.
function editor_support.hit_box(annotation)
    if annotation.tool == "text" then
        local height = editor_support.text_height(annotation.line_width or 4)
        local columns = math.max(2, #(annotation.text or ""))
        return annotation.x1, annotation.y1,
            annotation.x1 + math.floor(columns * height * 0.6),
            annotation.y1 + height
    end
    return annotation_bounds(annotation)
end

function editor_support.contains(annotation, x, y, tolerance)
    local left, top, right, bottom = editor_support.hit_box(annotation)
    return x >= left - tolerance and x <= right + tolerance
        and y >= top - tolerance and y <= bottom + tolerance
end

-- Handles only exist for box tools; arrows and labels are moved, not resized.
function editor_support.handle_at(annotation, x, y, tolerance)
    if annotation.tool == "text" or annotation.tool == "arrow" then
        return nil
    end

    local left, top, right, bottom = annotation_bounds(annotation)
    local corners = {
        { "nw", left, top },
        { "ne", right, top },
        { "sw", left, bottom },
        { "se", right, bottom },
    }
    for _, corner in ipairs(corners) do
        if math.abs(x - corner[2]) <= tolerance and math.abs(y - corner[3]) <= tolerance then
            return corner[1]
        end
    end
    return nil
end

function editor_support.hit_test(annotations, x, y, tolerance)
    for index = #annotations, 1, -1 do
        local annotation = annotations[index]
        local handle = editor_support.handle_at(annotation, x, y, tolerance)
        if handle ~= nil then
            return annotation, handle
        end
        if editor_support.contains(annotation, x, y, tolerance) then
            return annotation, nil
        end
    end
    return nil, nil
end

-- Clamp a translation so the shape stays inside the image; labels only have an
-- anchor to keep in bounds.
function editor_support.translate(annotation, dx, dy, width, height)
    if annotation.tool == "text" then
        local next_x = math.max(0, math.min(width, annotation.x1 + dx))
        local next_y = math.max(0, math.min(height, annotation.y1 + dy))
        if next_x == annotation.x1 and next_y == annotation.y1 then
            return false
        end
        annotation.x1, annotation.y1 = next_x, next_y
        return true
    end

    local left, top, right, bottom = annotation_bounds(annotation)
    if right - left <= width then
        if left + dx < 0 then
            dx = -left
        elseif right + dx > width then
            dx = width - right
        end
    end
    if bottom - top <= height then
        if top + dy < 0 then
            dy = -top
        elseif bottom + dy > height then
            dy = height - bottom
        end
    end
    if dx == 0 and dy == 0 then
        return false
    end

    annotation.x1 = annotation.x1 + dx
    annotation.y1 = annotation.y1 + dy
    annotation.x2 = annotation.x2 + dx
    annotation.y2 = annotation.y2 + dy
    return true
end

-- Resize from one corner. The opposite edges stay put and the box never gets
-- smaller than two pixels, so a handle can be dragged past its neighbor.
function editor_support.resize(annotation, corner, x, y, width, height)
    local left, top, right, bottom = annotation_bounds(annotation)
    x = math.max(0, math.min(width, x))
    y = math.max(0, math.min(height, y))

    if corner == "nw" then
        left, top = x, y
    elseif corner == "ne" then
        right, top = x, y
    elseif corner == "sw" then
        left, bottom = x, y
    else
        right, bottom = x, y
    end

    if right - left < 2 then
        if corner == "nw" or corner == "sw" then
            left = math.max(0, right - 2)
        else
            right = math.min(width, left + 2)
        end
    end
    if bottom - top < 2 then
        if corner == "nw" or corner == "ne" then
            top = math.max(0, bottom - 2)
        else
            bottom = math.min(height, top + 2)
        end
    end

    if left == math.min(annotation.x1, annotation.x2)
        and top == math.min(annotation.y1, annotation.y2)
        and right == math.max(annotation.x1, annotation.x2)
        and bottom == math.max(annotation.y1, annotation.y2) then
        return false
    end

    annotation.x1, annotation.y1, annotation.x2, annotation.y2 = left, top, right, bottom
    return true
end

-- Endpoints of the two barbs for an arrow whose tip is (x2, y2).
local function arrow_head_points(x1, y1, x2, y2, head_length)
    local delta_x = x2 - x1
    local delta_y = y2 - y1
    local length = math.sqrt(delta_x * delta_x + delta_y * delta_y)
    if length < 1 then
        return x2, y2, x2, y2
    end

    local unit_x = delta_x / length
    local unit_y = delta_y / length
    local spread = math.rad(24)
    local cosine = math.cos(spread)
    local sine = math.sin(spread)

    local left_x = x2 - head_length * (unit_x * cosine - unit_y * sine)
    local left_y = y2 - head_length * (unit_y * cosine + unit_x * sine)
    local right_x = x2 - head_length * (unit_x * cosine + unit_y * sine)
    local right_y = y2 - head_length * (unit_y * cosine - unit_x * sine)
    return left_x, left_y, right_x, right_y
end

-- Shared by the editor and the self-tests: shrink the region into the scratch
-- surface, then stretch the blocks back over the destination.
local function blit_redaction(dc, source_dc, scratch_dc,
                              source_left, source_top, source_width, source_height,
                              destination_left, destination_top,
                              destination_width, destination_height)
    if source_width <= 0 or source_height <= 0
        or destination_width <= 0 or destination_height <= 0 then
        return false
    end

    -- One block per ~12 px of the shorter side keeps text unreadable.
    local block = math.max(4, math.floor(math.min(source_width, source_height) / 12))
    local blocks_x = math.min(64, math.max(1, math.floor(source_width / block)))
    local blocks_y = math.min(64, math.max(1, math.floor(source_height / block)))

    -- HALFTONE averages each block instead of sampling a single pixel, so thin
    -- glyph strokes average into the block instead of being dropped or, worse,
    -- surviving as a readable pixel run. Windows requires the brush origin to be
    -- reset after selecting HALFTONE; skip the call if the mode was refused.
    local halftone = gdi32.SetStretchBltMode(scratch_dc, HALFTONE) ~= 0
    if halftone then
        gdi32.SetBrushOrgEx(scratch_dc, 0, 0, nil)
    else
        gdi32.SetStretchBltMode(scratch_dc, COLORONCOLOR)
    end
    gdi32.StretchBlt(scratch_dc, 0, 0, blocks_x, blocks_y, source_dc,
        source_left, source_top, source_width, source_height, SRCCOPY)
    if halftone then
        gdi32.SetStretchBltMode(scratch_dc, COLORONCOLOR)
    end

    gdi32.SetStretchBltMode(dc, COLORONCOLOR)
    return gdi32.StretchBlt(dc, destination_left, destination_top,
        destination_width, destination_height, scratch_dc,
        0, 0, blocks_x, blocks_y, SRCCOPY) ~= 0
end

-- Grouped so the editor's nested window procedures stay well under LuaJIT's
-- 60-upvalue limit; each message/key constant would otherwise cost one each.
local EDITOR_KEYS = {
    WM_PAINT = WM_PAINT,
    WM_ERASEBKGND = WM_ERASEBKGND,
    WM_SIZE = WM_SIZE,
    WM_SETCURSOR = WM_SETCURSOR,
    WM_LBUTTONDOWN = WM_LBUTTONDOWN,
    WM_MOUSEMOVE = WM_MOUSEMOVE,
    WM_LBUTTONUP = WM_LBUTTONUP,
    WM_RBUTTONUP = WM_RBUTTONUP,
    WM_KEYDOWN = WM_KEYDOWN,
    WM_CHAR = 0x0102,
    WM_CLOSE = WM_CLOSE,
    WM_DESTROY = WM_DESTROY,
    VK_BACK = editor_support.BACKSPACE_CODE,
    VK_ESCAPE = VK_ESCAPE,
    VK_E = 0x45,
    VK_RETURN = VK_RETURN,
    VK_CONTROL = VK_CONTROL,
    VK_1 = VK_1,
    VK_6 = VK_6,
    VK_R = VK_R,
    VK_T = VK_T,
    VK_C = VK_C,
    VK_S = VK_S,
    VK_Y = VK_Y,
    VK_Z = VK_Z,
    VK_OEM_4 = VK_OEM_4,
    VK_OEM_6 = VK_OEM_6,
    VK_ADD = VK_ADD,
    VK_SUBTRACT = VK_SUBTRACT,
    VK_M = VK_M,
    DT_LEFT = DT_LEFT,
    DT_CENTER = DT_CENTER,
    DT_VCENTER = DT_VCENTER,
    DT_SINGLELINE = DT_SINGLELINE,
    DT_NOCLIP = 0x00000100,
    DT_END_ELLIPSIS = DT_END_ELLIPSIS,
    VK_DELETE = 0x2E,
    VK_LEFT = 0x25,
    VK_UP = 0x26,
    VK_RIGHT = 0x27,
    VK_DOWN = 0x28,
    VK_SHIFT = 0x10,
    IDC_SIZEALL = 32646,
    IDC_SIZENWSE = 32642,
    IDC_SIZENESW = 32643,
}

local COLOR_NAMES = {
    red = "#E53935",
    orange = "#FB8C00",
    yellow = "#FDD835",
    green = "#43A047",
    blue = "#1E88E5",
    black = "#000000",
    white = "#FFFFFF",
}

-- Parse "#RRGGBB" or a palette name into a Win32 COLORREF (0x00BBGGRR).
local function parse_color(text)
    if not text or text == "" then
        return nil, "--color requires #RRGGBB or a color name"
    end

    local value = COLOR_NAMES[text:lower()] or text
    local red, green, blue = value:match("^#(%x%x)(%x%x)(%x%x)$")
    if not red then
        return nil, string.format(
            "invalid color %q: use #RRGGBB or one of red, orange, yellow, green, blue, black, white",
            text)
    end

    return tonumber(red, 16) + tonumber(green, 16) * 256 + tonumber(blue, 16) * 65536
end

local function color_to_hex(color)
    local red = color % 256
    local green = math.floor(color / 256) % 256
    local blue = math.floor(color / 65536) % 256
    return string.format("#%02X%02X%02X", red, green, blue)
end

for _, entry in ipairs(EDITOR_PALETTE) do
    entry.colorref = parse_color(entry.hex)
end

-- Largest scale that fits the image without ever upscaling past 1:1.
local function fit_scale(image_width, image_height, available_width, available_height)
    if image_width <= 0 or image_height <= 0
        or available_width <= 0 or available_height <= 0 then
        return 1
    end

    return math.min(1, available_width / image_width, available_height / image_height)
end

local function win_edit_image(image, options)
    if not IS_WINDOWS then
        return nil, "the annotation editor is only implemented on Windows"
    end

    local image_width = image.width
    local image_height = image.height
    local color_index = 1
    local width_index = 2
    for index, entry in ipairs(EDITOR_PALETTE) do
        if entry.colorref == options.editor_color then
            color_index = index
            break
        end
    end
    for index, width in ipairs(EDITOR_WIDTHS) do
        if width == options.editor_width then
            width_index = index
            break
        end
    end

    local screen_dc = user32.GetDC(nil)
    if screen_dc == nil then
        return nil, "GetDC(NULL) failed: " .. win_error_message()
    end

    local dpi = tonumber(gdi32.GetDeviceCaps(screen_dc, LOGPIXELSY))
    if dpi <= 0 then
        dpi = 96
    end
    local ui = dpi / 96
    local toolbar_height = math.max(34, math.floor(38 * ui))
    local status_height = math.max(22, math.floor(26 * ui))

    -- One layout pass drives both hit testing and the initial window width, so
    -- adding a tool can never push the right-hand buttons off-screen silently.
    local function build_toolbar_buttons(bar_height)
        local buttons = {}
        local cursor_x = math.floor(10 * ui)
        local cursor_y = math.floor(7 * ui)
        local button_height = math.max(18, bar_height - 2 * cursor_y)

        local function push_button(id, label, width)
            table.insert(buttons, {
                id = id,
                label = label,
                rect = {
                    left = cursor_x,
                    top = cursor_y,
                    right = cursor_x + width,
                    bottom = cursor_y + button_height,
                },
            })
            cursor_x = cursor_x + width + math.floor(6 * ui)
        end

        for _, tool in ipairs(EDITOR_TOOLS) do
            push_button("tool_" .. tool.id, tool.label, math.floor(tool.width * ui))
        end

        local swatch_size = math.max(12, button_height - math.floor(6 * ui))
        local swatch_pad = math.floor(3 * ui)
        for index = 1, #EDITOR_PALETTE do
            table.insert(buttons, {
                id = "color",
                index = index,
                rect = {
                    left = cursor_x,
                    top = cursor_y + swatch_pad,
                    right = cursor_x + swatch_size,
                    bottom = cursor_y + swatch_pad + swatch_size,
                },
            })
            cursor_x = cursor_x + swatch_size + math.floor(5 * ui)
        end

        cursor_x = cursor_x + math.floor(8 * ui)
        push_button("width_down", "-", math.floor(26 * ui))
        push_button("width_up", "+", math.floor(26 * ui))
        push_button("undo", "Undo", math.floor(54 * ui))
        push_button("copy", "Copy", math.floor(54 * ui))
        push_button("save", "Save", math.floor(54 * ui))

        return buttons, cursor_x + math.floor(10 * ui)
    end

    local image_bitmap, image_dc, previous_image
    local scratch_bitmap, scratch_dc, previous_scratch
    local font, owns_font
    local background_brush, toolbar_brush, status_brush, button_brush, active_brush
    local ring_brush, image_border_brush
    local swatch_brushes = {}
    local text_fonts = {}
    local owned_text_fonts = {}

    local function release_resources()
        if image_dc ~= nil and previous_image ~= nil then
            gdi32.SelectObject(image_dc, previous_image)
        end
        if image_dc ~= nil then
            gdi32.DeleteDC(image_dc)
        end
        if image_bitmap ~= nil then
            gdi32.DeleteObject(image_bitmap)
        end
        if scratch_dc ~= nil and previous_scratch ~= nil then
            gdi32.SelectObject(scratch_dc, previous_scratch)
        end
        if scratch_dc ~= nil then
            gdi32.DeleteDC(scratch_dc)
        end
        if scratch_bitmap ~= nil then
            gdi32.DeleteObject(scratch_bitmap)
        end
        for _, brush in ipairs(swatch_brushes) do
            gdi32.DeleteObject(brush)
        end
        for _, text_font in pairs(owned_text_fonts) do
            gdi32.DeleteObject(text_font)
        end
        if background_brush ~= nil then
            gdi32.DeleteObject(background_brush)
        end
        if toolbar_brush ~= nil then
            gdi32.DeleteObject(toolbar_brush)
        end
        if status_brush ~= nil then
            gdi32.DeleteObject(status_brush)
        end
        if button_brush ~= nil then
            gdi32.DeleteObject(button_brush)
        end
        if active_brush ~= nil then
            gdi32.DeleteObject(active_brush)
        end
        if ring_brush ~= nil then
            gdi32.DeleteObject(ring_brush)
        end
        if image_border_brush ~= nil then
            gdi32.DeleteObject(image_border_brush)
        end
        if owns_font and font ~= nil then
            gdi32.DeleteObject(font)
        end
        user32.ReleaseDC(nil, screen_dc)
    end

    local image_info = ffi.new("BITMAPINFO")
    image_info.bmiHeader.biSize = ffi.sizeof("BITMAPINFOHEADER")
    image_info.bmiHeader.biWidth = image_width
    image_info.bmiHeader.biHeight = -image_height
    image_info.bmiHeader.biPlanes = 1
    image_info.bmiHeader.biBitCount = 32
    image_info.bmiHeader.biCompression = BI_RGB

    local image_bits = ffi.new("void*[1]")
    image_bitmap = gdi32.CreateDIBSection(screen_dc, image_info, DIB_RGB_COLORS,
        image_bits, nil, 0)
    if image_bitmap == nil then
        local reason = win_error_message()
        release_resources()
        return nil, "cannot create the editor bitmap: " .. reason
    end
    ffi.copy(image_bits[0], image.pixels, image_width * image_height * 4)

    image_dc = gdi32.CreateCompatibleDC(screen_dc)
    if image_dc == nil then
        local reason = win_error_message()
        release_resources()
        return nil, "CreateCompatibleDC failed for the editor image: " .. reason
    end
    previous_image = gdi32.SelectObject(image_dc, image_bitmap)

    -- Shared scratch surface: redaction downsampling and the 1x1 alpha source
    -- for highlights both draw through it, so neither allocates per frame.
    local scratch_info = ffi.new("BITMAPINFO")
    scratch_info.bmiHeader.biSize = ffi.sizeof("BITMAPINFOHEADER")
    scratch_info.bmiHeader.biWidth = 64
    scratch_info.bmiHeader.biHeight = -64
    scratch_info.bmiHeader.biPlanes = 1
    scratch_info.bmiHeader.biBitCount = 32
    scratch_info.bmiHeader.biCompression = BI_RGB
    scratch_bitmap = gdi32.CreateDIBSection(screen_dc, scratch_info, DIB_RGB_COLORS,
        ffi.new("void*[1]"), nil, 0)
    if scratch_bitmap == nil then
        local reason = win_error_message()
        release_resources()
        return nil, "cannot create the annotation scratch surface: " .. reason
    end
    scratch_dc = gdi32.CreateCompatibleDC(screen_dc)
    if scratch_dc == nil then
        local reason = win_error_message()
        release_resources()
        return nil, "CreateCompatibleDC failed for the annotation scratch surface: "
            .. reason
    end
    previous_scratch = gdi32.SelectObject(scratch_dc, scratch_bitmap)

    local font_face = utf8_to_wide("Segoe UI")
    font = gdi32.CreateFontW(-math.max(12, math.floor(15 * ui)), 0, 0, 0, 400,
        0, 0, 0, 1, 0, 0, 4, 0, font_face)
    if font ~= nil then
        owns_font = true
    else
        font = gdi32.GetStockObject(DEFAULT_GUI_FONT)
    end

    background_brush = gdi32.CreateSolidBrush(0x00202020)
    toolbar_brush = gdi32.CreateSolidBrush(0x00342F2F)
    status_brush = gdi32.CreateSolidBrush(0x002A2525)
    button_brush = gdi32.CreateSolidBrush(0x004A4343)
    active_brush = gdi32.CreateSolidBrush(0x006E5A5A)
    ring_brush = gdi32.CreateSolidBrush(0x00FFFFFF)
    image_border_brush = gdi32.CreateSolidBrush(0x00787878)
    for index, entry in ipairs(EDITOR_PALETTE) do
        swatch_brushes[index] = gdi32.CreateSolidBrush(entry.colorref)
    end

    -- Place the editor on the monitor that owned the capture.
    local monitor_rect = ffi.new("RECT")
    monitor_rect.left = image.x or 0
    monitor_rect.top = image.y or 0
    monitor_rect.right = monitor_rect.left + image_width
    monitor_rect.bottom = monitor_rect.top + image_height

    local monitor_info = ffi.new("MONITORINFO")
    monitor_info.cbSize = ffi.sizeof("MONITORINFO")
    local monitor = user32.MonitorFromRect(monitor_rect, MONITOR_DEFAULTTONEAREST)

    local work = {
        x = 0,
        y = 0,
        width = user32.GetSystemMetrics(0),
        height = user32.GetSystemMetrics(1),
    }
    if monitor ~= nil and user32.GetMonitorInfoW(monitor, monitor_info) ~= 0 then
        work.x = monitor_info.rcWork.left
        work.y = monitor_info.rcWork.top
        work.width = monitor_info.rcWork.right - monitor_info.rcWork.left
        work.height = monitor_info.rcWork.bottom - monitor_info.rcWork.top
    end

    local margin_x = math.floor(24 * ui)
    local margin_y = math.floor(20 * ui)

    -- Reserve room for the title bar and borders so the fitted window stays
    -- inside the work area instead of hanging off the bottom edge.
    local frame_rect = ffi.new("RECT")
    frame_rect.left = 0
    frame_rect.top = 0
    frame_rect.right = 1000
    frame_rect.bottom = 1000
    user32.AdjustWindowRect(frame_rect, WS_OVERLAPPEDWINDOW, 0)
    local frame_width = frame_rect.right - frame_rect.left - 1000
    local frame_height = frame_rect.bottom - frame_rect.top - 1000

    local available_width = math.max(1, work.width - 2 * margin_x - frame_width)
    local available_height = math.max(1,
        work.height - toolbar_height - status_height - 2 * margin_y - frame_height)

    local initial_scale = fit_scale(image_width, image_height,
        available_width, available_height)
    local initial_display_width = math.max(1, math.floor(image_width * initial_scale + 0.5))
    local initial_display_height = math.max(1, math.floor(image_height * initial_scale + 0.5))
    local _, toolbar_natural_width = build_toolbar_buttons(toolbar_height)
    local initial_client_width = math.max(initial_display_width + 2 * margin_x,
        math.floor(660 * ui), toolbar_natural_width)
    local initial_client_height = toolbar_height + initial_display_height + status_height
        + 2 * margin_y

    local window_rect = ffi.new("RECT")
    window_rect.left = 0
    window_rect.top = 0
    window_rect.right = initial_client_width
    window_rect.bottom = initial_client_height
    user32.AdjustWindowRect(window_rect, WS_OVERLAPPEDWINDOW, 0)
    local window_width = window_rect.right - window_rect.left
    local window_height = window_rect.bottom - window_rect.top
    local window_x = work.x + math.floor((work.width - window_width) / 2)
    local window_y = work.y + math.floor((work.height - window_height) / 2)
    window_x = math.max(work.x, math.min(window_x, work.x + work.width - window_width))
    window_y = math.max(work.y, math.min(window_y, work.y + work.height - window_height))

    local state = {
        client_width = initial_client_width,
        client_height = initial_client_height,
        scale = initial_scale,
        display_width = initial_display_width,
        display_height = initial_display_height,
        ox = 0,
        oy = 0,
        annotations = {},
        undo_stack = {},
        redo_stack = {},
        buttons = {},
        dragging = false,
        start_x = 0,
        start_y = 0,
        current_x = 0,
        current_y = 0,
        last_x = 0,
        last_y = 0,
        color_index = color_index,
        color = options.editor_color,
        tool = options.tool or "rect",
        width_index = width_index,
        width_px = options.editor_width,
        text_edit = nil,
        selection = nil,
        hover = nil,
        gesture = nil,
        loupe = false,
        discard_armed = false,
        status = string.format(
            "%s  %s  %d px   |   drag to draw   |   T tool   |   M loupe   |   Ctrl+Z undo   |   Enter save+copy   |   Esc discard",
            tool_label(options.tool), color_to_hex(options.editor_color),
            options.editor_width),
        status_is_error = false,
        result = nil,
        fatal = nil,
        destroyed = false,
        back_bitmap = nil,
        back_dc = nil,
        previous_back = nil,
    }

    local hwnd

    local function set_status(text, is_error)
        state.status = tostring(text):gsub("%s+", " ")
        state.status_is_error = is_error or false
        if hwnd ~= nil and not state.destroyed then
            user32.InvalidateRect(hwnd, nil, 0)
        end
    end

    local function copy_annotations()
        local copied = {}
        for index, annotation in ipairs(state.annotations) do
            copied[index] = {
                tool = annotation.tool,
                x1 = annotation.x1,
                y1 = annotation.y1,
                x2 = annotation.x2,
                y2 = annotation.y2,
                color = annotation.color,
                line_width = annotation.line_width,
                text = annotation.text,
            }
        end
        return copied
    end

    local function undo()
        if #state.undo_stack == 0 then
            set_status("Nothing to undo")
            return
        end
        table.insert(state.redo_stack, copy_annotations())
        state.annotations = table.remove(state.undo_stack)
        -- Undo replaces the annotation tables, so any selection would dangle.
        state.selection = nil
        state.hover = nil
        state.gesture = nil
        set_status(string.format("Undo  (%d shape%s)", #state.annotations,
            #state.annotations == 1 and "" or "s"))
    end

    local function redo()
        if #state.redo_stack == 0 then
            set_status("Nothing to redo")
            return
        end
        table.insert(state.undo_stack, copy_annotations())
        state.annotations = table.remove(state.redo_stack)
        state.selection = nil
        state.hover = nil
        state.gesture = nil
        set_status(string.format("Redo  (%d shape%s)", #state.annotations,
            #state.annotations == 1 and "" or "s"))
    end

    local function adjust_width(delta)
        state.width_index = math.max(1, math.min(#EDITOR_WIDTHS,
            state.width_index + delta))
        state.width_px = EDITOR_WIDTHS[state.width_index]
        set_status(string.format("Line width  %d px", state.width_px))
    end

    local function set_tool(tool_id)
        if not EDITOR_TOOL_IDS[tool_id] then
            return
        end

        state.tool = tool_id
        state.hover = nil
        if tool_id ~= "move" then
            state.gesture = nil
        end
        set_status(string.format("Tool  %s", tool_label(tool_id)))
    end

    local function cycle_tool()
        local next_index = 1
        for index, tool in ipairs(EDITOR_TOOLS) do
            if tool.id == state.tool then
                next_index = index % #EDITOR_TOOLS + 1
                break
            end
        end

        set_tool(EDITOR_TOOLS[next_index].id)
    end

    -- Label editing lives in one table so the window procedure, which is close
    -- to LuaJIT's upvalue limit, captures a single additional binding.
    local text_editor = {}

    function text_editor.status()
        local editing = state.text_edit
        if editing == nil then
            return
        end

        set_status(string.format(
            "Text  %d char%s   |   type   |   Enter commit   |   Esc cancel",
            #editing.buffer, #editing.buffer == 1 and "" or "s"))
    end

    function text_editor.cancel()
        if state.text_edit == nil then
            return false
        end

        state.text_edit = nil
        set_status("Text cancelled")
        return true
    end

    function text_editor.commit()
        local editing = state.text_edit
        if editing == nil then
            return false
        end

        state.text_edit = nil
        local text = editing.buffer:gsub("%s+$", "")
        if text == "" then
            set_status("Empty label discarded")
            return false
        end

        table.insert(state.undo_stack, copy_annotations())
        state.redo_stack = {}
        table.insert(state.annotations, {
            tool = "text",
            x1 = editing.x,
            y1 = editing.y,
            x2 = editing.x,
            y2 = editing.y,
            text = text,
            color = editing.color,
            line_width = editing.line_width,
        })
        set_status(string.format("Text  %q", text))
        return true
    end

    function text_editor.start(image_x, image_y)
        text_editor.commit()
        state.text_edit = {
            x = image_x,
            y = image_y,
            buffer = "",
            color = state.color,
            line_width = state.width_px,
        }
        text_editor.status()
    end

    function text_editor.type_code(code)
        local editing = state.text_edit
        if editing == nil then
            return
        end

        editing.buffer = editor_support.apply_text_code(editing.buffer, code)
        text_editor.status()
    end

    local function to_rect(rectangle)
        local rect = ffi.new("RECT")
        rect.left = rectangle.left
        rect.top = rectangle.top
        rect.right = rectangle.right
        rect.bottom = rectangle.bottom
        return rect
    end

    local function draw_text(dc, text, rect, color, format)
        gdi32.SetBkMode(dc, 1) -- TRANSPARENT
        gdi32.SetTextColor(dc, color)
        gdi32.SelectObject(dc, font)
        user32.DrawTextW(dc, utf8_to_wide(text), -1, rect, format)
    end

    local function fill_alpha_rect(dc, left, top, right, bottom, color, alpha)
        local destination_left = math.floor(left + 0.5)
        local destination_top = math.floor(top + 0.5)
        local width = math.floor(right + 0.5) - destination_left
        local height = math.floor(bottom + 0.5) - destination_top
        if width <= 0 or height <= 0 then
            return
        end

        local brush = gdi32.CreateSolidBrush(color)
        if msimg32 == nil or scratch_dc == nil then
            -- Without AlphaBlend, outline the region so it is still visible.
            if brush ~= nil then
                local frame = ffi.new("RECT")
                frame.left = destination_left
                frame.top = destination_top
                frame.right = destination_left + width
                frame.bottom = destination_top + height
                user32.FrameRect(dc, frame, brush)
                gdi32.DeleteObject(brush)
            end
            return
        end

        local pixel = ffi.new("RECT")
        pixel.left = 0
        pixel.top = 0
        pixel.right = 1
        pixel.bottom = 1
        user32.FillRect(scratch_dc, pixel, brush)
        gdi32.DeleteObject(brush)

        local blend = ffi.new("BLENDFUNCTION")
        blend.BlendOp = 0
        blend.BlendFlags = 0
        blend.SourceConstantAlpha = alpha
        blend.AlphaFormat = 0
        msimg32.AlphaBlend(dc, destination_left, destination_top, width, height,
            scratch_dc, 0, 0, 1, 1, blend)
    end

    -- Labels get one font per pixel height; the cache keeps [ and ] responsive
    -- while typing, and the editor deletes what it created.
    local function font_for_text_height(pixel_height)
        local height = math.max(6, math.floor(pixel_height + 0.5))
        local cached = text_fonts[height]
        if cached ~= nil then
            return cached
        end

        local face = utf8_to_wide("Segoe UI")
        local created = gdi32.CreateFontW(-height, 0, 0, 0, 600, 0, 0, 0, 1, 0, 0, 5, 0,
            face)
        if created ~= nil then
            text_fonts[height] = created
            owned_text_fonts[#owned_text_fonts + 1] = created
            return created
        end

        text_fonts[height] = font
        return font
    end

    local function draw_text_label(dc, annotation, origin_x, origin_y, scale,
                                   preview_suffix)
        local text = (annotation.text or "") .. (preview_suffix or "")
        if text == "" then
            return
        end

        local height = editor_support.text_height(annotation.line_width or 4) * scale
        local label_font = font_for_text_height(height)
        local previous_font = gdi32.SelectObject(dc, label_font)

        gdi32.SetBkMode(dc, 1) -- TRANSPARENT
        gdi32.SetTextColor(dc, annotation.color)
        local rect = ffi.new("RECT")
        rect.left = math.floor(origin_x + annotation.x1 * scale + 0.5)
        rect.top = math.floor(origin_y + annotation.y1 * scale + 0.5)
        rect.right = rect.left + math.floor(image_width * scale) + 1
        rect.bottom = rect.top + math.floor(height * 1.5 + 4 * scale) + 2
        user32.DrawTextW(dc, utf8_to_wide(text), -1, rect,
            bit.bor(EDITOR_KEYS.DT_LEFT, EDITOR_KEYS.DT_SINGLELINE,
                EDITOR_KEYS.DT_NOCLIP))

        gdi32.SelectObject(dc, previous_font)
    end

    -- Everything outside the kept region is dimmed, so the crop preview cannot
    -- be mistaken for the saved image.
    local function draw_crop_mask(dc, annotation, origin_x, origin_y, scale)
        local left, top, right, bottom = annotation_bounds(annotation)
        local destination_left = math.floor(origin_x + left * scale + 0.5)
        local destination_top = math.floor(origin_y + top * scale + 0.5)
        local destination_right = math.floor(origin_x + right * scale + 0.5)
        local destination_bottom = math.floor(origin_y + bottom * scale + 0.5)

        local area_left = origin_x
        local area_top = origin_y
        local area_right = origin_x + image_width * scale
        local area_bottom = origin_y + image_height * scale
        local shadow = 0x00000000

        fill_alpha_rect(dc, area_left, area_top, area_right, destination_top, shadow, 150)
        fill_alpha_rect(dc, area_left, destination_bottom, area_right, area_bottom,
            shadow, 150)
        fill_alpha_rect(dc, area_left, destination_top, destination_left,
            destination_bottom, shadow, 150)
        fill_alpha_rect(dc, destination_right, destination_top, area_right,
            destination_bottom, shadow, 150)

        local frame = ffi.new("RECT")
        frame.left = destination_left
        frame.top = destination_top
        frame.right = destination_right
        frame.bottom = destination_bottom
        user32.FrameRect(dc, frame, ring_brush)
    end

    -- Pixelate the pixels under the annotation by shrinking them into the
    -- scratch surface and stretching the blocks back over the region.
    local function draw_redaction(dc, source_dc, left, top, right, bottom,
                                  origin_x, origin_y, scale)
        if source_dc == nil or scratch_dc == nil then
            return
        end

        local source_left = math.max(0, math.floor(left))
        local source_top = math.max(0, math.floor(top))
        local source_right = math.min(image_width, math.ceil(right))
        local source_bottom = math.min(image_height, math.ceil(bottom))
        local source_width = source_right - source_left
        local source_height = source_bottom - source_top
        if source_width <= 0 or source_height <= 0 then
            return
        end

        local destination_left = math.floor(origin_x + left * scale + 0.5)
        local destination_top = math.floor(origin_y + top * scale + 0.5)
        local destination_right = math.floor(origin_x + right * scale + 0.5)
        local destination_bottom = math.floor(origin_y + bottom * scale + 0.5)
        local destination_width = destination_right - destination_left
        local destination_height = destination_bottom - destination_top
        if destination_width <= 0 or destination_height <= 0 then
            return
        end

        blit_redaction(dc, source_dc, scratch_dc,
            source_left, source_top, source_width, source_height,
            destination_left, destination_top, destination_width, destination_height)
    end

    local function draw_annotation(dc, annotation, origin_x, origin_y, scale, source_dc)
        -- Labels are anchored at a point, so they have no box to normalize.
        if annotation.tool == "text" then
            draw_text_label(dc, annotation, origin_x, origin_y, scale)
            return
        end

        local left, top, right, bottom = annotation_bounds(annotation)
        if right <= left and bottom <= top then
            return
        end

        if annotation.tool == "crop" then
            draw_crop_mask(dc, annotation, origin_x, origin_y, scale)
            return
        end

        if annotation.tool == "redact" then
            draw_redaction(dc, source_dc, left, top, right, bottom,
                origin_x, origin_y, scale)
            return
        end

        local destination_left = origin_x + left * scale
        local destination_top = origin_y + top * scale
        local destination_right = origin_x + right * scale
        local destination_bottom = origin_y + bottom * scale

        if annotation.tool == "highlight" then
            fill_alpha_rect(dc, destination_left, destination_top,
                destination_right, destination_bottom, annotation.color, 70)
            return
        end

        local pen_width = math.max(1, math.floor(annotation.line_width * scale + 0.5))
        local pen = gdi32.CreatePen(0, pen_width, annotation.color)
        if pen == nil then
            return
        end
        local old_pen = gdi32.SelectObject(dc, pen)

        if annotation.tool == "ellipse" then
            local old_brush = gdi32.SelectObject(dc, gdi32.GetStockObject(NULL_BRUSH))
            gdi32.Ellipse(dc, math.floor(destination_left + 0.5),
                math.floor(destination_top + 0.5), math.floor(destination_right + 0.5),
                math.floor(destination_bottom + 0.5))
            gdi32.SelectObject(dc, old_brush)
        elseif annotation.tool == "arrow" then
            local start_x = origin_x + annotation.x1 * scale
            local start_y = origin_y + annotation.y1 * scale
            local tip_x = origin_x + annotation.x2 * scale
            local tip_y = origin_y + annotation.y2 * scale
            local head_length = math.max(8 * scale, pen_width * 4)
            local left_x, left_y, right_x, right_y = arrow_head_points(
                start_x, start_y, tip_x, tip_y, head_length)

            gdi32.MoveToEx(dc, math.floor(start_x + 0.5), math.floor(start_y + 0.5), nil)
            gdi32.LineTo(dc, math.floor(tip_x + 0.5), math.floor(tip_y + 0.5))
            gdi32.MoveToEx(dc, math.floor(tip_x + 0.5), math.floor(tip_y + 0.5), nil)
            gdi32.LineTo(dc, math.floor(left_x + 0.5), math.floor(left_y + 0.5))
            gdi32.MoveToEx(dc, math.floor(tip_x + 0.5), math.floor(tip_y + 0.5), nil)
            gdi32.LineTo(dc, math.floor(right_x + 0.5), math.floor(right_y + 0.5))
        else
            local old_brush = gdi32.SelectObject(dc, gdi32.GetStockObject(NULL_BRUSH))
            gdi32.Rectangle(dc, math.floor(destination_left + 0.5),
                math.floor(destination_top + 0.5), math.floor(destination_right + 0.5),
                math.floor(destination_bottom + 0.5))
            gdi32.SelectObject(dc, old_brush)
        end

        gdi32.SelectObject(dc, old_pen)
        gdi32.DeleteObject(pen)
    end

    -- Selection, moving, resizing, and deletion for the Move tool. Grouped in one
    -- table to stay clear of the window procedure's upvalue budget.
    local move_tool = {}

    function move_tool.tolerance()
        return math.max(2, 5 / math.max(state.scale, 0.05))
    end

    function move_tool.reset()
        state.selection = nil
        state.hover = nil
        state.gesture = nil
    end

    function move_tool.hit(x, y)
        return editor_support.hit_test(state.annotations, x, y, move_tool.tolerance())
    end

    function move_tool.begin(x, y)
        local annotation, handle = move_tool.hit(x, y)
        if annotation == nil then
            state.selection = nil
            set_status("Move  click a shape to select it")
            return false
        end

        state.selection = annotation
        state.gesture = {
            annotation = annotation,
            handle = handle,
            start_x = x,
            start_y = y,
            origin = {
                x1 = annotation.x1,
                y1 = annotation.y1,
                x2 = annotation.x2,
                y2 = annotation.y2,
            },
            snapshot = copy_annotations(),
            changed = false,
        }
        set_status(string.format(
            "%s  |  drag to move  |  Delete removes  |  arrows nudge",
            tool_label(annotation.tool)))
        return true
    end

    function move_tool.update(x, y)
        local gesture = state.gesture
        if gesture == nil then
            return false
        end

        local annotation = gesture.annotation
        local changed
        if gesture.handle ~= nil then
            changed = editor_support.resize(annotation, gesture.handle, x, y,
                image_width, image_height)
        else
            annotation.x1, annotation.y1 = gesture.origin.x1, gesture.origin.y1
            annotation.x2, annotation.y2 = gesture.origin.x2, gesture.origin.y2
            changed = editor_support.translate(annotation, x - gesture.start_x,
                y - gesture.start_y, image_width, image_height)
        end

        gesture.changed = gesture.changed or changed
        return changed
    end

    function move_tool.finish()
        local gesture = state.gesture
        if gesture == nil then
            return
        end

        state.gesture = nil
        if gesture.changed then
            table.insert(state.undo_stack, gesture.snapshot)
            state.redo_stack = {}
            set_status(string.format("%s  updated  |  Ctrl+Z undoes",
                tool_label(gesture.annotation.tool)))
        end
    end

    function move_tool.delete()
        local selected = state.selection
        if selected == nil then
            set_status("Nothing selected; click a shape with the Move tool first", true)
            return
        end

        for index, annotation in ipairs(state.annotations) do
            if annotation == selected then
                table.insert(state.undo_stack, copy_annotations())
                state.redo_stack = {}
                table.remove(state.annotations, index)
                move_tool.reset()
                set_status(string.format("Deleted %s  |  Ctrl+Z restores it",
                    tool_label(selected.tool)))
                return
            end
        end

        move_tool.reset()
    end

    function move_tool.nudge(dx, dy)
        local selected = state.selection
        if selected == nil then
            set_status("Nothing selected; click a shape with the Move tool first", true)
            return
        end

        table.insert(state.undo_stack, copy_annotations())
        state.redo_stack = {}
        if editor_support.translate(selected, dx, dy, image_width, image_height) then
            set_status(string.format("%s  nudged %d,%d", tool_label(selected.tool), dx, dy))
        end
    end

    function move_tool.draw_frame(dc, annotation, with_handles)
        local left, top, right, bottom = editor_support.hit_box(annotation)
        local screen_left = math.floor(state.ox + left * state.scale + 0.5)
        local screen_top = math.floor(state.oy + top * state.scale + 0.5)
        local screen_right = math.floor(state.ox + right * state.scale + 0.5)
        local screen_bottom = math.floor(state.oy + bottom * state.scale + 0.5)

        local frame = ffi.new("RECT")
        frame.left = screen_left - 1
        frame.top = screen_top - 1
        frame.right = screen_right + 1
        frame.bottom = screen_bottom + 1
        user32.FrameRect(dc, frame, ring_brush)

        if not with_handles or annotation.tool == "text" or annotation.tool == "arrow" then
            return
        end

        local handle_size = math.max(4, math.floor(5 * ui))
        local points = {
            { screen_left, screen_top },
            { screen_right, screen_top },
            { screen_left, screen_bottom },
            { screen_right, screen_bottom },
        }
        for _, point in ipairs(points) do
            local handle = ffi.new("RECT")
            handle.left = point[1] - math.floor(handle_size / 2)
            handle.top = point[2] - math.floor(handle_size / 2)
            handle.right = handle.left + handle_size
            handle.bottom = handle.top + handle_size
            user32.FillRect(dc, handle, ring_brush)
        end
    end

    function move_tool.draw(dc)
        local selected = state.selection
        local hovered = state.hover
        if hovered ~= nil and hovered ~= selected then
            move_tool.draw_frame(dc, hovered, false)
        end
        if selected ~= nil then
            move_tool.draw_frame(dc, selected, true)
        end
    end

    local function update_layout()
        local client_width = math.max(1, state.client_width)
        local client_height = math.max(1, state.client_height)
        local area_top = toolbar_height
        local area_height = math.max(1, client_height - toolbar_height - status_height)

        state.scale = fit_scale(image_width, image_height,
            math.max(1, client_width - 2 * margin_x),
            math.max(1, area_height - 2 * margin_y))
        state.display_width = math.max(1, math.floor(image_width * state.scale + 0.5))
        state.display_height = math.max(1, math.floor(image_height * state.scale + 0.5))
        state.ox = math.floor((client_width - state.display_width) / 2)
        state.oy = area_top + math.floor((area_height - state.display_height) / 2)

        state.buttons = build_toolbar_buttons(toolbar_height)
    end

    local function release_back_buffer()
        if state.back_dc ~= nil and state.previous_back ~= nil then
            gdi32.SelectObject(state.back_dc, state.previous_back)
        end
        if state.back_dc ~= nil then
            gdi32.DeleteDC(state.back_dc)
            state.back_dc = nil
        end
        if state.back_bitmap ~= nil then
            gdi32.DeleteObject(state.back_bitmap)
            state.back_bitmap = nil
        end
    end

    local function create_back_buffer()
        release_back_buffer()
        local width = math.max(1, state.client_width)
        local height = math.max(1, state.client_height)

        local back_info = ffi.new("BITMAPINFO")
        back_info.bmiHeader.biSize = ffi.sizeof("BITMAPINFOHEADER")
        back_info.bmiHeader.biWidth = width
        back_info.bmiHeader.biHeight = -height
        back_info.bmiHeader.biPlanes = 1
        back_info.bmiHeader.biBitCount = 32
        back_info.bmiHeader.biCompression = BI_RGB

        state.back_bitmap = gdi32.CreateDIBSection(screen_dc, back_info,
            DIB_RGB_COLORS, ffi.new("void*[1]"), nil, 0)
        if state.back_bitmap == nil then
            state.fatal = "cannot create the editor frame buffer: " .. win_error_message()
            return false
        end

        state.back_dc = gdi32.CreateCompatibleDC(screen_dc)
        if state.back_dc == nil then
            state.fatal = "CreateCompatibleDC failed for the editor frame buffer: "
                .. win_error_message()
            return false
        end
        state.previous_back = gdi32.SelectObject(state.back_dc, state.back_bitmap)
        return true
    end

    local function draw_swatch_ring(dc, button)
        local rect = to_rect(button.rect)
        user32.FrameRect(dc, rect, ring_brush)
    end

    local function draw_toolbar(dc)
        local bar = ffi.new("RECT")
        bar.left = 0
        bar.top = 0
        bar.right = state.client_width
        bar.bottom = toolbar_height
        user32.FillRect(dc, bar, toolbar_brush)

        for _, button in ipairs(state.buttons) do
            local rect = to_rect(button.rect)
            if button.id == "color" then
                user32.FillRect(dc, rect, swatch_brushes[button.index])
                if button.index == state.color_index then
                    draw_swatch_ring(dc, button)
                end
            else
                local active = button.id == ("tool_" .. state.tool)
                user32.FillRect(dc, rect, active and active_brush or button_brush)
                draw_text(dc, button.label, rect,
                    active and 0x00FFFFFF or 0x00D8D8D8,
                    bit.bor(EDITOR_KEYS.DT_CENTER, EDITOR_KEYS.DT_VCENTER,
                        EDITOR_KEYS.DT_SINGLELINE))
            end
        end
    end

    local function draw_status(dc)
        local bar = ffi.new("RECT")
        bar.left = 0
        bar.top = state.client_height - status_height
        bar.right = state.client_width
        bar.bottom = state.client_height
        user32.FillRect(dc, bar, status_brush)

        local text_rect = ffi.new("RECT")
        text_rect.left = math.floor(10 * ui)
        text_rect.top = bar.top
        text_rect.right = state.client_width - math.floor(10 * ui)
        text_rect.bottom = bar.bottom
        draw_text(dc, state.status, text_rect,
            state.status_is_error and 0x008080FF or 0x00E2E2E2,
            bit.bor(EDITOR_KEYS.DT_LEFT, EDITOR_KEYS.DT_VCENTER,
                EDITOR_KEYS.DT_SINGLELINE, EDITOR_KEYS.DT_END_ELLIPSIS))
    end

    local function compose()
        local dc = state.back_dc
        if dc == nil then
            return
        end

        local full = ffi.new("RECT")
        full.left = 0
        full.top = 0
        full.right = state.client_width
        full.bottom = state.client_height
        user32.FillRect(dc, full, background_brush)

        gdi32.SetStretchBltMode(dc, COLORONCOLOR)
        if state.scale >= 0.999 then
            gdi32.BitBlt(dc, state.ox, state.oy, state.display_width, state.display_height,
                image_dc, 0, 0, SRCCOPY)
        else
            gdi32.StretchBlt(dc, state.ox, state.oy, state.display_width,
                state.display_height, image_dc, 0, 0, image_width, image_height, SRCCOPY)
        end

        local image_rect = ffi.new("RECT")
        image_rect.left = state.ox
        image_rect.top = state.oy
        image_rect.right = state.ox + state.display_width
        image_rect.bottom = state.oy + state.display_height
        user32.FrameRect(dc, image_rect, image_border_brush)

        -- Only the newest crop decides what is kept; older ones are history and
        -- would stack their dimming on top of each other.
        local active_crop = nil
        for _, annotation in ipairs(state.annotations) do
            if annotation.tool == "crop" then
                active_crop = annotation
            end
        end

        for _, annotation in ipairs(state.annotations) do
            if annotation.tool ~= "crop" or annotation == active_crop then
                draw_annotation(dc, annotation, state.ox, state.oy, state.scale, image_dc)
            end
        end

        if state.dragging then
            draw_annotation(dc, {
                tool = state.tool,
                x1 = state.start_x,
                y1 = state.start_y,
                x2 = state.current_x,
                y2 = state.current_y,
                color = state.color,
                line_width = state.width_px,
            }, state.ox, state.oy, state.scale, image_dc)
        end

        if state.text_edit ~= nil then
            draw_text_label(dc, {
                text = state.text_edit.buffer,
                x1 = state.text_edit.x,
                y1 = state.text_edit.y,
                color = state.text_edit.color,
                line_width = state.text_edit.line_width,
            }, state.ox, state.oy, state.scale, "|")
        end

        if state.tool == "move" then
            move_tool.draw(dc)
        end

        if state.loupe then
            local pointer_x = state.last_x
            local pointer_y = state.last_y
            local over = pointer_x >= state.ox and pointer_x < state.ox + state.display_width
                and pointer_y >= state.oy and pointer_y < state.oy + state.display_height
            if over then
                local image_x = (pointer_x - state.ox) / state.scale
                local image_y = (pointer_y - state.oy) / state.scale
                loupe.draw(dc, image_dc, {
                    cursor_x = image_x,
                    cursor_y = image_y,
                    cursor_view_x = pointer_x,
                    cursor_view_y = pointer_y,
                    view_width = state.client_width,
                    view_height = state.client_height - status_height,
                    image_width = image_width,
                    image_height = image_height,
                    sample_width = 40,
                    sample_height = 30,
                    zoom = 4,
                    scale = state.scale,
                    font = font,
                    label_brush = status_brush,
                    text = loupe.readout(image_x, image_y),
                })
            end
        end

        draw_toolbar(dc)
        draw_status(dc)
    end

    local function paint(paint_hwnd)
        local paint_struct = ffi.new("PAINTSTRUCT")
        local dc = user32.BeginPaint(paint_hwnd, paint_struct)
        if state.back_dc ~= nil then
            compose()
            gdi32.BitBlt(dc, 0, 0, state.client_width, state.client_height,
                state.back_dc, 0, 0, SRCCOPY)
        end
        user32.EndPaint(paint_hwnd, paint_struct)
    end

    local function flatten_image()
        local flat_info = ffi.new("BITMAPINFO")
        flat_info.bmiHeader.biSize = ffi.sizeof("BITMAPINFOHEADER")
        flat_info.bmiHeader.biWidth = image_width
        flat_info.bmiHeader.biHeight = -image_height
        flat_info.bmiHeader.biPlanes = 1
        flat_info.bmiHeader.biBitCount = 32
        flat_info.bmiHeader.biCompression = BI_RGB

        local flat_bits = ffi.new("void*[1]")
        local flat_bitmap = gdi32.CreateDIBSection(screen_dc, flat_info, DIB_RGB_COLORS,
            flat_bits, nil, 0)
        if flat_bitmap == nil then
            return nil, "cannot create the flattened image: " .. win_error_message()
        end
        ffi.copy(flat_bits[0], image.pixels, image_width * image_height * 4)

        local flat_dc = gdi32.CreateCompatibleDC(screen_dc)
        if flat_dc == nil then
            local reason = win_error_message()
            gdi32.DeleteObject(flat_bitmap)
            return nil, "CreateCompatibleDC failed for the flattened image: " .. reason
        end
        local previous = gdi32.SelectObject(flat_dc, flat_bitmap)

        for _, annotation in ipairs(state.annotations) do
            -- Crop is a viewport, not a mark; it is applied to the pixels below.
            if annotation.tool ~= "crop" then
                -- Redaction always samples the untouched capture, so preview and
                -- final output agree even when shapes overlap.
                draw_annotation(flat_dc, annotation, 0, 0, 1, image_dc)
            end
        end

        gdi32.SelectObject(flat_dc, previous)
        local pixels = ffi.new("uint8_t[?]", image_width * image_height * 4)
        local rows = gdi32.GetDIBits(flat_dc, flat_bitmap, 0, image_height, pixels,
            flat_info, DIB_RGB_COLORS)
        gdi32.DeleteDC(flat_dc)
        gdi32.DeleteObject(flat_bitmap)

        if rows ~= image_height then
            return nil, string.format("GetDIBits returned %d of %d rows", rows, image_height)
        end

        local crop_left, crop_top, crop_width, crop_height =
            editor_support.crop_bounds(state.annotations, image_width, image_height)
        if crop_left == nil then
            return pixels, image_width, image_height
        end

        local cropped, crop_error = editor_support.crop_pixels(pixels, image_width, image_height,
            crop_left, crop_top, crop_width, crop_height)
        if not cropped then
            return nil, crop_error
        end
        return cropped, crop_width, crop_height
    end

    local function encode_annotated()
        local pixels, pixel_width, pixel_height = flatten_image()
        if not pixels then
            return nil, pixel_width
        end

        local png, size_or_error, compressed = encode_png({
            width = pixel_width,
            height = pixel_height,
            pixels = pixels,
        }, options.compress)
        if not png then
            return nil, "PNG encoding failed: " .. tostring(size_or_error)
        end

        return png, size_or_error, compressed, pixels, pixel_width, pixel_height
    end

    local function copy_current()
        text_editor.commit()
        local png, png_size, _compressed, pixels, pixel_width, pixel_height =
            encode_annotated()
        if not png then
            set_status(png_size, true)
            return false
        end

        local copied, clipboard_error, warnings = win_copy_to_clipboard({
            width = pixel_width,
            height = pixel_height,
            pixels = pixels,
        }, png, png_size)
        if not copied then
            io.stderr:write("fshot: " .. tostring(clipboard_error) .. "\n")
            set_status(clipboard_error, true)
            return false
        end

        for _, warning in ipairs(warnings or {}) do
            io.stderr:write("fshot: warning: " .. warning .. "\n")
        end
        set_status(string.format("Copied %dx%d to clipboard", pixel_width, pixel_height))
        return true
    end

    local function accept()
        text_editor.commit()
        local started = now_ms()
        local png, png_size, compressed, pixels, pixel_width, pixel_height =
            encode_annotated()
        if not png then
            set_status(png_size, true)
            return
        end

        local result = nil
        local output_path = nil
        if options.stdout then
            local written, write_error = write_stdout_binary(png, png_size)
            if not written then
                io.stderr:write("fshot: " .. write_error .. "\n")
                set_status(write_error, true)
                return
            end
        elseif options.write_file then
            local path_error
            output_path, path_error = resolve_output_path(options.output, options)
            if not output_path then
                io.stderr:write("fshot: " .. path_error .. "\n")
                set_status(path_error, true)
                return
            end

            local written, write_error = write_binary_file(output_path, png, png_size)
            if not written then
                io.stderr:write("fshot: " .. write_error .. "\n")
                set_status(write_error, true)
                return
            end
            result = {
                path = output_path,
                copied = false,
                path_copied = false,
                bytes = png_size,
                compressed = compressed,
                elapsed_ms = 0,
            }
        end

        local copied = false
        if options.clipboard then
            local clipboard_ok, clipboard_error, warnings = win_copy_to_clipboard({
                width = pixel_width,
                height = pixel_height,
                pixels = pixels,
            }, png, png_size)
            if not clipboard_ok then
                io.stderr:write("fshot: " .. tostring(clipboard_error) .. "\n")
                if result then
                    -- The file is already on disk; keep the editor open so the
                    -- user can retry, and close with a successful file result.
                    result.elapsed_ms = now_ms() - started
                    state.result = result
                    set_status(
                        "Clipboard failed; the file was saved. Esc closes the editor.",
                        true)
                else
                    set_status(clipboard_error, true)
                end
                return
            end

            for _, warning in ipairs(warnings or {}) do
                io.stderr:write("fshot: warning: " .. warning .. "\n")
            end
            copied = true
        end

        local path_copied = false
        if options.clip_path then
            local copied_path, path_copy_error = copy_saved_path(output_path, options.clip_path)
            if not copied_path then
                io.stderr:write("fshot: " .. tostring(path_copy_error) .. "\n")
                if result then
                    result.elapsed_ms = now_ms() - started
                    state.result = result
                    set_status("Path copy failed; the file was saved. Esc closes the editor.",
                        true)
                else
                    set_status(path_copy_error, true)
                end
                return
            end
            path_copied = true
        end

        if result == nil then
            result = {
                path = nil,
                copied = false,
                path_copied = false,
                bytes = png_size,
                compressed = compressed,
                elapsed_ms = 0,
            }
        end
        result.copied = copied
        result.path_copied = path_copied
        result.width = pixel_width
        result.height = pixel_height
        result.stdout = options.stdout and true or false
        result.elapsed_ms = now_ms() - started
        state.result = result
        user32.DestroyWindow(hwnd)
    end

    local function request_close()
        if #state.annotations > 0 and not state.discard_armed then
            state.discard_armed = true
            set_status(string.format(
                "Press Esc again to discard %d annotation%s without saving",
                #state.annotations, #state.annotations == 1 and "" or "s"))
            return
        end
        user32.DestroyWindow(hwnd)
    end

    local function handle_toolbar_click(x, y)
        for _, button in ipairs(state.buttons) do
            local rect = button.rect
            if x >= rect.left and x < rect.right and y >= rect.top and y < rect.bottom then
                state.discard_armed = false
                text_editor.commit()
                local tool_id = button.id:match("^tool_(.+)$")
                if tool_id then
                    set_tool(tool_id)
                elseif button.id == "color" then
                    state.color_index = button.index
                    state.color = EDITOR_PALETTE[button.index].colorref
                    set_status(string.format("Color  %s", EDITOR_PALETTE[button.index].hex))
                elseif button.id == "width_down" then
                    adjust_width(-1)
                elseif button.id == "width_up" then
                    adjust_width(1)
                elseif button.id == "undo" then
                    undo()
                elseif button.id == "copy" then
                    copy_current()
                elseif button.id == "save" then
                    accept()
                end
                return true
            end
        end
        return false
    end

    local function mouse_x(lparam)
        local packed = tonumber(lparam) or 0
        local value = bit.band(packed, 0xFFFF)
        if value >= 32768 then
            value = value - 65536
        end
        return value
    end

    local function mouse_y(lparam)
        local packed = tonumber(lparam) or 0
        local value = bit.band(bit.rshift(packed, 16), 0xFFFF)
        if value >= 32768 then
            value = value - 65536
        end
        return value
    end

    local function client_to_image(x, y)
        local image_x = (x - state.ox) / state.scale
        local image_y = (y - state.oy) / state.scale
        image_x = math.max(0, math.min(image_width, image_x))
        image_y = math.max(0, math.min(image_height, image_y))
        return image_x, image_y
    end

    local function over_image(x, y)
        return x >= state.ox and x < state.ox + state.display_width
            and y >= state.oy and y < state.oy + state.display_height
    end

    -- Load the cursors before the window procedure that references them;
    -- a later local would resolve to a nil global inside the closure and hide
    -- the pointer with SetCursor(NULL).
    local cross_cursor = user32.LoadCursorW(nil, ffi.cast("const wchar_t*", IDC_CROSS))
    local arrow_cursor = user32.LoadCursorW(nil, ffi.cast("const wchar_t*", IDC_ARROW))
    local size_all_cursor = user32.LoadCursorW(nil,
        ffi.cast("const wchar_t*", EDITOR_KEYS.IDC_SIZEALL))
    local nwse_cursor = user32.LoadCursorW(nil,
        ffi.cast("const wchar_t*", EDITOR_KEYS.IDC_SIZENWSE))
    local nesw_cursor = user32.LoadCursorW(nil,
        ffi.cast("const wchar_t*", EDITOR_KEYS.IDC_SIZENESW))

    -- The Move tool previews what a press would grab: handles first, then body.
    local function cursor_for(x, y)
        if not over_image(x, y) then
            return arrow_cursor
        end
        if state.tool ~= "move" then
            return cross_cursor
        end

        local image_x, image_y = client_to_image(x, y)
        local annotation, handle = move_tool.hit(image_x, image_y)
        if handle == "nw" or handle == "se" then
            return nwse_cursor
        end
        if handle == "ne" or handle == "sw" then
            return nesw_cursor
        end
        if annotation ~= nil then
            return size_all_cursor
        end
        return arrow_cursor
    end

    local function handle_message(message_hwnd, message, wparam, lparam)
        if message == EDITOR_KEYS.WM_PAINT then
            paint(message_hwnd)
            return 0
        elseif message == EDITOR_KEYS.WM_ERASEBKGND then
            return 1
        elseif message == EDITOR_KEYS.WM_SIZE then
            local client_rect = ffi.new("RECT")
            if user32.GetClientRect(message_hwnd, client_rect) ~= 0 then
                state.client_width = math.max(1, client_rect.right - client_rect.left)
                state.client_height = math.max(1, client_rect.bottom - client_rect.top)
                create_back_buffer()
                update_layout()
                user32.InvalidateRect(message_hwnd, nil, 0)
            end
            return 0
        elseif message == EDITOR_KEYS.WM_SETCURSOR then
            user32.SetCursor(cursor_for(state.last_x, state.last_y))
            return 1
        elseif message == EDITOR_KEYS.WM_LBUTTONDOWN then
            local x = mouse_x(lparam)
            local y = mouse_y(lparam)
            state.last_x, state.last_y = x, y
            if y < toolbar_height then
                handle_toolbar_click(x, y)
                return 0
            end
            if y >= state.client_height - status_height then
                return 0
            end
            if not over_image(x, y) then
                return 0
            end

            if state.tool == "move" then
                state.discard_armed = false
                local image_x, image_y = client_to_image(x, y)
                if move_tool.begin(image_x, image_y) then
                    user32.SetCapture(message_hwnd)
                end
                user32.InvalidateRect(message_hwnd, nil, 0)
                return 0
            end

            if state.tool == "text" then
                local image_x, image_y = client_to_image(x, y)
                text_editor.start(image_x, image_y)
                user32.InvalidateRect(message_hwnd, nil, 0)
                return 0
            end

            state.discard_armed = false
            state.dragging = true
            state.start_x, state.start_y = client_to_image(x, y)
            state.current_x, state.current_y = state.start_x, state.start_y
            user32.SetCursor(cross_cursor)
            user32.SetCapture(message_hwnd)
            user32.InvalidateRect(message_hwnd, nil, 0)
            return 0
        elseif message == EDITOR_KEYS.WM_MOUSEMOVE then
            local x = mouse_x(lparam)
            local y = mouse_y(lparam)
            local previous_x, previous_y = state.last_x, state.last_y
            state.last_x, state.last_y = x, y
            if state.gesture ~= nil then
                local image_x, image_y = client_to_image(x, y)
                if move_tool.update(image_x, image_y) then
                    user32.InvalidateRect(message_hwnd, nil, 0)
                end
                user32.SetCursor(cursor_for(x, y))
            elseif state.dragging then
                user32.SetCursor(cross_cursor)
                local next_x, next_y = client_to_image(x, y)
                if next_x ~= state.current_x or next_y ~= state.current_y then
                    state.current_x, state.current_y = next_x, next_y
                    user32.InvalidateRect(message_hwnd, nil, 0)
                end
            elseif state.tool == "move" then
                local image_x, image_y = client_to_image(x, y)
                local annotation = move_tool.hit(image_x, image_y)
                if annotation ~= state.hover then
                    state.hover = annotation
                    user32.InvalidateRect(message_hwnd, nil, 0)
                end
                user32.SetCursor(cursor_for(x, y))
            elseif over_image(x, y) then
                user32.SetCursor(cross_cursor)
            else
                user32.SetCursor(arrow_cursor)
            end

            -- The loupe tracks the pointer, so a move with no other visible
            -- change still needs a repaint while it is on.
            if state.loupe and (previous_x ~= x or previous_y ~= y) then
                user32.InvalidateRect(message_hwnd, nil, 0)
            end
            return 0
        elseif message == EDITOR_KEYS.WM_LBUTTONUP then
            if state.gesture ~= nil then
                local image_x, image_y = client_to_image(mouse_x(lparam), mouse_y(lparam))
                move_tool.update(image_x, image_y)
                move_tool.finish()
                user32.ReleaseCapture()
                user32.InvalidateRect(message_hwnd, nil, 0)
                return 0
            end

            if state.dragging then
                state.dragging = false
                user32.ReleaseCapture()
                state.current_x, state.current_y = client_to_image(mouse_x(lparam), mouse_y(lparam))

                local start_x = state.start_x
                local start_y = state.start_y
                local end_x = state.current_x
                local end_y = state.current_y
                local rectangle = normalize_selection(start_x, start_y, end_x, end_y)
                local span = math.max(math.abs(end_x - start_x), math.abs(end_y - start_y))
                if span >= 2 then
                    table.insert(state.undo_stack, copy_annotations())
                    state.redo_stack = {}
                    table.insert(state.annotations, {
                        tool = state.tool,
                        x1 = start_x,
                        y1 = start_y,
                        x2 = end_x,
                        y2 = end_y,
                        color = state.color,
                        line_width = state.width_px,
                    })
                    set_status(string.format("%s  %dx%d  %s  %d px",
                        tool_label(state.tool), rectangle.width, rectangle.height,
                        color_to_hex(state.color), state.width_px))
                else
                    set_status("Shape too small; drag at least 2 image pixels", true)
                end

                user32.InvalidateRect(message_hwnd, nil, 0)
            end
            return 0
        elseif message == EDITOR_KEYS.WM_RBUTTONUP then
            if state.dragging then
                state.dragging = false
                user32.ReleaseCapture()
                set_status("Shape cancelled")
                user32.InvalidateRect(message_hwnd, nil, 0)
            end
            return 0
        elseif message == EDITOR_KEYS.WM_CHAR then
            if state.text_edit ~= nil then
                local code = tonumber(wparam)
                if code == 13 then
                    text_editor.commit()
                else
                    text_editor.type_code(code)
                end
                user32.InvalidateRect(message_hwnd, nil, 0)
            end
            return 0
        elseif message == EDITOR_KEYS.WM_KEYDOWN then
            local key = tonumber(wparam)
            if state.text_edit ~= nil then
                if key == EDITOR_KEYS.VK_ESCAPE then
                    text_editor.cancel()
                elseif key == EDITOR_KEYS.VK_RETURN then
                    text_editor.commit()
                end
                user32.InvalidateRect(message_hwnd, nil, 0)
                return 0
            end

            if key == EDITOR_KEYS.VK_ESCAPE then
                if state.dragging then
                    state.dragging = false
                    user32.ReleaseCapture()
                    set_status("Shape cancelled")
                    user32.InvalidateRect(message_hwnd, nil, 0)
                    return 0
                end
                request_close()
                return 0
            end

            state.discard_armed = false
            local control = bit.band(user32.GetKeyState(EDITOR_KEYS.VK_CONTROL), 0x8000) ~= 0

            if key == EDITOR_KEYS.VK_RETURN then
                accept()
            elseif key == EDITOR_KEYS.VK_Z and control then
                undo()
            elseif key == EDITOR_KEYS.VK_Y and control then
                redo()
            elseif key == EDITOR_KEYS.VK_C and not control then
                copy_current()
            elseif key == EDITOR_KEYS.VK_S and control then
                accept()
            elseif key == EDITOR_KEYS.VK_OEM_4 or key == EDITOR_KEYS.VK_SUBTRACT then
                adjust_width(-1)
            elseif key == EDITOR_KEYS.VK_OEM_6 or key == EDITOR_KEYS.VK_ADD then
                adjust_width(1)
            elseif key >= EDITOR_KEYS.VK_1 and key <= EDITOR_KEYS.VK_6 then
                state.color_index = key - EDITOR_KEYS.VK_1 + 1
                state.color = EDITOR_PALETTE[state.color_index].colorref
                set_status(string.format("Color  %s", EDITOR_PALETTE[state.color_index].hex))
            elseif key == EDITOR_KEYS.VK_T then
                cycle_tool()
            elseif key == EDITOR_KEYS.VK_R then
                set_tool("rect")
            elseif key == EDITOR_KEYS.VK_E then
                set_tool("ellipse")
            elseif key == EDITOR_KEYS.VK_M then
                state.loupe = not state.loupe
                set_status(state.loupe and "Loupe on" or "Loupe off")
            elseif key == EDITOR_KEYS.VK_DELETE then
                move_tool.delete()
            elseif key == EDITOR_KEYS.VK_LEFT or key == EDITOR_KEYS.VK_RIGHT
                or key == EDITOR_KEYS.VK_UP or key == EDITOR_KEYS.VK_DOWN then
                local shift = bit.band(user32.GetKeyState(EDITOR_KEYS.VK_SHIFT), 0x8000) ~= 0
                local step = shift and 10 or 1
                local dx, dy = 0, 0
                if key == EDITOR_KEYS.VK_LEFT then
                    dx = -step
                elseif key == EDITOR_KEYS.VK_RIGHT then
                    dx = step
                elseif key == EDITOR_KEYS.VK_UP then
                    dy = -step
                else
                    dy = step
                end
                move_tool.nudge(dx, dy)
            end

            user32.InvalidateRect(message_hwnd, nil, 0)
            return 0
        elseif message == EDITOR_KEYS.WM_CLOSE then
            request_close()
            return 0
        elseif message == EDITOR_KEYS.WM_DESTROY then
            state.destroyed = true
            user32.PostQuitMessage(0)
            return 0
        end

        return user32.DefWindowProcW(message_hwnd, message, wparam, lparam)
    end

    local function wnd_proc(message_hwnd, message, wparam, lparam)
        local ok, result = pcall(handle_message, message_hwnd, message, wparam, lparam)
        if ok then
            return result
        end

        -- Never let a Lua error escape a Win32 callback. Report it and close so
        -- the caller can print the real reason instead of hanging.
        state.fatal = "editor error: " .. tostring(result)
        if not state.destroyed then
            user32.DestroyWindow(message_hwnd)
        end
        return 0
    end

    local class_name = utf8_to_wide("FShotAnnotationEditor")
    local window_title = utf8_to_wide(string.format("fshot editor - %dx%d",
        image_width, image_height))

    -- Anchor the callback for the whole message loop (see window_procs).
    local wnd_proc_pointer = ffi.cast("WNDPROC", wnd_proc)
    window_procs.active = wnd_proc_pointer
    local window_class = ffi.new("WNDCLASSW")
    window_class.style = 0x0003 -- CS_HREDRAW | CS_VREDRAW
    window_class.lpfnWndProc = wnd_proc_pointer
    window_class.hCursor = arrow_cursor
    window_class.hbrBackground = background_brush
    window_class.lpszClassName = class_name

    local atom = user32.RegisterClassW(window_class)
    if atom == 0 then
        local code = tonumber(kernel32.GetLastError())
        if code ~= ERROR_CLASS_ALREADY_EXISTS then
            release_resources()
            window_procs.release_class(class_name, wnd_proc_pointer)
            return nil, "RegisterClassW failed: " .. win_error_message(code)
        end
    end

    hwnd = user32.CreateWindowExW(
        bit.bor(WS_EX_TOPMOST, WS_EX_TOOLWINDOW, WS_EX_LAYERED),
        class_name, window_title, WS_OVERLAPPEDWINDOW,
        window_x, window_y, window_width, window_height,
        nil, nil, nil, nil)
    if hwnd == nil then
        local reason = win_error_message()
        release_resources()
        window_procs.release_class(class_name, wnd_proc_pointer)
        return nil, "CreateWindowExW failed: " .. reason
    end

    local client_rect = ffi.new("RECT")
    user32.GetClientRect(hwnd, client_rect)
    state.client_width = math.max(1, client_rect.right - client_rect.left)
    state.client_height = math.max(1, client_rect.bottom - client_rect.top)
    if not create_back_buffer() then
        local reason = state.fatal
        user32.DestroyWindow(hwnd)
        release_resources()
        return nil, reason
    end
    update_layout()

    -- Seed the pointer so the loupe can draw before the first mouse move.
    local pointer = ffi.new("POINT")
    if user32.GetCursorPos(pointer) ~= 0
        and user32.ScreenToClient(hwnd, pointer) ~= 0 then
        state.last_x = tonumber(pointer.x)
        state.last_y = tonumber(pointer.y)
    end

    -- Same reveal discipline as the selector: compose the first frame while the
    -- layered window is fully transparent, then fade it in.
    local layered = user32.SetLayeredWindowAttributes(hwnd, 0, 0, LWA_ALPHA) ~= 0
    user32.ShowWindow(hwnd, SW_SHOW)
    pcall(function()
        user32.SetForegroundWindow(hwnd)
    end)
    user32.InvalidateRect(hwnd, nil, 0)
    user32.UpdateWindow(hwnd)
    if layered then
        user32.SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA)
    end

    local loop_error = nil
    local message = ffi.new("MSG")
    while true do
        local result = user32.GetMessageW(message, nil, 0, 0)
        if result == 0 then
            break
        end
        if result == -1 then
            loop_error = "window message loop failed: " .. win_error_message()
            break
        end
        user32.TranslateMessage(message)
        user32.DispatchMessageW(message)
    end

    if not state.destroyed then
        user32.DestroyWindow(hwnd)
    end
    window_procs.release_class(class_name, wnd_proc_pointer)

    release_back_buffer()
    release_resources()

    if state.fatal then
        return nil, state.fatal
    end
    if loop_error then
        return nil, loop_error
    end
    if not state.result then
        return nil, "edit cancelled"
    end

    return state.result
end

--------------------------------------------------------------------------------
-- X11 Capture
--------------------------------------------------------------------------------

local x11_destroy_image
if IS_LINUX and x11 then
    pcall(function()
        x11_destroy_image = x11.XDestroyImage
    end)
end

local function x11_open_display()
    if not x11 then
        return nil, "libX11 could not be loaded; install the X11 client library "
            .. "or capture with an external tool"
    end

    local display = x11.XOpenDisplay(nil)
    if display == nil then
        if os.getenv("WAYLAND_DISPLAY") then
            return nil, "Wayland session detected and no X display is available.\n"
                .. "  Screen capture needs the XDG portal; try "
                .. "'grim -g \"$(slurp)\" out.png' or run under XWayland."
        end
        return nil, "cannot open the X display (is DISPLAY set and X11 running?)"
    end

    return display
end

local function x11_screen_bounds()
    local display, display_error = x11_open_display()
    if not display then
        return nil, display_error
    end

    local root = x11.XDefaultRootWindow(display)
    local root_return = ffi.new("unsigned long[1]")
    local x_return = ffi.new("int[1]")
    local y_return = ffi.new("int[1]")
    local width_return = ffi.new("unsigned int[1]")
    local height_return = ffi.new("unsigned int[1]")
    local border_return = ffi.new("unsigned int[1]")
    local depth_return = ffi.new("unsigned int[1]")

    local ok = x11.XGetGeometry(display, root, root_return, x_return, y_return,
        width_return, height_return, border_return, depth_return)
    x11.XCloseDisplay(display)

    if ok == 0 then
        return nil, "XGetGeometry failed on the root window"
    end

    return {
        x = tonumber(x_return[0]),
        y = tonumber(y_return[0]),
        width = tonumber(width_return[0]),
        height = tonumber(height_return[0]),
    }
end

local function channel_extractor(mask)
    mask = tonumber(mask)
    if mask == 0 then
        return 0, 0
    end

    local shift = 0
    while bit.band(mask, 1) == 0 do
        mask = bit.rshift(mask, 1)
        shift = shift + 1
    end

    return shift, mask
end

local function scale_channel(value, maximum)
    if maximum == 0 then
        return 0
    end
    return math.floor(value * 255 / maximum + 0.5)
end

local function x11_capture_rect(x, y, width, height)
    local display, display_error = x11_open_display()
    if not display then
        return nil, display_error
    end

    if x < 0 or y < 0 then
        x11.XCloseDisplay(display)
        return nil, string.format("X11 cannot capture at a negative origin (%d,%d)", x, y)
    end

    local root = x11.XDefaultRootWindow(display)
    local image = x11.XGetImage(display, root, x, y, width, height,
        ffi.cast("unsigned long", -1), ZPIXMAP)
    if image == nil then
        x11.XCloseDisplay(display)
        return nil, string.format("XGetImage failed for %dx%d at %d,%d "
            .. "(is the region inside the screen?)", width, height, x, y)
    end

    local bits_per_pixel = tonumber(image.bits_per_pixel)
    local bytes_per_line = tonumber(image.bytes_per_line)
    local byte_order = tonumber(image.byte_order)

    if bits_per_pixel ~= 32 and bits_per_pixel ~= 24 then
        if x11_destroy_image then
            x11_destroy_image(image)
        end
        x11.XCloseDisplay(display)
        return nil, string.format("unsupported X11 visual: %d bits per pixel "
            .. "(need 24 or 32); use a 24-bit TrueColor display", bits_per_pixel)
    end

    local pixels = ffi.new("uint8_t[?]", width * height * 4)
    local red_shift, red_max = channel_extractor(image.red_mask)
    local green_shift, green_max = channel_extractor(image.green_mask)
    local blue_shift, blue_max = channel_extractor(image.blue_mask)
    local destination = 0

    if bits_per_pixel == 32 then
        local words = ffi.cast("const uint32_t*", image.data)
        local words_per_line = bytes_per_line / 4
        for row = 0, height - 1 do
            for column = 0, width - 1 do
                local value = tonumber(words[row * words_per_line + column])
                if byte_order ~= LSB_FIRST then
                    value = bit.bswap(value)
                end
                local red = scale_channel(bit.band(bit.rshift(value, red_shift), red_max), red_max)
                local green = scale_channel(bit.band(bit.rshift(value, green_shift), green_max), green_max)
                local blue = scale_channel(bit.band(bit.rshift(value, blue_shift), blue_max), blue_max)
                pixels[destination] = blue
                pixels[destination + 1] = green
                pixels[destination + 2] = red
                pixels[destination + 3] = 255
                destination = destination + 4
            end
        end
    else
        local bytes = ffi.cast("const uint8_t*", image.data)
        for row = 0, height - 1 do
            local line = row * bytes_per_line
            for column = 0, width - 1 do
                local offset = line + column * 3
                local red, green, blue
                if byte_order == LSB_FIRST then
                    blue, green, red = bytes[offset], bytes[offset + 1], bytes[offset + 2]
                else
                    red, green, blue = bytes[offset], bytes[offset + 1], bytes[offset + 2]
                end
                pixels[destination] = blue
                pixels[destination + 1] = green
                pixels[destination + 2] = red
                pixels[destination + 3] = 255
                destination = destination + 4
            end
        end
    end

    -- XDestroyImage is exported by libX11 in practice; if a build hides it, the
    -- one-shot process exit reclaims the image rather than failing the capture.
    if x11_destroy_image then
        x11_destroy_image(image)
    end
    x11.XCloseDisplay(display)

    return {
        width = width,
        height = height,
        pixels = pixels,
        x = x,
        y = y,
        source = "screen",
    }
end

--------------------------------------------------------------------------------
-- Platform Dispatch
--------------------------------------------------------------------------------

local function platform_prepare()
    if not IS_WINDOWS then
        return
    end

    -- DPI awareness must be set before any device context exists, otherwise GDI
    -- captures a scaled, blurry virtual screen.
    local applied = pcall(function()
        return user32.SetProcessDpiAwarenessContext(ffi.cast("void*", -4))
    end)
    if not applied then
        pcall(function()
            return user32.SetProcessDPIAware()
        end)
    end
end

local function platform_screen_bounds()
    if IS_WINDOWS then
        return win_screen_bounds()
    end
    if IS_LINUX then
        return x11_screen_bounds()
    end
    return nil, "capture is only implemented for Windows and Linux"
end

local function platform_capture_rect(x, y, width, height)
    if IS_WINDOWS then
        return win_capture_rect(x, y, width, height)
    end
    if IS_LINUX then
        return x11_capture_rect(x, y, width, height)
    end
    return nil, "capture is only implemented for Windows and Linux"
end

local function platform_list_windows()
    if IS_WINDOWS then
        return win_list_windows()
    end
    return nil, "window listing and window capture are only implemented on Windows; "
        .. "use --region with the window geometry instead"
end

local function platform_capture_window(window)
    if IS_WINDOWS then
        return win_capture_window(window)
    end
    return nil, "window capture is only implemented on Windows; "
        .. "use --region with the window geometry instead"
end

local function platform_active_window()
    if IS_WINDOWS then
        return win_active_window()
    end
    return nil, "--active-window is only implemented on Windows; "
        .. "use --window TEXT or --region X,Y,W,H instead"
end

local function platform_select_region()
    if IS_WINDOWS then
        return win_select_region()
    end
    return nil, "interactive region selection is only implemented on Windows; "
        .. "use --region X,Y,W,H instead"
end

--------------------------------------------------------------------------------
-- Capture Targeting
--------------------------------------------------------------------------------

local function capture_region(x, y, width, height)
    local bounds, bounds_error = platform_screen_bounds()
    if not bounds then
        return nil, bounds_error
    end

    local left = math.max(x, bounds.x)
    local top = math.max(y, bounds.y)
    local right = math.min(x + width, bounds.x + bounds.width)
    local bottom = math.min(y + height, bounds.y + bounds.height)

    if right <= left or bottom <= top then
        return nil, string.format("region %d,%d %dx%d lies outside the screen (%d,%d %dx%d)",
            x, y, width, height, bounds.x, bounds.y, bounds.width, bounds.height)
    end

    local warnings = {}
    if left ~= x or top ~= y or right ~= x + width or bottom ~= y + height then
        table.insert(warnings, string.format(
            "region clamped to %d,%d %dx%d to fit the screen",
            left, top, right - left, bottom - top))
    end

    local image, capture_error = platform_capture_rect(left, top, right - left, bottom - top)
    if not image then
        return nil, capture_error
    end

    image.warnings = warnings
    return image
end

local function describe_window_candidates(windows, limit)
    if #windows == 0 then
        return "No visible top-level windows were found (is this an interactive desktop session?)."
    end

    local lines = { "Visible windows:" }
    for index = 1, math.min(#windows, limit) do
        local window = windows[index]
        table.insert(lines, string.format("  %-24s %s", window.process or "?", window.title))
    end
    if #windows > limit then
        table.insert(lines, string.format("  ... and %d more (run --list-windows)",
            #windows - limit))
    end

    return table.concat(lines, "\n")
end

local function resolve_window(query)
    local windows, list_error = platform_list_windows()
    if not windows then
        return nil, list_error, 0
    end

    local needle = query:lower()
    local matches = {}
    for _, window in ipairs(windows) do
        local title = window.title:lower()
        local process = (window.process or ""):lower()
        local score = nil

        if title == needle then
            score = 100
        elseif title:sub(1, #needle) == needle then
            score = 80
        elseif title:find(needle, 1, true) then
            score = 60
        elseif process == needle then
            score = 50
        elseif process:find(needle, 1, true) then
            score = 40
        end

        if score then
            table.insert(matches, { window = window, score = score })
        end
    end

    if #matches == 0 then
        return nil, string.format("no visible window matches %q.\n%s",
            query, describe_window_candidates(windows, 5)), #windows
    end

    table.sort(matches, function(first, second)
        return first.score > second.score
    end)

    return matches[1].window, nil, #matches
end

--------------------------------------------------------------------------------
-- Clipboard
--------------------------------------------------------------------------------

local function win_global_from_bytes(data, length)
    local memory = kernel32.GlobalAlloc(GMEM_MOVEABLE, length)
    if memory == nil then
        return nil, "GlobalAlloc(" .. length .. " bytes) failed: " .. win_error_message()
    end

    local pointer = kernel32.GlobalLock(memory)
    if pointer == nil then
        kernel32.GlobalFree(memory)
        return nil, "GlobalLock failed: " .. win_error_message()
    end

    ffi.copy(pointer, data, length)
    kernel32.GlobalUnlock(memory)
    return memory
end

-- The clipboard is a single-owner resource; retry briefly when another process
-- holds it, then explain which flag could be dropped instead of failing blind.
local function win_open_clipboard(flag_name)
    for attempt = 1, 5 do
        if user32.OpenClipboard(nil) ~= 0 then
            return true
        end
        sleep_ms(50)
    end

    return nil, "cannot open the clipboard after 5 attempts (" .. win_error_message()
        .. ").\n  Another application is holding it; retry in a moment, "
        .. "or drop " .. flag_name .. " to write a file only."
end

function win_copy_to_clipboard(image, png, png_size)
    local stride = image.width * 4
    local dib_size = ffi.sizeof("BITMAPINFOHEADER") + stride * image.height
    local dib_memory = kernel32.GlobalAlloc(GMEM_MOVEABLE, dib_size)
    if dib_memory == nil then
        return nil, "GlobalAlloc(" .. dib_size .. " bytes for CF_DIB) failed: "
            .. win_error_message()
    end

    local dib_pointer = kernel32.GlobalLock(dib_memory)
    if dib_pointer == nil then
        kernel32.GlobalFree(dib_memory)
        return nil, "GlobalLock failed for CF_DIB: " .. win_error_message()
    end

    local header = ffi.cast("BITMAPINFOHEADER*", dib_pointer)
    header.biSize = ffi.sizeof("BITMAPINFOHEADER")
    header.biWidth = image.width
    header.biHeight = image.height -- positive: bottom-up rows, as CF_DIB requires
    header.biPlanes = 1
    header.biBitCount = 32
    header.biCompression = BI_RGB
    header.biSizeImage = stride * image.height

    local header_size = ffi.sizeof("BITMAPINFOHEADER")
    local source_stride = image.width * 4
    local destination = ffi.cast("uint8_t*", dib_pointer) + header_size
    for row = 0, image.height - 1 do
        local source_row = image.height - 1 - row
        ffi.copy(destination + row * source_stride,
            image.pixels + source_row * source_stride, source_stride)
    end
    kernel32.GlobalUnlock(dib_memory)

    local opened, open_error = win_open_clipboard("--clip")
    if not opened then
        kernel32.GlobalFree(dib_memory)
        return nil, open_error
    end

    local warnings = {}
    if user32.EmptyClipboard() == 0 then
        local reason = win_error_message()
        user32.CloseClipboard()
        kernel32.GlobalFree(dib_memory)
        return nil, "EmptyClipboard failed: " .. reason
    end

    if user32.SetClipboardData(CF_DIB, dib_memory) == nil then
        local reason = win_error_message()
        user32.CloseClipboard()
        kernel32.GlobalFree(dib_memory)
        return nil, "SetClipboardData(CF_DIB) failed: " .. reason
    end

    -- Ownership of dib_memory now belongs to the clipboard; do not free it.
    local png_memory, png_error = win_global_from_bytes(png, png_size)
    if png_memory then
        local png_format = user32.RegisterClipboardFormatW(utf8_to_wide("PNG"))
        if png_format == 0 then
            kernel32.GlobalFree(png_memory)
            table.insert(warnings, "the CF_DIB image was copied, but the PNG clipboard "
                .. "format could not be registered: " .. win_error_message())
        elseif user32.SetClipboardData(png_format, png_memory) == nil then
            kernel32.GlobalFree(png_memory)
            table.insert(warnings, "the CF_DIB image was copied, but the PNG clipboard "
                .. "format was rejected: " .. win_error_message())
        end
    else
        table.insert(warnings, "the CF_DIB image was copied, but preparing the PNG "
            .. "clipboard format failed: " .. png_error)
    end

    user32.CloseClipboard()
    return true, nil, warnings
end

function win_copy_text_to_clipboard(text)
    local wide_text = utf8_to_wide(text)
    if not wide_text then
        return nil, "the text could not be converted to UTF-16"
    end

    -- ffi.sizeof includes the terminating NUL that utf8_to_wide appends.
    local memory, memory_error = win_global_from_bytes(wide_text, ffi.sizeof(wide_text))
    if not memory then
        return nil, memory_error
    end

    local opened, open_error = win_open_clipboard("--clip-path")
    if not opened then
        kernel32.GlobalFree(memory)
        return nil, open_error
    end

    if user32.EmptyClipboard() == 0 then
        local reason = win_error_message()
        user32.CloseClipboard()
        kernel32.GlobalFree(memory)
        return nil, "EmptyClipboard failed: " .. reason
    end

    if user32.SetClipboardData(CF_UNICODETEXT, memory) == nil then
        local reason = win_error_message()
        user32.CloseClipboard()
        kernel32.GlobalFree(memory)
        return nil, "SetClipboardData(CF_UNICODETEXT) failed: " .. reason
    end

    -- Ownership of memory now belongs to the clipboard; do not free it.
    user32.CloseClipboard()
    return true
end

local function execute_command(command)
    local first, second, third = os.execute(command)
    if first == 0 or first == true then
        return true, nil
    end

    local detail
    if type(second) == "string" then
        detail = second
        if third then
            detail = detail .. " (" .. tostring(third) .. ")"
        end
    else
        detail = tostring(first)
    end

    return false, detail
end

local LINUX_CLIPBOARD_TOOLS = {
    {
        name = "wl-copy",
        probe = "command -v wl-copy >/dev/null 2>&1",
        commands = {
            image = "wl-copy --type image/png < %q",
            text = "wl-copy < %q",
        },
    },
    {
        name = "xclip",
        probe = "command -v xclip >/dev/null 2>&1",
        commands = {
            image = "xclip -selection clipboard -t image/png -i %q",
            text = "xclip -selection clipboard < %q",
        },
    },
}

-- Both payload kinds go through a temporary file so the data never has to be
-- escaped into a shell command line.
local function linux_copy_to_clipboard(data, size, kind)
    local temporary_path = os.tmpname()
    local file, open_error = io.open(temporary_path, "wb")
    if not file then
        return nil, "cannot create a temporary file for the clipboard: "
            .. tostring(open_error)
    end
    file:write(ffi.string(data, size))
    file:close()

    for _, tool in ipairs(LINUX_CLIPBOARD_TOOLS) do
        if execute_command(tool.probe) then
            local copied, failure = execute_command(
                string.format(tool.commands[kind], temporary_path))
            os.remove(temporary_path)
            if not copied then
                return nil, string.format("%s failed (%s); install a working clipboard tool "
                    .. "or write a file and copy it manually", tool.name, tostring(failure))
            end
            return true, nil, {}
        end
    end

    os.remove(temporary_path)
    return nil, "no clipboard tool found.\n  Install wl-clipboard (wl-copy) or xclip, "
        .. "or write a file and copy it manually."
end

local function copy_text_to_clipboard(text)
    if IS_WINDOWS then
        return win_copy_text_to_clipboard(text)
    end
    if IS_LINUX then
        return linux_copy_to_clipboard(text, #text, "text")
    end
    return nil, "clipboard copy is only implemented for Windows and Linux"
end

local function platform_copy_clipboard(image, png, png_size)
    if IS_WINDOWS then
        return win_copy_to_clipboard(image, png, png_size)
    end
    if IS_LINUX then
        return linux_copy_to_clipboard(png, png_size, "image")
    end
    return nil, "clipboard copy is only implemented for Windows and Linux"
end

-- Copy the saved file path (or a markdown link to it) as clipboard text.
function copy_saved_path(path, mode)
    if not path or not mode then
        return true
    end

    return copy_text_to_clipboard(format_clip_path(path, mode))
end

--------------------------------------------------------------------------------
-- Hotkey Parsing
--------------------------------------------------------------------------------

-- Ctrl+Alt+A is typed the same way on a PC keyboard and on a Mac keyboard
-- over RDP (Control+Option+A), which has no PrintScreen key; Command is
-- avoided because RDP clients map it to Win or Ctrl depending on settings.
hotkey_support.DEFAULT = "ctrl+alt+a"
hotkey_support.KEY_HELP = "use A-Z, 0-9, F1-F24, or PrintScreen"

-- Modifier names accepted in combos; "option" is the Mac name for Alt.
hotkey_support.MODIFIER_FLAGS = {
    ctrl = hotkey_support.WIN32.MOD_CONTROL,
    control = hotkey_support.WIN32.MOD_CONTROL,
    alt = hotkey_support.WIN32.MOD_ALT,
    option = hotkey_support.WIN32.MOD_ALT,
    shift = hotkey_support.WIN32.MOD_SHIFT,
    win = hotkey_support.WIN32.MOD_WIN,
}

-- Display order for canonical names, following the Windows convention
-- ("Win+Shift+S", "Ctrl+Alt+A").
hotkey_support.MODIFIER_LABELS = {
    {
        flag = hotkey_support.WIN32.MOD_WIN,
        label = "Win",
    },
    {
        flag = hotkey_support.WIN32.MOD_CONTROL,
        label = "Ctrl",
    },
    {
        flag = hotkey_support.WIN32.MOD_ALT,
        label = "Alt",
    },
    {
        flag = hotkey_support.WIN32.MOD_SHIFT,
        label = "Shift",
    },
}

-- Returns the virtual-key code and display label for a lower-case key name,
-- or nil when the name is not a supported key.
function hotkey_support.find_key(name)
    local WIN32 = hotkey_support.WIN32

    if name:match("^%a$") then
        return string.byte(name:upper()), name:upper()
    end

    if name:match("^%d$") then
        return string.byte(name), name
    end

    local function_number = tonumber(name:match("^f(%d%d?)$"))
    if function_number and function_number >= 1 and function_number <= 24 then
        return WIN32.VK_F1 + function_number - 1, "F" .. function_number
    end

    if name == "printscreen" or name == "prtsc" or name == "print" then
        return WIN32.VK_SNAPSHOT, "PrintScreen"
    end

    return nil
end

-- A global hotkey swallows its key in every app, so a bare key is allowed
-- only where nothing types it: PrintScreen and F13-F24.
function hotkey_support.is_bare_key_allowed(virtual_key)
    local WIN32 = hotkey_support.WIN32
    if virtual_key == WIN32.VK_SNAPSHOT then
        return true
    end

    local vk_f13 = WIN32.VK_F1 + 12
    local vk_f24 = WIN32.VK_F1 + 23
    return virtual_key >= vk_f13 and virtual_key <= vk_f24
end

-- Builds the canonical display name, e.g. modifiers Ctrl|Alt + "A".
function hotkey_support.format_name(modifiers, key_label)
    local parts = {}
    for _, modifier in ipairs(hotkey_support.MODIFIER_LABELS) do
        if bit.band(modifiers, modifier.flag) ~= 0 then
            parts[#parts + 1] = modifier.label
        end
    end

    parts[#parts + 1] = key_label
    return table.concat(parts, "+")
end

-- Spells a combo as typed on a Mac keyboard over RDP, where Control and
-- Option arrive in Windows as Ctrl and Alt. Returns nil for combos a Mac
-- cannot type reliably (Win maps to Command only in some client settings).
function hotkey_support.format_mac_name(name)
    if name:find("Win", 1, true) or name:find("PrintScreen", 1, true) then
        return nil
    end

    local mac_name = name:gsub("Ctrl", "Control"):gsub("Alt", "Option")
    return mac_name
end

-- Parses one combo such as "ctrl+alt+a" (case-insensitive, any order).
-- Returns { name, modifiers, virtual_key } or nil, err.
function hotkey_support.parse(text)
    local modifiers = 0
    local virtual_key = nil
    local key_label = nil

    for part in (text .. "+"):gmatch("(.-)%+") do
        local name = part:lower():gsub("^%s+", ""):gsub("%s+$", "")
        local modifier_flag = hotkey_support.MODIFIER_FLAGS[name]

        if name == "" then
            return nil, string.format("invalid hotkey %q: empty key name", text)
        elseif modifier_flag then
            modifiers = bit.bor(modifiers, modifier_flag)
        elseif virtual_key then
            return nil, string.format(
                "invalid hotkey %q: more than one key (%s and %s)",
                text, key_label, name)
        else
            virtual_key, key_label = hotkey_support.find_key(name)
            if not virtual_key then
                return nil, string.format(
                    "invalid hotkey %q: unknown key %q (%s)",
                    text, name, hotkey_support.KEY_HELP)
            end
        end
    end

    if not virtual_key then
        return nil, string.format(
            "invalid hotkey %q: no key after the modifiers (%s)",
            text, hotkey_support.KEY_HELP)
    end

    local is_bare = (modifiers == 0)
    if is_bare and not hotkey_support.is_bare_key_allowed(virtual_key) then
        return nil, string.format(
            "invalid hotkey %q: a bare %s would stop it typing in every app; "
            .. "add ctrl, alt, shift, or win", text, key_label)
    end

    return {
        name = hotkey_support.format_name(modifiers, key_label),
        modifiers = modifiers,
        virtual_key = virtual_key,
    }
end

-- Parses a comma-separated list of combos, e.g. "ctrl+alt+a,f13".
-- Returns an array of parsed hotkeys or nil, err.
function hotkey_support.parse_list(text)
    if type(text) ~= "string" or text:match("^%s*$") then
        return nil, "hotkey list is empty; expected a combo such as ctrl+alt+a"
    end

    local hotkeys = {}
    local seen_names = {}
    for entry in (text .. ","):gmatch("(.-),") do
        local hotkey, hotkey_error = hotkey_support.parse(entry)
        if not hotkey then
            return nil, hotkey_error
        end

        if seen_names[hotkey.name] then
            return nil, string.format("hotkey %s is listed twice in %q",
                hotkey.name, text)
        end

        seen_names[hotkey.name] = true
        hotkeys[#hotkeys + 1] = hotkey
    end

    return hotkeys
end

--------------------------------------------------------------------------------
-- Command-Line Handling
--------------------------------------------------------------------------------

local DEFAULT_FILENAME_TEMPLATE = "shot-%Y%m%d-%H%M%S"
-- Captures go to D:\screenshots when the D:\ root exists, else to
-- ~/Pictures/shots. An empty removable drive (e.g. a DVD drive without a
-- disc) reports its root as missing, so it falls back to the home folder.
local DEFAULT_OUTPUT_DIRECTORY = join_path(home_directory(), "Pictures/shots")

-- Scoped in a do block: the main chunk is at LuaJIT's 200-local limit.
do
    local preferred_drive_root = "D:\\"
    local preferred_output_directory = "D:\\screenshots"

    if IS_WINDOWS then
        local attributes = kernel32.GetFileAttributesW(
            utf8_to_wide(preferred_drive_root))
        if attributes ~= hotkey_support.WIN32.INVALID_FILE_ATTRIBUTES then
            DEFAULT_OUTPUT_DIRECTORY = preferred_output_directory
        end
    end
end

local CONFIG_KEYS = {
    output_dir = true,
    filename = true,
    hotkey = true,
}

local function config_file_path()
    return join_path(home_directory(), ".config/fshot/config.lua")
end

local function validate_config(config, path)
    if type(config) ~= "table" then
        return nil, string.format("config %q must return a table", path)
    end

    for key in pairs(config) do
        if not CONFIG_KEYS[key] then
            return nil, string.format(
                "invalid config %q: unknown key %q "
                .. "(valid keys: output_dir, filename, hotkey)",
                path, tostring(key))
        end
    end

    if config.output_dir ~= nil
        and (type(config.output_dir) ~= "string" or config.output_dir == "") then
        return nil, string.format(
            "invalid config %q: output_dir must be a non-empty string", path)
    end

    if config.filename ~= nil then
        if type(config.filename) ~= "string" or config.filename == "" then
            return nil, string.format(
                "invalid config %q: filename must be a non-empty os.date format", path)
        end

        if config.filename:find("[/\\]") then
            return nil, string.format(
                "invalid config %q: filename %q must not contain path separators; "
                .. "use output_dir for the directory", path, config.filename)
        end

        local renderable, render_error = pcall(os.date, config.filename)
        if not renderable then
            return nil, string.format(
                "invalid config %q: filename %q is not a valid os.date format (%s)",
                path, config.filename, tostring(render_error))
        end
    end

    if config.hotkey ~= nil then
        local hotkeys, hotkey_error = hotkey_support.parse_list(config.hotkey)
        if not hotkeys then
            return nil, string.format("invalid config %q: %s",
                path, hotkey_error)
        end
    end

    return config
end

local function arguments_skip_config(arguments)
    for _, argument in ipairs(arguments) do
        if argument == "-h" or argument == "--help" or argument == "--test"
            or argument == "--list-windows" then
            return true
        end
    end

    return false
end

local function load_config()
    local path = config_file_path()
    local handle = io.open(path, "rb")
    if not handle then
        return {}
    end
    handle:close()

    local chunk, load_error = loadfile(path)
    if not chunk then
        return nil, string.format("cannot load config %q: %s", path, load_error)
    end

    local executed, result = pcall(chunk)
    if not executed then
        return nil, string.format("config %q raised an error: %s", path, tostring(result))
    end

    return validate_config(result, path)
end

local function create_single_directory(path)
    if IS_WINDOWS then
        local wide_path = utf8_to_wide(path)
        if not wide_path then
            return nil, "the path could not be converted to UTF-16"
        end

        if kernel32.CreateDirectoryW(wide_path, nil) ~= 0 then
            return true
        end

        local code = tonumber(kernel32.GetLastError())
        if code == ERROR_ALREADY_EXISTS then
            return true
        end

        return nil, win_error_message(code)
    end

    if ffi.C.mkdir(path, 493) == 0 then -- 0755
        return true
    end

    local code = ffi.errno()
    if code == EEXIST then
        return true
    end

    return nil, string.format("errno %d: %s", code, ffi.string(ffi.C.strerror(code)))
end

local function split_path_components(path)
    local separator = IS_WINDOWS and "\\" or "/"
    local normalized = path:gsub("[\\/]", separator)
    local prefix = ""

    if IS_WINDOWS then
        local drive = normalized:match("^(%a:)")
        if drive then
            prefix = drive
            normalized = normalized:sub(3)
        end
    end

    if normalized:sub(1, 1) == separator then
        prefix = prefix .. separator
        normalized = normalized:sub(2)
    end

    local pattern_separator = (separator == "\\") and "\\\\" or separator
    local components = {}
    for component in normalized:gmatch("[^" .. pattern_separator .. "]+") do
        table.insert(components, component)
    end

    return components, prefix, separator
end

-- Create every missing level of a directory path. Existing directories are
-- success; the first real failure is reported with its native error text.
local function ensure_directory(path)
    if path == "" or path == "." then
        return true
    end

    local components, prefix, separator = split_path_components(path)
    local current = prefix

    for _, component in ipairs(components) do
        if component ~= "." then
            local candidate = current .. component
            local created, create_error = create_single_directory(candidate)
            if not created then
                return nil, string.format("cannot create %q: %s", candidate, create_error)
            end

            current = candidate .. separator
        end
    end

    return true
end

local function parse_region(text)
    if not text:match("^%-?%d+,%-?%d+,%-?%d+,%-?%d+$") then
        return nil, string.format("invalid region %q: expected X,Y,W,H "
            .. "(for example 0,0,1920,1080)", text)
    end

    local values = {}
    for value in text:gmatch("%-?%d+") do
        table.insert(values, tonumber(value))
    end

    local width = values[3]
    local height = values[4]
    if width <= 0 or height <= 0 then
        return nil, string.format("invalid region %q: width and height must be positive",
            text)
    end

    return { x = values[1], y = values[2], width = width, height = height }
end

hotkey_support.SINGLE_CAPTURE_TARGET_FLAGS = {
    region = "--region",
    window = "--window",
    active = "--active-window",
}

-- Hotkey mode reruns the region selector on every press, so it rejects
-- other targets and outputs that only make sense for one capture.
-- Returns true or nil, err.
function hotkey_support.validate_options(options)
    if not IS_WINDOWS then
        return nil, "--hotkey is only implemented on Windows; on Linux bind "
            .. "'fshot --select' to a key in your window manager instead"
    end

    local target_flags = hotkey_support.SINGLE_CAPTURE_TARGET_FLAGS
    local target_flag = target_flags[options.target]
    if target_flag then
        return nil, string.format(
            "cannot combine --hotkey with %s: the hotkey always opens the "
            .. "region selector", target_flag)
    end

    if options.stdout then
        return nil, "cannot combine --hotkey with --stdout: each press would "
            .. "append another PNG to one stream"
    end

    return true
end

local function parse_options(arguments, config)
    config = config or {}

    local options = {
        target = "screen",
        region = nil,
        window_query = nil,
        delay_ms = 0,
        output = nil,
        output_dir = os.getenv("FSHOT_DIR") or config.output_dir
            or DEFAULT_OUTPUT_DIRECTORY,
        filename_template = config.filename or DEFAULT_FILENAME_TEMPLATE,
        clipboard = false,
        clipboard_set = false,
        clip_path = nil,
        write_file = true,
        stdout = false,
        exec = nil,
        json = false,
        compress = true,
        edit = false,
        tool = "rect",
        editor_color = EDITOR_PALETTE[1].colorref,
        editor_width = EDITOR_WIDTHS[2],
        list_windows = false,
        hotkeys = nil,
        no_tray = false,
        test = false,
        help = false,
    }

    local index = 1
    while index <= #arguments do
        local argument = arguments[index]

        if argument == "-h" or argument == "--help" then
            options.help = true
        elseif argument == "--test" then
            options.test = true
        elseif argument == "--full" then
            options.target = "screen"
            options.region = nil
            options.window_query = nil
        elseif argument == "--region" then
            index = index + 1
            if not arguments[index] then
                return nil, "--region requires X,Y,W,H"
            end
            local region, region_error = parse_region(arguments[index])
            if not region then
                return nil, region_error
            end
            options.target = "region"
            options.region = region
            options.window_query = nil
        elseif argument == "--window" then
            index = index + 1
            if not arguments[index] or arguments[index] == "" then
                return nil, "--window requires a title or process substring"
            end
            options.target = "window"
            options.window_query = arguments[index]
            options.region = nil
        elseif argument == "--active-window" or argument == "-a" then
            options.target = "active"
            options.region = nil
            options.window_query = nil
        elseif argument == "--select" or argument == "-s" then
            options.target = "select"
            options.region = nil
            options.window_query = nil
        elseif argument == "--delay" then
            index = index + 1
            local delay = tonumber(arguments[index])
            if not delay or delay < 0 or delay ~= math.floor(delay) then
                return nil, string.format("invalid --delay %q: expected milliseconds",
                    tostring(arguments[index]))
            end
            options.delay_ms = delay
        elseif argument == "--out" then
            index = index + 1
            if not arguments[index] or arguments[index] == "" then
                return nil, "--out requires a path"
            end
            options.output = arguments[index]
        elseif argument == "--clip" then
            options.clipboard = true
            options.clipboard_set = true
        elseif argument == "--clip-path" then
            local mode = arguments[index + 1]
            if mode == nil or mode:sub(1, 1) == "-" then
                options.clip_path = "plain"
            elseif mode == "plain" or mode == "md" then
                options.clip_path = mode
                index = index + 1
            else
                return nil, string.format(
                    "invalid --clip-path mode %q: expected plain or md", mode)
            end
        elseif argument == "--no-clip" then
            options.clipboard = false
            options.clipboard_set = true
        elseif argument == "--stdout" then
            options.stdout = true
        elseif argument == "--exec" then
            index = index + 1
            if not arguments[index] or arguments[index] == "" then
                return nil, "--exec requires a shell command"
            end
            options.exec = arguments[index]
        elseif argument == "--edit" then
            options.edit = true
        elseif argument == "--tool" then
            index = index + 1
            if not arguments[index] then
                return nil, "--tool requires a name (" .. editor_support.tool_names() .. ")"
            end
            if not EDITOR_TOOL_IDS[arguments[index]] then
                return nil, string.format("unsupported --tool %q: use %s",
                    arguments[index], editor_support.tool_names())
            end
            options.tool = arguments[index]
        elseif argument == "--color" then
            index = index + 1
            local editor_color, color_error = parse_color(arguments[index])
            if not editor_color then
                return nil, color_error
            end
            options.editor_color = editor_color
        elseif argument == "--width" then
            index = index + 1
            local width = tonumber(arguments[index])
            if not width or width < 1 or width > 64 or width ~= math.floor(width) then
                return nil, string.format("invalid --width %q: expected 1-64 pixels",
                    tostring(arguments[index]))
            end
            options.editor_width = width
        elseif argument == "--no-file" then
            options.write_file = false
        elseif argument == "--json" then
            options.json = true
        elseif argument == "--no-compress" then
            options.compress = false
        elseif argument == "--list-windows" then
            options.list_windows = true
        elseif argument == "--hotkey" then
            -- The combo is optional, like --clip-path's mode: a following
            -- option or the end of the line means "use the configured key".
            local combo_text = arguments[index + 1]
            if combo_text == nil or combo_text:sub(1, 1) == "-" then
                combo_text = config.hotkey or hotkey_support.DEFAULT
            else
                index = index + 1
            end

            local hotkeys, hotkey_error = hotkey_support.parse_list(combo_text)
            if not hotkeys then
                return nil, "--hotkey: " .. hotkey_error
            end
            options.hotkeys = hotkeys
        elseif argument == "--no-tray" then
            options.no_tray = true
        else
            return nil, string.format("unknown option %q (see --help)", argument)
        end

        index = index + 1
    end

    -- The editor saves and copies on accept by default (Greenshot behavior);
    -- --no-clip opts out and --no-file keeps only the clipboard copy. A path
    -- copy takes the clipboard instead of the image, so the paths never fight.
    if options.edit and not options.clipboard_set then
        options.clipboard = (options.clip_path == nil) and not options.stdout
    end

    if options.stdout and options.output then
        return nil, "cannot combine --stdout with --out: stdout already carries the image"
    end

    if options.stdout and options.json then
        return nil, "cannot combine --stdout with --json: the summary would corrupt "
            .. "the PNG stream"
    end

    if options.stdout and options.clip_path then
        return nil, "cannot combine --stdout with --clip-path: there is no saved file "
            .. "to copy"
    end

    if options.stdout then
        options.write_file = false
    end

    if options.exec and not options.write_file then
        return nil, "--exec needs a saved file for FSHOT_FILE; drop --stdout or --no-file"
    end

    if options.edit and not IS_WINDOWS then
        return nil, "--edit is only implemented on Windows"
    end

    if options.target == "active" and not IS_WINDOWS then
        return nil, "--active-window is only implemented on Windows; "
            .. "use --window TEXT or --region X,Y,W,H instead"
    end

    if not options.write_file and options.output then
        return nil, "cannot combine --out with --no-file"
    end

    if options.clip_path and not options.write_file then
        return nil, "--clip-path needs a saved file; drop --no-file, "
            .. "or use --clip for image-only copies"
    end

    if options.clip_path and options.clipboard_set and options.clipboard then
        return nil, "cannot combine --clip (image) with --clip-path (text): "
            .. "both replace the clipboard contents"
    end

    if not options.write_file and not options.clipboard and not options.stdout
        and not options.test and not options.help and not options.list_windows then
        return nil, "--no-file requires --clip or --stdout (or --edit without "
            .. "--no-clip), otherwise the capture would be discarded"
    end

    if options.no_tray and not options.hotkeys then
        return nil, "--no-tray only applies to --hotkey"
    end

    if options.hotkeys then
        local hotkey_ok, hotkey_error = hotkey_support.validate_options(options)
        if not hotkey_ok then
            return nil, hotkey_error
        end
        options.target = "select"
    end

    return options
end

local function default_output_path(directory, filename_template)
    local base = os.date(filename_template or DEFAULT_FILENAME_TEMPLATE)
    local candidate = join_path(directory, base .. ".png")
    local counter = 1

    while true do
        local existing = io.open(candidate, "rb")
        if not existing then
            return candidate
        end
        existing:close()
        candidate = join_path(directory, string.format("%s-%d.png", base, counter))
        counter = counter + 1
    end
end

function resolve_output_path(requested, options)
    options = options or {}
    local filename_template = options.filename_template or DEFAULT_FILENAME_TEMPLATE

    if requested then
        local last_character = requested:sub(-1)
        if last_character == "/" or last_character == "\\" then
            local created, create_error = ensure_directory(requested)
            if not created then
                return nil, create_error
            end

            return default_output_path(requested, filename_template)
        end

        return requested
    end

    local directory = options.output_dir or DEFAULT_OUTPUT_DIRECTORY
    local created, create_error = ensure_directory(directory)
    if not created then
        return nil, create_error
    end

    return default_output_path(directory, filename_template)
end

local function describe_write_error(path, raw_error)
    local message = tostring(raw_error or "write failed")
    local path_prefix = path .. ": "
    if message:sub(1, #path_prefix) == path_prefix then
        message = message:sub(#path_prefix + 1)
    end
    if message:find("No such file or directory", 1, true) then
        message = message .. " (check that the parent directory exists)"
    end
    return string.format("cannot write %q: %s", path, message)
end

function write_binary_file(path, data, size)
    local file, open_error = io.open(path, "wb")
    if not file then
        return false, describe_write_error(path, open_error)
    end

    local written, write_error = file:write(ffi.string(data, size))
    if not written then
        file:close()
        return false, describe_write_error(path, write_error)
    end

    local closed, close_error = file:close()
    if closed == nil then
        return false, describe_write_error(path, close_error)
    end

    return true
end

-- Windows stdio is text mode and would turn every 0x0A into CRLF, corrupting
-- the PNG, so the bytes go straight to the standard handle instead.
function write_stdout_binary(data, size)
    if not IS_WINDOWS then
        local written, write_error = io.stdout:write(ffi.string(data, size))
        if not written then
            return false, "cannot write the PNG to stdout: " .. tostring(write_error)
        end

        local flushed, flush_error = io.stdout:flush()
        if not flushed then
            return false, "cannot flush the PNG on stdout: " .. tostring(flush_error)
        end
        return true
    end

    local standard_output = -11 -- STD_OUTPUT_HANDLE
    local handle = kernel32.GetStdHandle(standard_output)
    if handle == nil or handle == ffi.cast("HANDLE", -1) then
        return false, "cannot write the PNG to stdout: no standard output handle"
    end

    local written = ffi.new("DWORD[1]")
    local source = ffi.cast("const uint8_t*", data)
    local offset = 0
    while offset < size do
        local chunk = math.min(65536, size - offset)
        written[0] = 0
        if kernel32.WriteFile(handle, source + offset, chunk, written, nil) == 0 then
            return false, "cannot write the PNG to stdout: " .. win_error_message()
        end
        if written[0] == 0 then
            return false, "cannot write the PNG to stdout: the reader closed the pipe"
        end
        offset = offset + written[0]
    end
    return true
end

-- FSHOT_FILE carries the saved path into the hook; the shell command runs
-- verbatim so users keep quoting and redirection control.
function run_exec_hook(command, path)
    if path == nil then
        return false, "no saved file for FSHOT_FILE"
    end

    if IS_WINDOWS then
        kernel32.SetEnvironmentVariableW(utf8_to_wide("FSHOT_FILE"), utf8_to_wide(path))
    elseif os.setenv ~= nil then
        pcall(os.setenv, "FSHOT_FILE", path)
    end

    local ok, how, code = os.execute(command)
    -- os.execute reports a number on LuaJIT/Windows but may report the
    -- (ok, "exit", code) triple elsewhere; collapse both shapes into an integer.
    local status
    if type(ok) == "number" then
        status = ok
    elseif how == "exit" and tonumber(code) then
        status = tonumber(code)
    elseif ok == true then
        status = 0
    else
        status = 1
    end
    if status ~= 0 then
        return false, status
    end
    return true
end

local function json_summary(image, path, size, compressed, elapsed_ms, clipboard_ok,
                            path_copied)
    local fields = {
        string.format('"path":%s', path and string.format("%q", path) or "null"),
        string.format('"width":%d', image.width),
        string.format('"height":%d', image.height),
        string.format('"x":%d', image.x or 0),
        string.format('"y":%d', image.y or 0),
        string.format('"bytes":%d', size),
        string.format('"compressed":%s', compressed and "true" or "false"),
        string.format('"source":"%s"', image.source or "screen"),
        string.format('"elapsed_ms":%d', elapsed_ms),
        string.format('"clipboard":%s', clipboard_ok and "true" or "false"),
        string.format('"clip_path":%s', path_copied and "true" or "false"),
    }
    return "{" .. table.concat(fields, ",") .. "}"
end

--------------------------------------------------------------------------------
-- Capture Delivery
--------------------------------------------------------------------------------

local capture_delivery = {}

function capture_delivery.capture_active_window()
    local window, window_error = platform_active_window()
    if not window then
        return nil, window_error
    end

    return platform_capture_window(window)
end

-- Captures the best window matching `query`, warning when several match.
function capture_delivery.capture_matching_window(query)
    local window, window_error, match_count = resolve_window(query)
    if not window then
        return nil, window_error
    end

    if match_count > 1 then
        io.stderr:write(string.format(
            "fshot: %d windows matched %q; capturing %q (%s)\n",
            match_count, query, window.title, window.process or "?"))
    end

    return platform_capture_window(window)
end

function capture_delivery.capture_full_screen()
    local bounds, bounds_error = platform_screen_bounds()
    if not bounds then
        return nil, bounds_error
    end

    return capture_region(bounds.x, bounds.y, bounds.width, bounds.height)
end

-- Captures options.target. Returns image, nil, started_at (the now_ms()
-- timestamp the elapsed summary is measured from) or nil, err.
function capture_delivery.capture_target_image(options)
    if options.target == "select" then
        local image, select_error = platform_select_region()
        -- Dragging is user time, not capture latency; time the work after
        -- release.
        return image, select_error, now_ms()
    end

    local started_at = now_ms()
    local image, capture_error

    if options.target == "active" then
        image, capture_error = capture_delivery.capture_active_window()
    elseif options.target == "window" then
        image, capture_error = capture_delivery.capture_matching_window(
            options.window_query)
    elseif options.target == "region" then
        local region = options.region
        image, capture_error = capture_region(region.x, region.y,
            region.width, region.height)
    else
        image, capture_error = capture_delivery.capture_full_screen()
    end

    return image, capture_error, started_at
end

-- Prints the one-line (or JSON) summary of a finished capture. `delivery`
-- holds image, path, bytes, compressed, elapsed_ms, copied (image on the
-- clipboard), path_copied, and stdout.
function capture_delivery.report_delivery(options, report, delivery)
    if options.json then
        print(json_summary(delivery.image, delivery.path, delivery.bytes,
            delivery.compressed, delivery.elapsed_ms, delivery.copied,
            delivery.path_copied))
        return
    end

    local compression = delivery.compressed and "zlib" or "stored"
    local summary = string.format("%dx%d  %s  %s  %d ms",
        delivery.image.width, delivery.image.height,
        format_bytes(delivery.bytes), compression, delivery.elapsed_ms)
    local path = delivery.path

    if delivery.stdout then
        report(string.format("PNG written to stdout  %s", summary))
    elseif path and delivery.path_copied then
        local copied_kind = (options.clip_path == "md") and "markdown" or "path"
        report(string.format("%s  %s  (%s copied)", path, summary, copied_kind))
    elseif path and delivery.copied then
        report(string.format("%s  %s  (also copied to clipboard)",
            path, summary))
    elseif path then
        report(string.format("%s  %s", path, summary))
    else
        report(string.format("copied to clipboard  %s", summary))
    end
end

-- Messages the selector and editor return when the user backs out; these
-- are not failures worth a tray notification.
capture_delivery.CANCEL_MESSAGES = {
    ["selection cancelled"] = true,
    ["edit cancelled"] = true,
}

-- Writes "fshot: <message>" to stderr. Returns exit code 1 and an outcome
-- carrying the same message, so the tray can show what went wrong.
function capture_delivery.fail(message)
    message = tostring(message)
    io.stderr:write("fshot: " .. message .. "\n")
    return 1, {
        error = message,
        cancelled = capture_delivery.CANCEL_MESSAGES[message] == true,
    }
end

-- Builds the success outcome (what was saved or copied) from the same
-- `delivery` table report_delivery prints.
function capture_delivery.outcome_from(delivery)
    return {
        path = delivery.path,
        width = delivery.image.width,
        height = delivery.image.height,
        copied = delivery.copied,
        path_copied = delivery.path_copied,
        stdout = delivery.stdout,
    }
end

-- Reports a failed --exec hook. Returns exit code 1 and an outcome that
-- keeps the saved path, since the image itself was written.
function capture_delivery.report_exec_failure(options, exec_status, outcome)
    local message = string.format(
        "--exec %q failed with status %s; the image is at %s",
        options.exec, tostring(exec_status), tostring(outcome.path))
    io.stderr:write("fshot: " .. message .. "\n")

    outcome.error = message
    return 1, outcome
end

-- Opens the annotation editor on `image`; the editor itself saves and
-- copies on accept. Returns the exit code and the capture outcome.
function capture_delivery.deliver_edited_image(image, options, report)
    local result, edit_error = win_edit_image(image, options)
    if not result then
        return capture_delivery.fail(edit_error)
    end

    local exec_ok = true
    local exec_status = nil
    if options.exec then
        exec_ok, exec_status = run_exec_hook(options.exec, result.path)
    end

    local delivery = {
        image = {
            width = result.width or image.width,
            height = result.height or image.height,
            x = image.x,
            y = image.y,
            source = image.source,
        },
        path = result.path,
        bytes = result.bytes,
        compressed = result.compressed,
        elapsed_ms = result.elapsed_ms,
        copied = result.copied,
        path_copied = result.path_copied,
        stdout = result.stdout,
    }
    capture_delivery.report_delivery(options, report, delivery)

    local outcome = capture_delivery.outcome_from(delivery)
    if not exec_ok then
        return capture_delivery.report_exec_failure(options, exec_status,
            outcome)
    end
    return 0, outcome
end

-- Streams the PNG to stdout or writes it to the resolved output path.
-- Returns true plus the saved path (nil when no file is written), or
-- nil, err. A path error carries a second "fshot:" guidance line.
function capture_delivery.store_encoded_png(png, png_size, options)
    if options.stdout then
        local written, write_error = write_stdout_binary(png, png_size)
        if not written then
            return nil, write_error
        end
        return true, nil
    end

    if not options.write_file then
        return true, nil
    end

    local output_path, path_error = resolve_output_path(options.output, options)
    if not output_path then
        return nil, path_error
            .. "\nfshot: set a writable directory with --out, FSHOT_DIR, "
            .. "or ~/.config/fshot/config.lua"
    end

    local write_ok, write_error = write_binary_file(output_path, png, png_size)
    if not write_ok then
        return nil, write_error
    end
    return true, output_path
end

-- Copies the image (--clip) and/or the saved path (--clip-path). `capture`
-- holds image, png, png_size, and path. Returns { image, path } flags for
-- what was copied, or nil, err.
function capture_delivery.copy_capture_to_clipboard(capture, options)
    local copied = {
        image = false,
        path = false,
    }

    if options.clipboard then
        local image_copied, clipboard_error, clipboard_warnings =
            platform_copy_clipboard(capture.image, capture.png,
                capture.png_size)
        if not image_copied then
            return nil, tostring(clipboard_error)
        end

        copied.image = true
        for _, warning in ipairs(clipboard_warnings or {}) do
            io.stderr:write("fshot: warning: " .. warning .. "\n")
        end
    end

    if options.clip_path then
        local path_copied, path_copy_error = copy_saved_path(capture.path,
            options.clip_path)
        if not path_copied then
            return nil, tostring(path_copy_error)
        end
        copied.path = true
    end

    return copied
end

-- Encodes `image`, then writes, copies, runs --exec, and reports it.
-- Returns the exit code and the capture outcome.
function capture_delivery.deliver_encoded_image(image, options, report,
                                                started_at)
    local png, png_size_or_error, compressed = encode_png(image,
        options.compress)
    if not png then
        return capture_delivery.fail("PNG encoding failed: "
            .. tostring(png_size_or_error))
    end
    local png_size = png_size_or_error

    local stored, path_or_error = capture_delivery.store_encoded_png(png,
        png_size, options)
    if not stored then
        return capture_delivery.fail(path_or_error)
    end
    local output_path = path_or_error

    local copied, copy_error = capture_delivery.copy_capture_to_clipboard({
        image = image,
        png = png,
        png_size = png_size,
        path = output_path,
    }, options)
    if not copied then
        if not output_path then
            return capture_delivery.fail(copy_error)
        end

        -- Second stderr line kept as before; the tray shows both facts.
        local exit_code, outcome = capture_delivery.fail(copy_error)
        io.stderr:write(string.format(
            "fshot: the image was still written to %s\n", output_path))
        outcome.path = output_path
        return exit_code, outcome
    end

    local exec_ok = true
    local exec_status = nil
    if options.exec then
        exec_ok, exec_status = run_exec_hook(options.exec, output_path)
    end

    local delivery = {
        image = image,
        path = output_path,
        bytes = png_size,
        compressed = compressed,
        elapsed_ms = now_ms() - started_at,
        copied = copied.image,
        path_copied = copied.path,
        stdout = options.stdout,
    }
    capture_delivery.report_delivery(options, report, delivery)

    local outcome = capture_delivery.outcome_from(delivery)
    if not exec_ok then
        return capture_delivery.report_exec_failure(options, exec_status,
            outcome)
    end
    return 0, outcome
end

-- Waits for --delay, captures the requested target, then saves, copies, and
-- reports it. Returns the process exit code and an outcome table: path,
-- width, height, copied, path_copied, stdout on success; error (and
-- cancelled) on failure.
function capture_delivery.capture_and_deliver(options, report)
    if options.delay_ms > 0 then
        io.stderr:write(string.format("fshot: capturing in %d ms...\n",
            options.delay_ms))
        sleep_ms(options.delay_ms)
    end

    local image, capture_error, started_at =
        capture_delivery.capture_target_image(options)
    if not image then
        return capture_delivery.fail(capture_error)
    end

    for _, warning in ipairs(image.warnings or {}) do
        io.stderr:write("fshot: warning: " .. warning .. "\n")
    end

    if options.edit then
        return capture_delivery.deliver_edited_image(image, options, report)
    end
    return capture_delivery.deliver_encoded_image(image, options, report,
        started_at)
end

--------------------------------------------------------------------------------
-- Tray Icon (hotkey mode)
--------------------------------------------------------------------------------

-- Tray icon state for one --hotkey session. The WNDPROC is anchored here
-- rather than in window_procs.active, because the selector and editor
-- replace that anchor while the tray window stays alive for the session.
hotkey_support.tray = {
    CLASS_NAME = "FShotTray",
    ICON_ID = 1,
    CALLBACK_MESSAGE = hotkey_support.WIN32.WM_APP + 1,
    MENU_CAPTURE = 1,
    MENU_OPEN_FOLDER = 2,
    MENU_QUIT = 3,
    -- Windows keeps a balloon up for roughly 5-10 seconds. A capture in
    -- that window first removes it and waits for the fade-out, so the
    -- frozen desktop does not include the previous notification.
    BALLOON_LINGER_MS = 10000,
    BALLOON_FADE_MS = 300,
    -- Camera glyph colors (B, G, R) on a 16x16 design grid.
    BODY_COLOR = { 0x35, 0x39, 0xE5 },
    LENS_RING_COLOR = { 0xFF, 0xFF, 0xFF },
    LENS_CENTER_COLOR = { 0x24, 0x21, 0x20 },

    shell32 = nil,
    hwnd = nil,
    icon = nil,
    wnd_proc = nil,
    class_name = nil,
    is_icon_added = false,
    taskbar_created_message = 0,
    tooltip = "fshot",
    first_hotkey_name = "",
    pending_action = nil,
    last_path = nil,
    balloon_shown_at = nil,
}

hotkey_support.tray.MENU_ACTIONS = {
    [hotkey_support.tray.MENU_CAPTURE] = "capture",
    [hotkey_support.tray.MENU_OPEN_FOLDER] = "open_folder",
    [hotkey_support.tray.MENU_QUIT] = "quit",
}

-- Returns the balloon title, text, and is_error flag for a capture outcome
-- (see capture_and_deliver), or nil when nothing should be shown: the user
-- cancelled the selection or the editor.
function hotkey_support.tray.format_balloon(outcome)
    if not outcome or outcome.cancelled then
        return nil
    end

    if outcome.error then
        -- Errors may carry a second "fshot:" guidance line for the console;
        -- the balloon has room for the reason only.
        local reason = outcome.error:match("^[^\n]*")
        local title = "fshot: capture failed"
        if outcome.path then
            title = "fshot: saved, but a step failed"
        end
        return title, reason, true
    end

    local size = string.format("%dx%d", outcome.width or 0,
        outcome.height or 0)
    if not outcome.path then
        return "fshot: copied to clipboard", size, false
    end

    local details = size
    if outcome.path_copied then
        details = details .. " - path copied"
    elseif outcome.copied then
        details = details .. " - copied to clipboard"
    end

    local file_name = outcome.path:match("([^/\\]+)$") or outcome.path
    return "fshot: saved " .. file_name, details .. " - click to open", false
end

-- Tooltip such as "fshot - Ctrl+Alt+A to capture".
function hotkey_support.tray.format_tooltip(registered)
    local names = {}
    for _, hotkey in ipairs(registered) do
        names[#names + 1] = hotkey.name
    end
    return "fshot - " .. table.concat(names, " or ") .. " to capture"
end

-- Returns the folder "Open captures folder" shows: the folder of the last
-- capture, else the --out location, else the configured output directory.
function hotkey_support.tray.find_captures_folder(options, last_path)
    local path = last_path or options.output
    if not path then
        return options.output_dir
    end

    if path:match("[/\\]$") then
        local directory = path:gsub("[/\\]+$", "")
        return directory
    end

    return path:match("^(.*)[/\\][^/\\]*$") or "."
end

-- Returns the (B, G, R) color of the camera glyph at design-grid point
-- (u, v) in [0, 16), or nil where the icon is transparent.
function hotkey_support.tray.find_icon_color(u, v)
    local tray = hotkey_support.tray
    local lens_distance = math.sqrt((u - 8) ^ 2 + (v - 9) ^ 2)
    if lens_distance <= 2.0 then
        return tray.LENS_CENTER_COLOR
    end
    if lens_distance <= 3.4 then
        return tray.LENS_RING_COLOR
    end

    local is_body = u >= 1 and u < 15 and v >= 4.5 and v < 14
    local is_viewfinder = u >= 4.5 and u < 9 and v >= 2.5 and v < 4.5
    if is_body or is_viewfinder then
        return tray.BODY_COLOR
    end
    return nil
end

-- Fills a top-down BGRA buffer of size x size pixels with the camera glyph,
-- sampling the 16x16 design grid at each pixel center so it scales with
-- the system's small-icon size (larger at high DPI).
function hotkey_support.tray.fill_icon_pixels(pixels, size)
    local tray = hotkey_support.tray
    for y = 0, size - 1 do
        for x = 0, size - 1 do
            local color = tray.find_icon_color((x + 0.5) * 16 / size,
                (y + 0.5) * 16 / size)
            local offset = (y * size + x) * 4
            if color then
                pixels[offset] = color[1]
                pixels[offset + 1] = color[2]
                pixels[offset + 2] = color[3]
                pixels[offset + 3] = 255
            end
        end
    end
end

-- Builds the tray HICON at the current small-icon size. Returns the icon
-- (destroyed by tray.stop) or nil, err.
function hotkey_support.tray.create_icon()
    local size = user32.GetSystemMetrics(hotkey_support.WIN32.SM_CXSMICON)
    if size <= 0 then
        size = 16
    end

    -- A 32bpp top-down DIB section starts zeroed: fully transparent.
    local info = ffi.new("BITMAPINFO")
    info.bmiHeader.biSize = ffi.sizeof("BITMAPINFOHEADER")
    info.bmiHeader.biWidth = size
    info.bmiHeader.biHeight = -size
    info.bmiHeader.biPlanes = 1
    info.bmiHeader.biBitCount = 32
    info.bmiHeader.biCompression = BI_RGB
    local bits = ffi.new("void*[1]")
    local color_bitmap = gdi32.CreateDIBSection(nil, info, DIB_RGB_COLORS,
        bits, nil, 0)
    if color_bitmap == nil then
        return nil, "CreateDIBSection failed: " .. win_error_message()
    end
    hotkey_support.tray.fill_icon_pixels(ffi.cast("uint8_t*", bits[0]), size)

    -- With per-pixel alpha in the color bitmap the mask is ignored, but
    -- CreateIconIndirect still requires one.
    local mask_bitmap = gdi32.CreateBitmap(size, size, 1, 1, nil)
    local icon_info = ffi.new("ICONINFO")
    icon_info.fIcon = 1
    icon_info.hbmMask = mask_bitmap
    icon_info.hbmColor = color_bitmap
    local icon = user32.CreateIconIndirect(icon_info)
    local icon_error = nil
    if icon == nil then
        icon_error = win_error_message()
    end

    -- CreateIconIndirect copies both bitmaps, so they are released here.
    gdi32.DeleteObject(color_bitmap)
    if mask_bitmap ~= nil then
        gdi32.DeleteObject(mask_bitmap)
    end

    if icon == nil then
        return nil, "CreateIconIndirect failed: " .. icon_error
    end
    return icon
end

-- Copies UTF-8 `text` into a fixed wchar_t field of `capacity` units,
-- truncating without splitting a surrogate pair and always terminating.
function hotkey_support.tray.copy_wide(destination, text, capacity)
    local wide = utf8_to_wide(text)
    local length = 0
    while wide[length] ~= 0 and length < capacity - 1 do
        length = length + 1
    end

    local is_cut = wide[length] ~= 0
    local last_unit = (length > 0) and wide[length - 1] or 0
    if is_cut and last_unit >= 0xD800 and last_unit <= 0xDBFF then
        length = length - 1
    end

    ffi.copy(destination, wide, length * ffi.sizeof("wchar_t"))
    destination[length] = 0
end

function hotkey_support.tray.new_notify_data(flags)
    local tray = hotkey_support.tray
    local data = ffi.new("NOTIFYICONDATAW")
    data.cbSize = ffi.sizeof(data)
    data.hWnd = tray.hwnd
    data.uID = tray.ICON_ID
    data.uFlags = flags
    return data
end

-- Adds the notification icon; also re-adds it after Explorer restarts.
-- Returns true or nil, err.
function hotkey_support.tray.add_icon()
    local tray = hotkey_support.tray
    local WIN32 = hotkey_support.WIN32
    local data = tray.new_notify_data(bit.bor(WIN32.NIF_MESSAGE,
        WIN32.NIF_ICON, WIN32.NIF_TIP))
    data.uCallbackMessage = tray.CALLBACK_MESSAGE
    data.hIcon = tray.icon
    tray.copy_wide(data.szTip, tray.tooltip, 128)

    if tray.shell32.Shell_NotifyIconW(WIN32.NIM_ADD, data) == 0 then
        return nil, "Shell_NotifyIconW(NIM_ADD) failed (is Explorer "
            .. "running?): " .. win_error_message()
    end
    tray.is_icon_added = true
    return true
end

function hotkey_support.tray.show_balloon(title, text, is_error)
    local tray = hotkey_support.tray
    local WIN32 = hotkey_support.WIN32
    local data = tray.new_notify_data(WIN32.NIF_INFO)
    tray.copy_wide(data.szInfoTitle, title, 64)
    tray.copy_wide(data.szInfo, text, 256)
    data.dwInfoFlags = is_error and WIN32.NIIF_ERROR or WIN32.NIIF_INFO

    if tray.shell32.Shell_NotifyIconW(WIN32.NIM_MODIFY, data) ~= 0 then
        tray.balloon_shown_at = now_ms()
    end
end

-- Removes a balloon that may still be on screen and waits for its fade, so
-- the next frozen-desktop capture does not include it.
function hotkey_support.tray.hide_recent_balloon()
    local tray = hotkey_support.tray
    local shown_at = tray.balloon_shown_at
    tray.balloon_shown_at = nil
    if not shown_at or now_ms() - shown_at > tray.BALLOON_LINGER_MS then
        return
    end

    -- NIF_INFO with an empty szInfo removes the current balloon.
    local data = tray.new_notify_data(hotkey_support.WIN32.NIF_INFO)
    tray.shell32.Shell_NotifyIconW(hotkey_support.WIN32.NIM_MODIFY, data)
    sleep_ms(tray.BALLOON_FADE_MS)
end

-- Shows the outcome of a capture as a balloon and remembers the saved
-- file for "click to open".
function hotkey_support.tray.notify_outcome(outcome)
    local tray = hotkey_support.tray
    if outcome and outcome.path then
        tray.last_path = outcome.path
    end

    local title, text, is_error = tray.format_balloon(outcome)
    if title then
        tray.show_balloon(title, text, is_error)
    end
end

-- Opens a file or folder with its default handler (Explorer for folders).
-- Returns true or nil, err.
function hotkey_support.tray.open_path(path)
    local WIN32 = hotkey_support.WIN32
    -- Explorer rejects forward slashes in folder paths.
    local native_path = path:gsub("/", "\\")

    -- ShellExecuteW reports a missing folder on a missing drive as "access
    -- denied", so existence is checked first for a clear message.
    local attributes = kernel32.GetFileAttributesW(utf8_to_wide(native_path))
    if attributes == WIN32.INVALID_FILE_ATTRIBUTES then
        return nil, string.format("cannot open %s: it does not exist",
            native_path)
    end

    local handle = hotkey_support.tray.shell32.ShellExecuteW(nil,
        utf8_to_wide("open"), utf8_to_wide(native_path), nil, nil,
        WIN32.SW_SHOWNORMAL)
    local result = tonumber(ffi.cast("intptr_t", handle))

    if result >= WIN32.SHELL_EXECUTE_MIN_SUCCESS then
        return true
    end

    local reason = hotkey_support.SHELL_EXECUTE_ERRORS[result]
        or "unknown error"
    return nil, string.format("cannot open %s: %s (ShellExecute error %d)",
        native_path, reason, result)
end

-- Opens `path`, reporting a failure on stderr and as an error balloon.
function hotkey_support.tray.open_or_notify(path)
    local opened, open_error = hotkey_support.tray.open_path(path)
    if not opened then
        io.stderr:write("fshot: " .. open_error .. "\n")
        hotkey_support.tray.show_balloon("fshot: cannot open", open_error,
            true)
    end
end

-- Shows Capture / Open captures folder / Quit at the cursor. The chosen
-- item arrives as WM_COMMAND, which handle_message turns into an action.
function hotkey_support.tray.show_menu()
    local tray = hotkey_support.tray
    local WIN32 = hotkey_support.WIN32
    local menu = user32.CreatePopupMenu()
    if menu == nil then
        io.stderr:write("fshot: warning: cannot open the tray menu: "
            .. win_error_message() .. "\n")
        return
    end

    user32.AppendMenuW(menu, WIN32.MF_STRING, tray.MENU_CAPTURE,
        utf8_to_wide("Capture region\t" .. tray.first_hotkey_name))
    user32.AppendMenuW(menu, WIN32.MF_STRING, tray.MENU_OPEN_FOLDER,
        utf8_to_wide("Open captures folder"))
    user32.AppendMenuW(menu, WIN32.MF_SEPARATOR, 0, nil)
    user32.AppendMenuW(menu, WIN32.MF_STRING, tray.MENU_QUIT,
        utf8_to_wide("Quit fshot"))

    -- The menu only closes on an outside click when its owner is in the
    -- foreground; the trailing WM_NULL is the documented companion step.
    local cursor = ffi.new("POINT")
    user32.GetCursorPos(cursor)
    user32.SetForegroundWindow(tray.hwnd)
    user32.TrackPopupMenu(menu, WIN32.TPM_RIGHTBUTTON, cursor.x, cursor.y, 0,
        tray.hwnd, nil)
    user32.PostMessageW(tray.hwnd, WIN32.WM_NULL, 0, 0)
    user32.DestroyMenu(menu)
end

-- Turns an icon callback event (WM_LBUTTONUP, ...) into an action.
function hotkey_support.tray.handle_icon_event(event)
    local tray = hotkey_support.tray
    if event == WM_LBUTTONUP then
        tray.pending_action = "capture"
    elseif event == WM_RBUTTONUP then
        tray.show_menu()
    elseif event == hotkey_support.WIN32.NIN_BALLOONUSERCLICK then
        tray.pending_action = "open_last"
    end
end

-- Window messages for the hidden tray window. Actions are only recorded
-- here; the hotkey loop runs them outside the Win32 callback.
function hotkey_support.tray.handle_message(hwnd, message, wparam, lparam)
    local tray = hotkey_support.tray

    if message == tray.CALLBACK_MESSAGE then
        tray.handle_icon_event(tonumber(lparam) % 0x10000)
        return 0
    end

    if message == hotkey_support.WIN32.WM_COMMAND then
        tray.pending_action = tray.MENU_ACTIONS[tonumber(wparam) % 0x10000]
        return 0
    end

    -- Explorer broadcasts TaskbarCreated after it restarts; every icon
    -- must be added again or it silently disappears.
    local taskbar_created = tray.taskbar_created_message
    if taskbar_created ~= 0 and message == taskbar_created then
        local added, add_error = tray.add_icon()
        if not added then
            io.stderr:write("fshot: warning: " .. add_error .. "\n")
        end
        return 0
    end

    return user32.DefWindowProcW(hwnd, message, wparam, lparam)
end

-- WNDPROC for the tray window. A Lua error must not cross the Win32
-- callback boundary, so it is reported and the message is defaulted.
function hotkey_support.tray.dispatch_message(hwnd, message, wparam, lparam)
    local ok, result = pcall(hotkey_support.tray.handle_message, hwnd,
        message, wparam, lparam)
    if ok then
        return result
    end

    io.stderr:write("fshot: tray error: " .. tostring(result) .. "\n")
    return user32.DefWindowProcW(hwnd, message, wparam, lparam)
end

-- Creates the hidden window that owns the icon. It is a never-shown
-- top-level window rather than HWND_MESSAGE, because message-only windows
-- miss the TaskbarCreated broadcast. Returns the HWND or nil, err.
function hotkey_support.tray.create_window()
    local tray = hotkey_support.tray
    tray.class_name = utf8_to_wide(tray.CLASS_NAME)
    tray.wnd_proc = ffi.cast("WNDPROC", tray.dispatch_message)

    local window_class = ffi.new("WNDCLASSW")
    window_class.lpfnWndProc = tray.wnd_proc
    window_class.lpszClassName = tray.class_name
    if user32.RegisterClassW(window_class) == 0 then
        local reason = win_error_message()
        tray.wnd_proc:free()
        tray.wnd_proc = nil
        return nil, "RegisterClassW failed: " .. reason
    end

    local hwnd = user32.CreateWindowExW(0, tray.class_name, tray.class_name,
        WS_POPUP, 0, 0, 0, 0, nil, nil, nil, nil)
    if hwnd == nil then
        local reason = win_error_message()
        window_procs.release_class(tray.class_name, tray.wnd_proc)
        tray.wnd_proc = nil
        return nil, "CreateWindowExW failed: " .. reason
    end

    tray.hwnd = hwnd
    return hwnd
end

-- Adds the tray icon for a hotkey session. Returns true or nil, err; on
-- failure everything already created is released.
function hotkey_support.tray.start(registered)
    local tray = hotkey_support.tray
    tray.shell32 = load_first_library({ "shell32" })
    if not tray.shell32 then
        return nil, "shell32.dll could not be loaded"
    end
    tray.first_hotkey_name = registered[1].name
    tray.tooltip = tray.format_tooltip(registered)

    local icon, icon_error = tray.create_icon()
    if not icon then
        return nil, icon_error
    end
    tray.icon = icon

    local hwnd, window_error = tray.create_window()
    if not hwnd then
        tray.stop()
        return nil, window_error
    end

    tray.taskbar_created_message = user32.RegisterWindowMessageW(
        utf8_to_wide("TaskbarCreated"))
    local added, add_error = tray.add_icon()
    if not added then
        tray.stop()
        return nil, add_error
    end
    return true
end

-- Removes the icon and releases the window, class, callback, and HICON.
-- Safe to call when start failed part-way or never ran.
function hotkey_support.tray.stop()
    local tray = hotkey_support.tray
    if tray.is_icon_added then
        local data = tray.new_notify_data(0)
        tray.shell32.Shell_NotifyIconW(hotkey_support.WIN32.NIM_DELETE, data)
        tray.is_icon_added = false
    end

    if tray.hwnd then
        user32.DestroyWindow(tray.hwnd)
        tray.hwnd = nil
    end
    if tray.wnd_proc then
        window_procs.release_class(tray.class_name, tray.wnd_proc)
        tray.wnd_proc = nil
    end
    if tray.icon then
        user32.DestroyIcon(tray.icon)
        tray.icon = nil
    end
end

function hotkey_support.tray.take_pending_action()
    local action = hotkey_support.tray.pending_action
    hotkey_support.tray.pending_action = nil
    return action
end

--------------------------------------------------------------------------------
-- Global Hotkey Mode
--------------------------------------------------------------------------------

function hotkey_support.describe_registration_error(code)
    if code == hotkey_support.WIN32.ERROR_HOTKEY_ALREADY_REGISTERED then
        return "already registered by another app (or another fshot --hotkey)"
    end
    return win_error_message(code)
end

-- Registers each hotkey for this thread, using its list position as the id.
-- Returns the registered hotkeys and "Name: reason" strings for failures.
function hotkey_support.register_all(hotkeys)
    local registered = {}
    local failures = {}

    for index, hotkey in ipairs(hotkeys) do
        local flags = bit.bor(hotkey.modifiers,
            hotkey_support.WIN32.MOD_NOREPEAT)
        local is_registered = user32.RegisterHotKey(nil, index, flags,
            hotkey.virtual_key) ~= 0

        if is_registered then
            hotkey.id = index
            registered[#registered + 1] = hotkey
        else
            local code = tonumber(kernel32.GetLastError())
            failures[#failures + 1] = string.format("%s: %s",
                hotkey.name, hotkey_support.describe_registration_error(code))
        end
    end

    return registered, failures
end

function hotkey_support.unregister_all(registered)
    for _, hotkey in ipairs(registered) do
        user32.UnregisterHotKey(nil, hotkey.id)
    end
end

-- Status lines go to stderr so --json keeps one JSON object per stdout line.
function hotkey_support.write_banner(registered)
    local names = {}
    local mac_names = {}
    for _, hotkey in ipairs(registered) do
        names[#names + 1] = hotkey.name
        mac_names[#mac_names + 1] = hotkey_support.format_mac_name(hotkey.name)
    end

    io.stderr:write(string.format(
        "fshot: listening for %s (region select); Ctrl+C to quit\n",
        table.concat(names, ", ")))
    if #mac_names > 0 then
        io.stderr:write(string.format("fshot: on a Mac over RDP press %s\n",
            table.concat(mac_names, ", ")))
    end
end

function hotkey_support.write_registration_failures(registered, failures)
    if #registered == 0 then
        io.stderr:write("fshot: no hotkey could be registered:\n")
        for _, failure in ipairs(failures) do
            io.stderr:write("         " .. failure .. "\n")
        end
        io.stderr:write("       pick a free combo with --hotkey, "
            .. "e.g. --hotkey ctrl+alt+shift+s\n")
        return
    end

    for _, failure in ipairs(failures) do
        io.stderr:write("fshot: warning: cannot register " .. failure .. "\n")
    end
end

-- Runs one capture: clears a lingering balloon so it is not frozen into
-- the shot, then saves/copies/execs and shows the outcome in the tray.
function hotkey_support.capture_once(options, report)
    local tray = hotkey_support.tray
    local is_tray_running = tray.hwnd ~= nil
    if is_tray_running then
        tray.hide_recent_balloon()
    end

    local _, outcome = capture_delivery.capture_and_deliver(options, report)
    -- Redirected stdout is fully buffered; flush so each summary reaches a
    -- log now, not when the loop is killed (and lost).
    io.stdout:flush()

    if is_tray_running then
        tray.notify_outcome(outcome)
    end
end

-- Runs one hotkey or tray action. Returns false when the loop should stop.
function hotkey_support.run_action(action, options, report)
    local tray = hotkey_support.tray
    if action == "quit" then
        return false
    end

    if action == "capture" then
        hotkey_support.capture_once(options, report)
    elseif action == "open_folder" then
        tray.open_or_notify(tray.find_captures_folder(options, tray.last_path))
    elseif action == "open_last" and tray.last_path then
        tray.open_or_notify(tray.last_path)
    end
    return true
end

-- Pumps messages until Quit or WM_QUIT. Hotkeys arrive as thread messages
-- (hwnd NULL); tray clicks are dispatched to the tray window, which records
-- an action that runs here, outside the Win32 callback. While the selector
-- or editor runs its own loop, presses are dropped there, so a second press
-- cannot start a nested selection. Returns the process exit code.
function hotkey_support.pump_messages(options, report)
    local message = ffi.new("MSG")
    while true do
        local result = user32.GetMessageW(message, nil, 0, 0)
        if result == 0 then
            return 0
        end
        if result == -1 then
            io.stderr:write("fshot: hotkey message loop failed: "
                .. win_error_message() .. "\n")
            return 1
        end

        local action
        if message.message == hotkey_support.WIN32.WM_HOTKEY then
            action = "capture"
        else
            user32.TranslateMessage(message)
            user32.DispatchMessageW(message)
            action = hotkey_support.tray.take_pending_action()
        end

        -- Tray clicks made during a capture are queued as the next action.
        while action do
            if not hotkey_support.run_action(action, options, report) then
                return 0
            end
            action = hotkey_support.tray.take_pending_action()
        end
    end
end

function hotkey_support.start_tray(registered)
    local started, tray_error = hotkey_support.tray.start(registered)
    if started then
        io.stderr:write("fshot: tray icon added; right-click it for "
            .. "Capture, Open captures folder, or Quit\n")
        return
    end
    io.stderr:write("fshot: warning: tray icon unavailable: "
        .. tostring(tray_error) .. "; the hotkey still works\n")
end

-- Runs the region selector (plus save/copy/exec) for every hotkey press or
-- tray click until Quit. A cancelled or failed capture is reported and the
-- loop keeps listening. Returns the process exit code.
--
-- Ctrl+C ends the process through the console's default handler; Windows
-- releases the hotkeys when the thread exits, but the tray icon lingers
-- until the pointer passes over it. A Lua console handler is not used
-- because it would run on another OS thread; Quit in the tray menu exits
-- cleanly instead.
function hotkey_support.run_loop(options, report)
    local registered, failures = hotkey_support.register_all(options.hotkeys)
    hotkey_support.write_registration_failures(registered, failures)
    if #registered == 0 then
        return 1
    end
    hotkey_support.write_banner(registered)

    if not options.no_tray then
        hotkey_support.start_tray(registered)
    end

    local exit_code = hotkey_support.pump_messages(options, report)

    hotkey_support.tray.stop()
    hotkey_support.unregister_all(registered)
    return exit_code
end

--------------------------------------------------------------------------------
-- Self-Tests
--------------------------------------------------------------------------------

local function run_tests()
    local passed, failed, skipped = 0, 0, 0

    local function check(name, condition, detail)
        if condition then
            passed = passed + 1
            print(string.format("  [PASS] %s", name))
        else
            failed = failed + 1
            print(string.format("  [FAIL] %s%s", name, detail and (": " .. detail) or ""))
        end
    end

    local function skip(name, reason)
        skipped = skipped + 1
        print(string.format("  [SKIP] %s (%s)", name, reason))
    end

    print("Running fshot.lua automated self-tests...")

    local crc_input = ffi.new("uint8_t[9]")
    ffi.copy(crc_input, "123456789", 9)
    check("crc32(\"123456789\") == 0xCBF43926",
        crc32_memory(crc_input, 9) == 0xCBF43926,
        string.format("got 0x%08X", crc32_memory(crc_input, 9)))
    check("crc32 (pure Lua fallback) == 0xCBF43926",
        crc32_lua(crc_input, 9) == 0xCBF43926,
        string.format("got 0x%08X", crc32_lua(crc_input, 9)))

    local adler_input = ffi.new("uint8_t[9]")
    ffi.copy(adler_input, "Wikipedia", 9)
    check("adler32(\"Wikipedia\") == 0x11E60398",
        adler32_memory(adler_input, 9) == 0x11E60398,
        string.format("got 0x%08X", adler32_memory(adler_input, 9)))
    check("adler32 (pure Lua fallback) == 0x11E60398",
        adler32_lua(adler_input, 9) == 0x11E60398,
        string.format("got 0x%08X", adler32_lua(adler_input, 9)))

    if zlib then
        local mixed = ffi.new("uint8_t[4096]")
        for index = 0, 4095 do
            mixed[index] = (index * 37 + 11) % 256
        end
        local native_crc = tonumber(zlib.crc32(0, ffi.cast("const Bytef*", mixed), 4096))
        local native_adler = tonumber(zlib.adler32(1, ffi.cast("const Bytef*", mixed), 4096))
        check("native and pure Lua crc32 agree over 4096 bytes",
            crc32_lua(mixed, 4096) == native_crc % 4294967296)
        check("native and pure Lua adler32 agree over 4096 bytes",
            adler32_lua(mixed, 4096) == native_adler)
    end

    local forward = normalize_selection(100, 120, 299, 249)
    check("normalize_selection handles a forward drag",
        forward.x == 100 and forward.y == 120 and forward.width == 200
            and forward.height == 130,
        string.format("got %d,%d %dx%d", forward.x, forward.y,
            forward.width, forward.height))

    local reverse = normalize_selection(299, 249, 100, 120)
    check("normalize_selection handles a reverse drag",
        reverse.x == 100 and reverse.y == 120 and reverse.width == 200
            and reverse.height == 130,
        string.format("got %d,%d %dx%d", reverse.x, reverse.y,
            reverse.width, reverse.height))

    local single_pixel = normalize_selection(7, 9, 7, 9)
    check("normalize_selection reports a single-pixel drag as 1x1",
        single_pixel.width == 1 and single_pixel.height == 1)

    local red_colorref = parse_color("#E53935")
    check("parse_color decodes #RRGGBB into COLORREF", red_colorref == 0x003539E5,
        string.format("got 0x%08X", red_colorref or 0))
    check("parse_color accepts palette names case-insensitively",
        parse_color("RED") == red_colorref)

    local bad_color, bad_color_error = parse_color("chartreuse")
    check("parse_color rejects unknown names with guidance",
        bad_color == nil and tostring(bad_color_error):find("#RRGGBB", 1, true) ~= nil,
        tostring(bad_color_error))

    check("color_to_hex round-trips a COLORREF",
        color_to_hex(red_colorref) == "#E53935", color_to_hex(red_colorref))

    check("fit_scale never upscales a small image", fit_scale(200, 100, 400, 400) == 1)
    check("fit_scale fits by width", fit_scale(400, 200, 200, 200) == 0.5)
    check("fit_scale fits by height", fit_scale(400, 400, 200, 100) == 0.25)
    check("fit_scale guards zero-sized inputs", fit_scale(0, 0, 100, 100) == 1)

    local crop_source = ffi.new("uint8_t[?]", 4 * 3 * 4)
    for row = 0, 2 do
        for column = 0, 3 do
            local offset = (row * 4 + column) * 4
            crop_source[offset] = row * 10 + column
            crop_source[offset + 1] = row * 10 + column + 1
            crop_source[offset + 2] = row * 10 + column + 2
            crop_source[offset + 3] = 255
        end
    end
    local cropped = crop_bgra(crop_source, 4, { x = 1, y = 1, width = 2, height = 2 })
    check("crop_bgra extracts the requested rectangle",
        cropped[0] == 11 and cropped[1] == 12 and cropped[2] == 13
            and cropped[4] == 12 and cropped[5] == 13 and cropped[6] == 14
            and cropped[8] == 21 and cropped[9] == 22 and cropped[10] == 23,
        string.format("got %d,%d,%d / %d,%d,%d / %d,%d,%d",
            cropped[0], cropped[1], cropped[2],
            cropped[4], cropped[5], cropped[6],
            cropped[8], cropped[9], cropped[10]))

    local region, region_error = parse_region("10,20,30,40")
    check("parse_region accepts 10,20,30,40",
        region and region.x == 10 and region.y == 20 and region.width == 30
            and region.height == 40,
        region_error)

    local negative_region = parse_region("-1920,0,1920,1080")
    check("parse_region accepts a negative origin",
        negative_region and negative_region.x == -1920, "negative origins are valid")

    local bad_region, bad_region_error = parse_region("1,2,3")
    check("parse_region rejects a short region",
        bad_region == nil and type(bad_region_error) == "string")

    local zero_region, zero_region_error = parse_region("0,0,0,10")
    check("parse_region rejects zero width",
        zero_region == nil and type(zero_region_error) == "string")

    local joined_path = join_path("C:/Users/me/shots/", "shot.png")
    if IS_WINDOWS then
        check("join_path produces native separators",
            joined_path == "C:\\Users\\me\\shots\\shot.png", joined_path)
    else
        check("join_path keeps POSIX separators",
            joined_path == "C:/Users/me/shots/shot.png", joined_path)
    end

    local markdown_link = format_clip_path("shot one.png", "md")
    local markdown_suffix = "shot%20one.png)"
    check("format_clip_path builds a percent-encoded markdown link",
        markdown_link:sub(1, 4) == "![]("
            and markdown_link:sub(-#markdown_suffix) == markdown_suffix,
        markdown_link)

    local plain_path = format_clip_path("shot one.png", "plain")
    check("format_clip_path returns an absolute native path",
        plain_path ~= "shot one.png"
            and (plain_path:find("/", 1, true) ~= nil
                or plain_path:find("\\", 1, true) ~= nil),
        plain_path)

    local validated_config, validated_config_error = validate_config(
        { output_dir = "tmp/shots", filename = "shot-%Y%m%d" }, "test")
    check("validate_config accepts output_dir and filename",
        validated_config ~= nil and validated_config.output_dir == "tmp/shots",
        validated_config_error)

    -- Scoped: the test function is near LuaJIT's 200-local limit.
    do
        -- Recomputes the expectation from the live drive table.
        local has_drive_d = IS_WINDOWS
            and kernel32.GetFileAttributesW(utf8_to_wide("D:\\"))
                ~= hotkey_support.WIN32.INVALID_FILE_ATTRIBUTES
        local expected_directory =
            join_path(home_directory(), "Pictures/shots")
        if has_drive_d then
            expected_directory = "D:\\screenshots"
        end
        check("default output directory is D:\\screenshots when D: exists",
            DEFAULT_OUTPUT_DIRECTORY == expected_directory,
            DEFAULT_OUTPUT_DIRECTORY)
    end

    local unknown_config, unknown_config_error = validate_config({ outputdir = "tmp" }, "test")
    check("validate_config rejects unknown keys with the valid list",
        unknown_config == nil
            and tostring(unknown_config_error):find("unknown key", 1, true) ~= nil
            and tostring(unknown_config_error):find("output_dir", 1, true) ~= nil,
        tostring(unknown_config_error))

    local separator_config, separator_config_error = validate_config(
        { filename = "a/b" }, "test")
    check("validate_config rejects path separators in filename",
        separator_config == nil
            and tostring(separator_config_error):find("separator", 1, true) ~= nil,
        tostring(separator_config_error))

    local reversed_annotation = { tool = "arrow", x1 = 90, y1 = 70, x2 = 10, y2 = 20 }
    local bounds_left, bounds_top, bounds_right, bounds_bottom =
        annotation_bounds(reversed_annotation)
    check("annotation_bounds normalizes reversed drags",
        bounds_left == 10 and bounds_top == 20
            and bounds_right == 90 and bounds_bottom == 70)

    local annotation_width, annotation_height = annotation_size(reversed_annotation)
    check("annotation_size counts inclusive pixels",
        annotation_width == 81 and annotation_height == 51,
        string.format("%dx%d", annotation_width, annotation_height))

    local head_left_x, head_left_y, head_right_x, head_right_y =
        arrow_head_points(0, 0, 100, 0, 10)
    check("arrow_head_points places symmetric barbs behind the tip",
        math.abs(head_left_x - 90.865) < 0.01 and math.abs(head_right_x - 90.865) < 0.01
            and math.abs(head_left_y + 4.067) < 0.01
            and math.abs(head_right_y - 4.067) < 0.01,
        string.format("%.2f,%.2f / %.2f,%.2f",
            head_left_x, head_left_y, head_right_x, head_right_y))

    local arrow_options, arrow_error = parse_options({ "--tool", "arrow" }, {})
    check("parse_options accepts --tool arrow",
        arrow_options ~= nil and arrow_options.tool == "arrow", arrow_error)

    local unknown_tool, unknown_tool_error = parse_options({ "--tool", "circle" }, {})
    check("parse_options rejects unknown tools with the valid list",
        unknown_tool == nil
            and tostring(unknown_tool_error):find(editor_support.tool_names(), 1, true)
                ~= nil,
        tostring(unknown_tool_error))

    for _, tool_id in ipairs({ "ellipse", "text", "crop", "move" }) do
        local tool_options, tool_error = parse_options({ "--tool", tool_id }, {})
        check(string.format("parse_options accepts --tool %s", tool_id),
            tool_options ~= nil and tool_options.tool == tool_id, tool_error)
    end

    check("tool_names lists every toolbar tool in order",
        editor_support.tool_names()
            == "rect, ellipse, arrow, text, highlight, redact, crop, move",
        editor_support.tool_names())

    check("text_height scales with the line width and clamps",
        editor_support.text_height(2) == 12
            and editor_support.text_height(4) == 20
            and editor_support.text_height(64) == 96,
        string.format("%d %d %d", editor_support.text_height(2),
            editor_support.text_height(4), editor_support.text_height(64)))

    check("remove_last_char drops one ASCII character",
        editor_support.remove_last_char("abc") == "ab")

    check("remove_last_char drops a multi-byte code point",
        editor_support.remove_last_char("caf\195\169") == "caf",
        editor_support.remove_last_char("caf\195\169"))

    check("remove_last_char handles an empty label",
        editor_support.remove_last_char("") == "")

    check("apply_text_code treats Backspace as delete",
        editor_support.apply_text_code("caf\195\169", 8) == "caf",
        editor_support.apply_text_code("caf\195\169", 8))

    check("apply_text_code Backspace on an empty label stays empty",
        editor_support.apply_text_code("", 8) == "")

    check("apply_text_code ignores other control codes",
        editor_support.apply_text_code("ab", 9) == "ab"
            and editor_support.apply_text_code("ab", 127) == "ab")

    local crop_annotations = {
        { tool = "crop", x1 = 2, y1 = 3, x2 = 10, y2 = 12 },
        { tool = "rect", x1 = 0, y1 = 0, x2 = 1, y2 = 1 },
        { tool = "crop", x1 = 20, y1 = 20, x2 = 99, y2 = 99 },
    }
    local crop_left, crop_top, crop_width, crop_height =
        editor_support.crop_bounds(crop_annotations, 32, 24)
    check("crop_bounds keeps the newest crop and clamps to the image",
        crop_left == 20 and crop_top == 20 and crop_width == 12 and crop_height == 4,
        string.format("%s,%s %sx%s", tostring(crop_left), tostring(crop_top),
            tostring(crop_width), tostring(crop_height)))

    check("crop_bounds ignores annotations without a crop",
        editor_support.crop_bounds({ { tool = "rect", x1 = 0, y1 = 0, x2 = 5, y2 = 5 } },
            10, 10) == nil)

    do
        local source_width, source_height = 4, 3
        local source_pixels = ffi.new("uint8_t[?]", source_width * source_height * 4)
        for pixel = 0, source_width * source_height - 1 do
            source_pixels[pixel * 4] = pixel
        end

        local cropped, crop_error = editor_support.crop_pixels(source_pixels,
            source_width, source_height, 1, 1, 2, 2)
        local crop_values = {}
        if cropped ~= nil then
            for pixel = 0, 3 do
                crop_values[#crop_values + 1] = cropped[pixel * 4]
            end
        end
        check("crop_pixels copies the requested rows",
            cropped ~= nil and table.concat(crop_values, ",") == "5,6,9,10",
            crop_error or table.concat(crop_values, ","))

        local outside, outside_error = editor_support.crop_pixels(source_pixels,
            source_width, source_height, 9, 9, 2, 2)
        check("crop_pixels rejects a region outside the image",
            outside == nil and tostring(outside_error):find("outside", 1, true) ~= nil,
            tostring(outside_error))
    end

    do
        local first = { tool = "rect", x1 = 0, y1 = 0, x2 = 10, y2 = 10 }
        local second = { tool = "ellipse", x1 = 5, y1 = 5, x2 = 20, y2 = 20 }
        local annotations = { first, second }

        local topmost = editor_support.hit_test(annotations, 7, 7, 0)
        check("hit_test prefers the topmost shape", topmost == second,
            tostring(topmost and topmost.tool))

        local miss, miss_handle = editor_support.hit_test(annotations, 50, 50, 0)
        check("hit_test finds nothing outside every shape",
            miss == nil and miss_handle == nil)

        local corner_hit, corner_handle = editor_support.hit_test(annotations, 20, 20, 2)
        check("hit_test grabs a corner handle before the body",
            corner_hit == second and corner_handle == "se",
            tostring(corner_handle))

        check("handle_at reports each corner",
            editor_support.handle_at(first, 0, 0, 1) == "nw"
                and editor_support.handle_at(first, 10, 0, 1) == "ne"
                and editor_support.handle_at(first, 0, 10, 1) == "sw"
                and editor_support.handle_at(first, 10, 10, 1) == "se")

        check("handle_at ignores arrows and labels",
            editor_support.handle_at(
                { tool = "arrow", x1 = 0, y1 = 0, x2 = 10, y2 = 10 }, 10, 10, 2) == nil
                and editor_support.handle_at(
                    { tool = "text", x1 = 3, y1 = 3, x2 = 3, y2 = 3, text = "hi",
                      line_width = 4 }, 3, 3, 2) == nil)

        local label_left, label_top, label_right, label_bottom =
            editor_support.hit_box({ tool = "text", x1 = 3, y1 = 3, x2 = 3, y2 = 3,
                text = "hi", line_width = 4 })
        check("hit_box covers a label height for its text",
            label_left == 3 and label_top == 3
                and label_right > label_left and label_bottom - label_top == 20,
            string.format("%d,%d %d,%d", label_left, label_top, label_right,
                label_bottom))
    end

    do
        local shape = { tool = "rect", x1 = 10, y1 = 10, x2 = 30, y2 = 20 }
        local moved = editor_support.translate(shape, 5, 5, 100, 100)
        check("translate moves both corners",
            moved and shape.x1 == 15 and shape.y1 == 15 and shape.x2 == 35
                and shape.y2 == 25,
            string.format("%d,%d %d,%d", shape.x1, shape.y1, shape.x2, shape.y2))

        local clamped = editor_support.translate(shape, -100, 0, 100, 100)
        check("translate clamps at the image edge",
            clamped and shape.x1 == 0 and shape.x2 == 20,
            string.format("%d..%d", shape.x1, shape.x2))

        check("translate reports no change when already clamped",
            editor_support.translate(shape, -5, 0, 100, 100) == false)

        local label = { tool = "text", x1 = 10, y1 = 10, x2 = 10, y2 = 10,
            text = "note", line_width = 4 }
        editor_support.translate(label, 4, 4, 50, 50)
        check("translate moves only the label anchor",
            label.x1 == 14 and label.y1 == 14 and label.x2 == 10 and label.y2 == 10,
            string.format("%d,%d %d,%d", label.x1, label.y1, label.x2, label.y2))
    end

    do
        local shape = { tool = "rect", x1 = 10, y1 = 10, x2 = 30, y2 = 30 }
        local resized = editor_support.resize(shape, "nw", 0, 0, 100, 100)
        check("resize drags the grabbed corner",
            resized and shape.x1 == 0 and shape.y1 == 0 and shape.x2 == 30
                and shape.y2 == 30,
            string.format("%d,%d %d,%d", shape.x1, shape.y1, shape.x2, shape.y2))

        local shrunk = editor_support.resize(shape, "se", 1, 1, 100, 100)
        local width = math.abs(shape.x2 - shape.x1)
        local height = math.abs(shape.y2 - shape.y1)
        check("resize enforces a two-pixel minimum", shrunk and width == 2 and height == 2,
            string.format("%d,%d %d,%d", shape.x1, shape.y1, shape.x2, shape.y2))
    end

    do
        local left, top, width, height = loupe.source_rect(100, 100, 400, 300, 40, 30)
        check("loupe source rect is centred on the cursor",
            left == 80 and top == 85 and width == 40 and height == 30,
            string.format("%d,%d %dx%d", left, top, width, height))

        local edge_left, edge_top = loupe.source_rect(0, 0, 400, 300, 40, 30)
        check("loupe source rect clamps at the top-left edge",
            edge_left == 0 and edge_top == 0,
            string.format("%d,%d", edge_left, edge_top))

        local far_left, far_top = loupe.source_rect(399, 299, 400, 300, 40, 30)
        check("loupe source rect clamps at the bottom-right edge",
            far_left == 360 and far_top == 270,
            string.format("%d,%d", far_left, far_top))

        local tiny_width, tiny_height = select(3, loupe.source_rect(5, 5, 10, 8, 40, 30))
        check("loupe source rect never exceeds a tiny image",
            tiny_width == 10 and tiny_height == 8,
            string.format("%dx%d", tiny_width, tiny_height))
    end

    do
        local panel_left, panel_top = loupe.panel_origin(100, 100, 800, 600, 160, 120, 18)
        check("loupe panel sits below and right of the cursor",
            panel_left == 118 and panel_top == 118,
            string.format("%d,%d", panel_left, panel_top))

        local flip_left, flip_top = loupe.panel_origin(700, 500, 800, 600, 160, 120, 18)
        check("loupe panel flips near the bottom-right corner",
            flip_left == 522 and flip_top == 362,
            string.format("%d,%d", flip_left, flip_top))

        local clamp_left, clamp_top = loupe.panel_origin(5, 5, 100, 80, 160, 120, 18)
        check("loupe panel clamps inside a small view",
            clamp_left == 0 and clamp_top == 0,
            string.format("%d,%d", clamp_left, clamp_top))

        local tight_left, tight_top = loupe.panel_origin(30, 180, 600, 320, 160, 167, 18)
        check("loupe panel falls back to the far edge when the flipped side is too small",
            tight_left == 48 and tight_top == 153,
            string.format("%d,%d", tight_left, tight_top))

        check("loupe readout rounds and labels coordinates",
            loupe.readout(12.4, 99.6) == "X 12   Y 100", loupe.readout(12.4, 99.6))
    end

    if IS_WINDOWS then
        local screen = user32.GetDC(nil)
        if screen == nil then
            skip("redaction blit", "no screen device context available")
        else
            local function make_surface(surface_width, surface_height)
                local surface_info = ffi.new("BITMAPINFO")
                surface_info.bmiHeader.biSize = ffi.sizeof("BITMAPINFOHEADER")
                surface_info.bmiHeader.biWidth = surface_width
                surface_info.bmiHeader.biHeight = -surface_height
                surface_info.bmiHeader.biPlanes = 1
                surface_info.bmiHeader.biBitCount = 32
                surface_info.bmiHeader.biCompression = BI_RGB

                local surface_bits = ffi.new("void*[1]")
                local surface_bitmap = gdi32.CreateDIBSection(screen, surface_info,
                    DIB_RGB_COLORS, surface_bits, nil, 0)
                if surface_bitmap == nil then
                    return nil
                end

                local surface_dc = gdi32.CreateCompatibleDC(screen)
                if surface_dc == nil then
                    gdi32.DeleteObject(surface_bitmap)
                    return nil
                end

                local previous = gdi32.SelectObject(surface_dc, surface_bitmap)
                return {
                    bitmap = surface_bitmap,
                    dc = surface_dc,
                    bits = surface_bits,
                    info = surface_info,
                    previous = previous,
                }
            end

            local source_surface = make_surface(32, 32)
            local destination_surface = make_surface(32, 32)
            local scratch_surface = make_surface(64, 64)

            if not source_surface or not destination_surface or not scratch_surface then
                check("blit_redaction produces uniform mosaic blocks", false,
                    "cannot create test surfaces: " .. win_error_message())
            else
                local source_pixels = ffi.cast("uint8_t*", source_surface.bits[0])
                for row = 0, 31 do
                    for column = 0, 31 do
                        local offset = (row * 32 + column) * 4
                        source_pixels[offset] = (column * 8) % 256
                        source_pixels[offset + 1] = (row * 8) % 256
                        source_pixels[offset + 2] = 0
                        source_pixels[offset + 3] = 255
                    end
                end

                local blitted = blit_redaction(destination_surface.dc, source_surface.dc,
                    scratch_surface.dc, 0, 0, 32, 32, 0, 0, 32, 32)

                local redacted = ffi.new("uint8_t[?]", 32 * 32 * 4)
                local rows = gdi32.GetDIBits(destination_surface.dc,
                    destination_surface.bitmap, 0, 32, redacted,
                    destination_surface.info, DIB_RGB_COLORS)

                local function redacted_pixel(column, row)
                    local offset = (row * 32 + column) * 4
                    return redacted[offset], redacted[offset + 1], redacted[offset + 2]
                end

                local first_blue, first_green = redacted_pixel(0, 0)
                local uniform = true
                for row = 0, 3 do
                    for column = 0, 3 do
                        local blue, green = redacted_pixel(column, row)
                        if blue ~= first_blue or green ~= first_green then
                            uniform = false
                        end
                    end
                end

                local next_blue = redacted_pixel(4, 0)
                check("blit_redaction produces uniform mosaic blocks",
                    blitted and rows == 32 and uniform and next_blue ~= first_blue,
                    string.format("rows=%d uniform=%s block=(%d,%d) next=%d",
                        rows, tostring(uniform), first_blue, first_green, next_blue))

                for _, surface in ipairs({ source_surface, destination_surface,
                                           scratch_surface }) do
                    gdi32.SelectObject(surface.dc, surface.previous)
                    gdi32.DeleteDC(surface.dc)
                    gdi32.DeleteObject(surface.bitmap)
                end
            end

            -- A thin stroke must be averaged into its block, not dropped. A
            -- plain sampling stretch keeps whichever pixel the block's corner
            -- lands on, which can erase 1-2 px glyph strokes completely and
            -- leave the redacted area looking untouched.
            local thin_source = make_surface(84, 84)
            local thin_destination = make_surface(84, 84)
            local thin_scratch = make_surface(64, 64)

            if not thin_source or not thin_destination or not thin_scratch then
                check("blit_redaction averages thin strokes into their block", false,
                    "cannot create test surfaces: " .. win_error_message())
            else
                local thin_pixels = ffi.cast("uint8_t*", thin_source.bits[0])
                for row = 0, 83 do
                    for column = 0, 83 do
                        local offset = (row * 84 + column) * 4
                        local shade = (column == 8 or column == 9) and 0 or 255
                        thin_pixels[offset] = shade
                        thin_pixels[offset + 1] = shade
                        thin_pixels[offset + 2] = shade
                        thin_pixels[offset + 3] = 255
                    end
                end

                local thin_blitted = blit_redaction(thin_destination.dc,
                    thin_source.dc, thin_scratch.dc, 0, 0, 84, 84, 0, 0, 84, 84)

                local thin_output = ffi.new("uint8_t[?]", 84 * 84 * 4)
                local thin_rows = gdi32.GetDIBits(thin_destination.dc,
                    thin_destination.bitmap, 0, 84, thin_output,
                    thin_destination.info, DIB_RGB_COLORS)

                local function thin_pixel(column, row)
                    local offset = (row * 84 + column) * 4
                    return thin_output[offset]
                end

                -- Blocks are 7 px here; column 8 sits inside block 1, whose
                -- corner pixel (column 7) is still white.
                local background_luma = thin_pixel(2, 10)
                local stroke_luma = thin_pixel(10, 10)
                local averaged = background_luma > 245 and stroke_luma < 230
                    and stroke_luma > 120
                local block_uniform = true
                for row = 7, 13 do
                    for column = 7, 13 do
                        if thin_pixel(column, row) ~= stroke_luma then
                            block_uniform = false
                        end
                    end
                end

                check("blit_redaction averages thin strokes into their block",
                    thin_blitted and thin_rows == 84 and averaged and block_uniform,
                    string.format("rows=%d background=%d stroke=%d uniform=%s",
                        thin_rows, background_luma, stroke_luma,
                        tostring(block_uniform)))

                for _, surface in ipairs({ thin_source, thin_destination,
                                           thin_scratch }) do
                    gdi32.SelectObject(surface.dc, surface.previous)
                    gdi32.DeleteDC(surface.dc)
                    gdi32.DeleteObject(surface.bitmap)
                end
            end

            user32.ReleaseDC(nil, screen)
        end
    else
        skip("redaction blit", "Windows only")
    end

    local clip_path_options = parse_options({ "--clip-path", "md" }, {})
    check("parse_options accepts --clip-path md",
        clip_path_options ~= nil and clip_path_options.clip_path == "md")

    local conflict_options, conflict_error = parse_options({ "--clip", "--clip-path" }, {})
    check("parse_options rejects --clip with --clip-path",
        conflict_options == nil
            and tostring(conflict_error):find("cannot combine", 1, true) ~= nil,
        tostring(conflict_error))

    local no_file_options, no_file_error = parse_options({ "--clip-path", "--no-file" }, {})
    check("parse_options rejects --clip-path with --no-file",
        no_file_options == nil
            and tostring(no_file_error):find("saved file", 1, true) ~= nil,
        tostring(no_file_error))

    local stdout_options = parse_options({ "--stdout" }, {})
    check("parse_options turns --stdout into a no-file capture",
        stdout_options ~= nil and stdout_options.stdout
            and stdout_options.write_file == false,
        "write_file not cleared")

    local stdout_out, stdout_out_error = parse_options(
        { "--stdout", "--out", "shot.png" }, {})
    check("parse_options rejects --stdout with --out",
        stdout_out == nil and tostring(stdout_out_error):find("--out", 1, true) ~= nil,
        tostring(stdout_out_error))

    local stdout_json, stdout_json_error = parse_options({ "--stdout", "--json" }, {})
    check("parse_options rejects --stdout with --json",
        stdout_json == nil and tostring(stdout_json_error):find("--json", 1, true) ~= nil,
        tostring(stdout_json_error))

    local stdout_path, stdout_path_error = parse_options({ "--stdout", "--clip-path" }, {})
    check("parse_options rejects --stdout with --clip-path",
        stdout_path == nil
            and tostring(stdout_path_error):find("no saved file", 1, true) ~= nil,
        tostring(stdout_path_error))

    -- Hotkey parsing and --hotkey options. The do-block keeps these locals
    -- out of run_tests' scope, which is close to Lua's 200-local limit.
    do
        local function has_text(message, expected)
            return tostring(message):find(expected, 1, true) ~= nil
        end

        local default_hotkey = hotkey_support.parse(hotkey_support.DEFAULT)
        check("default hotkey is Ctrl+Alt+A",
            default_hotkey ~= nil and default_hotkey.name == "Ctrl+Alt+A"
                and default_hotkey.virtual_key == 0x41
                and default_hotkey.modifiers == bit.bor(
                    hotkey_support.WIN32.MOD_CONTROL,
                    hotkey_support.WIN32.MOD_ALT),
            default_hotkey and default_hotkey.name)

        local mac_alias = hotkey_support.parse("Option+Control+a")
        check("hotkey accepts Mac names in any order and case",
            mac_alias ~= nil and mac_alias.name == "Ctrl+Alt+A",
            mac_alias and mac_alias.name)

        local spaced = hotkey_support.parse(" ctrl + shift + PrintScreen ")
        check("hotkey trims spaces and maps PrintScreen",
            spaced ~= nil and spaced.name == "Ctrl+Shift+PrintScreen"
                and spaced.virtual_key == 0x2C,
            spaced and spaced.name)

        local function_key = hotkey_support.parse("win+f24")
        check("hotkey maps F24 to VK 0x87",
            function_key ~= nil and function_key.virtual_key == 0x87)

        local bare_f13 = hotkey_support.parse("f13")
        local bare_print = hotkey_support.parse("printscreen")
        check("hotkey allows bare F13 and PrintScreen",
            bare_f13 ~= nil and bare_print ~= nil)

        local invalid_cases = {
            { text = "ctrl+foo", expected = 'unknown key "foo"' },
            { text = "ctrl+alt", expected = "no key after the modifiers" },
            { text = "a", expected = "a bare A would stop it typing" },
            { text = "f5", expected = "a bare F5 would stop it typing" },
            { text = "ctrl+a+b", expected = "more than one key (A and b)" },
            { text = "ctrl++a", expected = "empty key name" },
            { text = "ctrl+f25", expected = 'unknown key "f25"' },
        }
        for _, case in ipairs(invalid_cases) do
            local parsed, parse_error = hotkey_support.parse(case.text)
            check(string.format("hotkey rejects %q with a reason", case.text),
                parsed == nil and has_text(parse_error, case.expected),
                tostring(parse_error))
        end

        local list = hotkey_support.parse_list(
            "ctrl+alt+a,ctrl+shift+printscreen")
        check("hotkey list parses two combos in order",
            list ~= nil and #list == 2
                and list[2].name == "Ctrl+Shift+PrintScreen")

        local duplicate, duplicate_error =
            hotkey_support.parse_list("ctrl+alt+a,alt+ctrl+a")
        check("hotkey list rejects the same combo twice",
            duplicate == nil and has_text(duplicate_error, "listed twice"),
            tostring(duplicate_error))

        local empty, empty_error = hotkey_support.parse_list(" ")
        check("hotkey list rejects an empty string",
            empty == nil and has_text(empty_error, "empty"),
            tostring(empty_error))

        local trailing, trailing_error =
            hotkey_support.parse_list("ctrl+alt+a,")
        check("hotkey list rejects a trailing comma",
            trailing == nil and has_text(trailing_error, "empty key name"),
            tostring(trailing_error))

        check("Mac spelling of Ctrl+Alt+A is Control+Option+A",
            hotkey_support.format_mac_name("Ctrl+Alt+A") == "Control+Option+A")
        check("Mac spelling is omitted for Win and PrintScreen combos",
            hotkey_support.format_mac_name("Win+Shift+X") == nil
                and hotkey_support.format_mac_name("Ctrl+PrintScreen") == nil)

        local bad_config, bad_config_error =
            validate_config({ hotkey = "ctrl+nope" }, "config.lua")
        check("config rejects an invalid hotkey",
            bad_config == nil
                and has_text(bad_config_error, 'unknown key "nope"'),
            tostring(bad_config_error))

        if IS_WINDOWS then
            local defaulted = parse_options({ "--hotkey", "--clip" }, {})
            check("--hotkey without a combo uses Ctrl+Alt+A and keeps --clip",
                defaulted ~= nil and defaulted.hotkeys[1].name == "Ctrl+Alt+A"
                    and defaulted.clipboard and defaulted.target == "select")

            local configured = parse_options({ "--hotkey" }, { hotkey = "f13" })
            check("--hotkey without a combo uses the configured hotkey",
                configured ~= nil and configured.hotkeys[1].name == "F13")

            local explicit = parse_options({ "--hotkey", "win+shift+x" },
                { hotkey = "f13" })
            check("--hotkey COMBO overrides the configured hotkey",
                explicit ~= nil and explicit.hotkeys[1].name == "Win+Shift+X")

            local bad_combo, bad_combo_error =
                parse_options({ "--hotkey", "ctrl+foo" }, {})
            check("--hotkey reports an invalid combo",
                bad_combo == nil
                    and has_text(bad_combo_error, "--hotkey: invalid hotkey"),
                tostring(bad_combo_error))

            local with_region, with_region_error =
                parse_options({ "--region", "0,0,1,1", "--hotkey" }, {})
            check("--hotkey rejects --region",
                with_region == nil and has_text(with_region_error,
                    "cannot combine --hotkey with --region"),
                tostring(with_region_error))

            local with_stdout, with_stdout_error =
                parse_options({ "--hotkey", "--stdout" }, {})
            check("--hotkey rejects --stdout",
                with_stdout == nil and has_text(with_stdout_error,
                    "cannot combine --hotkey with --stdout"),
                tostring(with_stdout_error))
        else
            local off_windows, off_windows_error =
                parse_options({ "--hotkey" }, {})
            check("--hotkey explains it is Windows-only",
                off_windows == nil and has_text(off_windows_error, "Windows"),
                tostring(off_windows_error))
        end
    end

    -- Tray icon text, folder lookup, and glyph. Scoped like the hotkey tests.
    do
        local tray = hotkey_support.tray

        local title, text, is_error = tray.format_balloon({
            path = "C:\\shots\\shot-1.png",
            width = 353,
            height = 265,
            copied = true,
        })
        check("balloon names the saved file and what was copied",
            title == "fshot: saved shot-1.png"
                and text == "353x265 - copied to clipboard - click to open"
                and is_error == false,
            tostring(title) .. " | " .. tostring(text))

        title, text = tray.format_balloon({
            path = "C:/shots/shot-2.png",
            width = 10,
            height = 20,
            path_copied = true,
        })
        check("balloon reports a copied path",
            title == "fshot: saved shot-2.png"
                and text == "10x20 - path copied - click to open",
            tostring(text))

        title, text = tray.format_balloon({
            width = 10,
            height = 20,
            copied = true,
        })
        check("balloon reports a clipboard-only capture",
            title == "fshot: copied to clipboard" and text == "10x20")

        title, text, is_error = tray.format_balloon({
            error = "cannot create \"Q:\\x\": not found\n"
                .. "fshot: set a writable directory with --out",
        })
        check("error balloon keeps only the first line of the reason",
            title == "fshot: capture failed"
                and text == "cannot create \"Q:\\x\": not found"
                and is_error == true,
            tostring(text))

        title = tray.format_balloon({
            path = "C:/shots/a.png",
            error = "--exec \"x\" failed with status 3",
        })
        check("balloon says the image was saved when only --exec failed",
            title == "fshot: saved, but a step failed", tostring(title))

        check("cancelled captures show no balloon",
            tray.format_balloon({
                error = "selection cancelled",
                cancelled = true,
            }) == nil
                and tray.format_balloon(nil) == nil)

        check("cancel messages are recognized as cancellations",
            capture_delivery.CANCEL_MESSAGES["selection cancelled"]
                and capture_delivery.CANCEL_MESSAGES["edit cancelled"]
                and not capture_delivery.CANCEL_MESSAGES["Win32 error 5"])

        local tooltip = tray.format_tooltip({
            { name = "Ctrl+Alt+A" },
            { name = "F13" },
        })
        check("tooltip lists every hotkey",
            tooltip == "fshot - Ctrl+Alt+A or F13 to capture", tooltip)

        local folder_cases = {
            {
                options = { output_dir = "C:/shots" },
                expected = "C:/shots",
            },
            {
                options = { output = "D:\\out\\", output_dir = "C:/shots" },
                expected = "D:\\out",
            },
            {
                options = { output = "D:/out/a.png", output_dir = "C:/x" },
                expected = "D:/out",
            },
            {
                options = { output = "a.png", output_dir = "C:/x" },
                expected = ".",
            },
            {
                options = { output_dir = "C:/x" },
                last_path = "E:\\last\\shot.png",
                expected = "E:\\last",
            },
        }
        for index, case in ipairs(folder_cases) do
            local folder = tray.find_captures_folder(case.options,
                case.last_path)
            check(string.format("captures folder case %d is %s", index,
                case.expected), folder == case.expected, tostring(folder))
        end

        check("icon glyph: lens center, ring, body, and transparent corner",
            tray.find_icon_color(8, 9) == tray.LENS_CENTER_COLOR
                and tray.find_icon_color(8, 6) == tray.LENS_RING_COLOR
                and tray.find_icon_color(2, 6) == tray.BODY_COLOR
                and tray.find_icon_color(0.5, 0.5) == nil)

        local icon_pixels = ffi.new("uint8_t[?]", 32 * 32 * 4)
        tray.fill_icon_pixels(icon_pixels, 32)
        local corner_alpha = icon_pixels[3]
        local center_offset = (18 * 32 + 16) * 4
        check("icon pixels: transparent corner, opaque lens at 32 px",
            corner_alpha == 0 and icon_pixels[center_offset + 3] == 255)

        if IS_WINDOWS then
            local field = ffi.new("wchar_t[8]")
            tray.copy_wide(field, "abcdefghij", 8)
            check("copy_wide truncates and terminates a fixed field",
                field[6] == string.byte("g") and field[7] == 0)

            -- U+1F600 is a surrogate pair; cutting after its first half
            -- would leave an unpaired surrogate, so it is dropped.
            local emoji_field = ffi.new("wchar_t[4]")
            tray.copy_wide(emoji_field, "ab\240\159\152\128", 4)
            check("copy_wide never splits a surrogate pair",
                emoji_field[2] == 0, string.format("unit 2 = 0x%X",
                    tonumber(emoji_field[2])))

            local no_tray = parse_options({ "--hotkey", "--no-tray" }, {})
            check("--no-tray turns the tray off for --hotkey",
                no_tray ~= nil and no_tray.no_tray == true)

            local stray, stray_error = parse_options({ "--no-tray" }, {})
            check("--no-tray without --hotkey is a usage error",
                stray == nil and tostring(stray_error):find(
                    "only applies to --hotkey", 1, true) ~= nil,
                tostring(stray_error))
        end
    end

    local exec_options, exec_error = parse_options({ "--exec", "echo hi" }, {})
    check("parse_options accepts --exec with a saved file",
        exec_options ~= nil and exec_options.exec == "echo hi", exec_error)

    local exec_stdout, exec_stdout_error = parse_options(
        { "--stdout", "--exec", "echo hi" }, {})
    check("parse_options rejects --exec with --stdout",
        exec_stdout == nil
            and tostring(exec_stdout_error):find("FSHOT_FILE", 1, true) ~= nil,
        tostring(exec_stdout_error))

    local exec_missing, exec_missing_error = parse_options({ "--exec" }, {})
    check("parse_options requires a command for --exec",
        exec_missing == nil
            and tostring(exec_missing_error):find("shell command", 1, true) ~= nil,
        tostring(exec_missing_error))

    if IS_WINDOWS then
        local hook_log = join_path(os.getenv("TEMP") or ".", "fshot-exec-test.txt")
        os.remove(hook_log)
        local hook_ok, hook_status = run_exec_hook(
            string.format('echo %%FSHOT_FILE%%> "%s"', hook_log), "C:/hook target.png")

        local hook_log_file = io.open(hook_log, "rb")
        local hook_content = nil
        if hook_log_file then
            hook_content = hook_log_file:read("*a")
            hook_log_file:close()
            os.remove(hook_log)
        end

        check("run_exec_hook exposes FSHOT_FILE to the command",
            hook_ok and hook_content ~= nil
                and hook_content:find("hook target.png", 1, true) ~= nil,
            string.format("ok=%s status=%s content=%s", tostring(hook_ok),
                tostring(hook_status), tostring(hook_content)))

        local failing_ok, failing_status = run_exec_hook("exit 7", "C:/hook.png")
        check("run_exec_hook reports a failing command status",
            failing_ok == false and tonumber(failing_status) == 7,
            string.format("ok=%s status=%s", tostring(failing_ok),
                tostring(failing_status)))
    else
        skip("run_exec_hook", "Windows only")
    end

    if IS_WINDOWS then
        local active_options = parse_options({ "--active-window" }, {})
        check("parse_options maps --active-window to the active target",
            active_options ~= nil and active_options.target == "active")

        local edit_clip_options = parse_options({ "--edit", "--clip-path" }, {})
        check("--edit with --clip-path copies the path instead of the image",
            edit_clip_options ~= nil and edit_clip_options.clip_path == "plain"
                and edit_clip_options.clipboard == false)
    else
        skip("--active-window and --edit parsing", "Windows only")
    end

    check("paeth_predictor chooses the closest neighbor",
        paeth_predictor(10, 10, 10) == 10
            and paeth_predictor(100, 10, 10) == 100
            and paeth_predictor(10, 100, 10) == 100
            and paeth_predictor(10, 20, 15) == 15)

    local function decode_single_row(filter, encoded)
        local raw = ffi.new("uint8_t[?]", 1 + #encoded)
        raw[0] = filter
        for index = 1, #encoded do
            raw[index] = encoded[index]
        end

        local decoded, decode_error = decode_scanlines(raw, 2, 1)
        if not decoded then
            return nil, decode_error
        end

        local bytes = {}
        for _, pixel in ipairs(decoded) do
            table.insert(bytes, pixel.r)
            table.insert(bytes, pixel.g)
            table.insert(bytes, pixel.b)
        end
        return table.concat(bytes, ",")
    end

    local expected_row = "10,20,30,40,50,60"
    local sub_row, sub_row_error = decode_single_row(PNG_FILTER_SUB,
        { 10, 20, 30, 30, 30, 30 })
    check("decode_scanlines reverses the Sub filter", sub_row == expected_row, sub_row_error)

    local up_row, up_row_error = decode_single_row(PNG_FILTER_UP,
        { 10, 20, 30, 40, 50, 60 })
    check("decode_scanlines reverses the Up filter", up_row == expected_row, up_row_error)

    local average_row, average_row_error = decode_single_row(PNG_FILTER_AVERAGE,
        { 10, 20, 30, 35, 40, 45 })
    check("decode_scanlines reverses the Average filter",
        average_row == expected_row, average_row_error)

    local paeth_row, paeth_row_error = decode_single_row(PNG_FILTER_PAETH,
        { 10, 20, 30, 30, 30, 30 })
    check("decode_scanlines reverses the Paeth filter",
        paeth_row == expected_row, paeth_row_error)

    local test_width, test_height = 4, 3
    local source = ffi.new("uint8_t[?]", test_width * test_height * 4)
    local expected = {}
    for row = 0, test_height - 1 do
        for column = 0, test_width - 1 do
            local red = (column * 60 + 20) % 256
            local green = (row * 90 + 30) % 256
            local blue = (column * 20 + row * 40 + 50) % 256
            local offset = (row * test_width + column) * 4
            source[offset] = blue
            source[offset + 1] = green
            source[offset + 2] = red
            source[offset + 3] = 255
            table.insert(expected, { r = red, g = green, b = blue })
        end
    end

    local test_image = {
        width = test_width,
        height = test_height,
        pixels = source,
    }

    local stored_png, stored_size = encode_png(test_image, false)
    check("stored-deflate PNG encodes", stored_png ~= nil and stored_size > 60)
    if not stored_png then
        print(string.format("\nSelf-test summary: %d passed, %d failed, %d skipped.",
            passed, failed, skipped))
        return 1
    end

    local inspected, inspect_error = inspect_png(stored_png, stored_size)
    check("PNG parses", inspected ~= nil, inspect_error)

    if inspected then
        check("IHDR dimensions and color type",
            inspected.width == test_width and inspected.height == test_height
                and inspected.depth == 8 and inspected.color_type == 2,
            string.format("width=%s height=%s depth=%s color=%s",
                tostring(inspected.width), tostring(inspected.height),
                tostring(inspected.depth), tostring(inspected.color_type)))

        local chunk_types = {}
        local all_crcs_ok = true
        for _, chunk in ipairs(inspected.chunks) do
            table.insert(chunk_types, chunk.type)
            if not chunk.crc_ok then
                all_crcs_ok = false
            end
        end
        check("PNG chunk CRCs are valid", all_crcs_ok)
        check("PNG chunk order is IHDR, IDAT, IEND",
            table.concat(chunk_types, ",") == "IHDR,IDAT,IEND",
            table.concat(chunk_types, ","))

        local raw, raw_error = inflate_stored(inspected.idat, inspected.idat_size,
            test_height * (1 + test_width * 3))
        check("stored IDAT inflates with a valid adler32", raw ~= nil, raw_error)

        if raw then
            local adaptive_raw = build_scanlines(test_width, test_height, source, "auto")
            local adaptive_filters = 0
            for row = 0, test_height - 1 do
                if adaptive_raw[row * (1 + test_width * 3)] ~= PNG_FILTER_NONE then
                    adaptive_filters = adaptive_filters + 1
                end
            end

            local adaptive_decoded, adaptive_error = decode_scanlines(adaptive_raw,
                test_width, test_height)
            local adaptive_matches = adaptive_decoded ~= nil
            if adaptive_decoded then
                for index = 1, #expected do
                    local actual = adaptive_decoded[index]
                    local wanted = expected[index]
                    if actual.r ~= wanted.r or actual.g ~= wanted.g
                        or actual.b ~= wanted.b then
                        adaptive_matches = false
                        break
                    end
                end
            end

            check("PNG auto filters round-trip to the source pixels",
                adaptive_filters > 0 and adaptive_matches,
                adaptive_error or string.format("%d of %d rows filtered",
                    adaptive_filters, test_height))

            local decoded, decode_error = decode_scanlines(raw, test_width, test_height)
            local matches = decoded ~= nil
            if decoded then
                for index = 1, #expected do
                    local actual = decoded[index]
                    local wanted = expected[index]
                    if actual.r ~= wanted.r or actual.g ~= wanted.g
                        or actual.b ~= wanted.b then
                        matches = false
                        break
                    end
                end
            end
            check("decoded pixels match the source image", matches, decode_error)
        end

        if zlib then
            local compressed_png, compressed_size = encode_png(test_image, true)
            local compressed_info, compressed_error = inspect_png(compressed_png or ffi.new("uint8_t[1]"),
                compressed_size or 0)
            check("zlib-compressed PNG encodes and parses",
                compressed_info ~= nil and compressed_info.idat_size < inspected.idat_size,
                compressed_error)

            if compressed_info then
                local compressed_raw, compressed_raw_error = inflate_with_zlib(
                    compressed_info.idat, compressed_info.idat_size,
                    test_height * (1 + test_width * 3))
                check("zlib IDAT decompresses to the expected size",
                    compressed_raw ~= nil, compressed_raw_error)
            end

            -- The filter chooser measures slices, so both outcomes have to
            -- decode back to the source: flat UI picks unfiltered, gradients
            -- usually pick the adaptive stream.
            local function round_trip(fill)
                local width = 64
                local height = 48
                -- Source images are 32-bit BGRA, like a Windows DIB.
                local sample = {
                    width = width,
                    height = height,
                    pixels = ffi.new("uint8_t[?]", width * height * 4),
                }
                for index = 0, width * height - 1 do
                    local r, g, b = fill(index)
                    local offset = index * 4
                    sample.pixels[offset] = b
                    sample.pixels[offset + 1] = g
                    sample.pixels[offset + 2] = r
                    sample.pixels[offset + 3] = 255
                end

                local png, size = encode_png(sample, true)
                local info, info_error = inspect_png(png or ffi.new("uint8_t[1]"), size or 0)
                if not info then
                    return false, info_error
                end

                local raw_pixels, raw_error = inflate_with_zlib(info.idat, info.idat_size,
                    height * (1 + width * 3))
                if not raw_pixels then
                    return false, raw_error
                end

                local decoded, decode_error = decode_scanlines(raw_pixels, width, height)
                if not decoded then
                    return false, decode_error
                end

                for index = 1, #decoded do
                    local r, g, b = fill(index - 1)
                    local actual = decoded[index]
                    if actual.r ~= r or actual.g ~= g or actual.b ~= b then
                        return false, string.format("pixel %d is %d,%d,%d expected %d,%d,%d",
                            index - 1, actual.r, actual.g, actual.b, r, g, b)
                    end
                end
                return true
            end

            check("flat image round-trips through the filter chooser",
                round_trip(function()
                    return 40, 44, 52
                end))
            check("gradient image round-trips through the filter chooser",
                round_trip(function(index)
                    local x = index % 64
                    local y = math.floor(index / 64)
                    return (x * 4) % 256, (y * 4) % 256, (x + y) % 256
                end))
        else
            skip("zlib-compressed PNG", "no zlib library found; stored blocks used instead")
        end
    end

    local temporary_path = os.tmpname()
    local write_ok, write_error = write_binary_file(temporary_path, stored_png, stored_size)
    if write_ok then
        local handle = io.open(temporary_path, "rb")
        local content = handle and handle:read("*a") or ""
        if handle then
            handle:close()
        end
        os.remove(temporary_path)
        check("PNG writes to disk and reads back byte-for-byte",
            #content == stored_size and content:sub(1, 8) == PNG_SIGNATURE)
    else
        check("PNG writes to disk and reads back byte-for-byte", false, write_error)
    end

    local image, capture_error = capture_region(0, 0, 16, 16)
    if image then
        check("live capture returns 16x16 pixels",
            image.width == 16 and image.height == 16)
        local live_png, live_size = encode_png(image, false)
        check("live capture encodes to PNG", live_png ~= nil and live_size > 60)
    else
        skip("live screen capture", tostring(capture_error))
    end

    print(string.format("\nSelf-test summary: %d passed, %d failed, %d skipped.",
        passed, failed, skipped))
    if failed > 0 then
        return 1
    end
    return 0
end

--------------------------------------------------------------------------------
-- Entry Point
--------------------------------------------------------------------------------

local function main(arguments)
    -- Help, self-tests, and window listing must stay usable while the user is
    -- fixing a broken config, so they do not load it at all.
    local config = {}
    if not arguments_skip_config(arguments) then
        local config_error
        config, config_error = load_config()
        if not config then
            io.stderr:write("fshot: " .. config_error .. "\n")
            return 1
        end
    end

    local options, option_error = parse_options(arguments, config)
    if not options then
        io.stderr:write("fshot: " .. option_error .. "\n")
        io.stderr:write("Try 'fshot --help' for usage.\n")
        return 2
    end

    if options.help then
        print(USAGE)
        return 0
    end

    if options.test then
        return run_tests()
    end

    -- With --stdout the PNG owns stdout, so human-readable summaries move to
    -- stderr instead of corrupting the stream.
    local function report(message)
        if options.stdout then
            io.stderr:write(message .. "\n")
        else
            print(message)
        end
    end

    platform_prepare()

    if options.list_windows then
        local windows, list_error = platform_list_windows()
        if not windows then
            io.stderr:write("fshot: " .. list_error .. "\n")
            return 1
        end
        if #windows == 0 then
            print("No visible top-level windows found.")
            return 0
        end

        print(string.format("%-13s %-24s %-11s %s", "WINDOW", "PROCESS", "SIZE", "TITLE"))
        print(string.format("%-13s %-24s %-11s %s", "------", "-------", "----", "-----"))
        for _, window in ipairs(windows) do
            print(string.format("%-13s %-24s %4dx%-6d %s",
                window.id, window.process or "?", window.width, window.height, window.title))
        end
        return 0
    end

    if options.hotkeys then
        return hotkey_support.run_loop(options, report)
    end

    return capture_delivery.capture_and_deliver(options, report)
end

local exit_code = main({ ... })
os.exit(exit_code)
