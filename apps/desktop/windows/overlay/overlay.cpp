// apps/desktop/windows/overlay/overlay.cpp
//
// LocalRoll's screen pen: a transparent layer over every screen. What is
// drawn shows on the real screen (so a screen recording simply records
// it), and in "operate" mode the mouse passes straight through to the
// apps underneath while the marks stay. One page of marks per window: the
// marks of a window show only while that window is in use.
//
// LocalRoll drives it through stdin / stdout, one command per line (UTF-8):
//   own <hwnd>            LocalRoll's window (never a page; its own UI)
//   page <hwnd>           start on this window's page
//   mode draw|operate     draw on the layer / let the mouse through
//   tool <name>           pen marker line arrow arrow2 rect ellipse bubble
//                         text check cross number select eraser
//   fill 0|1|2            rectangles, ovals, bubbles: hollow / see-through /
//                         solid (the chosen mark too)
//   bubble 0..4           the next bubble: square round cloud oval thought
//   labels <names…>       the right-click panel's names (tab-separated)
//   color <AARRGGBB>      level 0|1|2
//   undo  redo  clear  delete  newpage  prevpage  nextpage
//   board none|white|black  highlight 0|1  fade 0|1  autoreturn 0|1
//   pendraw 0|1           a pen (stylus) draws even in operate mode
//   pages screen|window   one layer for the whole screen (default), or
//                         one per program window (dialogs of the same
//                         program share it; back to it: its marks return)
//   togglekey <vk>        this key switches draw / operate (0: none);
//                         the key is not passed on to the app in front
//   text <x> <y> <words>  put words at x, y (screen pixels)
//   retext <id> <words>   new words for text mark <id>
//   border <x> <y> <w> <h> | border off   red frame around an area
//   visible 0|1           quit
//   probe <x> <y>         answers "pixel AARRGGBB" (a self-check)
// It answers:
//   ready <x> <y> <w> <h>                   the screens it covers
//   state <mode> <undo> <redo> <selected> <sheet> <sheets>
//   text <x> <y>                            the text tool was clicked there
//   textedit <id> <x> <y> <words>           change the words of this text
//   quick <what> [<value>]                  chosen on the right-click panel
//   quick bucket                            the paint bucket came on
//   quick noteall 0|1                       numbers' words: always shown or not
//   bar face <group> <id>                   a tool group shows another tool now
//   bar fix|unfix <id>                      a common slot kept / no longer kept
// Commands (beta.192): barstamp <id>, noteall 0|1, layer 0|1 (the marks'
// window shown / hidden; nothing else changes), faces <id>\t… (the groups'
// tools); "slots": an id starting with "!" is a kept slot.
// Marks ("mark {json}") carry "note": what a number says.
// Closing stdin ends it too.

#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <d2d1.h>
#include <dwrite.h>
#include <dwrite_3.h>
#include <wincrypt.h>
#include <wincodec.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <iostream>
#include <map>
#include <set>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#ifndef WDA_EXCLUDEFROMCAPTURE
#define WDA_EXCLUDEFROMCAPTURE 0x00000011
#endif

namespace {

template <class T>
struct Com {
  T* p = nullptr;
  Com() = default;
  Com(const Com&) = delete;
  Com& operator=(const Com&) = delete;
  Com(Com&& o) noexcept : p(o.p) { o.p = nullptr; }
  Com& operator=(Com&& o) noexcept {
    if (this != &o) {
      reset();
      p = o.p;
      o.p = nullptr;
    }
    return *this;
  }
  ~Com() { reset(); }
  void reset() {
    if (p) p->Release();
    p = nullptr;
  }
  T** put() {
    reset();
    return &p;
  }
  T* operator->() const { return p; }
  explicit operator bool() const { return p != nullptr; }
};

constexpr UINT kCmd = WM_APP + 1;
constexpr UINT kQuit = WM_APP + 2;
constexpr UINT kHung = WM_APP + 3;   // lParam: the window not answering
constexpr UINT kAlive = WM_APP + 4;  // it answers again
constexpr UINT_PTR kTimerTick = 1;
constexpr UINT_PTR kTimerCursor = 2;
constexpr float kPi = 3.14159265358979f;

enum Tool { kPen, kMarker, kLine, kArrow, kRect, kEllipse, kText, kCheck, kCross, kNumber, kSelect, kEraser, kStamp, kCandle, kArrow2, kBubble,
            kSquare, kCircle, kTriangle, kDiamond, kStar, kToolCount };
// beta.199: square and circle draw boxes / ovals kept even; triangle,
// diamond and star are shapes of their own (filled like boxes).

const wchar_t* const kToolNames[] = {L"pen",    L"marker", L"line",   L"arrow",  L"rect",  L"ellipse", L"text",   L"check",
                                     L"cross",  L"number", L"select", L"eraser", L"stamp", L"candle",  L"arrow2", L"bubble",
                                     L"square", L"circle", L"triangle", L"diamond", L"star"};

// Bubbles: square, round, cloud, oval, thought (as packages/ink Bubbles).
constexpr int kBubbleCloud = 2, kBubbleOval = 3, kBubbleThought = 4;

// A stamp's picture (premultiplied BGRA), made into a bitmap when drawn.
struct StampPic {
  std::vector<BYTE> px;
  UINT w = 0, h = 0;
  float aspect = 1;
  int no = 0;  // which "stamp" command it came with (reports name it)
  // Which render target its bitmap belongs to (a serial number, never an
  // address: a new target can get an old one's address).
  unsigned long long gen = 0;
  ID2D1Bitmap* bmp = nullptr;
  ~StampPic() {
    if (bmp) bmp->Release();
  }
};

struct Mark {
  int id = 0;
  std::shared_ptr<StampPic> pic;  // a stamp: its picture; pts: two corners of its box
  UINT32 argb2 = 0xFFE53935;       // a candle: falling colour; pts: open, close, high, low
  bool noTurn = false;             // candles and candle stamps stay upright
  int tool = kPen;
  UINT32 argb = 0xFFFF3B30;
  float width = 6;   // line width (pixels)
  float size = 36;   // text / stamp size (pixels)
  std::vector<D2D1_POINT_2F> pts;
  std::wstring text;
  int number = 0;
  float dx = 0, dy = 0, scale = 1, rot = 0;  // rot in degrees
  ULONGLONG doneAt = 0;
  bool fades = false;
  int fill = 0;    // rectangles, ovals, bubbles: 0 hollow, 1 see-through, 2 solid
  int bubble = 0;  // a bubble's look; pts: two corners of its box, then the tail's tip
  std::wstring note;  // a number: what it says (a small label beside it)
  bool noteShown = false;  // its words kept showing (a click on it: on / off)
  UINT32 textArgb = 0;     // a bubble's words (beta.196): 0 = as its edge (solid: black / white)
};

struct Sheet {
  std::vector<Mark> marks;
  std::vector<std::vector<Mark>> undo, redo;
};

struct Page {
  std::vector<Sheet> sheets = std::vector<Sheet>(1);
  int cur = 0;
  // A window's page: where the window was (its marks move with it), and
  // whether it is minimised (its marks hidden).
  RECT at{};
  bool known = false;
  bool hidden = false;
  Sheet& sheet() { return sheets[cur]; }
};

// ---------------------------------------------------------------- state

HINSTANCE g_inst;
HWND g_msg = nullptr, g_layer = nullptr, g_spot = nullptr, g_frame = nullptr;
HWND g_own = nullptr;
RECT g_virt{};  // all screens, pixels
std::map<HWND, Page> g_pages;
HWND g_page = nullptr;
bool g_draw = false, g_pass = false, g_visible = true;
int g_tool = kPen, g_level = 1, g_nextId = 1;
int g_beforeDelete = kSelect;  // the tool in use before the delete tool
// The tool [t] taken (the one before the delete tool remembered).
void takeTool(int t) {
  if (t == kEraser && g_tool != kEraser) g_beforeDelete = g_tool;
  g_tool = t;
}
// A selected number being typed: when the last digit came, and on which.
ULONGLONG g_typedAt = 0;
int g_typedOn = 0;
UINT32 g_color = 0xFFFF3B30;
UINT32 g_wordArgb = 0;  // the next bubble's words (0: as its edge)
int g_fill = 0, g_bubble = 1;
UINT32 g_up = 0xFF16A34A, g_down = 0xFFE53935;
int g_candleKind = 0;  // 0 normal, 1 long upper, 2 long lower, 3 bald, 4 doji
bool g_stampNoTurn = false;
std::shared_ptr<StampPic> g_stamp;
bool g_fade = false, g_autoReturn = false, g_penDraw = true, g_highlight = false;
int g_board = 0;  // 0 none, 1 white, 2 black
RECT g_boardRect{};
int g_selected = 0;

// Render targets' serial numbers (see StampPic::gen).
unsigned long long g_rtSerial = 0, g_mainGen = 0, g_qGen = 0, g_barGen = 0, g_drawGen = 0;

// The fill rule (标注操作规则表): a fill picked goes to the chosen shape,
// else to the one just drawn (with this tool), else the paint bucket
// comes on: a click on a box, oval or bubble fills it; Esc, a click on
// nothing or another tool ends it.
int g_lastMade = 0, g_lastMadeTool = -1;
bool g_bucket = false;
int g_bucketTool = -1;
bool bucketOn() {
  if (g_bucket && g_bucketTool != g_tool) g_bucket = false;
  return g_bucket;
}
void sayDeleted();

// Numbers' words: hidden, shown while the pointer is on the number; a
// click on it keeps them showing (again: hidden); "always" shows them all.
// Recordings: only those kept showing (or all, "always").
bool g_noteAll = false;
int g_hoverNote = 0;
int g_pinCand = 0, g_pinFire = 0;
POINT g_pinFrom{};
ULONGLONG g_pinAt = 0;
// Typing in place (see there): the mark whose words change, and whether
// they are a number's words.
int g_typeFor = 0;
bool g_typeNote = false;
// One box only: a number's label is not drawn while its words are typed.
bool noteVisible(const Mark& m) {
  if (g_typeNote && m.id == g_typeFor) return false;
  return !m.note.empty() && (m.noteShown || g_noteAll || m.id == g_hoverNote);
}

// The right-click panel (see "right-click panel" below).
HWND g_quick = nullptr;
std::vector<std::wstring> g_labels;
void closeQuick();
void openQuick(D2D1_POINT_2F at);
void command(const std::string& line);
// 全部清除: asked first (beta.198).
bool askClear();
DWORD pidOf(HWND w);

// The toolbar (see "the toolbar") and typing in place.
HWND g_bar = nullptr;
HWND g_typeHost = nullptr, g_typeEdit = nullptr;
void startTyping(POINT at, int markId, const std::wstring& words);
void finishTyping(bool keep);

// What a drag does.
enum Drag { kNone, kDrawing, kErasing, kMoving, kScaling, kRotating, kTail };
Drag g_drag = kNone;
Mark g_draft;
bool g_hasDraft = false;
D2D1_POINT_2F g_from{};
Mark g_start;
int g_made = 0;
ULONGLONG g_lastDown = 0;
POINT g_lastAt{};
bool g_penDown = false;

// Drawing.
Com<ID2D1Factory> g_d2d;
Com<IDWriteFactory> g_dw;
Com<ID2D1DCRenderTarget> g_rt;
HDC g_dc = nullptr;
HBITMAP g_dib = nullptr;
UINT32* g_bits = nullptr;
HGDIOBJ g_oldBmp = nullptr;
HHOOK g_hook = nullptr, g_keys = nullptr;
int g_toggleKey = VK_F8;
ULONGLONG g_lastEsc = 0;  // Esc twice quickly: end the pen
bool g_keyHeld = false;
ULONGLONG g_lastWheel = 0;
HWINEVENTHOOK g_fgHook = nullptr;

Page& page() { return g_pages[g_page]; }
Sheet& sheet() { return page().sheet(); }

void emit(const std::string& line) {
  std::fputs(line.c_str(), stdout);
  std::fputc('\n', stdout);
  std::fflush(stdout);
  // Whatever changed shows on the toolbar.
  if (g_bar) InvalidateRect(g_bar, nullptr, FALSE);
}

// A line for LocalRoll's diagnostics log (stderr goes there as "[pen]").
void logLine(const std::string& line) {
  std::fputs(line.c_str(), stderr);
  std::fputc('\n', stderr);
  std::fflush(stderr);
}

// "page 0x1234 (title)" for the log.
std::string pageName(HWND w);

// ---------------------------------------------------------------- reports
// While a recording keeps the marks apart from the picture ("report 1"),
// every change of what is shown is written out: "mark <json>" when a mark
// appears or changes, "gone <id>" when it goes, "board <0|1|2> l t r b".
bool g_report = false, g_reportDirty = false;
int g_reportTick = 0, g_stampNo = 0, g_lastBoard = 0;
RECT g_lastBoardRect{};
std::map<int, std::string> g_reported;

std::string utf8(const std::wstring& w) {
  if (w.empty()) return {};
  const int n = WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
  std::string out(static_cast<size_t>(std::max(n, 0)), '\0');
  if (n > 0) WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), out.data(), n, nullptr, nullptr);
  return out;
}

std::string jsonText(const std::string& in) {
  std::string out;
  for (const unsigned char c : in) {
    if (c == '"' || c == '\\') {
      out += '\\';
      out += static_cast<char>(c);
    } else if (c < 0x20) {
      char b[8];
      std::snprintf(b, sizeof b, "\\u%04x", c);
      out += b;
    } else {
      out += static_cast<char>(c);
    }
  }
  return out;
}

std::string num(float v, int digits = 1) {
  char b[40];
  std::snprintf(b, sizeof b, "%.*f", digits, static_cast<double>(v));
  return b;
}

std::string markJson(const Mark& m, long long pg) {
  std::string j = "{\"id\":" + std::to_string(m.id) + ",\"t\":\"" + utf8(kToolNames[m.tool]) + "\",\"c\":" +
                  std::to_string(m.argb) + ",\"c2\":" + std::to_string(m.argb2) + ",\"w\":" + num(m.width) +
                  ",\"s\":" + num(m.size) + ",\"p\":[";
  for (size_t i = 0; i < m.pts.size(); ++i) {
    if (i) j += ',';
    j += num(m.pts[i].x) + "," + num(m.pts[i].y);
  }
  j += "],\"n\":" + std::to_string(m.number) + ",\"dx\":" + num(m.dx) + ",\"dy\":" + num(m.dy) + ",\"k\":" + num(m.scale, 3) +
       ",\"r\":" + num(m.rot, 2) + ",\"fade\":" + (m.fades ? "1" : "0") + ",\"up\":" + (m.noTurn ? "1" : "0") +
       ",\"pic\":" + std::to_string(m.pic ? m.pic->no : 0) + ",\"pg\":" + std::to_string(pg) + ",\"f\":" + std::to_string(m.fill) +
       ",\"b\":" + std::to_string(m.bubble);
  if (!m.text.empty()) j += ",\"text\":\"" + jsonText(utf8(m.text)) + "\"";
  if (!m.note.empty()) j += ",\"note\":\"" + jsonText(utf8(m.note)) + "\"";
  if (!m.note.empty() && (m.noteShown || g_noteAll)) j += ",\"ns\":1";
  if (m.textArgb) j += ",\"tc\":" + std::to_string(m.textArgb);
  return j + "}";
}

// What is shown now, against what was last written out.
void reportDiff() {
  g_reportDirty = false;
  std::map<int, std::string> now;
  const long long pg = static_cast<long long>(reinterpret_cast<INT_PTR>(g_page));
  if (g_visible) {
    Page& pa = g_pages[g_page];
    if (!pa.hidden) {
      for (const auto& m : pa.sheet().marks) now[m.id] = markJson(m, pg);
    }
    if (g_hasDraft) now[g_draft.id] = markJson(g_draft, pg);
  }
  for (const auto& [id, j] : now) {
    const auto it = g_reported.find(id);
    if (it == g_reported.end() || it->second != j) emit("mark " + j);
  }
  for (const auto& [id, j] : g_reported) {
    if (!now.count(id)) emit("gone " + std::to_string(id));
  }
  g_reported.swap(now);
  const int b = g_visible ? g_board : 0;
  if (b != g_lastBoard || (b && !EqualRect(&g_boardRect, &g_lastBoardRect))) {
    emit("board " + std::to_string(b) + " " + std::to_string(g_boardRect.left) + " " + std::to_string(g_boardRect.top) + " " +
         std::to_string(g_boardRect.right) + " " + std::to_string(g_boardRect.bottom));
    g_lastBoard = b;
    g_lastBoardRect = g_boardRect;
  }
}

int nextNumber() {
  std::set<int> used;
  for (const auto& m : sheet().marks) {
    if (m.tool == kNumber) used.insert(m.number);
  }
  int n = 1;
  while (used.count(n)) ++n;
  return n;
}

bool hasNumbers() {
  for (const auto& m : sheet().marks) {
    if (m.tool == kNumber) return true;
  }
  return false;
}

void emitState() {
  Page& p = page();
  Sheet& s = p.sheet();
  char b[200];
  const Mark* sm = nullptr;
  for (const auto& m : s.marks) {
    if (m.id == g_selected) sm = &m;
  }
  // …then: the chosen mark is a bubble, and its words' own colour (0: none).
  std::snprintf(b, sizeof b, "state %s %d %d %d %d %d %d %d %08X", g_draw ? "draw" : "operate", s.undo.empty() ? 0 : 1,
                s.redo.empty() ? 0 : 1, g_selected != 0 ? 1 : 0, p.cur + 1, static_cast<int>(p.sheets.size()), hasNumbers() ? 1 : 0,
                sm && sm->tool == kBubble ? 1 : 0, static_cast<unsigned>(sm && sm->tool == kBubble ? sm->textArgb : g_wordArgb));
  emit(b);
}

float dpiScaleAt(POINT pt) {
  using Fn = HRESULT(WINAPI*)(HMONITOR, int, UINT*, UINT*);
  static Fn fn = reinterpret_cast<Fn>(reinterpret_cast<void*>(GetProcAddress(LoadLibraryW(L"shcore.dll"), "GetDpiForMonitor")));
  UINT x = 96, y = 96;
  if (fn) fn(MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST), 0, &x, &y);
  return x / 96.0f;
}

D2D1_COLOR_F colorOf(UINT32 argb, float alpha = 1) {
  return D2D1::ColorF(((argb >> 16) & 0xFF) / 255.0f, ((argb >> 8) & 0xFF) / 255.0f, (argb & 0xFF) / 255.0f,
                      ((argb >> 24) & 0xFF) / 255.0f * alpha);
}

// ---------------------------------------------------------------- geometry

Com<IDWriteTextLayout> textLayout(const Mark& m) {
  Com<IDWriteTextFormat> fmt;
  Com<IDWriteTextLayout> lay;
  g_dw->CreateTextFormat(L"Segoe UI", nullptr, DWRITE_FONT_WEIGHT_SEMI_BOLD, DWRITE_FONT_STYLE_NORMAL,
                         DWRITE_FONT_STRETCH_NORMAL, m.size, L"", fmt.put());
  if (fmt) g_dw->CreateTextLayout(m.text.c_str(), static_cast<UINT32>(m.text.size()), fmt.p, 4000, 4000, lay.put());
  return lay;
}

// A number's words: a small label to its right (mark coordinates, before
// its move / turn / scale). Empty: none.
Com<IDWriteTextLayout> noteLayout(const Mark& m) {
  Com<IDWriteTextFormat> fmt;
  Com<IDWriteTextLayout> lay;
  if (m.tool != kNumber || m.note.empty()) return lay;
  g_dw->CreateTextFormat(L"Segoe UI", nullptr, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL,
                         std::max(12.0f, m.size * 0.38f), L"", fmt.put());
  if (fmt) g_dw->CreateTextLayout(m.note.c_str(), static_cast<UINT32>(m.note.size()), fmt.p, std::max(160.0f, m.size * 8), 4000, lay.put());
  return lay;
}

D2D1_RECT_F noteBox(const Mark& m, IDWriteTextLayout* lay) {
  if (!lay || m.pts.empty()) return D2D1::RectF();
  DWRITE_TEXT_METRICS tm{};
  lay->GetMetrics(&tm);
  const auto p = m.pts[0];
  const float r = m.size * 0.45f, pad = std::max(4.0f, m.size * 0.12f);
  const float w = tm.widthIncludingTrailingWhitespace + 2 * pad, h = tm.height + 2 * pad;
  const float l = p.x + r + pad;
  return D2D1::RectF(l, p.y - h / 2, l + w, p.y + h / 2);
}

// A bubble's box (its two corners).
D2D1_RECT_F bodyOf(const Mark& m) {
  if (m.pts.size() < 2) return D2D1::RectF();
  const auto a = m.pts[0], b = m.pts[1];
  return D2D1::RectF(std::min(a.x, b.x), std::min(a.y, b.y), std::max(a.x, b.x), std::max(a.y, b.y));
}

// Where a bubble's tail starts: its box's edge on the way to the tip.
D2D1_POINT_2F bubbleEdge(D2D1_RECT_F r, int kind, D2D1_POINT_2F tip) {
  const float cx = (r.left + r.right) / 2, cy = (r.top + r.bottom) / 2;
  const float vx = tip.x - cx, vy = tip.y - cy;
  const float hw = std::max((r.right - r.left) / 2, 0.5f), hh = std::max((r.bottom - r.top) / 2, 0.5f);
  if (std::fabs(vx) < 1e-4f && std::fabs(vy) < 1e-4f) return D2D1::Point2F(cx, cy);
  float k;
  if (kind == 0 || kind == 1) {
    const float sx = std::fabs(vx) < 1e-4f ? 1e9f : hw / std::fabs(vx), sy = std::fabs(vy) < 1e-4f ? 1e9f : hh / std::fabs(vy);
    k = std::min(sx, sy);
  } else {
    k = 1.0f / std::sqrt((vx / hw) * (vx / hw) + (vy / hh) * (vy / hh));
  }
  k = std::min(k, 1.0f);
  return D2D1::Point2F(cx + vx * k, cy + vy * k);
}

bool tailShows(D2D1_RECT_F r, int kind, D2D1_POINT_2F tip) {
  const float cx = (r.left + r.right) / 2, cy = (r.top + r.bottom) / 2;
  const auto e = bubbleEdge(r, kind, tip);
  const float dt = std::sqrt((tip.x - cx) * (tip.x - cx) + (tip.y - cy) * (tip.y - cy));
  const float de = std::sqrt((e.x - cx) * (e.x - cx) + (e.y - cy) * (e.y - cy));
  return dt > de + 2;
}

// The mark's own box (before moving / turning / scaling).
D2D1_RECT_F rawBox(const Mark& m) {
  if (m.pts.empty()) return D2D1::RectF();
  const auto p0 = m.pts[0];
  if (m.tool == kBubble && m.pts.size() >= 2) {
    auto r = bodyOf(m);
    const float mm = std::min(r.right - r.left, r.bottom - r.top);
    if (m.pts.size() >= 3) {
      r.left = std::min(r.left, m.pts[2].x);
      r.top = std::min(r.top, m.pts[2].y);
      r.right = std::max(r.right, m.pts[2].x);
      r.bottom = std::max(r.bottom, m.pts[2].y);
    }
    const float pad = m.width / 2 + (m.bubble == kBubbleCloud ? mm * 0.1f : 0) + 2;
    return D2D1::RectF(r.left - pad, r.top - pad, r.right + pad, r.bottom + pad);
  }
  if (m.tool == kText) {
    auto lay = textLayout(m);
    DWRITE_TEXT_METRICS tm{};
    if (lay) lay->GetMetrics(&tm);
    return D2D1::RectF(p0.x, p0.y, p0.x + std::max(tm.widthIncludingTrailingWhitespace, m.size * 0.5f),
                       p0.y + std::max(tm.height, m.size));
  }
  if (m.tool == kCheck || m.tool == kCross || m.tool == kNumber) {
    const float h = m.size * 0.5f;
    return D2D1::RectF(p0.x - h, p0.y - h, p0.x + h, p0.y + h);
  }
  if (m.tool == kStamp && m.pts.size() >= 2) {
    const auto z = m.pts[1];
    return D2D1::RectF(std::min(p0.x, z.x), std::min(p0.y, z.y), std::max(p0.x, z.x), std::max(p0.y, z.y));
  }
  if (m.tool == kCandle && m.pts.size() >= 4) {
    const float h = std::max(2.0f, m.size / 2);
    return D2D1::RectF(p0.x - h, m.pts[2].y, p0.x + h, m.pts[3].y);
  }
  float l = p0.x, t = p0.y, r = p0.x, b = p0.y;
  for (const auto& p : m.pts) {
    l = std::min(l, p.x);
    t = std::min(t, p.y);
    r = std::max(r, p.x);
    b = std::max(b, p.y);
  }
  const float pad = (m.tool == kArrow || m.tool == kArrow2) ? std::max(12.0f, m.width * 4) : m.width / 2;
  return D2D1::RectF(l - pad, t - pad, r + pad, b + pad);
}

// What a mark turns and grows around: its box's middle (a bubble: its
// body's, so dragging the tail does not shift it).
D2D1_POINT_2F pivotOf(const Mark& m) {
  const auto b = (m.tool == kBubble && m.pts.size() >= 2) ? bodyOf(m) : rawBox(m);
  return D2D1::Point2F((b.left + b.right) / 2, (b.top + b.bottom) / 2);
}

D2D1::Matrix3x2F transformOf(const Mark& m) {
  const D2D1_POINT_2F c = pivotOf(m);
  return D2D1::Matrix3x2F::Scale(m.scale, m.scale, c) * D2D1::Matrix3x2F::Rotation(m.rot, c) *
         D2D1::Matrix3x2F::Translation(m.dx, m.dy);
}

D2D1_POINT_2F centerOf(const Mark& m) { return transformOf(m).TransformPoint(pivotOf(m)); }

Com<ID2D1Geometry> asGeometry(ID2D1Geometry* g) {
  Com<ID2D1Geometry> out;
  if (g) {
    g->AddRef();
    out.p = g;
  }
  return out;
}

// A bubble's outline: box and tail as one shape (thought bubbles: the box,
// and their little circles in [dots]).
Com<ID2D1Geometry> bubbleGeometry(const Mark& m, std::vector<D2D1_ELLIPSE>* dots) {
  Com<ID2D1Geometry> box;
  if (m.pts.size() < 2) return box;
  const auto r = bodyOf(m);
  const float w = r.right - r.left, h = r.bottom - r.top, mm = std::min(w, h);
  const float cx = (r.left + r.right) / 2, cy = (r.top + r.bottom) / 2, hw = w / 2, hh = h / 2;
  if (m.bubble == 1) {
    Com<ID2D1RoundedRectangleGeometry> g;
    g_d2d->CreateRoundedRectangleGeometry(D2D1::RoundedRect(r, mm * 0.22f, mm * 0.22f), g.put());
    box = asGeometry(g.p);
  } else if (m.bubble == kBubbleCloud) {
    Com<ID2D1PathGeometry> g;
    g_d2d->CreatePathGeometry(g.put());
    if (g) {
      Com<ID2D1GeometrySink> sink;
      g->Open(sink.put());
      const float per = kPi * (hw + hh);
      const int n = std::clamp(static_cast<int>(std::round(per / std::max(mm * 0.32f, 1.0f))), 8, 28);
      sink->BeginFigure(D2D1::Point2F(cx + hw, cy), D2D1_FIGURE_BEGIN_FILLED);
      for (int k = 1; k <= n; ++k) {
        const float a = 2 * kPi * k / n, am = 2 * kPi * (k - 0.5f) / n;
        sink->AddQuadraticBezier(D2D1::QuadraticBezierSegment(D2D1::Point2F(cx + hw * 1.18f * std::cos(am), cy + hh * 1.18f * std::sin(am)),
                                                              D2D1::Point2F(cx + hw * std::cos(a), cy + hh * std::sin(a))));
      }
      sink->EndFigure(D2D1_FIGURE_END_CLOSED);
      sink->Close();
      box = asGeometry(g.p);
    }
  } else if (m.bubble == kBubbleOval || m.bubble == kBubbleThought) {
    Com<ID2D1EllipseGeometry> g;
    g_d2d->CreateEllipseGeometry(D2D1::Ellipse(D2D1::Point2F(cx, cy), hw, hh), g.put());
    box = asGeometry(g.p);
  } else {
    Com<ID2D1RectangleGeometry> g;
    g_d2d->CreateRectangleGeometry(r, g.put());
    box = asGeometry(g.p);
  }
  if (!box || m.pts.size() < 3 || !tailShows(r, m.bubble, m.pts[2])) return box;
  const auto tip = m.pts[2];
  const auto e = bubbleEdge(r, m.bubble, tip);
  if (m.bubble == kBubbleThought) {
    if (dots) {
      const float f[] = {0.3f, 0.65f, 1.0f}, k[] = {0.10f, 0.065f, 0.04f};
      for (int i = 0; i < 3; ++i) {
        const float rad = std::max(mm * k[i], 2.0f);
        dots->push_back(D2D1::Ellipse(D2D1::Point2F(e.x + (tip.x - e.x) * f[i], e.y + (tip.y - e.y) * f[i]), rad, rad));
      }
    }
    return box;
  }
  const float vx = tip.x - cx, vy = tip.y - cy, len = std::max(1e-3f, std::sqrt(vx * vx + vy * vy));
  const float ux = vx / len, uy = vy / len, nx = -uy, ny = ux;
  const float bw = std::max(mm * 0.14f, 3.0f);
  const float bx = e.x - ux * bw * 1.2f, by = e.y - uy * bw * 1.2f;
  Com<ID2D1PathGeometry> tail;
  g_d2d->CreatePathGeometry(tail.put());
  if (!tail) return box;
  {
    Com<ID2D1GeometrySink> sink;
    tail->Open(sink.put());
    sink->BeginFigure(D2D1::Point2F(bx + nx * bw, by + ny * bw), D2D1_FIGURE_BEGIN_FILLED);
    sink->AddLine(tip);
    sink->AddLine(D2D1::Point2F(bx - nx * bw, by - ny * bw));
    sink->EndFigure(D2D1_FIGURE_END_CLOSED);
    sink->Close();
  }
  Com<ID2D1PathGeometry> both;
  g_d2d->CreatePathGeometry(both.put());
  if (!both) return box;
  Com<ID2D1GeometrySink> sink;
  both->Open(sink.put());
  box->CombineWithGeometry(tail.p, D2D1_COMBINE_MODE_UNION, nullptr, sink.p);
  sink->Close();
  return asGeometry(both.p);
}

// Where a bubble's words go, and how big (as much as fits).
D2D1_RECT_F bubbleTextArea(const Mark& m) {
  const auto r = bodyOf(m);
  const float w = r.right - r.left, h = r.bottom - r.top;
  if (m.bubble == 0 || m.bubble == 1) {
    const float d = std::min(w, h) * 0.12f;
    return D2D1::RectF(r.left + d, r.top + d, r.right - d, r.bottom - d);
  }
  const float cx = (r.left + r.right) / 2, cy = (r.top + r.bottom) / 2;
  return D2D1::RectF(cx - w * 0.34f, cy - h * 0.31f, cx + w * 0.34f, cy + h * 0.31f);
}

Com<IDWriteTextLayout> bubbleText(const Mark& m, D2D1_RECT_F area) {
  Com<IDWriteTextLayout> lay;
  if (m.text.empty()) return lay;
  const float aw = std::max(area.right - area.left, 1.0f), ah = std::max(area.bottom - area.top, 1.0f);
  int lines = 1;
  for (auto c : m.text) {
    if (c == L'\n') ++lines;
  }
  float fs = std::max(ah / (lines * 1.3f), 8.0f);
  auto make = [&](float size, float width) {
    Com<IDWriteTextFormat> fmt;
    Com<IDWriteTextLayout> l;
    g_dw->CreateTextFormat(L"Segoe UI", nullptr, DWRITE_FONT_WEIGHT_SEMI_BOLD, DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, size,
                           L"", fmt.put());
    if (!fmt) return l;
    fmt->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_CENTER);
    fmt->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
    g_dw->CreateTextLayout(m.text.c_str(), static_cast<UINT32>(m.text.size()), fmt.p, width, ah, l.put());
    return l;
  };
  {
    auto probe = make(fs, 100000);
    DWRITE_TEXT_METRICS tm{};
    if (probe && SUCCEEDED(probe->GetMetrics(&tm)) && tm.widthIncludingTrailingWhitespace > aw) {
      fs = std::max(fs * aw / tm.widthIncludingTrailingWhitespace, 8.0f);
    }
  }
  return make(fs, aw);
}

// Black or white on a solid bubble, whichever shows; else its colour.
UINT32 bubbleTextColor(const Mark& m) {
  if (m.textArgb) return m.textArgb;  // chosen on its own
  if (m.fill != 2) return m.argb;
  const float r = ((m.argb >> 16) & 0xFF) / 255.0f, g = ((m.argb >> 8) & 0xFF) / 255.0f, b = (m.argb & 0xFF) / 255.0f;
  return 0.2126f * r + 0.7152f * g + 0.0722f * b > 0.6f ? 0xFF111111 : 0xFFFFFFFF;
}

float dist2(D2D1_POINT_2F a, D2D1_POINT_2F b) { return (a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y); }

// Triangle, diamond, star: their corners in the box a–z.
bool polyShape(int t) { return t == kTriangle || t == kDiamond || t == kStar; }
std::vector<D2D1_POINT_2F> polyOf(int t, D2D1_POINT_2F a, D2D1_POINT_2F z) {
  const float l = std::min(a.x, z.x), r = std::max(a.x, z.x), tp = std::min(a.y, z.y), b = std::max(a.y, z.y);
  const float cx = (l + r) / 2, cy = (tp + b) / 2;
  std::vector<D2D1_POINT_2F> v;
  if (t == kTriangle) {
    v = {D2D1::Point2F(cx, tp), D2D1::Point2F(r, b), D2D1::Point2F(l, b)};
  } else if (t == kDiamond) {
    v = {D2D1::Point2F(cx, tp), D2D1::Point2F(r, cy), D2D1::Point2F(cx, b), D2D1::Point2F(l, cy)};
  } else if (t == kStar) {
    const float rx = (r - l) / 2, ry = (b - tp) / 2;
    for (int i = 0; i < 10; ++i) {
      const float ang = -kPi / 2 + i * kPi / 5, k = i % 2 ? 0.42f : 1.0f;
      v.push_back(D2D1::Point2F(cx + rx * k * std::cos(ang), cy + ry * k * std::sin(ang)));
    }
  }
  return v;
}

bool insidePoly(const std::vector<D2D1_POINT_2F>& v, D2D1_POINT_2F q) {
  bool in = false;
  for (size_t i = 0, j = v.size() - 1; i < v.size(); j = i++) {
    if (((v[i].y > q.y) != (v[j].y > q.y)) && q.x < (v[j].x - v[i].x) * (q.y - v[i].y) / (v[j].y - v[i].y) + v[i].x) in = !in;
  }
  return in;
}

// The outline to stroke for lines and shapes (null for text / stamps).
Com<ID2D1Geometry> outline(const Mark& m) {
  Com<ID2D1Geometry> g;
  if (m.pts.empty()) return g;
  const auto a = m.pts.front(), z = m.pts.back();
  switch (m.tool) {
    case kRect: {
      Com<ID2D1RectangleGeometry> r;
      g_d2d->CreateRectangleGeometry(D2D1::RectF(std::min(a.x, z.x), std::min(a.y, z.y), std::max(a.x, z.x), std::max(a.y, z.y)),
                                     r.put());
      if (r) r->QueryInterface(__uuidof(ID2D1Geometry), reinterpret_cast<void**>(g.put()));
      return g;
    }
    case kEllipse: {
      Com<ID2D1EllipseGeometry> e;
      g_d2d->CreateEllipseGeometry(
          D2D1::Ellipse(D2D1::Point2F((a.x + z.x) / 2, (a.y + z.y) / 2), std::fabs(z.x - a.x) / 2, std::fabs(z.y - a.y) / 2), e.put());
      if (e) e->QueryInterface(__uuidof(ID2D1Geometry), reinterpret_cast<void**>(g.put()));
      return g;
    }
    case kBubble:
      return bubbleGeometry(m, nullptr);
    case kTriangle:
    case kDiamond:
    case kStar: {
      const auto v = polyOf(m.tool, a, z);
      Com<ID2D1PathGeometry> path;
      g_d2d->CreatePathGeometry(path.put());
      if (!path || v.empty()) return g;
      Com<ID2D1GeometrySink> sink;
      path->Open(sink.put());
      if (!sink) return g;
      sink->BeginFigure(v[0], D2D1_FIGURE_BEGIN_FILLED);
      for (size_t i = 1; i < v.size(); ++i) sink->AddLine(v[i]);
      sink->EndFigure(D2D1_FIGURE_END_CLOSED);
      sink->Close();
      path->QueryInterface(__uuidof(ID2D1Geometry), reinterpret_cast<void**>(g.put()));
      return g;
    }
    case kPen:
    case kMarker:
    case kLine:
    case kArrow:
    case kArrow2:
    case kCheck:
    case kCross: {
      Com<ID2D1PathGeometry> path;
      g_d2d->CreatePathGeometry(path.put());
      if (!path) return g;
      Com<ID2D1GeometrySink> sink;
      path->Open(sink.put());
      auto line = [&](std::initializer_list<D2D1_POINT_2F> ps) {
        auto it = ps.begin();
        sink->BeginFigure(*it, D2D1_FIGURE_BEGIN_HOLLOW);
        for (++it; it != ps.end(); ++it) sink->AddLine(*it);
        sink->EndFigure(D2D1_FIGURE_END_OPEN);
      };
      if (m.tool == kCheck) {
        const float s = m.size;
        line({D2D1::Point2F(a.x - s * 0.35f, a.y), D2D1::Point2F(a.x - s * 0.1f, a.y + s * 0.28f),
              D2D1::Point2F(a.x + s * 0.4f, a.y - s * 0.32f)});
      } else if (m.tool == kCross) {
        const float s = m.size * 0.32f;
        line({D2D1::Point2F(a.x - s, a.y - s), D2D1::Point2F(a.x + s, a.y + s)});
        line({D2D1::Point2F(a.x + s, a.y - s), D2D1::Point2F(a.x - s, a.y + s)});
      } else if (m.tool == kLine || m.tool == kArrow || m.tool == kArrow2) {
        line({a, z});
        if ((m.tool == kArrow || m.tool == kArrow2) && dist2(a, z) > 0.25f) {
          const float len = std::max(12.0f, m.width * 4);
          auto head = [&](D2D1_POINT_2F from, D2D1_POINT_2F to) {
            const float ang = std::atan2(to.y - from.y, to.x - from.x);
            for (float s : {1.0f, -1.0f}) {
              const float t = ang + kPi + s * 0.5f;
              line({to, D2D1::Point2F(to.x + len * std::cos(t), to.y + len * std::sin(t))});
            }
          };
          head(a, z);
          if (m.tool == kArrow2) head(z, a);
        }
      } else {
        sink->BeginFigure(a, D2D1_FIGURE_BEGIN_HOLLOW);
        if (m.pts.size() == 1) {
          sink->AddLine(D2D1::Point2F(a.x + 0.01f, a.y + 0.01f));
        } else {
          for (size_t i = 1; i < m.pts.size(); ++i) sink->AddLine(m.pts[i]);
        }
        sink->EndFigure(D2D1_FIGURE_END_OPEN);
      }
      sink->Close();
      path->QueryInterface(__uuidof(ID2D1Geometry), reinterpret_cast<void**>(g.put()));
      return g;
    }
    default:
      return g;
  }
}

Com<ID2D1StrokeStyle> roundStroke() {
  Com<ID2D1StrokeStyle> st;
  g_d2d->CreateStrokeStyle(D2D1::StrokeStyleProperties(D2D1_CAP_STYLE_ROUND, D2D1_CAP_STYLE_ROUND, D2D1_CAP_STYLE_ROUND,
                                                       D2D1_LINE_JOIN_ROUND),
                           nullptr, 0, st.put());
  return st;
}

float lineWidth(const Mark& m) { return m.tool == kMarker ? m.width * 4 : (m.tool == kCheck || m.tool == kCross) ? m.size * 0.12f : m.width; }

float dist(D2D1_POINT_2F a, D2D1_POINT_2F b) { return std::sqrt((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)); }

// The lines a mark is made of (its own coordinates), for touching it.
std::vector<std::vector<D2D1_POINT_2F>> linesOf(const Mark& m) {
  std::vector<std::vector<D2D1_POINT_2F>> out;
  if (m.pts.empty()) return out;
  const auto a = m.pts.front(), z = m.pts.back();
  switch (m.tool) {
    case kRect:
      out.push_back({a, D2D1::Point2F(z.x, a.y), z, D2D1::Point2F(a.x, z.y), a});
      break;
    case kTriangle:
    case kDiamond:
    case kStar: {
      auto v = polyOf(m.tool, a, z);
      if (!v.empty()) v.push_back(v[0]);
      out.push_back(v);
      break;
    }
    case kEllipse: {
      std::vector<D2D1_POINT_2F> e;
      const float cx = (a.x + z.x) / 2, cy = (a.y + z.y) / 2, rx = std::fabs(z.x - a.x) / 2, ry = std::fabs(z.y - a.y) / 2;
      for (int i = 0; i <= 48; ++i) {
        const float t = i * 2 * kPi / 48;
        e.push_back(D2D1::Point2F(cx + rx * std::cos(t), cy + ry * std::sin(t)));
      }
      out.push_back(e);
      break;
    }
    case kLine:
    case kArrow:
    case kArrow2:
      out.push_back({a, z});
      break;
    case kCheck: {
      const float s = m.size;
      out.push_back({D2D1::Point2F(a.x - s * 0.35f, a.y), D2D1::Point2F(a.x - s * 0.1f, a.y + s * 0.28f),
                     D2D1::Point2F(a.x + s * 0.4f, a.y - s * 0.32f)});
      break;
    }
    case kCross: {
      const float s = m.size * 0.32f;
      out.push_back({D2D1::Point2F(a.x - s, a.y - s), D2D1::Point2F(a.x + s, a.y + s)});
      out.push_back({D2D1::Point2F(a.x + s, a.y - s), D2D1::Point2F(a.x - s, a.y + s)});
      break;
    }
    default:
      out.push_back(m.pts);
  }
  return out;
}

float segDist(D2D1_POINT_2F p, D2D1_POINT_2F a, D2D1_POINT_2F b) {
  const float vx = b.x - a.x, vy = b.y - a.y, len2 = vx * vx + vy * vy;
  float t = len2 > 0 ? ((p.x - a.x) * vx + (p.y - a.y) * vy) / len2 : 0;
  t = std::clamp(t, 0.0f, 1.0f);
  const float x = a.x + t * vx - p.x, y = a.y + t * vy - p.y;
  return std::sqrt(x * x + y * y);
}

// Whether [p] (screen pixels) touches mark [m].
bool hits(const Mark& m, D2D1_POINT_2F p, float slop) {
  auto inv = transformOf(m);
  if (!inv.Invert()) return false;
  const auto q = inv.TransformPoint(p);
  slop /= std::max(0.1f, m.scale);
  if (m.tool == kText || m.tool == kNumber || m.tool == kStamp || m.tool == kCandle || m.tool == kBubble) {
    const auto b = rawBox(m);
    if (q.x >= b.left - slop && q.x <= b.right + slop && q.y >= b.top - slop && q.y <= b.bottom + slop) return true;
    if (m.tool == kNumber && noteVisible(m)) {
      auto lay = noteLayout(m);
      const auto n = noteBox(m, lay.p);
      return q.x >= n.left && q.x <= n.right && q.y >= n.top && q.y <= n.bottom;
    }
    return false;
  }
  // Filled rectangles and ovals: anywhere inside.
  if ((m.tool == kRect || m.tool == kEllipse) && m.fill != 0 && m.pts.size() >= 2) {
    const auto a = m.pts.front(), z = m.pts.back();
    const float l = std::min(a.x, z.x), r = std::max(a.x, z.x), t = std::min(a.y, z.y), b = std::max(a.y, z.y);
    if (m.tool == kRect && q.x >= l && q.x <= r && q.y >= t && q.y <= b) return true;
    if (m.tool == kEllipse && r - l > 0 && b - t > 0) {
      const float dx = (q.x - (l + r) / 2) / ((r - l) / 2), dy = (q.y - (t + b) / 2) / ((b - t) / 2);
      if (dx * dx + dy * dy <= 1) return true;
    }
  }
  if (polyShape(m.tool) && m.fill != 0 && m.pts.size() >= 2 && insidePoly(polyOf(m.tool, m.pts.front(), m.pts.back()), q)) return true;
  const float reach = lineWidth(m) / 2 + slop;
  for (const auto& line : linesOf(m)) {
    if (line.size() == 1 && dist(q, line[0]) <= reach) return true;
    for (size_t i = 1; i < line.size(); ++i) {
      if (segDist(q, line[i - 1], line[i]) <= reach) return true;
    }
  }
  return false;
}

// Inside a mark's box (a selected mark is dragged from anywhere in it).
bool insideBox(const Mark& m, D2D1_POINT_2F p) {
  auto inv = transformOf(m);
  if (!inv.Invert()) return false;
  const auto q = inv.TransformPoint(p);
  const auto b = rawBox(m);
  return q.x >= b.left && q.x <= b.right && q.y >= b.top && q.y <= b.bottom;
}

Mark* findMark(int id) {
  for (auto& m : sheet().marks) {
    if (m.id == id) return &m;
  }
  return nullptr;
}

Mark* topAt(D2D1_POINT_2F p) {
  auto& ms = sheet().marks;
  for (auto it = ms.rbegin(); it != ms.rend(); ++it) {
    if (hits(*it, p, 8)) return &*it;
  }
  return nullptr;
}

// The four corners and the turning knob of a selected mark (screen pixels).
void handles(const Mark& m, D2D1_POINT_2F corners[4], D2D1_POINT_2F& knob) {
  const auto b = rawBox(m);
  const auto t = transformOf(m);
  corners[0] = t.TransformPoint(D2D1::Point2F(b.left, b.top));
  corners[1] = t.TransformPoint(D2D1::Point2F(b.right, b.top));
  corners[2] = t.TransformPoint(D2D1::Point2F(b.right, b.bottom));
  corners[3] = t.TransformPoint(D2D1::Point2F(b.left, b.bottom));
  const D2D1_POINT_2F top = D2D1::Point2F((corners[0].x + corners[1].x) / 2, (corners[0].y + corners[1].y) / 2);
  const auto c = centerOf(m);
  const float dx = top.x - c.x, dy = top.y - c.y, len = std::max(1.0f, std::sqrt(dx * dx + dy * dy));
  knob = D2D1::Point2F(top.x + dx / len * 26, top.y + dy / len * 26);
}


// ---------------------------------------------------------------- painting

float fadeAlpha(const Mark& m, ULONGLONG now) {
  if (!m.fades || m.doneAt == 0) return 1;
  const ULONGLONG age = now - m.doneAt;
  if (age < 3000) return 1;
  return std::max(0.0f, 1.0f - static_cast<float>(age - 3000) / 500.0f);
}

// A candle's high / low a little beyond its body.
void autoWicks(Mark& m, int kind) {
  if (m.pts.size() < 2) return;
  const auto o = m.pts[0];
  const float c = m.pts[1].y;
  if (kind == 4) {
    // Doji: open = close; the drag is how long the wicks are.
    const float reach = std::max(std::fabs(c - o.y), 12.0f);
    m.pts = {o, o, D2D1::Point2F(o.x, o.y - reach), D2D1::Point2F(o.x, o.y + reach)};
    return;
  }
  const float top = std::min(o.y, c), bot = std::max(o.y, c), body = bot - top;
  const float shortT = std::max(body * 0.25f, 8.0f), longT = std::max(body * 2, 40.0f), tiny = std::max(body * 0.1f, 4.0f);
  const float up = kind == 1 ? longT : kind == 2 ? tiny : kind == 3 ? 0 : shortT;
  const float down = kind == 2 ? longT : kind == 1 ? tiny : kind == 3 ? 0 : shortT;
  m.pts = {o, D2D1::Point2F(o.x, c), D2D1::Point2F(o.x, top - up), D2D1::Point2F(o.x, bot + down)};
}

// "stamp <aspect> <base64 PNG>": the picture of the stamp to place next.
std::shared_ptr<StampPic> decodeStamp(const std::string& b64, float aspect) {
  DWORD n = 0;
  if (!CryptStringToBinaryA(b64.c_str(), static_cast<DWORD>(b64.size()), CRYPT_STRING_BASE64, nullptr, &n, nullptr, nullptr) || !n) return nullptr;
  std::vector<BYTE> png(n);
  if (!CryptStringToBinaryA(b64.c_str(), static_cast<DWORD>(b64.size()), CRYPT_STRING_BASE64, png.data(), &n, nullptr, nullptr)) return nullptr;
  Com<IWICImagingFactory> wic;
  if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, __uuidof(IWICImagingFactory), reinterpret_cast<void**>(wic.put())))) return nullptr;
  Com<IWICStream> st;
  Com<IWICBitmapDecoder> dec;
  Com<IWICBitmapFrameDecode> fr;
  Com<IWICFormatConverter> conv;
  if (FAILED(wic->CreateStream(st.put())) || FAILED(st->InitializeFromMemory(png.data(), n)) ||
      FAILED(wic->CreateDecoderFromStream(st.p, nullptr, WICDecodeMetadataCacheOnLoad, dec.put())) || FAILED(dec->GetFrame(0, fr.put())) ||
      FAILED(wic->CreateFormatConverter(conv.put())) ||
      FAILED(conv->Initialize(fr.p, GUID_WICPixelFormat32bppPBGRA, WICBitmapDitherTypeNone, nullptr, 0, WICBitmapPaletteTypeCustom))) {
    return nullptr;
  }
  auto pic = std::make_shared<StampPic>();
  conv->GetSize(&pic->w, &pic->h);
  pic->px.resize(static_cast<size_t>(pic->w) * pic->h * 4);
  if (FAILED(conv->CopyPixels(nullptr, pic->w * 4, static_cast<UINT>(pic->px.size()), pic->px.data()))) return nullptr;
  pic->aspect = aspect > 0 ? aspect : static_cast<float>(pic->w) / std::max(1u, pic->h);
  return pic;
}

void present(const RECT* dirty) {
  POINT src{0, 0}, dst{g_virt.left, g_virt.top};
  SIZE size{g_virt.right - g_virt.left, g_virt.bottom - g_virt.top};
  BLENDFUNCTION bf{AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
  UPDATELAYEREDWINDOWINFO info{};
  info.cbSize = sizeof info;
  info.hdcSrc = g_dc;
  info.pptDst = &dst;
  info.psize = &size;
  info.pptSrc = &src;
  info.pblend = &bf;
  info.dwFlags = ULW_ALPHA;
  info.prcDirty = dirty;
  // Only the changed part when it can; else the whole layer.
  if (!dirty || !UpdateLayeredWindowIndirect(g_layer, &info)) {
    UpdateLayeredWindow(g_layer, nullptr, &dst, &size, g_dc, &src, 0, &bf, ULW_ALPHA);
  }
}

// Paints [dirty] (layer pixels; null: everything) and shows it.
void render(const RECT* dirty = nullptr) {
  if (!g_rt) return;
  const LONG w = g_virt.right - g_virt.left, h = g_virt.bottom - g_virt.top;
  RECT all{0, 0, w, h};
  RECT d = dirty ? *dirty : all;
  IntersectRect(&d, &d, &all);
  if (IsRectEmpty(&d)) return;
  RECT bind{0, 0, w, h};
  g_rt->BindDC(g_dc, &bind);
  g_rt->BeginDraw();
  g_rt->SetTransform(D2D1::Matrix3x2F::Identity());
  g_rt->PushAxisAlignedClip(D2D1::RectF(static_cast<float>(d.left), static_cast<float>(d.top), static_cast<float>(d.right),
                                        static_cast<float>(d.bottom)),
                            D2D1_ANTIALIAS_MODE_ALIASED);
  // Drawing: almost invisible everywhere, so every click lands here.
  g_rt->Clear(D2D1::ColorF(0, 0, 0, g_draw && !g_pass ? 1.0f / 255 : 0));
  // Everything is drawn in layer pixels: the layer starts at the screens' corner.
  const auto shift = D2D1::Matrix3x2F::Translation(static_cast<float>(-g_virt.left), static_cast<float>(-g_virt.top));
  if (g_board && g_visible) {
    Com<ID2D1SolidColorBrush> bb;
    g_rt->CreateSolidColorBrush(g_board == 1 ? D2D1::ColorF(0xFAFAF7) : D2D1::ColorF(0x1E2A24), bb.put());
    if (bb) {
      g_rt->SetTransform(shift);
      g_rt->FillRectangle(D2D1::RectF(static_cast<float>(g_boardRect.left), static_cast<float>(g_boardRect.top),
                                      static_cast<float>(g_boardRect.right), static_cast<float>(g_boardRect.bottom)),
                          bb.p);
    }
  }
  if (g_visible) {
    auto round = roundStroke();
    const ULONGLONG now = GetTickCount64();
    // Each mark with its own move / turn / scale, then into layer pixels.
    auto paintAll = [&](const Mark& m, float alpha) {
      g_rt->SetTransform(transformOf(m) * shift);
      Com<ID2D1SolidColorBrush> br;
      const float a = alpha * (m.tool == kMarker ? 0.38f : 1.0f);
      g_rt->CreateSolidColorBrush(colorOf(m.argb, a), br.put());
      if (!br) return;
      if (m.tool == kText) {
        auto lay = textLayout(m);
        if (lay) g_rt->DrawTextLayout(m.pts[0], lay.p, br.p);
      } else if (m.tool == kNumber) {
        const auto p = m.pts[0];
        const float r = m.size * 0.45f;
        g_rt->FillEllipse(D2D1::Ellipse(p, r, r), br.p);
        Com<ID2D1SolidColorBrush> white;
        g_rt->CreateSolidColorBrush(D2D1::ColorF(1, 1, 1, alpha), white.put());
        Com<IDWriteTextFormat> fmt;
        g_dw->CreateTextFormat(L"Segoe UI", nullptr, DWRITE_FONT_WEIGHT_BOLD, DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL,
                               m.size * 0.5f, L"", fmt.put());
        if (fmt && white) {
          fmt->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_CENTER);
          fmt->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
          const std::wstring n = std::to_wstring(m.number);
          g_rt->DrawText(n.c_str(), static_cast<UINT32>(n.size()), fmt.p, D2D1::RectF(p.x - r, p.y - r, p.x + r, p.y + r), white.p);
        }
        // Words in it: a small white dot on its edge; the words themselves
        // in a white label beside it, edged in its colour (when shown).
        if (!m.note.empty()) {
          Com<ID2D1SolidColorBrush> dotBr;
          g_rt->CreateSolidColorBrush(D2D1::ColorF(1, 1, 1, alpha), dotBr.put());
          const float dr = std::max(3.0f, r * 0.22f);
          const auto dc = D2D1::Point2F(p.x + r * 0.72f, p.y - r * 0.72f);
          if (dotBr) g_rt->FillEllipse(D2D1::Ellipse(dc, dr, dr), dotBr.p);
          g_rt->DrawEllipse(D2D1::Ellipse(dc, dr, dr), br.p, std::max(1.2f, dr * 0.45f));
        }
        if (auto lay = noteVisible(m) ? noteLayout(m) : Com<IDWriteTextLayout>()) {
          const auto nb = noteBox(m, lay.p);
          const float pad = std::max(4.0f, m.size * 0.12f), rr = std::min(8.0f, (nb.bottom - nb.top) / 2);
          Com<ID2D1SolidColorBrush> paper, words;
          g_rt->CreateSolidColorBrush(D2D1::ColorF(1, 1, 1, 0.96f * alpha), paper.put());
          g_rt->CreateSolidColorBrush(D2D1::ColorF(0x1F2937, alpha), words.put());
          if (paper && words) {
            g_rt->FillRoundedRectangle(D2D1::RoundedRect(nb, rr, rr), paper.p);
            g_rt->DrawRoundedRectangle(D2D1::RoundedRect(nb, rr, rr), br.p, std::max(1.5f, m.size * 0.04f));
            g_rt->DrawTextLayout(D2D1::Point2F(nb.left + pad, nb.top + pad), lay.p, words.p);
          }
        }
      } else if (m.tool == kStamp) {
        StampPic* pic = m.pic.get();
        if (pic && !pic->px.empty()) {
          if (pic->gen != g_mainGen || !pic->bmp) {
            if (pic->bmp) pic->bmp->Release();
            pic->bmp = nullptr;
            g_rt->CreateBitmap(D2D1::SizeU(pic->w, pic->h), pic->px.data(), pic->w * 4,
                               D2D1::BitmapProperties(D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED)), &pic->bmp);
            pic->gen = g_mainGen;
          }
          if (pic->bmp) {
            const auto b = rawBox(m);
            const float bw = b.right - b.left, bh = b.bottom - b.top;
            const float w = std::min(bw, bh * pic->aspect), h = w / pic->aspect;
            const float cx = (b.left + b.right) / 2, cy = (b.top + b.bottom) / 2;
            g_rt->DrawBitmap(pic->bmp, D2D1::RectF(cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2), alpha, D2D1_BITMAP_INTERPOLATION_MODE_LINEAR);
          }
        }
      } else if (m.tool == kCandle) {
        if (m.pts.size() >= 4) {
          const bool up = m.pts[1].y <= m.pts[0].y;
          Com<ID2D1SolidColorBrush> cb;
          g_rt->CreateSolidColorBrush(colorOf(up ? m.argb : m.argb2, alpha), cb.put());
          if (cb) {
            const float x = m.pts[0].x, w = std::max(4.0f, m.size);
            g_rt->DrawLine(m.pts[2], m.pts[3], cb.p, std::max(1.2f, w * 0.12f));
            const float top = std::min(m.pts[0].y, m.pts[1].y), bot = std::max(std::max(m.pts[0].y, m.pts[1].y), top + 1.5f);
            g_rt->FillRectangle(D2D1::RectF(x - w / 2, top, x + w / 2, bot), cb.p);
          }
        }
      } else if (m.tool == kBubble) {
        std::vector<D2D1_ELLIPSE> dots;
        auto g = bubbleGeometry(m, &dots);
        if (g) {
          if (m.fill) {
            Com<ID2D1SolidColorBrush> fb;
            g_rt->CreateSolidColorBrush(colorOf(m.argb, alpha * (m.fill == 1 ? 0.3f : 1.0f)), fb.put());
            if (fb) {
              g_rt->FillGeometry(g.p, fb.p);
              for (const auto& d : dots) g_rt->FillEllipse(d, fb.p);
            }
          }
          g_rt->DrawGeometry(g.p, br.p, lineWidth(m), round.p);
          for (const auto& d : dots) g_rt->DrawEllipse(d, br.p, lineWidth(m));
        }
        const auto area = bubbleTextArea(m);
        auto lay = bubbleText(m, area);
        Com<ID2D1SolidColorBrush> tb;
        g_rt->CreateSolidColorBrush(colorOf(bubbleTextColor(m), alpha), tb.put());
        if (lay && tb) g_rt->DrawTextLayout(D2D1::Point2F(area.left, area.top), lay.p, tb.p);
      } else {
        auto g = outline(m);
        if (g) {
          if ((m.tool == kRect || m.tool == kEllipse || polyShape(m.tool)) && m.fill) {
            Com<ID2D1SolidColorBrush> fb;
            g_rt->CreateSolidColorBrush(colorOf(m.argb, alpha * (m.fill == 1 ? 0.3f : 1.0f)), fb.put());
            if (fb) g_rt->FillGeometry(g.p, fb.p);
          }
          g_rt->DrawGeometry(g.p, br.p, lineWidth(m), round.p);
        }
      }
    };
    if (!page().hidden) {
      for (const auto& m : sheet().marks) paintAll(m, fadeAlpha(m, now));
    }
    if (g_hasDraft) paintAll(g_draft, 1);
    g_rt->SetTransform(shift);
    if (const Mark* s = findMark(g_selected)) {
      // Handles in screen pixels, shifted.
      D2D1_POINT_2F c[4], knob;
      handles(*s, c, knob);
      Com<ID2D1SolidColorBrush> br, fill;
      g_rt->CreateSolidColorBrush(D2D1::ColorF(0x2F8CFF), br.put());
      g_rt->CreateSolidColorBrush(D2D1::ColorF(1, 1, 1, 1), fill.put());
      Com<ID2D1StrokeStyle> dash;
      g_d2d->CreateStrokeStyle(D2D1::StrokeStyleProperties(D2D1_CAP_STYLE_FLAT, D2D1_CAP_STYLE_FLAT, D2D1_CAP_STYLE_FLAT,
                                                           D2D1_LINE_JOIN_MITER, 10, D2D1_DASH_STYLE_DASH),
                               nullptr, 0, dash.put());
      if (br && fill) {
        for (int i = 0; i < 4; ++i) g_rt->DrawLine(c[i], c[(i + 1) % 4], br.p, 1.5f, dash.p);
        const D2D1_POINT_2F top = D2D1::Point2F((c[0].x + c[1].x) / 2, (c[0].y + c[1].y) / 2);
        if (!s->noTurn) g_rt->DrawLine(top, knob, br.p, 1.5f);
        for (auto p : c) {
          const auto r = D2D1::RectF(p.x - 5, p.y - 5, p.x + 5, p.y + 5);
          g_rt->FillRectangle(r, fill.p);
          g_rt->DrawRectangle(r, br.p, 1.5f);
        }
        if (!s->noTurn) {
          g_rt->FillEllipse(D2D1::Ellipse(knob, 6, 6), fill.p);
          g_rt->DrawEllipse(D2D1::Ellipse(knob, 6, 6), br.p, 1.5f);
        }
        // A bubble: its tail's tip can be dragged.
        if (s->tool == kBubble && s->pts.size() >= 3) {
          const auto t = transformOf(*s).TransformPoint(s->pts[2]);
          Com<ID2D1SolidColorBrush> orange;
          g_rt->CreateSolidColorBrush(D2D1::ColorF(0xFFB020), orange.put());
          if (orange) g_rt->FillEllipse(D2D1::Ellipse(t, 7, 7), orange.p);
          g_rt->DrawEllipse(D2D1::Ellipse(t, 7, 7), br.p, 1.5f);
        }
      }
    }
  }
  g_rt->SetTransform(D2D1::Matrix3x2F::Identity());
  g_rt->PopAxisAlignedClip();
  if (g_rt->EndDraw() == static_cast<HRESULT>(D2DERR_RECREATE_TARGET)) {
    g_rt.reset();
    D2D1_RENDER_TARGET_PROPERTIES props = D2D1::RenderTargetProperties(
        D2D1_RENDER_TARGET_TYPE_DEFAULT, D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED));
    g_d2d->CreateDCRenderTarget(&props, g_rt.put());
    g_mainGen = ++g_rtSerial;
  }
  present(dirty ? &d : nullptr);
  g_reportDirty = true;
}

// The layer pixels a mark covers (with room for its handles).
RECT areaOf(const Mark& m) {
  D2D1_POINT_2F c[4], knob;
  handles(m, c, knob);
  float l = knob.x, t = knob.y, r = knob.x, b = knob.y;
  if (m.tool == kBubble && m.pts.size() >= 3) {
    const auto tp = transformOf(m).TransformPoint(m.pts[2]);
    l = std::min(l, tp.x - 10);
    t = std::min(t, tp.y - 10);
    r = std::max(r, tp.x + 10);
    b = std::max(b, tp.y + 10);
  }
  for (auto p : c) {
    l = std::min(l, p.x);
    t = std::min(t, p.y);
    r = std::max(r, p.x);
    b = std::max(b, p.y);
  }
  if (auto lay = noteLayout(m)) {
    const auto nb = noteBox(m, lay.p);
    const auto tf = transformOf(m);
    for (auto q : {D2D1::Point2F(nb.left, nb.top), D2D1::Point2F(nb.right, nb.top), D2D1::Point2F(nb.right, nb.bottom), D2D1::Point2F(nb.left, nb.bottom)}) {
      const auto p = tf.TransformPoint(q);
      l = std::min(l, p.x);
      t = std::min(t, p.y);
      r = std::max(r, p.x);
      b = std::max(b, p.y);
    }
  }
  const float pad = lineWidth(m) * 2 + 16;
  return RECT{static_cast<LONG>(l - pad) - g_virt.left, static_cast<LONG>(t - pad) - g_virt.top,
              static_cast<LONG>(r + pad) - g_virt.left, static_cast<LONG>(b + pad) - g_virt.top};
}

// ---------------------------------------------------------------- the layer window

void setPassThrough() {
  const bool through = !g_draw || g_pass;
  LONG_PTR ex = GetWindowLongPtrW(g_layer, GWL_EXSTYLE);
  const LONG_PTR want = through ? (ex | WS_EX_TRANSPARENT) : (ex & ~static_cast<LONG_PTR>(WS_EX_TRANSPARENT));
  if (want != ex) {
    SetWindowLongPtrW(g_layer, GWL_EXSTYLE, want);
    SetWindowPos(g_layer, nullptr, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
  }
}

void setMode(bool draw) {
  if (!draw) closeQuick();
  if (g_draw == draw) return;
  g_draw = draw;
  g_pass = false;
  if (!draw && g_drag != kNone) {
    g_drag = kNone;
    g_hasDraft = false;
    ReleaseCapture();
  }
  setPassThrough();
  render();
  emitState();
}

// The next number: the smallest one not on this sheet (5 deleted: 5 again).
int nextNumber();
bool hasNumbers();

void remember() {
  auto& s = sheet();
  s.undo.push_back(s.marks);
  if (s.undo.size() > 100) s.undo.erase(s.undo.begin());
  s.redo.clear();
}

void select(int id) {
  if (id) {
    g_lastMade = 0;
    g_bucket = false;
  }
  const Mark* old = findMark(g_selected);
  RECT a{};
  if (old) a = areaOf(*old);
  g_selected = id;
  if (const Mark* m = findMark(id)) {
    RECT b = areaOf(*m);
    if (old) UnionRect(&a, &a, &b); else a = b;
  }
  if (!IsRectEmpty(&a)) render(&a);
  emitState();
}

void deleteSelected() {
  if (!findMark(g_selected)) return;
  remember();
  auto& ms = sheet().marks;
  ms.erase(std::remove_if(ms.begin(), ms.end(), [](const Mark& m) { return m.id == g_selected; }), ms.end());
  logLine("mark deleted");
  g_selected = 0;
  render();
  emitState();
  sayDeleted();
}

// Takes back the mark a click just made (the first click of a double-click).
void dropMade(int id) {
  auto& s = sheet();
  auto it = std::find_if(s.marks.begin(), s.marks.end(), [id](const Mark& m) { return m.id == id; });
  if (it == s.marks.end()) return;
  s.marks.erase(it);
  if (!s.undo.empty()) s.undo.pop_back();
}

Mark newMark(int tool, D2D1_POINT_2F p) {
  Mark m;
  m.id = g_nextId++;
  // A square is a box, a circle an oval (kept even while drawn).
  m.tool = tool == kSquare ? kRect : tool == kCircle ? kEllipse : tool;
  m.argb = g_color;
  POINT sp{static_cast<LONG>(p.x), static_cast<LONG>(p.y)};
  const float k = dpiScaleAt(sp);
  const float widths[] = {3, 6, 12};
  const float sizes[] = {24, 36, 54};
  const float stamps[] = {28, 40, 60};
  m.width = widths[g_level] * k;
  m.size = (tool == kText ? sizes[g_level] : stamps[g_level]) * k;
  m.pts.push_back(p);
  m.fades = g_fade;
  if (m.tool == kRect || m.tool == kEllipse || m.tool == kBubble || polyShape(m.tool)) m.fill = g_fill;
  if (tool == kBubble) {
    m.bubble = g_bubble;
    m.textArgb = g_wordArgb;
  }
  return m;
}

void endDrawing() {
  if (!g_hasDraft) return;
  g_hasDraft = false;
  Mark m = g_draft;
  if (m.tool == kStamp && m.pts.size() >= 2 && dist(m.pts[0], m.pts[1]) < 4) {
    // Clicked: its usual size, centred there.
    const float h = m.size * 2.2f, w = h * (m.pic ? m.pic->aspect : 1);
    const auto c = m.pts[0];
    m.pts = {D2D1::Point2F(c.x - w / 2, c.y - h / 2), D2D1::Point2F(c.x + w / 2, c.y + h / 2)};
  }
  if (m.tool == kCandle && m.pts.size() >= 2 && std::fabs(m.pts[0].y - m.pts[1].y) < 3) {
    // Clicked after a candle: the next one, opening at its close.
    const Mark* prev = nullptr;
    for (const auto& x : sheet().marks) {
      if (x.tool == kCandle && x.pts.size() >= 4) prev = &x;
    }
    if (!prev) {
      g_made = 0;
      render();
      return;
    }
    const float y = m.pts[0].y;
    const float px = prev->pts[0].x + prev->dx + prev->size * 1.7f, open = prev->pts[1].y + prev->dy;
    m.size = prev->size;
    m.pts = {D2D1::Point2F(px, open), D2D1::Point2F(px, y)};
    autoWicks(m, g_candleKind == 4 ? 0 : g_candleKind);
  }
  const bool tiny = m.tool != kPen && m.tool != kMarker && m.tool != kStamp && m.tool != kCandle && m.pts.size() >= 2 &&
                    dist(m.pts.front(), m.pts.back()) < 3;
  if (!tiny) {
    remember();
    m.doneAt = GetTickCount64();
    if (m.tool == kBubble && m.pts.size() >= 2) {
      // Its tail, down and to the left.
      const auto r = bodyOf(m);
      m.pts.resize(2);
      m.pts.push_back(D2D1::Point2F(r.left + (r.right - r.left) * 0.25f, r.bottom + (r.bottom - r.top) * 0.55f));
    }
    sheet().marks.push_back(m);
    logLine("mark " + std::to_string(m.tool) + " on " + pageName(g_page));
    g_lastMade = m.id;
    g_lastMadeTool = g_tool;
    if (m.tool == kBubble) {
      // Chosen, and its words asked for.
      g_selected = m.id;
      render();
      emitState();
      const auto c = centerOf(m);
      if (g_bar) {
        const auto body = bodyOf(m);
        startTyping(POINT{static_cast<LONG>(body.left), static_cast<LONG>(body.bottom + 8)}, m.id, L"");
        return;
      }
      char b[64];
      std::snprintf(b, sizeof b, "textedit %d %ld %ld ", m.id, static_cast<long>(c.x), static_cast<long>(c.y));
      emit(b);
      return;
    }
  } else {
    g_made = 0;
  }
  render();
  emitState();
  if (g_autoReturn) setMode(false);
}

// A one-click mark (stamp, check, cross, number) clicked onto another mark
// is held a moment, in case it is the first click of a double-click (which
// selects): it no longer flashes up and away.
bool g_heldOn = false, g_firing = false;
ULONGLONG g_heldUntil = 0;

// Text, like any other mark: a click chooses it (g_justPicked: a double-
// click then keeps it chosen, a later double-click deletes it); a click
// without dragging on the chosen one asks for new words, after a moment
// (in case a second click comes).
int g_justPicked = 0, g_maybeEdit = 0, g_editId = 0;

// Drawing began on a mark already there: a click (no drag) chooses that
// mark instead of leaving a dot.
int g_clickOn = 0;
D2D1_POINT_2F g_clickFrom{};
bool g_clickMoved = false;

// New lines travel as U+2028 (one command / event per line).
std::wstring fromWire(std::wstring w) {
  for (auto& c : w) {
    if (c == 0x2028) c = L'\n';
  }
  return w;
}
std::wstring toWire(std::wstring w) {
  std::wstring out;
  for (auto c : w) {
    if (c == L'\r') continue;
    out.push_back(c == L'\n' ? 0x2028 : c);
  }
  return out;
}
ULONGLONG g_editAt = 0;
POINT g_editPt{};

void askEdit() {
  const int id = g_editId;
  g_editId = 0;
  Mark* m = findMark(id);
  if (!m || (m->tool != kText && m->tool != kBubble) || id != g_selected) return;
  if (g_bar) {
    startTyping(g_editPt, id, m->text);
    return;
  }
  char b[64];
  std::snprintf(b, sizeof b, "textedit %d %ld %ld ", id, g_editPt.x, g_editPt.y);
  emit(std::string(b) + utf8(toWire(m->text)));
}
D2D1_POINT_2F g_heldAt{};

void onDown(D2D1_POINT_2F p);
void onUp();

// The held mark goes down now.
void fireHeld() {
  if (!g_heldOn) return;
  g_heldOn = false;
  g_firing = true;
  g_lastDown = 0;
  onDown(g_heldAt);
  if (g_drag == kDrawing) onUp();
  g_firing = false;
  g_made = 0;
  g_lastDown = 0;
}

Mark* fillableAt(D2D1_POINT_2F p);
void fillMark(Mark& m);
void endBucket();
void startNote(int id);

void onDown(D2D1_POINT_2F p) {
  const ULONGLONG now = GetTickCount64();
  POINT pt{static_cast<LONG>(p.x), static_cast<LONG>(p.y)};
  // The paint bucket: a box, oval or bubble clicked is filled; a click on
  // nothing ends it.
  if (bucketOn()) {
    if (Mark* f = fillableAt(p)) {
      fillMark(*f);
    } else {
      endBucket();
    }
    g_drag = kNone;
    return;
  }
  const bool twice = now - g_lastDown < 400 && std::abs(pt.x - g_lastAt.x) < 8 && std::abs(pt.y - g_lastAt.y) < 8;
  // A click on a number with words: they are kept showing / hidden (a
  // moment later, so a double-click changes nothing but opens them).
  if (twice) {
    g_pinCand = 0;
    g_pinFire = 0;
  } else if (!g_firing) {
    const Mark* ph = topAt(p);
    g_pinCand = ph && ph->tool == kNumber && !ph->note.empty() ? ph->id : 0;
    g_pinFrom = pt;
  }
  bool heldBack = false;
  if (g_heldOn) {
    if (twice) {
      g_heldOn = false;
      heldBack = true;
    } else {
      fireHeld();
    }
  }
  g_lastDown = now;
  g_lastAt = pt;
  const int made = g_made;
  g_made = 0;
  g_editId = 0;
  g_maybeEdit = 0;
  const int picked = g_justPicked;
  g_justPicked = 0;
  const bool oneClick = g_tool == kCheck || g_tool == kCross || g_tool == kNumber || (g_tool == kStamp && g_stamp);
  if (!g_firing && !twice && oneClick && !findMark(g_selected) && topAt(p)) {
    g_heldOn = true;
    g_heldAt = p;
    g_heldUntil = now + 380;
    return;
  }
  if (twice || heldBack) {
    if (made) {
      // The first click made a mark. Another mark under it: the double-click
      // selects that one (the new mark is taken back). None: the new mark
      // stays and the second click adds nothing (it used to go and come
      // back, a flicker).
      bool other = false;
      for (const auto& m : sheet().marks) {
        if (m.id != made && hits(m, p, 8)) other = true;
      }
      if (!other) {
        logLine("double click: the new mark stays");
        g_lastDown = 0;
        g_drag = kNone;
        return;
      }
      dropMade(made);
      logLine("double click: selects the mark under it");
    }
    if (Mark* hit = topAt(p); hit && hit->tool == kBubble) {
      select(hit->id);
      g_editId = hit->id;
      g_editPt = pt;
      askEdit();
      g_lastDown = 0;
      g_drag = kNone;
      return;
    }
    // A double-click on a number: what it says.
    if (Mark* hit = topAt(p); hit && hit->tool == kNumber) {
      select(hit->id);
      startNote(hit->id);
      g_lastDown = 0;
      g_drag = kNone;
      return;
    }
    // Any other mark: chosen (never deleted: Delete, the eraser or the
    // menu do that).
    if (Mark* hit = topAt(p)) {
      if (hit->id != g_selected || picked != hit->id) {
        select(hit->id);
        render();
      }
      g_drag = kNone;
      return;
    }
    render();
  }
  // Something selected: drag it, its corners or knob; elsewhere lets it go.
  if (Mark* s = findMark(g_selected)) {
    D2D1_POINT_2F c[4], knob;
    handles(*s, c, knob);
    Drag d = kNone;
    if (s->tool == kBubble && s->pts.size() >= 3 && !twice && dist(p, transformOf(*s).TransformPoint(s->pts[2])) < 12) {
      d = kTail;
    } else if (dist(p, knob) < 12 && !s->noTurn) {
      d = kRotating;
    } else if (std::any_of(c, c + 4, [&](D2D1_POINT_2F q) { return dist(p, q) < 10; })) {
      d = kScaling;
    } else if (insideBox(*s, p) || hits(*s, p, 8)) {
      d = kMoving;
    }
    if (d != kNone) {
      remember();
      g_drag = d;
      g_from = p;
      g_start = *s;
      if (d == kMoving && s->tool == kText && g_tool == kText && !twice) {
        g_maybeEdit = s->id;
        g_editPt = pt;
      }
      return;
    }
    if (g_tool != kSelect) {
      select(0);
      return;
    }
    select(0);
  }
  // A click on a mark already there chooses it (any drawing tool).
  g_clickOn = 0;
  if (g_tool != kSelect && g_tool != kEraser && g_tool != kText) {
    if (Mark* under = topAt(p)) {
      if (g_tool == kCheck || g_tool == kCross || g_tool == kNumber) {
        select(under->id);
        g_justPicked = under->id;
        remember();
        g_drag = kMoving;
        g_from = p;
        g_start = *under;
        render();
        return;
      }
      g_clickOn = under->id;
      g_clickFrom = p;
      g_clickMoved = false;
    }
  }
  switch (g_tool) {
    case kEraser:
      // The delete tool (beta.198): the top mark under it goes, then the
      // tool in use before comes back (a click on nothing: back too) — a
      // later click never deletes by mistake.
      g_drag = kNone;
      if (Mark* hit = topAt(p)) {
        remember();
        const int id = hit->id;
        auto& ms = sheet().marks;
        ms.erase(std::remove_if(ms.begin(), ms.end(), [id](const Mark& m) { return m.id == id; }), ms.end());
        render();
        sayDeleted();
      }
      g_tool = g_beforeDelete == kEraser ? kSelect : g_beforeDelete;
      emit("quick tool " + utf8(kToolNames[g_tool]));
      emitState();
      if (g_bar) InvalidateRect(g_bar, nullptr, FALSE);
      return;
    case kSelect:
      if (Mark* hit = topAt(p)) {
        select(hit->id);
        remember();
        g_drag = kMoving;
        g_from = p;
        g_start = *hit;
      }
      return;
    case kText: {
      // Words already there: choose them (move, corners, turn knob).
      for (auto it = sheet().marks.rbegin(); it != sheet().marks.rend(); ++it) {
        if (it->tool == kText && (insideBox(*it, p) || hits(*it, p, 8))) {
          select(it->id);
          g_justPicked = it->id;
          remember();
          g_drag = kMoving;
          g_from = p;
          g_start = *it;
          render();
          return;
        }
      }
      if (g_bar) {
        startTyping(pt, 0, L"");
        return;
      }
      char b[64];
      std::snprintf(b, sizeof b, "text %ld %ld", pt.x, pt.y);
      emit(b);
      return;
    }
    case kCheck:
    case kCross:
    case kNumber: {
      remember();
      Mark m = newMark(g_tool, p);
      if (g_tool == kNumber) m.number = nextNumber();
      m.doneAt = now;
      sheet().marks.push_back(m);
      logLine("mark " + std::to_string(m.tool) + " on " + pageName(g_page));
      g_made = m.id;
      g_lastMade = m.id;
      g_lastMadeTool = g_tool;
      RECT a = areaOf(m);
      render(&a);
      emitState();
      if (g_autoReturn) setMode(false);
      return;
    }
    case kStamp:
    case kCandle:
      if (g_tool == kStamp && !g_stamp) return;
      g_draft = newMark(g_tool, p);
      g_draft.pts.push_back(p);
      if (g_tool == kStamp) {
        g_draft.pic = g_stamp;
        g_draft.noTurn = g_stampNoTurn;
      } else {
        const float cw[] = {10, 16, 24};
        POINT sp{static_cast<LONG>(p.x), static_cast<LONG>(p.y)};
        g_draft.size = cw[g_level] * dpiScaleAt(sp);
        g_draft.argb = g_up;
        g_draft.argb2 = g_down;
        g_draft.noTurn = true;
        autoWicks(g_draft, g_candleKind);
      }
      g_hasDraft = true;
      g_made = g_draft.id;
      g_drag = kDrawing;
      return;
    default:
      g_draft = newMark(g_tool, p);
      if (g_tool != kPen && g_tool != kMarker) g_draft.pts.push_back(p);
      g_hasDraft = true;
      g_made = g_draft.id;
      g_drag = kDrawing;
      return;
  }
}

void onMove(D2D1_POINT_2F p) {
  const bool shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
  switch (g_drag) {
    case kDrawing: {
      if (dist(p, g_clickFrom) > 3) g_clickMoved = true;
      auto& d = g_draft;
      RECT before = areaOf(d);
      if (d.tool == kPen || d.tool == kMarker) {
        if (dist(d.pts.back(), p) < 1.5f) return;
        const auto last = d.pts.back();
        d.pts.push_back(p);
        const float pad = lineWidth(d) + 4;
        RECT r{static_cast<LONG>(std::min(last.x, p.x) - pad) - g_virt.left, static_cast<LONG>(std::min(last.y, p.y) - pad) - g_virt.top,
               static_cast<LONG>(std::max(last.x, p.x) + pad) - g_virt.left, static_cast<LONG>(std::max(last.y, p.y) + pad) - g_virt.top};
        render(&r);
        return;
      }
      if (d.tool == kStamp) {
        // Its own proportions, as big as the drag.
        const auto a = d.pts[0];
        const float k = d.pic ? d.pic->aspect : 1, vx = p.x - a.x, vy = p.y - a.y;
        const float h = std::max(std::fabs(vy), std::fabs(vx) / k);
        d.pts[1] = D2D1::Point2F(a.x + (vx < 0 ? -h * k : h * k), a.y + (vy < 0 ? -h : h));
        RECT after = areaOf(d);
        UnionRect(&before, &before, &after);
        render(&before);
        return;
      }
      if (d.tool == kCandle) {
        d.pts[1] = D2D1::Point2F(d.pts[0].x, p.y);
        autoWicks(d, g_candleKind);
        RECT after = areaOf(d);
        UnionRect(&before, &before, &after);
        render(&before);
        return;
      }
      auto to = p;
      if (shift || g_tool == kSquare || g_tool == kCircle) {
        const auto a = d.pts.front();
        const float vx = p.x - a.x, vy = p.y - a.y;
        if (d.tool == kRect || d.tool == kEllipse || d.tool == kBubble || polyShape(d.tool)) {
          const float m = std::max(std::fabs(vx), std::fabs(vy));
          to = D2D1::Point2F(a.x + (vx < 0 ? -m : m), a.y + (vy < 0 ? -m : m));
        } else {
          const float ang = std::round(std::atan2(vy, vx) / (kPi / 4)) * (kPi / 4), len = std::sqrt(vx * vx + vy * vy);
          to = D2D1::Point2F(a.x + std::cos(ang) * len, a.y + std::sin(ang) * len);
        }
      }
      d.pts.back() = to;
      RECT after = areaOf(d);
      UnionRect(&before, &before, &after);
      render(&before);
      return;
    }
    case kErasing:
      if (Mark* hit = topAt(p)) {
        const int id = hit->id;
        auto& ms = sheet().marks;
        ms.erase(std::remove_if(ms.begin(), ms.end(), [id](const Mark& m) { return m.id == id; }), ms.end());
        render();
        emitState();
      }
      return;
    case kTail: {
      Mark* s = findMark(g_selected);
      if (!s || s->pts.size() < 3) return;
      RECT before = areaOf(*s);
      auto inv = transformOf(*s);
      if (!inv.Invert()) return;
      s->pts[2] = inv.TransformPoint(p);
      RECT after = areaOf(*s);
      UnionRect(&before, &before, &after);
      render(&before);
      return;
    }
    case kMoving:
    case kScaling:
    case kRotating: {
      Mark* s = findMark(g_selected);
      if (!s) return;
      RECT before = areaOf(*s);
      const auto c = centerOf(g_start);
      if (g_drag == kMoving) {
        if (dist(p, g_from) > 3) g_maybeEdit = 0;
        s->dx = g_start.dx + (p.x - g_from.x);
        s->dy = g_start.dy + (p.y - g_from.y);
      } else if (g_drag == kScaling) {
        const float d0 = dist(g_from, c);
        if (d0 > 1) s->scale = std::clamp(g_start.scale * dist(p, c) / d0, 0.1f, 20.0f);
      } else {
        const float a0 = std::atan2(g_from.y - c.y, g_from.x - c.x), a1 = std::atan2(p.y - c.y, p.x - c.x);
        float r = g_start.rot + (a1 - a0) * 180 / kPi;
        if (shift) r = std::round(r / 15) * 15;
        s->rot = r;
      }
      RECT after = areaOf(*s);
      UnionRect(&before, &before, &after);
      render(&before);
      return;
    }
    case kNone:
      return;
  }
}

void onUp() {
  if (g_pinCand) {
    POINT sp{};
    GetCursorPos(&sp);
    if (std::abs(sp.x - g_pinFrom.x) <= 4 && std::abs(sp.y - g_pinFrom.y) <= 4) {
      g_pinFire = g_pinCand;
      g_pinAt = GetTickCount64() + 400;
    }
    g_pinCand = 0;
  }
  if (g_maybeEdit) {
    g_editId = g_maybeEdit;
    g_editAt = GetTickCount64() + 400;
    g_maybeEdit = 0;
  }
  if (g_drag == kDrawing) {
    g_drag = kNone;
    if (g_clickOn && !g_clickMoved && findMark(g_clickOn)) {
      // A click on a mark: choose it, no dot.
      const int id = g_clickOn;
      g_clickOn = 0;
      g_hasDraft = false;
      g_made = 0;
      select(id);
      g_justPicked = id;
      render();
      emitState();
      return;
    }
    g_clickOn = 0;
    endDrawing();
    return;
  }
  if (g_drag == kTail) {
    const Mark* s = findMark(g_selected);
    auto& u = sheet().undo;
    if (s && !u.empty() && s->pts.size() >= 3 && g_start.pts.size() >= 3 && s->pts[2].x == g_start.pts[2].x && s->pts[2].y == g_start.pts[2].y) u.pop_back();
    emitState();
  }
  if (g_drag == kMoving || g_drag == kScaling || g_drag == kRotating) {
    // Nothing really moved: no undo step.
    const Mark* s = findMark(g_selected);
    auto& u = sheet().undo;
    if (s && !u.empty() && s->dx == g_start.dx && s->dy == g_start.dy && s->scale == g_start.scale && s->rot == g_start.rot) u.pop_back();
    emitState();
  }
  g_drag = kNone;
}

// The pointer's shape where it is: on the chosen mark's corners, slanted
// arrows (as turned); on its turning knob, four arrows; on the mark (or
// any mark with the pointer tool), a hand; else the tool's own.
LPCWSTR cursorAt() {
  if (bucketOn()) return IDC_HAND;
  LPCWSTR own = g_tool == kSelect ? IDC_ARROW : g_tool == kText ? IDC_IBEAM : IDC_CROSS;
  POINT sp{};
  if (!GetCursorPos(&sp)) return own;
  const D2D1_POINT_2F p = D2D1::Point2F(static_cast<float>(sp.x), static_cast<float>(sp.y));
  if (Mark* s = findMark(g_selected)) {
    D2D1_POINT_2F c[4], knob;
    handles(*s, c, knob);
    if (s->tool == kBubble && s->pts.size() >= 3 && dist(p, transformOf(*s).TransformPoint(s->pts[2])) < 12) return IDC_HAND;
    if (dist(p, knob) < 12 && !s->noTurn) return IDC_SIZEALL;
    D2D1_POINT_2F mid{(c[0].x + c[2].x) / 2, (c[0].y + c[2].y) / 2};
    for (const auto& q : c) {
      if (dist(p, q) < 10) return (q.x - mid.x) * (q.y - mid.y) > 0 ? IDC_SIZENWSE : IDC_SIZENESW;
    }
    if (insideBox(*s, p) || hits(*s, p, 8)) return IDC_HAND;
  }
  if ((g_tool == kSelect || g_tool == kText) && topAt(p)) {
    if (g_tool == kSelect || topAt(p)->tool == kText) return IDC_HAND;
  }
  return own;
}

// Holding a stamp: the cross with a small picture of it beside, so it is
// clear which one a click puts down.
HCURSOR g_stampCur = nullptr;
int g_stampCurNo = -1;
HCURSOR stampCursor() {
  if (!g_stamp || g_stamp->px.empty() || !g_stamp->w || !g_stamp->h) return LoadCursorW(nullptr, IDC_CROSS);
  if (g_stampCur && g_stampCurNo == g_stamp->no) return g_stampCur;
  if (g_stampCur) DestroyIcon(g_stampCur);
  g_stampCur = nullptr;
  constexpr int S = 48, box = 28, ox = 18, oy = 18, hot = 9;
  BITMAPV5HEADER bi{};
  bi.bV5Size = sizeof bi;
  bi.bV5Width = S;
  bi.bV5Height = -S;
  bi.bV5Planes = 1;
  bi.bV5BitCount = 32;
  bi.bV5Compression = BI_BITFIELDS;
  bi.bV5RedMask = 0x00FF0000;
  bi.bV5GreenMask = 0x0000FF00;
  bi.bV5BlueMask = 0x000000FF;
  bi.bV5AlphaMask = 0xFF000000;
  void* bits = nullptr;
  HDC dc = GetDC(nullptr);
  HBITMAP col = CreateDIBSection(dc, reinterpret_cast<BITMAPINFO*>(&bi), DIB_RGB_COLORS, &bits, nullptr, 0);
  ReleaseDC(nullptr, dc);
  if (!col || !bits) {
    if (col) DeleteObject(col);
    return LoadCursorW(nullptr, IDC_CROSS);
  }
  auto* px = static_cast<UINT32*>(bits);
  std::fill(px, px + S * S, 0u);
  auto put = [&](int x, int y, UINT32 c) {
    if (x >= 0 && y >= 0 && x < S && y < S) px[y * S + x] = c;
  };
  for (int d = -8; d <= 8; ++d) {
    for (int e = -1; e <= 1; ++e) {
      put(hot + d, hot + e, 0xFFFFFFFF);
      put(hot + e, hot + d, 0xFFFFFFFF);
    }
  }
  for (int d = -8; d <= 8; ++d) {
    put(hot + d, hot, 0xFF000000);
    put(hot, hot + d, 0xFF000000);
  }
  const StampPic& st = *g_stamp;
  const float a = st.aspect > 0 ? st.aspect : 1;
  const int w = std::max(1, a >= 1 ? box : static_cast<int>(box * a)), h = std::max(1, a >= 1 ? static_cast<int>(box / a) : box);
  const int x0 = ox + (box - w) / 2, y0 = oy + (box - h) / 2;
  for (int y = 0; y < h; ++y) {
    for (int x = 0; x < w; ++x) {
      const UINT sx = std::min(st.w - 1, static_cast<UINT>(x) * st.w / static_cast<UINT>(w));
      const UINT sy = std::min(st.h - 1, static_cast<UINT>(y) * st.h / static_cast<UINT>(h));
      const size_t o = (static_cast<size_t>(sy) * st.w + sx) * 4;
      if (o + 3 >= st.px.size()) continue;
      put(x0 + x, y0 + y, (static_cast<UINT32>(st.px[o + 3]) << 24) | (static_cast<UINT32>(st.px[o + 2]) << 16) | (static_cast<UINT32>(st.px[o + 1]) << 8) | st.px[o]);
    }
  }
  std::vector<BYTE> zero(S * S / 8, 0);
  HBITMAP mask = CreateBitmap(S, S, 1, 1, zero.data());
  ICONINFO ii{FALSE, static_cast<DWORD>(hot), static_cast<DWORD>(hot), mask, col};
  g_stampCur = CreateIconIndirect(&ii);
  if (mask) DeleteObject(mask);
  DeleteObject(col);
  g_stampCurNo = st.no;
  return g_stampCur ? g_stampCur : LoadCursorW(nullptr, IDC_CROSS);
}

HCURSOR cursorNow() {
  const LPCWSTR c = cursorAt();
  if (c == IDC_CROSS && g_tool == kStamp && g_stamp) return stampCursor();
  return LoadCursorW(nullptr, c);
}

D2D1_POINT_2F screenPoint(LPARAM lp) {
  // Client coordinates of the layer → screen pixels.
  return D2D1::Point2F(static_cast<float>(static_cast<short>(LOWORD(lp)) + g_virt.left),
                       static_cast<float>(static_cast<short>(HIWORD(lp)) + g_virt.top));
}

LRESULT CALLBACK layerProc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
  switch (msg) {
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;
    case WM_SETCURSOR:
      SetCursor(cursorNow());
      return TRUE;
    case WM_LBUTTONDOWN:
      // Typing: this click puts the words.
      if (g_typeHost) {
        finishTyping(true);
        return 0;
      }
      // The right-click panel open: this click only closes it.
      if (g_quick) {
        closeQuick();
        return 0;
      }
      SetCapture(h);
      onDown(screenPoint(lp));
      return 0;
    case WM_RBUTTONDOWN:
      if (g_quick) {
        closeQuick();
      } else if (g_drag == kNone) {
        openQuick(screenPoint(lp));
      }
      return 0;
    case WM_MOUSEMOVE:
      if (wp & MK_LBUTTON) onMove(screenPoint(lp));
      return 0;
    case WM_LBUTTONUP:
      ReleaseCapture();
      onUp();
      return 0;
    case WM_CAPTURECHANGED:
      if (g_drag != kNone) onUp();
      return 0;
    default:
      return DefWindowProcW(h, msg, wp, lp);
  }
}

// Keys while the pen is on: the toggle key switches draw / operate;
// Delete / Backspace remove what is selected, Esc lets it go (only while
// drawing, so typing in an app is never taken).
LRESULT CALLBACK keyHook(int code, WPARAM wp, LPARAM lp) {
  // The typing box has the keys (Delete, Esc, digits …) to itself.
  if (code == HC_ACTION && g_typeHost && GetForegroundWindow() == g_typeHost) return CallNextHookEx(nullptr, code, wp, lp);
  if (code == HC_ACTION && g_visible) {
    const auto* k = reinterpret_cast<const KBDLLHOOKSTRUCT*>(lp);
    const bool down = wp == WM_KEYDOWN || wp == WM_SYSKEYDOWN;
    const int vk = static_cast<int>(k->vkCode);
    if (g_toggleKey != 0 && vk == g_toggleKey) {
      if (down && !g_keyHeld) {
        g_keyHeld = true;
        setMode(!g_draw);
      } else if (!down) {
        g_keyHeld = false;
      }
      return 1;
    }
    // Esc: back to operating the computer (the mouse goes back); twice
    // quickly: end the pen. Only while drawing (or just after), so Esc in
    // apps is never taken otherwise.
    if (down && vk == VK_ESCAPE && g_quick) {
      closeQuick();
      return 1;
    }
    if (down && vk == VK_ESCAPE && g_draw && !g_pass && bucketOn()) {
      endBucket();
      return 1;
    }
    if (down && vk == VK_ESCAPE && g_selected == 0) {
      const ULONGLONG now = GetTickCount64();
      const bool second = g_lastEsc != 0 && now - g_lastEsc < 700;
      if ((g_draw && !g_pass) || second) {
        if (second) {
          g_lastEsc = 0;
          emit("hung end");
        } else {
          g_lastEsc = now;
        }
        setMode(false);
        return 1;
      }
    }
    // Typing in Keepnear (the words of a text or bubble): its keys are its own.
    HWND fg = GetForegroundWindow();
    const bool ownFront = fg && g_own && pidOf(fg) == pidOf(g_own);
    if (down && g_draw && !g_pass && g_selected != 0 && !ownFront) {
      if (vk == VK_DELETE || vk == VK_BACK) {
        deleteSelected();
        return 1;
      }
      if (vk == VK_ESCAPE) {
        select(0);
        return 1;
      }
      // A selected number: Enter, what it says.
      if (vk == VK_RETURN && (GetKeyState(VK_CONTROL) & 0x8000) == 0) {
        if (const Mark* s = findMark(g_selected); s && s->tool == kNumber) {
          startNote(s->id);
          return 1;
        }
      }
      // A selected number: a digit key changes it (1, 2 quickly: 12).
      const int d = vk >= '0' && vk <= '9' ? vk - '0' : (vk >= VK_NUMPAD0 && vk <= VK_NUMPAD9 ? vk - VK_NUMPAD0 : -1);
      if (d >= 0) {
        if (Mark* s = findMark(g_selected); s && s->tool == kNumber) {
          const ULONGLONG now = GetTickCount64();
          const bool more = g_typedOn == s->id && now - g_typedAt < 1200;
          const int n = more ? s->number * 10 + d : d;
          g_typedAt = now;
          g_typedOn = s->id;
          if (n > 0 && n <= 999) {
            if (!more) remember();
            RECT before = areaOf(*s);
            s->number = n;
            RECT after = areaOf(*s);
            UnionRect(&before, &before, &after);
            render(&before);
            emitState();
          }
          return 1;
        }
      }
    }
  }
  return CallNextHookEx(nullptr, code, wp, lp);
}

// The wheel over a selected mark: bigger / smaller (Shift: turn 15°).
bool wheelOnSelected(const MSLLHOOKSTRUCT* m) {
  Mark* s = findMark(g_selected);
  const auto p = D2D1::Point2F(static_cast<float>(m->pt.x), static_cast<float>(m->pt.y));
  if (!s || !insideBox(*s, p) || g_drag != kNone) return false;
  const int notches = static_cast<short>(HIWORD(m->mouseData)) / WHEEL_DELTA;
  if (notches == 0) return true;
  // One undo step for a turn of the wheel (not for each notch).
  const ULONGLONG now = GetTickCount64();
  if (now - g_lastWheel > 700) remember();
  g_lastWheel = now;
  RECT before = areaOf(*s);
  if (GetAsyncKeyState(VK_SHIFT) & 0x8000) {
    if (s->noTurn) return true;
    s->rot = std::round((s->rot + 15.0f * notches) / 15) * 15;
  } else {
    s->scale = std::clamp(s->scale * std::pow(1.1f, static_cast<float>(notches)), 0.1f, 20.0f);
  }
  RECT after = areaOf(*s);
  UnionRect(&before, &before, &after);
  render(&before);
  emitState();
  return true;
}

// A pen (stylus) draws even while the mouse goes through to the apps.
LRESULT CALLBACK mouseHook(int code, WPARAM wp, LPARAM lp) {
  if (code == HC_ACTION && wp == WM_MOUSEWHEEL && g_draw && !g_pass && g_visible && g_selected != 0) {
    if (wheelOnSelected(reinterpret_cast<const MSLLHOOKSTRUCT*>(lp))) return 1;
  }
  if (code == HC_ACTION && g_penDraw && !g_draw && g_visible) {
    const auto* m = reinterpret_cast<const MSLLHOOKSTRUCT*>(lp);
    const bool pen = (m->dwExtraInfo & 0xFFFFFF80) == 0xFF515700;
    // The pen on the toolbar or a panel: a click there, not a line.
    HWND under = WindowFromPoint(m->pt);
    const bool ours = under && (under == g_bar || under == g_quick || under == g_typeHost || GetParent(under) == g_typeHost);
    if (pen && (g_penDown || !ours) && g_tool != kSelect && g_tool != kEraser && g_tool != kText) {
      const auto p = D2D1::Point2F(static_cast<float>(m->pt.x), static_cast<float>(m->pt.y));
      if (wp == WM_LBUTTONDOWN) {
        g_penDown = true;
        onDown(p);
        return 1;
      }
      if (wp == WM_MOUSEMOVE && g_penDown) {
        onMove(p);
        return 1;
      }
      if (wp == WM_LBUTTONUP && g_penDown) {
        g_penDown = false;
        onUp();
        return 1;
      }
    }
  }
  return CallNextHookEx(nullptr, code, wp, lp);
}

// ---------------------------------------------------------------- pages

bool isShell(HWND w) {
  wchar_t cls[96] = {};
  GetClassNameW(w, cls, 96);
  const std::wstring c = cls;
  return c == L"Shell_TrayWnd" || c == L"Shell_SecondaryTrayWnd" || c == L"Windows.UI.Core.CoreWindow" ||
         c == L"XamlExplorerHostIslandWindow" || c == L"MultitaskingViewFrame" || c == L"TaskSwitcherWnd" ||
         c == L"ForegroundStaging" || c == L"NotifyIconOverflowWindow" || c == L"TopLevelWindowForOverflowXamlIsland";
}

bool g_perWindow = false;

// Recording one window: the marks belong to it only, whichever window is
// in front (clicking LocalRoll's bar or panel used to move them there).
HWND g_lock = nullptr;

std::string pageName(HWND w) {
  if (!w) return "screen";
  wchar_t t[80] = {};
  GetWindowTextW(w, t, 80);
  char b[32];
  std::snprintf(b, sizeof b, "0x%llx", static_cast<unsigned long long>(reinterpret_cast<UINT_PTR>(w)));
  return std::string(b) + " (" + utf8(t) + ")";
}

DWORD pidOf(HWND w) {
  DWORD pid = 0;
  GetWindowThreadProcessId(w, &pid);
  return pid;
}

// The page for [w]: a window of a program that already has a page uses
// that page (its dialogs and other windows keep the marks).
HWND pageKeyFor(HWND w) {
  if (g_pages.count(w)) return w;
  const DWORD pid = pidOf(w);
  for (const auto& [h, p] : g_pages) {
    if (h && IsWindow(h) && pidOf(h) == pid) return h;
  }
  return w;
}

void switchPage(HWND w) {
  if (w == g_page) return;
  if (g_drag != kNone) onUp();
  logLine("page " + pageName(g_page) + " -> " + pageName(w));
  g_page = w;
  g_selected = 0;
  render();
  emitState();
}

void CALLBACK onForeground(HWINEVENTHOOK, DWORD, HWND w, LONG, LONG, DWORD, DWORD) {
  if (!w) return;
  w = GetAncestor(w, GA_ROOT);
  if (!w || w == g_own || w == g_layer || w == g_spot || w == g_frame || w == g_msg || isShell(w)) return;
  DWORD pid = 0;
  GetWindowThreadProcessId(w, &pid);
  if (pid == GetCurrentProcessId()) return;
  if (!g_perWindow) return;  // one layer for the whole screen
  if (g_lock) return;        // recording one window: its marks only
  switchPage(pageKeyFor(w));
}

// ---------------------------------------------------------------- the light around the mouse

void makeSpot() {
  const int d = static_cast<int>(84 * dpiScaleAt(POINT{0, 0}));
  HDC screen = GetDC(nullptr);
  HDC dc = CreateCompatibleDC(screen);
  BITMAPINFO bi{};
  bi.bmiHeader.biSize = sizeof bi.bmiHeader;
  bi.bmiHeader.biWidth = d;
  bi.bmiHeader.biHeight = -d;
  bi.bmiHeader.biPlanes = 1;
  bi.bmiHeader.biBitCount = 32;
  void* bits = nullptr;
  HBITMAP bmp = CreateDIBSection(dc, &bi, DIB_RGB_COLORS, &bits, nullptr, 0);
  HGDIOBJ old = SelectObject(dc, bmp);
  auto* px = static_cast<UINT32*>(bits);
  const float r = d / 2.0f;
  for (int y = 0; y < d; ++y) {
    for (int x = 0; x < d; ++x) {
      const float dd = std::sqrt((x + 0.5f - r) * (x + 0.5f - r) + (y + 0.5f - r) * (y + 0.5f - r));
      float a = dd > r ? 0 : (dd > r - 3 ? 0.75f : 0.32f);
      if (dd > r - 1 && dd <= r) a = 0.4f;
      const auto A = static_cast<UINT32>(a * 255);
      // Premultiplied warm yellow.
      px[y * d + x] = (A << 24) | ((255 * A / 255) << 16) | ((214 * A / 255) << 8) | (64 * A / 255);
    }
  }
  POINT src{0, 0}, at{0, 0};
  SIZE size{d, d};
  BLENDFUNCTION bf{AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
  UpdateLayeredWindow(g_spot, screen, &at, &size, dc, &src, 0, &bf, ULW_ALPHA);
  SelectObject(dc, old);
  DeleteObject(bmp);
  DeleteDC(dc);
  ReleaseDC(nullptr, screen);
}

void moveSpot() {
  if (!g_highlight || !g_spot) return;
  POINT p;
  GetCursorPos(&p);
  RECT r;
  GetWindowRect(g_spot, &r);
  const int d = r.right - r.left;
  SetWindowPos(g_spot, HWND_TOPMOST, p.x - d / 2, p.y - d / 2, 0, 0, SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
}

// ---------------------------------------------------------------- red frame around the recorded area

bool g_frameShown = false;

void showFrame(const RECT* area) {
  if (!area) {
    g_frameShown = false;
    ShowWindow(g_frame, SW_HIDE);
    return;
  }
  g_frameShown = true;
  const int pad = 6;
  const int w = area->right - area->left + pad * 2, h = area->bottom - area->top + pad * 2;
  HDC screen = GetDC(nullptr);
  HDC dc = CreateCompatibleDC(screen);
  BITMAPINFO bi{};
  bi.bmiHeader.biSize = sizeof bi.bmiHeader;
  bi.bmiHeader.biWidth = w;
  bi.bmiHeader.biHeight = -h;
  bi.bmiHeader.biPlanes = 1;
  bi.bmiHeader.biBitCount = 32;
  void* bits = nullptr;
  HBITMAP bmp = CreateDIBSection(dc, &bi, DIB_RGB_COLORS, &bits, nullptr, 0);
  HGDIOBJ old = SelectObject(dc, bmp);
  auto* px = static_cast<UINT32*>(bits);
  std::fill(px, px + static_cast<size_t>(w) * h, 0u);
  // Dashes 10 on, 6 off, 3 pixels thick, just outside the area.
  auto dot = [&](int x, int y, int along) {
    if (x < 0 || y < 0 || x >= w || y >= h) return;
    if (along % 16 < 10) px[y * w + x] = 0xFFFF3B30;
  };
  for (int t = 0; t < 3; ++t) {
    for (int x = 0; x < w; ++x) {
      dot(x, t + 1, x);
      dot(x, h - 2 - t, x);
    }
    for (int y = 0; y < h; ++y) {
      dot(t + 1, y, y);
      dot(w - 2 - t, y, y);
    }
  }
  POINT src{0, 0}, at{area->left - pad, area->top - pad};
  SIZE size{w, h};
  BLENDFUNCTION bf{AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
  UpdateLayeredWindow(g_frame, screen, &at, &size, dc, &src, 0, &bf, ULW_ALPHA);
  SelectObject(dc, old);
  DeleteObject(bmp);
  DeleteDC(dc);
  ReleaseDC(nullptr, screen);
  SetWindowPos(g_frame, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
}

// ---------------------------------------------------------------- commands

std::wstring wide(const std::string& s) {
  if (s.empty()) return {};
  const int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
  std::wstring w(static_cast<size_t>(n), L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), w.data(), n);
  return w;
}

// ------------------------------------------------- not answering
// Keepnear's windows (its toolbar, itself) are checked from a thread of
// their own every second. One not answering in time: the pen lets go of
// the mouse at once (operate) and says so in a small window of its own,
// so the computer is never left caught under the screen-wide layer.
struct Watch {
  HWND h;
  DWORD ms;
};
std::vector<Watch> g_watch;
std::mutex g_watchLock;
HWND g_note = nullptr;
std::wstring g_noteText = L"Keepnear's toolbar is not answering. The pen is paused: the computer works as usual.";
std::wstring g_noteReopen = L"Reopen toolbar";
std::wstring g_noteEnd = L"End pen";

void watchLoop() {
  std::set<HWND> hung;
  // When each window was first seen, and since when it has been quiet: a
  // window just started gets 10 s, and only 8 s of quiet counts as stuck
  // (a short pause is not; the note used to flash at every start).
  std::map<HWND, ULONGLONG> seen, quietSince;
  for (;;) {
    Sleep(1000);
    std::vector<Watch> ws;
    {
      std::lock_guard<std::mutex> lock(g_watchLock);
      ws = g_watch;
    }
    for (const auto& w : ws) {
      if (!IsWindow(w.h)) continue;
      DWORD_PTR r = 0;
      bool ok = SendMessageTimeoutW(w.h, WM_NULL, 0, 0, SMTO_ABORTIFHUNG | SMTO_BLOCK, w.ms, &r) != 0;
      // Its program's own "still alive" (the window can answer while the
      // program behind it is stuck).
      if (ok) {
        const auto beat = static_cast<DWORD>(reinterpret_cast<UINT_PTR>(GetPropW(w.h, L"KeepnearBeat")));
        if (beat != 0 && GetTickCount() - beat > w.ms) ok = false;
      }
      const ULONGLONG now = GetTickCount64();
      if (!seen.count(w.h)) seen[w.h] = now;
      if (ok) {
        if (quietSince.count(w.h) && !hung.count(w.h) && now - quietSince[w.h] >= 1500) {
          char b[128];
          std::snprintf(b, sizeof b, "keepnear window %llu quiet for %llu ms (fine again)", static_cast<unsigned long long>(reinterpret_cast<UINT_PTR>(w.h)),
                        static_cast<unsigned long long>(now - quietSince[w.h]));
          logLine(b);
        }
        quietSince.erase(w.h);
      } else if (!quietSince.count(w.h)) {
        quietSince[w.h] = now;
      }
      const bool stuck = !ok && now - seen[w.h] >= 10000 && now - quietSince[w.h] >= 8000;
      if (stuck && hung.insert(w.h).second) {
        wchar_t title[96] = {};
        GetWindowTextW(w.h, title, 96);
        char b[192];
        std::snprintf(b, sizeof b, "keepnear window %llu (%s) quiet for %llu ms", static_cast<unsigned long long>(reinterpret_cast<UINT_PTR>(w.h)),
                      utf8(title).c_str(), static_cast<unsigned long long>(now - quietSince[w.h]));
        logLine(b);
        PostMessageW(g_msg, kHung, 0, reinterpret_cast<LPARAM>(w.h));
      }
      // The toolbar (checked quickly) stays above the drawing layer, so it
      // can always be clicked.
      if (ok && w.ms <= 2000) {
        SetWindowPos(w.h, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_ASYNCWINDOWPOS);
      }
      if (ok && hung.erase(w.h) > 0) PostMessageW(g_msg, kAlive, 0, reinterpret_cast<LPARAM>(w.h));
    }
  }
}

LRESULT CALLBACK noteProc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
  if (msg == WM_COMMAND) {
    const int id = LOWORD(wp);
    if (id == 1) emit("hung reopen");
    if (id == 2) emit("hung end");
    DestroyWindow(h);
    return 0;
  }
  if (msg == WM_CTLCOLORSTATIC) {
    SetBkMode(reinterpret_cast<HDC>(wp), TRANSPARENT);
    return reinterpret_cast<LRESULT>(GetSysColorBrush(COLOR_WINDOW));
  }
  if (msg == WM_DESTROY && h == g_note) g_note = nullptr;
  return DefWindowProcW(h, msg, wp, lp);
}

void showNote() {
  if (g_note) return;
  static bool registered = false;
  HINSTANCE inst = GetModuleHandleW(nullptr);
  if (!registered) {
    WNDCLASSW wc{};
    wc.lpfnWndProc = noteProc;
    wc.hInstance = inst;
    wc.lpszClassName = L"KeepnearPenNote";
    wc.hbrBackground = GetSysColorBrush(COLOR_WINDOW);
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    RegisterClassW(&wc);
    registered = true;
  }
  const double k = GetDpiForSystem() / 96.0;
  auto px = [k](int v) { return static_cast<int>(v * k); };
  MONITORINFO mi{sizeof mi};
  GetMonitorInfoW(MonitorFromPoint(POINT{0, 0}, MONITOR_DEFAULTTOPRIMARY), &mi);
  const int W = px(560), H = px(118);
  const int x = (mi.rcWork.left + mi.rcWork.right - W) / 2, y = mi.rcWork.top + px(40);
  g_note = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW, L"KeepnearPenNote", L"Keepnear", WS_POPUP | WS_BORDER, x, y, W, H, nullptr,
                           nullptr, inst, nullptr);
  if (!g_note) return;
  HFONT font = CreateFontW(-px(15), 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Microsoft YaHei UI");
  HWND t = CreateWindowExW(0, L"STATIC", (L"\u26A0  " + g_noteText).c_str(), WS_CHILD | WS_VISIBLE, px(16), px(14), W - px(32), px(44),
                           g_note, nullptr, inst, nullptr);
  HWND b1 = CreateWindowExW(0, L"BUTTON", g_noteReopen.c_str(), WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON, W - px(16 + 130 + 10 + 170),
                            H - px(48), px(170), px(34), g_note, reinterpret_cast<HMENU>(1), inst, nullptr);
  HWND b2 = CreateWindowExW(0, L"BUTTON", g_noteEnd.c_str(), WS_CHILD | WS_VISIBLE | BS_DEFPUSHBUTTON, W - px(16 + 130), H - px(48),
                            px(130), px(34), g_note, reinterpret_cast<HMENU>(2), inst, nullptr);
  for (HWND c : {t, b1, b2}) SendMessageW(c, WM_SETFONT, reinterpret_cast<WPARAM>(font), TRUE);
  ShowWindow(g_note, SW_SHOWNOACTIVATE);
}

// ------------------------------------------------- right-click panel
// Right click while drawing: every tool, bubble, colour, size and fill
// laid out by the pointer (one click: chosen, closed); on a mark: what to
// do with it. Kept out of recordings. Its names come from LocalRoll
// ("labels", in the order of the L_ numbers below).

enum QLabel {
  L_pen, L_marker, L_line, L_arrow, L_arrow2, L_text, L_number, L_check, L_cross, L_rect, L_ellipse, L_select, L_eraser, L_stamp,
  L_candle, L_b0, L_b1, L_b2, L_b3, L_b4, L_color, L_small, L_medium, L_large, L_f0, L_f1, L_f2, L_undo, L_redo, L_clear, L_board,
  L_shot, L_operate, L_edit, L_copy, L_front, L_delete, L_hint, L_tools, L_bubbles, L_look, L_unpin, L_swap, L_moreStamps, L_starHint,
  L_fade, L_autoReturn, L_perWindow, L_blackboard, L_spot, L_library, L_moreMenu, L_draw, L_end, L_fold, L_addSlot, L_typeHint, L_stamps,
  L_size, L_fillHead, L_deleted, L_swDraw, L_swOperate, L_noteHint,
  L_holdMore, L_noteAll, L_keep, L_unkeep,
  L_edge, L_words, L_wordsAuto,
  L_smallBar, L_flat, L_upright,
  L_recStart, L_recStop, L_recPause, L_recResume, L_cancel, L_clearAsk,
  L_square, L_circle, L_triangle, L_diamond, L_star,
  L_count
};

enum QKind { qTool, qBubble, qColor, qLevel, qFill, qAct, qToggle, qPick, qMoreStamps, qWordInk };
enum QToggle { tFade, tAutoReturn, tPerWindow, tBlack, tNoteAll, tSmallBar, tFlat, tUpright };
// The toolbar's shape, from the panel its fold arrow opens (beta.197).
bool barUpright();
void barShape(int t);
enum QAct { aUndo, aRedo, aClear, aBoard, aShot, aStamp, aCandle, aOperate, aEdit, aCopy, aFront, aDelete };

struct QItem {
  int kind = 0, arg = 0, label = 0;
  D2D1_RECT_F r{};
  std::string id;  // qPick: a slot id (tool name, bubbleN, candle, stamp:…)
};

// ---- the toolbar's common slots (Keepnear keeps the list; see "slots")
struct NamedId {
  std::string id;
  std::wstring name;
  bool kept = false;  // a common slot never pushed off ("!" in "slots")
};
std::vector<NamedId> g_slots;                                       // the 16 (or fewer)
std::vector<NamedId> g_libStamps;                                   // stamps offered in the icon library
std::map<std::string, std::shared_ptr<StampPic>> g_icons;          // stamps' small pictures
std::string g_barStamp;                                             // the stamp slot in use
int g_qMode = 0;                                                    // 0 right-click, 1 size/fill, 2 more, 3 icon library
int g_libReplace = -1;                                              // the library chooses for this slot

const char* const kSlotTools[] = {"pen", "marker", "line", "arrow", "arrow2", "text", "number", "check", "cross", "rect", "ellipse", "select",
                                  "eraser", "candle"};

int toolIndex(const std::string& n) {
  for (int i = 0; i < kToolCount; ++i) {
    if (utf8(kToolNames[i]) == n) return i;
  }
  return -1;
}

bool inSlots(const std::string& id) {
  for (const auto& s : g_slots) {
    if (s.id == id) return true;
  }
  return false;
}

struct QHead {
  int label;
  float y;
};

const UINT32 kQColors[9] = {0xFFFF3B30, 0xFFFF9500, 0xFFFFCC00, 0xFF34C759, 0xFF32D3E6, 0xFF0A84FF, 0xFFBF5AF2, 0xFFFFFFFF, 0xFF000000};

// Where the icons below are drawn (the panel's, the toolbar's).
ID2D1RenderTarget* g_drawRt = nullptr;

std::vector<QItem> g_qItems;
std::vector<QHead> g_qHeads;
float g_qDivider = 0, g_qStatus = 0, g_qW = 0, g_qH = 0, g_qk = 1;
int g_qHover = -1;
bool g_qOnMark = false;
Com<ID2D1HwndRenderTarget> g_qrt;

std::wstring qLabel(int i) {
  if (i >= 0 && i < static_cast<int>(g_labels.size()) && !g_labels[i].empty()) return g_labels[i];
  return L"";
}

void closeQuick() {
  if (!g_quick) return;
  HWND q = g_quick;
  g_quick = nullptr;
  g_qrt.reset();
  DestroyWindow(q);
}

// Which size a mark was drawn at (its line width against the three sizes).
int levelOf(const Mark& m) {
  POINT sp{static_cast<LONG>(m.pts.empty() ? 0 : m.pts[0].x), static_cast<LONG>(m.pts.empty() ? 0 : m.pts[0].y)};
  const float k = dpiScaleAt(sp), w = m.width / std::max(k, 0.1f);
  const float ws[] = {3, 6, 12};
  int best = 0;
  for (int i = 1; i < 3; ++i) {
    if (std::fabs(ws[i] - w) < std::fabs(ws[best] - w)) best = i;
  }
  return best;
}

// Laid out in DIPs (times g_qk when drawn).
// Tool groups (see "tool groups" below).
const std::vector<std::vector<std::string>> kGroups = {
    {"select"}, {"pen", "marker"}, {"line", "arrow", "arrow2"}, {"rect", "ellipse", "square", "circle", "triangle", "diamond", "star"},
    {"bubble0", "bubble1", "bubble2", "bubble3", "bubble4"}, {"text"}, {"check", "cross", "number"}, {}, {"eraser"}};
constexpr int kGroupMark = 6, kGroupStamp = 7, kGroupEraser = 8;
std::string g_groupFace[9] = {"select", "pen", "arrow", "rect", "bubble1", "text", "number", "", "eraser"};
int g_qGroup = -1;
bool slotLit(const std::string& id);

void layoutQuick() {
  g_qItems.clear();
  g_qHeads.clear();
  const float cell = 34, gap = 4, pad = 10, head = 18;
  float y = pad;
  auto row = [&](std::initializer_list<QItem> items) {
    float x = pad;
    for (auto it : items) {
      it.r = D2D1::RectF(x, y, x + cell, y + cell);
      g_qItems.push_back(it);
      x += cell + gap;
    }
    y += cell + gap;
  };
  auto heading = [&](int label) {
    g_qHeads.push_back({label, y});
    y += head;
  };
  // Rows of up to nine, wrapping.
  auto flow = [&](const std::vector<QItem>& items) {
    const int per = 9;
    float x = pad;
    int n = 0;
    for (auto it : items) {
      const float w = it.kind == qMoreStamps ? cell * 3 + gap * 2 : cell;
      if (n > 0 && (n % per == 0 || x + w > pad + per * (cell + gap))) {
        x = pad;
        y += cell + gap;
        n = 0;
      }
      it.r = D2D1::RectF(x, y, x + w, y + cell);
      g_qItems.push_back(it);
      x += w + gap;
      n += it.kind == qMoreStamps ? 3 : 1;
    }
    if (!items.empty()) y += cell + gap;
  };
  g_qDivider = 0;
  const Mark* sel = findMark(g_selected);
  // Thickness, then fill, each on its own row (fill: boxes, ovals, bubbles).
  auto looks = [&](bool fill) {
    heading(L_size);
    row({{qLevel, 0, L_small}, {qLevel, 1, L_medium}, {qLevel, 2, L_large}});
    if (fill) {
      heading(L_fillHead);
      row({{qFill, 0, L_f0}, {qFill, 1, L_f1}, {qFill, 2, L_f2}});
    }
  };
  // A bubble's words: their own colour, or as its edge (beta.196). Cyan
  // left out so the row fits.
  auto words = [&]() {
    heading(L_words);
    row({{qWordInk, 0, L_words}, {qWordInk, 1, L_words}, {qWordInk, 2, L_words}, {qWordInk, 3, L_words}, {qWordInk, 5, L_words}, {qWordInk, 6, L_words},
         {qWordInk, 7, L_words}, {qWordInk, 8, L_words}, {qWordInk, -1, L_wordsAuto}});
  };
  if (g_qMode == 1) {
    looks(true);
  } else if (g_qMode == 4 && g_qGroup >= 0 && g_qGroup < 9) {
    // A tool group's others.
    std::vector<QItem> picks;
    auto pick = [&](const std::string& id) {
      QItem it;
      it.kind = qPick;
      it.id = id;
      picks.push_back(it);
    };
    if (g_qGroup == kGroupStamp) {
      int n = 0;
      for (const auto& st : g_libStamps) {
        if (n++ >= 8) break;
        pick(st.id);
      }
      pick("candle");
      QItem more;
      more.kind = qMoreStamps;
      more.label = L_moreStamps;
      picks.push_back(more);
    } else {
      for (const auto& id : kGroups[g_qGroup]) pick(id);
      if (g_qGroup == kGroupEraser) picks.push_back({qAct, aClear, L_clear});
    }
    flow(picks);
    if (g_qGroup == kGroupMark) {
      QItem it;
      it.kind = qToggle;
      it.arg = tNoteAll;
      it.label = L_noteAll;
      it.r = D2D1::RectF(pad, y, pad + 230, y + 30);
      g_qItems.push_back(it);
      y += 32;
    }
  } else if (g_qMode == 5) {
    const bool bub = sel ? sel->tool == kBubble : g_tool == kBubble;
    if (bub) heading(L_edge);
    row({{qColor, 0, L_color}, {qColor, 1, L_color}, {qColor, 2, L_color}, {qColor, 3, L_color}, {qColor, 4, L_color},
         {qColor, 5, L_color}, {qColor, 6, L_color}, {qColor, 7, L_color}, {qColor, 8, L_color}});
    if (bub) words();
  } else if (g_qMode == 6) {
    // The fold arrow: small, flat or upright.
    for (int t : {tSmallBar, tFlat, tUpright}) {
      QItem it;
      it.kind = qToggle;
      it.arg = t;
      it.label = t == tSmallBar ? L_smallBar : t == tFlat ? L_flat : L_upright;
      it.r = D2D1::RectF(pad, y, pad + 200, y + 30);
      g_qItems.push_back(it);
      y += 32;
    }
  } else if (g_qMode == 2) {
    for (int t : {tFade, tAutoReturn, tPerWindow, tBlack}) {
      QItem it;
      it.kind = qToggle;
      it.arg = t;
      it.label = t == tFade ? L_fade : t == tAutoReturn ? L_autoReturn : t == tPerWindow ? L_perWindow : L_blackboard;
      it.r = D2D1::RectF(pad, y, pad + 250, y + 30);
      g_qItems.push_back(it);
      y += 32;
    }
  } else if (g_qMode == 3) {
    std::vector<QItem> tools, bubbles, stamps;
    for (const char* t : kSlotTools) {
      QItem it;
      it.kind = qPick;
      it.id = t;
      tools.push_back(it);
    }
    for (int k = 0; k < 5; ++k) {
      QItem it;
      it.kind = qPick;
      it.id = "bubble" + std::to_string(k);
      bubbles.push_back(it);
    }
    for (const auto& st : g_libStamps) {
      QItem it;
      it.kind = qPick;
      it.id = st.id;
      stamps.push_back(it);
    }
    QItem more;
    more.kind = qMoreStamps;
    more.label = L_moreStamps;
    stamps.push_back(more);
    heading(L_tools);
    flow(tools);
    heading(L_bubbles);
    flow(bubbles);
    heading(L_stamps);
    flow(stamps);
  } else if (g_qOnMark && sel) {
    if (sel->tool == kBubble) heading(L_edge);
    row({{qColor, 0, L_color}, {qColor, 1, L_color}, {qColor, 2, L_color}, {qColor, 3, L_color}, {qColor, 4, L_color},
         {qColor, 5, L_color}, {qColor, 6, L_color}, {qColor, 7, L_color}, {qColor, 8, L_color}});
    if (sel->tool == kBubble) words();
    looks(sel->tool == kRect || sel->tool == kEllipse || sel->tool == kBubble || polyShape(sel->tool));
    if (sel->tool == kBubble) {
      heading(L_bubbles);
      row({{qBubble, 0, L_b0}, {qBubble, 1, L_b1}, {qBubble, 2, L_b2}, {qBubble, 3, L_b3}, {qBubble, 4, L_b4}});
    }
    g_qDivider = y + 2;
    y += 8;
    if (sel->tool == kText || sel->tool == kBubble) {
      row({{qAct, aEdit, L_edit}, {qAct, aCopy, L_copy}, {qAct, aFront, L_front}, {qAct, aDelete, L_delete}});
    } else {
      row({{qAct, aCopy, L_copy}, {qAct, aFront, L_front}, {qAct, aDelete, L_delete}});
    }
  } else {
    heading(L_tools);
    row({{qTool, kPen, L_pen}, {qTool, kMarker, L_marker}, {qTool, kLine, L_line}, {qTool, kArrow, L_arrow}, {qTool, kArrow2, L_arrow2},
         {qTool, kText, L_text}, {qTool, kNumber, L_number}, {qTool, kCheck, L_check}, {qTool, kCross, L_cross}});
    row({{qTool, kRect, L_rect}, {qTool, kEllipse, L_ellipse}, {qTool, kSelect, L_select}, {qTool, kEraser, L_eraser},
         {qAct, aStamp, L_stamp}, {qAct, aCandle, L_candle}});
    heading(L_bubbles);
    row({{qBubble, 0, L_b0}, {qBubble, 1, L_b1}, {qBubble, 2, L_b2}, {qBubble, 3, L_b3}, {qBubble, 4, L_b4}});
    heading(g_tool == kBubble ? L_edge : L_color);
    row({{qColor, 0, L_color}, {qColor, 1, L_color}, {qColor, 2, L_color}, {qColor, 3, L_color}, {qColor, 4, L_color},
         {qColor, 5, L_color}, {qColor, 6, L_color}, {qColor, 7, L_color}, {qColor, 8, L_color}});
    if (g_tool == kBubble) words();
    looks(true);
    g_qDivider = y + 2;
    y += 8;
    row({{qAct, aUndo, L_undo}, {qAct, aRedo, L_redo}, {qAct, aClear, L_clear}, {qAct, aBoard, L_board}, {qAct, aShot, L_shot}});
    // Back to operating the computer: at the far right.
    auto& last = g_qItems.emplace_back();
    last.kind = qAct;
    last.arg = aOperate;
    last.label = L_operate;
    const float x = pad + 8 * (cell + gap);
    last.r = D2D1::RectF(x, y - cell - gap, x + cell, y - gap);
  }
  float right = 0;
  for (const auto& it : g_qItems) right = std::max(right, it.r.right);
  g_qW = g_qMode == 0 || g_qMode == 3 ? pad * 2 + 9 * cell + 8 * gap : std::max(right + pad, 150.0f);
  g_qStatus = y;
  g_qH = g_qMode == 2 || g_qMode == 6 ? y + pad - 2 : y + 22 + pad - 4;
}

bool qLit(const QItem& it) {
  const Mark* sel = g_qOnMark ? findMark(g_selected) : nullptr;
  switch (it.kind) {
    case qTool:
      return !sel && g_tool == it.arg;
    case qBubble:
      return sel ? sel->bubble == it.arg : (g_tool == kBubble && g_bubble == it.arg);
    case qColor:
      return (sel ? sel->argb : g_color) == kQColors[it.arg];
    case qWordInk: {
      const Mark* b = findMark(g_selected);
      const UINT32 w = b && b->tool == kBubble ? b->textArgb : g_wordArgb;
      return it.arg < 0 ? w == 0 : w == kQColors[it.arg];
    }
    case qLevel:
      return sel ? levelOf(*sel) == it.arg : g_level == it.arg;
    case qFill:
      return sel ? sel->fill == it.arg : g_fill == it.arg;
    case qAct:
      return it.arg == aBoard && g_board != 0;
    case qToggle:
      if (it.arg == tSmallBar) return false;
      if (it.arg == tFlat || it.arg == tUpright) return (it.arg == tUpright) == barUpright();
      return it.arg == tNoteAll ? g_noteAll : it.arg == tFade ? g_fade : it.arg == tAutoReturn ? g_autoReturn : it.arg == tPerWindow ? g_perWindow : g_board == 2;
    case qPick:
      return g_qMode == 4 && slotLit(it.id);
    default:
      return false;
  }
}

bool qEnabled(const QItem& it) {
  if (it.kind != qAct) return true;
  if (it.arg == aUndo) return !sheet().undo.empty();
  if (it.arg == aRedo) return !sheet().redo.empty();
  if (it.arg == aClear) return !sheet().marks.empty();
  return true;
}

// A Segoe MDL2 Assets icon.
void qGlyph(wchar_t g, D2D1_RECT_F r, ID2D1Brush* br) {
  Com<IDWriteTextFormat> f;
  g_dw->CreateTextFormat(L"Segoe MDL2 Assets", nullptr, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL,
                         16 * g_qk, L"", f.put());
  if (!f) return;
  f->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_CENTER);
  f->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
  g_drawRt->DrawText(&g, 1, f.p, r, br);
}

void qWord(const wchar_t* t, D2D1_RECT_F r, ID2D1Brush* br, float size, bool bold = true) {
  Com<IDWriteTextFormat> f;
  g_dw->CreateTextFormat(L"Segoe UI", nullptr, bold ? DWRITE_FONT_WEIGHT_BOLD : DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STYLE_NORMAL,
                         DWRITE_FONT_STRETCH_NORMAL, size, L"", f.put());
  if (!f) return;
  f->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_CENTER);
  f->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
  g_drawRt->DrawText(t, static_cast<UINT32>(wcslen(t)), f.p, r, br);
}

// One item's picture, in its cell (pixels).
// ---- icons as Keepnear draws them (beta.197): Keepnear's own icon font
// (its file and each icon's letter are sent: "iconfont", "iconmap"), so
// the pen's toolbar and panels look like the file editor's. Not loaded
// (an old Windows): the drawn icons below.
Com<IDWriteFontCollection1> g_iconFonts;
std::wstring g_iconFamily;
std::map<std::string, UINT32> g_iconCodes;

void loadIconFont(const std::wstring& path) {
  g_iconFonts.reset();
  g_iconFamily.clear();
  Com<IDWriteFactory5> f5;
  if (!g_dw || FAILED(g_dw->QueryInterface(__uuidof(IDWriteFactory5), reinterpret_cast<void**>(f5.put()))) || !f5) return;
  Com<IDWriteFontSetBuilder1> b;
  Com<IDWriteFontFile> file;
  Com<IDWriteFontSet> set;
  if (FAILED(f5->CreateFontSetBuilder(b.put())) || !b) return;
  if (FAILED(f5->CreateFontFileReference(path.c_str(), nullptr, file.put())) || !file) return;
  if (FAILED(b->AddFontFile(file.p)) || FAILED(b->CreateFontSet(set.put())) || !set) return;
  if (FAILED(f5->CreateFontCollectionFromFontSet(set.p, g_iconFonts.put())) || !g_iconFonts) return;
  Com<IDWriteFontFamily> fam;
  Com<IDWriteLocalizedStrings> names;
  if (g_iconFonts->GetFontFamilyCount() == 0 || FAILED(g_iconFonts->GetFontFamily(0, fam.put())) || !fam ||
      FAILED(fam->GetFamilyNames(names.put())) || !names) {
    g_iconFonts.reset();
    return;
  }
  UINT32 len = 0;
  names->GetStringLength(0, &len);
  std::wstring n(len + 1, L'\0');
  names->GetString(0, n.data(), len + 1);
  n.resize(len);
  g_iconFamily = n;
  logLine("icon font: " + utf8(n));
}

// "pen=e3c9,undo=e166,…"
void setIconCodes(const std::string& arg) {
  g_iconCodes.clear();
  size_t at = 0;
  while (at < arg.size()) {
    size_t end = arg.find(',', at);
    if (end == std::string::npos) end = arg.size();
    const std::string one = arg.substr(at, end - at);
    const size_t eq = one.find('=');
    if (eq != std::string::npos) g_iconCodes[one.substr(0, eq)] = static_cast<UINT32>(std::strtoul(one.substr(eq + 1).c_str(), nullptr, 16));
    at = end + 1;
  }
}

// [key]'s icon from Keepnear's font, if there is one.
bool fontIcon(const std::string& key, D2D1_RECT_F r, ID2D1Brush* ink) {
  if (!g_iconFonts || g_iconFamily.empty() || !g_drawRt) return false;
  const auto f = g_iconCodes.find(key);
  if (f == g_iconCodes.end() || !f->second) return false;
  const float size = std::min(r.right - r.left, r.bottom - r.top) * 0.62f;
  Com<IDWriteTextFormat> fmt;
  if (FAILED(g_dw->CreateTextFormat(g_iconFamily.c_str(), g_iconFonts.p, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STYLE_NORMAL,
                                    DWRITE_FONT_STRETCH_NORMAL, size, L"", fmt.put())) || !fmt) {
    return false;
  }
  fmt->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_CENTER);
  fmt->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
  // One letter (above U+FFFF: two halves).
  std::wstring g;
  const UINT32 c = f->second;
  if (c > 0xFFFF) {
    g += static_cast<wchar_t>(0xD800 + ((c - 0x10000) >> 10));
    g += static_cast<wchar_t>(0xDC00 + ((c - 0x10000) & 0x3FF));
  } else {
    g += static_cast<wchar_t>(c);
  }
  g_drawRt->DrawText(g.c_str(), static_cast<UINT32>(g.size()), fmt.p, r, ink, D2D1_DRAW_TEXT_OPTIONS_NO_SNAP);
  return true;
}

void qIcon(const QItem& it, D2D1_RECT_F r, ID2D1SolidColorBrush* ink, bool lit) {
  {
    // Keepnear's own icons first (tools; undo, redo, clear).
    std::string key;
    if (it.kind == qTool && it.arg >= 0 && it.arg < kToolCount) key = utf8(kToolNames[it.arg]);
    if (it.kind == qAct) key = it.arg == aUndo ? "undo" : it.arg == aRedo ? "redo" : it.arg == aClear ? "clear" : it.arg == aCandle ? "candle" : it.arg == aStamp ? "stamp" : "";
    if (!key.empty() && fontIcon(key, r, ink)) return;
  }
  const float k = g_qk, cx = (r.left + r.right) / 2, cy = (r.top + r.bottom) / 2, u = 8 * k;
  auto P = [&](float x, float y) { return D2D1::Point2F(cx + x * u, cy + y * u); };
  Com<ID2D1StrokeStyle> round = roundStroke();
  const float sw = 1.8f * k;
  auto path = [&](std::initializer_list<D2D1_POINT_2F> ps, bool closed, bool fill) {
    Com<ID2D1PathGeometry> g;
    g_d2d->CreatePathGeometry(g.put());
    if (!g) return;
    Com<ID2D1GeometrySink> s;
    g->Open(s.put());
    auto i = ps.begin();
    s->BeginFigure(*i, fill ? D2D1_FIGURE_BEGIN_FILLED : D2D1_FIGURE_BEGIN_HOLLOW);
    for (++i; i != ps.end(); ++i) s->AddLine(*i);
    s->EndFigure(closed ? D2D1_FIGURE_END_CLOSED : D2D1_FIGURE_END_OPEN);
    s->Close();
    if (fill) g_drawRt->FillGeometry(g.p, ink);
    g_drawRt->DrawGeometry(g.p, ink, sw, round.p);
  };
  auto head = [&](D2D1_POINT_2F from, D2D1_POINT_2F to) {
    const float ang = std::atan2(to.y - from.y, to.x - from.x), len = 0.6f * u;
    for (float s : {1.0f, -1.0f}) {
      const float t = ang + kPi + s * 0.5f;
      g_drawRt->DrawLine(to, D2D1::Point2F(to.x + len * std::cos(t), to.y + len * std::sin(t)), ink, sw, round.p);
    }
  };
  switch (it.kind) {
    case qTool:
      switch (it.arg) {
        case kPen: {
          Com<ID2D1PathGeometry> g;
          g_d2d->CreatePathGeometry(g.put());
          if (g) {
            Com<ID2D1GeometrySink> s;
            g->Open(s.put());
            s->BeginFigure(P(-0.9f, 0.4f), D2D1_FIGURE_BEGIN_HOLLOW);
            s->AddBezier(D2D1::BezierSegment(P(-0.4f, -0.9f), P(0.1f, 0.9f), P(0.9f, -0.4f)));
            s->EndFigure(D2D1_FIGURE_END_OPEN);
            s->Close();
            g_drawRt->DrawGeometry(g.p, ink, sw, round.p);
          }
          break;
        }
        case kMarker: {
          const float o = ink->GetOpacity();
          ink->SetOpacity(o * 0.45f);
          g_drawRt->DrawLine(P(-0.8f, 0.3f), P(0.8f, -0.3f), ink, 5 * k, round.p);
          ink->SetOpacity(o);
          break;
        }
        case kLine:
          g_drawRt->DrawLine(P(-0.8f, 0.7f), P(0.8f, -0.7f), ink, sw, round.p);
          break;
        case kArrow:
          g_drawRt->DrawLine(P(-0.8f, 0.7f), P(0.8f, -0.7f), ink, sw, round.p);
          head(P(-0.8f, 0.7f), P(0.8f, -0.7f));
          break;
        case kArrow2:
          g_drawRt->DrawLine(P(-0.9f, 0), P(0.9f, 0), ink, sw, round.p);
          head(P(-0.9f, 0), P(0.9f, 0));
          head(P(0.9f, 0), P(-0.9f, 0));
          break;
        case kText:
          qWord(L"A", r, ink, 17 * k);
          break;
        case kNumber: {
          g_drawRt->FillEllipse(D2D1::Ellipse(P(0, 0), 0.85f * u, 0.85f * u), ink);
          Com<ID2D1SolidColorBrush> w;
          g_drawRt->CreateSolidColorBrush(lit ? D2D1::ColorF(0x2F6BFF) : D2D1::ColorF(1, 1, 1, 1), w.put());
          if (w) qWord(L"1", r, w.p, 11 * k);
          break;
        }
        case kCheck:
          path({P(-0.7f, 0), P(-0.2f, 0.55f), P(0.75f, -0.6f)}, false, false);
          break;
        case kCross:
          g_drawRt->DrawLine(P(-0.6f, -0.6f), P(0.6f, 0.6f), ink, sw, round.p);
          g_drawRt->DrawLine(P(0.6f, -0.6f), P(-0.6f, 0.6f), ink, sw, round.p);
          break;
        case kRect:
          g_drawRt->DrawRectangle(D2D1::RectF(cx - 0.85f * u, cy - 0.6f * u, cx + 0.85f * u, cy + 0.6f * u), ink, sw);
          break;
        case kEllipse:
          g_drawRt->DrawEllipse(D2D1::Ellipse(P(0, 0), 0.9f * u, 0.65f * u), ink, sw);
          break;
        case kSquare:
          g_drawRt->DrawRectangle(D2D1::RectF(cx - 0.7f * u, cy - 0.7f * u, cx + 0.7f * u, cy + 0.7f * u), ink, sw);
          break;
        case kCircle:
          g_drawRt->DrawEllipse(D2D1::Ellipse(P(0, 0), 0.75f * u, 0.75f * u), ink, sw);
          break;
        case kTriangle:
          path({P(0, -0.8f), P(0.85f, 0.7f), P(-0.85f, 0.7f)}, true, false);
          break;
        case kDiamond:
          path({P(0, -0.85f), P(0.8f, 0), P(0, 0.85f), P(-0.8f, 0)}, true, false);
          break;
        case kStar: {
          std::vector<D2D1_POINT_2F> v = polyOf(kStar, P(-0.9f, -0.9f), P(0.9f, 0.9f));
          for (size_t i = 0; i < v.size(); ++i) g_drawRt->DrawLine(v[i], v[(i + 1) % v.size()], ink, sw * 0.8f, round.p);
          break;
        }
        case kSelect:
          path({P(-0.45f, -0.85f), P(-0.45f, 0.6f), P(-0.1f, 0.25f), P(0.2f, 0.85f), P(0.42f, 0.74f), P(0.12f, 0.15f), P(0.55f, 0.15f)}, true, true);
          break;
        case kEraser:
          qGlyph(0xE75C, r, ink);
          break;
      }
      break;
    case qBubble: {
      Mark m;
      m.tool = kBubble;
      m.bubble = it.arg;
      m.pts = {P(-0.9f, -0.8f), P(0.9f, 0.3f), P(-0.45f, 0.95f)};
      std::vector<D2D1_ELLIPSE> dots;
      auto g = bubbleGeometry(m, &dots);
      if (g) g_drawRt->DrawGeometry(g.p, ink, 1.5f * k, round.p);
      for (const auto& d : dots) g_drawRt->DrawEllipse(d, ink, 1.5f * k);
      break;
    }
    case qWordInk: {
      // A colour with an "A" on it; "as the edge": the letter alone.
      Com<ID2D1SolidColorBrush> c, ring;
      g_drawRt->CreateSolidColorBrush(D2D1::ColorF(0xD7DDEA), ring.put());
      if (it.arg >= 0) {
        g_drawRt->CreateSolidColorBrush(colorOf(kQColors[it.arg]), c.put());
        if (c) g_drawRt->FillRoundedRectangle(D2D1::RoundedRect(D2D1::RectF(cx - 0.9f * u, cy - 0.9f * u, cx + 0.9f * u, cy + 0.9f * u), 0.3f * u, 0.3f * u), c.p);
      }
      if (ring) g_drawRt->DrawRoundedRectangle(D2D1::RoundedRect(D2D1::RectF(cx - 0.9f * u, cy - 0.9f * u, cx + 0.9f * u, cy + 0.9f * u), 0.3f * u, 0.3f * u), ring.p, 1.5f * k);
      const UINT32 bg = it.arg >= 0 ? kQColors[it.arg] : 0xFFFFFFFF;
      const float r0 = ((bg >> 16) & 0xFF) / 255.0f, g0 = ((bg >> 8) & 0xFF) / 255.0f, b0 = (bg & 0xFF) / 255.0f;
      Com<ID2D1SolidColorBrush> letter;
      g_drawRt->CreateSolidColorBrush(D2D1::ColorF(0.2126f * r0 + 0.7152f * g0 + 0.0722f * b0 > 0.6f ? 0x33415C : 0xFFFFFF), letter.put());
      if (letter) {
        // "A": two slants and a bar.
        g_drawRt->DrawLine(P(-0.45f, 0.55f), P(0, -0.55f), letter.p, 1.6f * k);
        g_drawRt->DrawLine(P(0, -0.55f), P(0.45f, 0.55f), letter.p, 1.6f * k);
        g_drawRt->DrawLine(P(-0.25f, 0.15f), P(0.25f, 0.15f), letter.p, 1.6f * k);
      }
      break;
    }
    case qColor: {
      Com<ID2D1SolidColorBrush> c, ring;
      g_drawRt->CreateSolidColorBrush(colorOf(kQColors[it.arg]), c.put());
      g_drawRt->CreateSolidColorBrush(D2D1::ColorF(0xD7DDEA), ring.put());
      if (c) g_drawRt->FillEllipse(D2D1::Ellipse(P(0, 0), 0.95f * u, 0.95f * u), c.p);
      if (ring) g_drawRt->DrawEllipse(D2D1::Ellipse(P(0, 0), 0.95f * u, 0.95f * u), ring.p, 1.5f * k);
      break;
    }
    case qLevel: {
      const float rad = (2.5f + it.arg * 2.5f) * k;
      g_drawRt->FillEllipse(D2D1::Ellipse(P(0, 0), rad, rad), ink);
      break;
    }
    case qFill: {
      const auto b = D2D1::RectF(cx - 0.85f * u, cy - 0.6f * u, cx + 0.85f * u, cy + 0.6f * u);
      if (it.arg) {
        const float o = ink->GetOpacity();
        ink->SetOpacity(o * (it.arg == 1 ? 0.35f : 1.0f));
        g_drawRt->FillRectangle(b, ink);
        ink->SetOpacity(o);
      }
      g_drawRt->DrawRectangle(b, ink, sw);
      break;
    }
    case qAct:
      switch (it.arg) {
        case aUndo:
          qGlyph(0xE7A7, r, ink);
          break;
        case aRedo:
          qGlyph(0xE7A6, r, ink);
          break;
        case aClear:
        case aDelete:
          qGlyph(0xE74D, r, ink);
          break;
        case aShot:
          qGlyph(0xE722, r, ink);
          break;
        case aEdit:
          qGlyph(0xE70F, r, ink);
          break;
        case aCopy:
          qGlyph(0xE8C8, r, ink);
          break;
        case aBoard:
          g_drawRt->DrawRectangle(D2D1::RectF(cx - 0.9f * u, cy - 0.8f * u, cx + 0.9f * u, cy + 0.35f * u), ink, sw);
          g_drawRt->DrawLine(P(0, 0.35f), P(0, 0.9f), ink, sw, round.p);
          g_drawRt->DrawLine(P(-0.45f, 0.9f), P(0.45f, 0.9f), ink, sw, round.p);
          break;
        case aOperate: {
          // A mouse: back to operating the computer.
          Com<ID2D1RoundedRectangleGeometry> g;
          g_d2d->CreateRoundedRectangleGeometry(D2D1::RoundedRect(D2D1::RectF(cx - 0.5f * u, cy - 0.85f * u, cx + 0.5f * u, cy + 0.85f * u), 0.5f * u, 0.5f * u),
                                                g.put());
          if (g) g_drawRt->DrawGeometry(g.p, ink, sw);
          g_drawRt->DrawLine(P(0, -0.85f), P(0, -0.2f), ink, sw, round.p);
          break;
        }
        case aFront:
          g_drawRt->DrawRectangle(D2D1::RectF(cx - 0.85f * u, cy - 0.85f * u, cx + 0.25f * u, cy + 0.25f * u), ink, sw);
          g_drawRt->FillRectangle(D2D1::RectF(cx - 0.25f * u, cy - 0.25f * u, cx + 0.85f * u, cy + 0.85f * u), ink);
          break;
        case aStamp:
          path({P(0, -0.95f), P(0.27f, -0.3f), P(0.95f, -0.3f), P(0.4f, 0.12f), P(0.6f, 0.85f), P(0, 0.42f), P(-0.6f, 0.85f), P(-0.4f, 0.12f),
                P(-0.95f, -0.3f), P(-0.27f, -0.3f)},
               true, false);
          break;
        case aCandle:
          g_drawRt->DrawLine(P(-0.45f, -0.9f), P(-0.45f, 0.6f), ink, 1.2f * k);
          g_drawRt->FillRectangle(D2D1::RectF(cx - 0.7f * u, cy - 0.5f * u, cx - 0.2f * u, cy + 0.3f * u), ink);
          g_drawRt->DrawLine(P(0.45f, -0.5f), P(0.45f, 0.95f), ink, 1.2f * k);
          g_drawRt->DrawRectangle(D2D1::RectF(cx + 0.2f * u, cy - 0.15f * u, cx + 0.7f * u, cy + 0.6f * u), ink, 1.2f * k);
          break;
      }
      break;
  }
}


// ---- slot ids: a tool's name, bubble0…bubble4, candle, stamp:<id>

int toolLabel(int t) {
  switch (t) {
    case kPen: return L_pen;
    case kMarker: return L_marker;
    case kLine: return L_line;
    case kArrow: return L_arrow;
    case kArrow2: return L_arrow2;
    case kText: return L_text;
    case kNumber: return L_number;
    case kCheck: return L_check;
    case kCross: return L_cross;
    case kRect: return L_rect;
    case kEllipse: return L_ellipse;
    case kSquare: return L_square;
    case kCircle: return L_circle;
    case kTriangle: return L_triangle;
    case kDiamond: return L_diamond;
    case kStar: return L_star;
    case kSelect: return L_select;
    case kEraser: return L_eraser;
    case kCandle: return L_candle;
    default: return L_pen;
  }
}

bool isStampId(const std::string& id) { return id.rfind("stamp:", 0) == 0; }

int bubbleOf(const std::string& id) { return id.size() == 7 && id.rfind("bubble", 0) == 0 ? id[6] - '0' : -1; }

std::wstring slotName(const std::string& id) {
  if (isStampId(id)) {
    for (const auto& v : {&g_slots, &g_libStamps}) {
      for (const auto& n : *v) {
        if (n.id == id && !n.name.empty()) return n.name;
      }
    }
    return qLabel(L_stamp);
  }
  const int b = bubbleOf(id);
  if (b >= 0) return qLabel(L_b0 + b);
  const int t = toolIndex(id);
  return t >= 0 ? qLabel(toolLabel(t)) : L"";
}

bool slotLit(const std::string& id) {
  if (isStampId(id)) return g_tool == kStamp && g_barStamp == id;
  const int b = bubbleOf(id);
  if (b >= 0) return g_tool == kBubble && g_bubble == b;
  return toolIndex(id) == g_tool;
}

// A picture fitted in [r] (its bitmap made for the target in use).
void drawPicIn(StampPic* pic, D2D1_RECT_F r) {
  if (!pic || !g_drawRt) return;
  if (pic->gen != g_drawGen || !pic->bmp) {
    if (pic->bmp) pic->bmp->Release();
    pic->bmp = nullptr;
    g_drawRt->CreateBitmap(D2D1::SizeU(pic->w, pic->h), pic->px.data(), pic->w * 4,
                           D2D1::BitmapProperties(D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED)), &pic->bmp);
    pic->gen = g_drawGen;
  }
  if (!pic->bmp) return;
  const float bw = r.right - r.left, bh = r.bottom - r.top, a = pic->aspect > 0 ? pic->aspect : 1;
  const float w = std::min(bw, bh * a), h = w / a, cx = (r.left + r.right) / 2, cy = (r.top + r.bottom) / 2;
  g_drawRt->DrawBitmap(pic->bmp, D2D1::RectF(cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2), 1, D2D1_BITMAP_INTERPOLATION_MODE_LINEAR);
}

void slotIcon(const std::string& id, D2D1_RECT_F r, ID2D1SolidColorBrush* ink, bool lit) {
  QItem it;
  if (isStampId(id)) {
    auto f = g_icons.find(id);
    const float d = 4 * g_qk;
    if (f != g_icons.end() && f->second) {
      drawPicIn(f->second.get(), D2D1::RectF(r.left + d, r.top + d, r.right - d, r.bottom - d));
      return;
    }
    it.kind = qAct;
    it.arg = aStamp;
  } else if (bubbleOf(id) >= 0) {
    it.kind = qBubble;
    it.arg = bubbleOf(id);
  } else if (id == "candle") {
    it.kind = qAct;
    it.arg = aCandle;
  } else {
    it.kind = qTool;
    it.arg = toolIndex(id);
  }
  qIcon(it, r, ink, lit);
}

void useSlot(const std::string& id);

// ---- tool groups (as in Photoshop): a click uses the tool shown, a hold
// (0.35 s) or a right-click opens the group's others; the one chosen is
// shown from then on (Keepnear keeps it, see "faces"). The groups never
// change; the common slots below them are for anything else.

int groupOf(const std::string& id) {
  if (id.empty()) return -1;
  if (isStampId(id) || id == "candle") return kGroupStamp;
  for (int g = 0; g < static_cast<int>(kGroups.size()); ++g) {
    for (const auto& t : kGroups[g]) {
      if (t == id) return g;
    }
  }
  return -1;
}

// The tool in use as a slot id (tool name, bubbleN, stamp:…, candle).
std::string currentSlotId() {
  if (g_tool == kStamp) return g_barStamp;
  if (g_tool == kBubble) return "bubble" + std::to_string(g_bubble);
  return g_tool >= 0 && g_tool < kToolCount ? utf8(kToolNames[g_tool]) : "";
}

std::string groupFace(int g) {
  if (g < 0 || g >= 9) return "";
  if (!g_groupFace[g].empty()) return g_groupFace[g];
  if (g == kGroupStamp) return g_libStamps.empty() ? "candle" : g_libStamps.front().id;
  return kGroups[g].empty() ? "" : kGroups[g].front();
}

// The tool in use shown on its group (Keepnear told when it changes).
void followFace() {
  const std::string id = currentSlotId();
  const int g = groupOf(id);
  if (g < 0 || g_groupFace[g] == id) return;
  g_groupFace[g] = id;
  emit("bar face " + std::to_string(g) + " " + id);
}

void setFaces(const std::string& arg) {
  size_t at = 0;
  for (int g = 0; g < 9 && at <= arg.size(); ++g) {
    const size_t tab = arg.find('\t', at);
    const std::string one = arg.substr(at, tab == std::string::npos ? std::string::npos : tab - at);
    if (groupOf(one) == g) g_groupFace[g] = one;
    if (tab == std::string::npos) break;
    at = tab + 1;
  }
  if (g_bar) InvalidateRect(g_bar, nullptr, FALSE);
}

// A small "more inside" corner (bottom right of [r]).
void moreCorner(D2D1_RECT_F r, ID2D1SolidColorBrush* br, float k) {
  for (int i = 0; i < 4; ++i) {
    const float y = r.bottom - (3 + i) * k;
    g_drawRt->DrawLine(D2D1::Point2F(r.right - (3 + 4 - i) * k, y), D2D1::Point2F(r.right - 3 * k, y), br, 1.0f * k);
  }
}

void paintQuick() {
  if (!g_quick) return;
  RECT rc;
  GetClientRect(g_quick, &rc);
  const D2D1_SIZE_U size = D2D1::SizeU(static_cast<UINT32>(rc.right), static_cast<UINT32>(rc.bottom));
  if (!g_qrt) {
    g_d2d->CreateHwndRenderTarget(D2D1::RenderTargetProperties(D2D1_RENDER_TARGET_TYPE_DEFAULT, D2D1::PixelFormat(), 96, 96),
                                  D2D1::HwndRenderTargetProperties(g_quick, size), g_qrt.put());
    g_qGen = ++g_rtSerial;
  }
  if (!g_qrt) return;
  const float k = g_qk;
  g_drawRt = g_qrt.p;
  g_drawGen = g_qGen;
  g_qrt->BeginDraw();
  g_qrt->Clear(D2D1::ColorF(1, 1, 1, 1));
  Com<ID2D1SolidColorBrush> ink, white, cellBg, hoverBg, blue, muted, line;
  g_qrt->CreateSolidColorBrush(D2D1::ColorF(0x33415C), ink.put());
  g_qrt->CreateSolidColorBrush(D2D1::ColorF(1, 1, 1, 1), white.put());
  g_qrt->CreateSolidColorBrush(D2D1::ColorF(0xF5F7FC), cellBg.put());
  g_qrt->CreateSolidColorBrush(D2D1::ColorF(0xE3EBFF), hoverBg.put());
  g_qrt->CreateSolidColorBrush(D2D1::ColorF(0x2F6BFF), blue.put());
  g_qrt->CreateSolidColorBrush(D2D1::ColorF(0x6B7A99), muted.put());
  g_qrt->CreateSolidColorBrush(D2D1::ColorF(0xE3E8F2), line.put());
  if (ink && white && cellBg && hoverBg && blue && muted && line) {
    g_qrt->DrawRectangle(D2D1::RectF(0.5f, 0.5f, rc.right - 0.5f, rc.bottom - 0.5f), line.p, 1);
    Com<IDWriteTextFormat> fmtSmall;
    g_dw->CreateTextFormat(L"Segoe UI", nullptr, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, 11.5f * k, L"",
                           fmtSmall.put());
    for (const auto& h : g_qHeads) {
      const std::wstring t = qLabel(h.label);
      if (fmtSmall && !t.empty()) {
        g_qrt->DrawText(t.c_str(), static_cast<UINT32>(t.size()), fmtSmall.p, D2D1::RectF(12 * k, h.y * k, g_qW * k, (h.y + 18) * k), muted.p);
      }
    }
    if (g_qDivider > 0) g_qrt->DrawLine(D2D1::Point2F(10 * k, g_qDivider * k), D2D1::Point2F((g_qW - 10) * k, g_qDivider * k), line.p, 1);
    for (size_t i = 0; i < g_qItems.size(); ++i) {
      const auto& it = g_qItems[i];
      const auto r = D2D1::RectF(it.r.left * k, it.r.top * k, it.r.right * k, it.r.bottom * k);
      const bool lit = qLit(it), on = qEnabled(it);
      const bool hov = static_cast<int>(i) == g_qHover;
      if (it.kind == qToggle) {
        // A check box and its words.
        if (hov) g_qrt->FillRoundedRectangle(D2D1::RoundedRect(r, 6 * k, 6 * k), hoverBg.p);
        const auto box = D2D1::RectF(r.left + 8 * k, r.top + 8 * k, r.left + 22 * k, r.top + 22 * k);
        if (lit) g_qrt->FillRoundedRectangle(D2D1::RoundedRect(box, 3 * k, 3 * k), blue.p);
        g_qrt->DrawRoundedRectangle(D2D1::RoundedRect(box, 3 * k, 3 * k), lit ? blue.p : ink.p, 1.4f * k);
        if (lit) {
          g_qrt->DrawLine(D2D1::Point2F(box.left + 3 * k, box.top + 7 * k), D2D1::Point2F(box.left + 6 * k, box.top + 10 * k), white.p, 1.8f * k);
          g_qrt->DrawLine(D2D1::Point2F(box.left + 6 * k, box.top + 10 * k), D2D1::Point2F(box.left + 11 * k, box.top + 4 * k), white.p, 1.8f * k);
        }
        const std::wstring t = qLabel(it.label);
        if (fmtSmall && !t.empty()) {
          Com<IDWriteTextFormat> f13;
          g_dw->CreateTextFormat(L"Segoe UI", nullptr, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, 13 * k, L"",
                                 f13.put());
          if (f13) {
            f13->SetParagraphAlignment(DWRITE_PARAGRAPH_ALIGNMENT_CENTER);
            g_qrt->DrawText(t.c_str(), static_cast<UINT32>(t.size()), f13.p, D2D1::RectF(r.left + 30 * k, r.top, r.right, r.bottom), ink.p);
          }
        }
        continue;
      }
      g_qrt->FillRoundedRectangle(D2D1::RoundedRect(r, 7 * k, 7 * k), lit ? blue.p : (hov && on) ? hoverBg.p : cellBg.p);
      if (it.kind == qMoreStamps) {
        qWord(qLabel(L_moreStamps).c_str(), r, ink.p, 12 * k, false);
        continue;
      }
      if (it.kind == qPick) {
        slotIcon(it.id, r, lit ? white.p : ink.p, lit);
        if (g_qMode != 3) continue;
        // Its star: on the toolbar or not.
        const bool pinned = inSlots(it.id);
        Com<ID2D1SolidColorBrush> st;
        g_qrt->CreateSolidColorBrush(pinned ? D2D1::ColorF(0xF5A623) : D2D1::ColorF(0xB4BDD0), st.put());
        if (st) {
          Com<IDWriteTextFormat> sf;
          g_dw->CreateTextFormat(L"Segoe MDL2 Assets", nullptr, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL,
                                 10 * k, L"", sf.put());
          if (sf) {
            const wchar_t g = pinned ? 0xE735 : 0xE734;
            g_qrt->DrawText(&g, 1, sf.p, D2D1::RectF(r.right - 13 * k, r.top + 1 * k, r.right, r.top + 13 * k), st.p);
          }
        }
        continue;
      }
      ID2D1SolidColorBrush* pen = lit ? white.p : ink.p;
      if (it.kind == qAct && it.arg == aDelete) {
        Com<ID2D1SolidColorBrush> red;
        g_qrt->CreateSolidColorBrush(D2D1::ColorF(0xD14343), red.put());
        if (red) {
          qIcon(it, r, red.p, lit);
          continue;
        }
      }
      const float o = pen->GetOpacity();
      if (!on) pen->SetOpacity(0.3f);
      qIcon(it, r, pen, lit);
      pen->SetOpacity(o);
    }
    std::wstring tip = qLabel(g_qMode == 3 ? L_starHint : L_hint);
    if (g_qHover >= 0 && g_qHover < static_cast<int>(g_qItems.size())) {
      const auto& h = g_qItems[g_qHover];
      tip = h.kind == qPick ? slotName(h.id) : qLabel(h.label);
    }
    if (g_qMode != 2 && fmtSmall && !tip.empty()) {
      fmtSmall->SetTextAlignment(DWRITE_TEXT_ALIGNMENT_LEADING);
      g_qrt->DrawText(tip.c_str(), static_cast<UINT32>(tip.size()), fmtSmall.p, D2D1::RectF(12 * k, g_qStatus * k, (g_qW - 10) * k, (g_qStatus + 20) * k),
                      muted.p);
    }
  }
  // Failed (whatever the reason): a new target and one more try, so the
  // panel is never left as an empty frame.
  static int retried = 0;
  if (const HRESULT hr = g_qrt->EndDraw(); FAILED(hr)) {
    char b[64];
    std::snprintf(b, sizeof b, "panel paint failed %08lx", static_cast<unsigned long>(hr));
    logLine(b);
    g_qrt.reset();
    if (retried++ < 3 && g_quick) InvalidateRect(g_quick, nullptr, FALSE);
  } else {
    retried = 0;
  }
}

int qAt(int x, int y) {
  const float fx = x / g_qk, fy = y / g_qk;
  for (size_t i = 0; i < g_qItems.size(); ++i) {
    const auto& r = g_qItems[i].r;
    if (fx >= r.left && fx <= r.right && fy >= r.top && fy <= r.bottom) return static_cast<int>(i);
  }
  return -1;
}

std::string hex8(UINT32 v) {
  char b[16];
  std::snprintf(b, sizeof b, "%08X", v);
  return b;
}

void applyLevel() {
  Mark* s = findMark(g_selected);
  if (!s || s->pts.empty()) return;
  POINT sp{static_cast<LONG>(s->pts[0].x), static_cast<LONG>(s->pts[0].y)};
  const float k = dpiScaleAt(sp);
  const float widths[] = {3, 6, 12}, sizes[] = {24, 36, 54}, stamps[] = {28, 40, 60};
  remember();
  RECT before = areaOf(*s);
  s->width = widths[g_level] * k;
  if (s->tool == kText) s->size = sizes[g_level] * k;
  if (s->tool == kCheck || s->tool == kCross || s->tool == kNumber) s->size = stamps[g_level] * k;
  RECT after = areaOf(*s);
  UnionRect(&before, &before, &after);
  render(&before);
  emitState();
}

bool fillable(const Mark& m) { return m.tool == kRect || m.tool == kEllipse || m.tool == kBubble || polyShape(m.tool); }

void fillMark(Mark& m) {
  if (!fillable(m) || m.fill == g_fill) return;
  remember();
  m.fill = g_fill;
  RECT a = areaOf(m);
  render(&a);
  emitState();
}

void endBucket() {
  if (!g_bucket) return;
  g_bucket = false;
  logLine("paint bucket off");
  SetCursor(LoadCursorW(nullptr, cursorAt()));
}

// The box, oval or bubble with [p] inside it (or on its edge), top first.
Mark* fillableAt(D2D1_POINT_2F p) {
  auto& ms = sheet().marks;
  for (auto it = ms.rbegin(); it != ms.rend(); ++it) {
    if (!fillable(*it) || it->pts.size() < 2) continue;
    if (hits(*it, p, 6)) return &*it;
    auto inv = transformOf(*it);
    if (!inv.Invert()) continue;
    const auto q = inv.TransformPoint(p);
    const auto b = it->tool == kBubble ? bodyOf(*it) : rawBox(*it);
    if (polyShape(it->tool)) {
      if (insidePoly(polyOf(it->tool, it->pts.front(), it->pts.back()), q)) return &*it;
    } else if (it->tool == kEllipse) {
      const float rx = (b.right - b.left) / 2, ry = (b.bottom - b.top) / 2;
      if (rx <= 0 || ry <= 0) continue;
      const float dx = (q.x - (b.left + b.right) / 2) / rx, dy = (q.y - (b.top + b.bottom) / 2) / ry;
      if (dx * dx + dy * dy <= 1) return &*it;
    } else if (q.x >= b.left && q.x <= b.right && q.y >= b.top && q.y <= b.bottom) {
      return &*it;
    }
  }
  return nullptr;
}

// A fill picked (toolbar, panel, Keepnear): for what is drawn next, and
// (标注操作规则表) the chosen shape, else the one just drawn, else the
// paint bucket.
void chooseFill(int f) {
  g_fill = std::clamp(f, 0, 2);
  Mark* s = findMark(g_selected);
  Mark* last = s || g_lastMadeTool != g_tool ? nullptr : findMark(g_lastMade);
  Mark* target = s ? (fillable(*s) ? s : nullptr) : (last && fillable(*last) ? last : nullptr);
  if (target) {
    fillMark(*target);
  } else if (!s && !bucketOn()) {
    g_bucket = true;
    g_bucketTool = g_tool;
    logLine("paint bucket on");
    emit("quick bucket");
  }
  if (g_bar) InvalidateRect(g_bar, nullptr, FALSE);
}

// What a click on the panel does.
void quickDo(const QItem& it) {
  if (!qEnabled(it)) return;
  switch (it.kind) {
    case qTool:
      takeTool(it.arg);
      if (g_selected) select(0);
      emit("quick tool " + utf8(kToolNames[it.arg]));
      break;
    case qBubble:
      g_bubble = it.arg;
      if (Mark* s = findMark(g_selected); g_qOnMark && s && s->tool == kBubble) {
        remember();
        RECT before = areaOf(*s);
        s->bubble = it.arg;
        RECT after = areaOf(*s);
        UnionRect(&before, &before, &after);
        render(&before);
        emitState();
        emit("quick bubble " + std::to_string(it.arg) + " keep");
      } else {
        g_tool = kBubble;
        if (g_selected) select(0);
        emit("quick bubble " + std::to_string(it.arg));
      }
      break;
    case qColor:
      g_color = kQColors[it.arg];
      if (Mark* s = findMark(g_selected); s && (g_qOnMark || g_qMode == 5)) {
        remember();
        s->argb = g_color;
        render();
        emitState();
      }
      emit("quick color " + hex8(g_color));
      break;
    case qWordInk: {
      g_wordArgb = it.arg < 0 ? 0 : kQColors[it.arg];
      if (Mark* s = findMark(g_selected); s && s->tool == kBubble && s->textArgb != g_wordArgb) {
        remember();
        s->textArgb = g_wordArgb;
        render();
      }
      emitState();
      emit("quick words " + hex8(g_wordArgb));
      break;
    }
    case qLevel:
      g_level = it.arg;
      if (g_qOnMark) applyLevel();
      emit("quick level " + std::to_string(it.arg));
      break;
    case qFill:
      chooseFill(it.arg);
      emit("quick fill " + std::to_string(it.arg));
      break;
    case qToggle:
      if (it.arg == tNoteAll) {
        g_noteAll = !g_noteAll;
        render();
        emitState();
        emit(std::string("quick noteall ") + (g_noteAll ? "1" : "0"));
        break;
      }
      emit(std::string("quick ") + (it.arg == tFade ? "fade" : it.arg == tAutoReturn ? "autoreturn" : it.arg == tPerWindow ? "perwindow" : "blackboard"));
      break;
    case qAct:
      switch (it.arg) {
        case aUndo:
          command("undo");
          break;
        case aRedo:
          command("redo");
          break;
        case aClear:
          if (askClear()) command("clear");
          break;
        case aDelete:
          deleteSelected();
          break;
        case aEdit:
          if (const Mark* s = findMark(g_selected)) {
            const auto c = centerOf(*s);
            g_editId = s->id;
            g_editPt = POINT{static_cast<LONG>(c.x), static_cast<LONG>(c.y)};
            askEdit();
          }
          break;
        case aCopy:
          if (const Mark* s = findMark(g_selected)) {
            remember();
            Mark c = *s;
            c.id = g_nextId++;
            c.dx += 20 * g_qk;
            c.dy += 20 * g_qk;
            c.doneAt = GetTickCount64();
            sheet().marks.push_back(c);
            g_selected = c.id;
            render();
            emitState();
          }
          break;
        case aFront: {
          auto& ms = sheet().marks;
          auto f = std::find_if(ms.begin(), ms.end(), [](const Mark& m) { return m.id == g_selected; });
          if (f != ms.end() && f + 1 != ms.end()) {
            remember();
            Mark m = *f;
            ms.erase(f);
            ms.push_back(m);
            render();
            emitState();
          }
          break;
        }
        case aStamp:
          // The stamp used last; none yet: LocalRoll's stamp list.
          if (g_stamp) {
            g_tool = kStamp;
            emit("quick tool stamp");
          } else {
            emit("quick stamp");
          }
          break;
        case aCandle:
          g_tool = kCandle;
          emit("quick tool candle");
          break;
        case aBoard:
          emit("quick board");
          break;
        case aShot:
          emit("quick shot");
          break;
        case aOperate:
          setMode(false);
          emit("quick operate");
          break;
      }
      break;
  }
}

LRESULT CALLBACK quickProc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
  switch (msg) {
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;
    case WM_PAINT: {
      PAINTSTRUCT ps;
      BeginPaint(h, &ps);
      paintQuick();
      EndPaint(h, &ps);
      return 0;
    }
    case WM_MOUSEMOVE: {
      TRACKMOUSEEVENT t{sizeof t, TME_LEAVE, h, 0};
      TrackMouseEvent(&t);
      const int i = qAt(static_cast<short>(LOWORD(lp)), static_cast<short>(HIWORD(lp)));
      if (i != g_qHover) {
        g_qHover = i;
        InvalidateRect(h, nullptr, FALSE);
      }
      return 0;
    }
    case WM_MOUSELEAVE:
      if (g_qHover != -1) {
        g_qHover = -1;
        InvalidateRect(h, nullptr, FALSE);
      }
      return 0;
    case WM_SETCURSOR:
      SetCursor(LoadCursorW(nullptr, IDC_ARROW));
      return TRUE;
    case WM_LBUTTONDOWN: {
      const int x = static_cast<short>(LOWORD(lp)), y = static_cast<short>(HIWORD(lp));
      const int i = qAt(x, y);
      if (i < 0) return 0;
      const QItem it = g_qItems[i];
      if (!qEnabled(it)) return 0;
      if (it.kind == qPick) {
        const float fx = x / g_qk, fy = y / g_qk;
        if (g_libReplace >= 0) {
          const int at = g_libReplace;
          closeQuick();
          emit("bar put " + std::to_string(at) + " " + it.id);
          return 0;
        }
        if (g_qMode == 3 && fx >= it.r.right - 15 && fy <= it.r.top + 15) {
          // The star: on / off the toolbar (the panel stays open).
          emit(std::string(inSlots(it.id) ? "bar unpin " : "bar pin ") + it.id);
          return 0;
        }
        closeQuick();
        useSlot(it.id);
        return 0;
      }
      if (it.kind == qMoreStamps) {
        closeQuick();
        emit("bar stamps");
        return 0;
      }
      if (it.kind == qToggle && (it.arg == tSmallBar || it.arg == tFlat || it.arg == tUpright)) {
        closeQuick();
        barShape(it.arg);
        return 0;
      }
      if (it.kind == qToggle) {
        // Stays open: one change after another.
        quickDo(it);
        return 0;
      }
      closeQuick();
      quickDo(it);
      return 0;
    }
    case WM_RBUTTONDOWN:
      closeQuick();
      return 0;
    case WM_ERASEBKGND:
      return 1;
    default:
      return DefWindowProcW(h, msg, wp, lp);
  }
}

bool g_barVert = true;
bool barUpright() { return g_barVert; }

// Opens a panel: [mode] 0 by the pointer [at] (on a mark there: its own
// panel); others beside the toolbar's button [anchor].
void openQuickPanel(int mode, POINT pt, const RECT* anchor) {
  closeQuick();
  if (g_drag != kNone) return;
  g_qMode = mode;
  if (mode != 3) g_libReplace = -1;
  if (mode == 0) {
    const auto at = D2D1::Point2F(static_cast<float>(pt.x), static_cast<float>(pt.y));
    Mark* hit = topAt(at);
    g_qOnMark = hit != nullptr;
    if (hit && hit->id != g_selected) select(hit->id);
    if (!hit && g_selected) select(0);
  } else {
    g_qOnMark = false;
  }
  g_qk = dpiScaleAt(pt);
  g_qHover = -1;
  layoutQuick();
  const int w = static_cast<int>(g_qW * g_qk), h = static_cast<int>(g_qH * g_qk);
  MONITORINFO mi{};
  mi.cbSize = sizeof mi;
  GetMonitorInfoW(MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST), &mi);
  const int gap = static_cast<int>(8 * g_qk);
  int x = pt.x + gap, y = pt.y + gap;
  if (anchor) {
    // Beside the toolbar, on the side with room.
    if (g_barVert) {
      x = anchor->right + gap;
      if (x + w > mi.rcWork.right) x = anchor->left - gap - w;
      y = anchor->top;
    } else {
      y = anchor->bottom + gap;
      if (y + h > mi.rcWork.bottom) y = anchor->top - gap - h;
      x = anchor->left;
    }
  } else if (x + w > mi.rcWork.right) {
    x = pt.x - w - gap;
  }
  if (y + h > mi.rcWork.bottom) y = static_cast<int>(mi.rcWork.bottom) - h;
  if (x + w > mi.rcWork.right) x = static_cast<int>(mi.rcWork.right) - w;
  x = std::max(x, static_cast<int>(mi.rcWork.left));
  y = std::max(y, static_cast<int>(mi.rcWork.top));
  static bool registered = false;
  if (!registered) {
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof wc;
    wc.hInstance = g_inst;
    wc.lpfnWndProc = quickProc;
    wc.lpszClassName = L"LocalRollPenQuick";
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    // No system shadow: Windows draws it apart and it would be recorded.
    wc.style = 0;
    RegisterClassExW(&wc);
    registered = true;
  }
  g_quick = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, L"LocalRollPenQuick", L"", WS_POPUP, x, y, w, h, nullptr, nullptr,
                            g_inst, nullptr);
  if (!g_quick) return;
  // The person's tool only: never in a recording.
  SetWindowDisplayAffinity(g_quick, WDA_EXCLUDEFROMCAPTURE);
  HRGN rgn = CreateRoundRectRgn(0, 0, w + 1, h + 1, static_cast<int>(14 * g_qk), static_cast<int>(14 * g_qk));
  SetWindowRgn(g_quick, rgn, FALSE);
  ShowWindow(g_quick, SW_SHOWNOACTIVATE);
  UpdateWindow(g_quick);
  logLine(mode == 0 ? (g_qOnMark ? "quick panel (a mark)" : "quick panel") : "toolbar panel " + std::to_string(mode));
}

void openQuick(D2D1_POINT_2F at) { openQuickPanel(0, POINT{static_cast<LONG>(at.x), static_cast<LONG>(at.y)}, nullptr); }

// ------------------------------------------------- the toolbar
// Drawing without recording: the toolbar is this helper's own window
// (ready at once, its lists never cut off by a small window, never in a
// recording). Upright (two columns) by a screen's left or right edge, flat
// (two rows) by its top or bottom: dragging it there turns it. Fixed parts
// (draw / operate, colours, size and fill, undo…, end) and up to 16 common
// slots Keepnear keeps (pinned from the icon library; see "slots").

enum BarKind { bGrip, bFold, bMode, bSlot, bAdd, bColor, bLook, bAct, bEnd, bGroup, bRec };
// The recording's part of the toolbar (beta.198: the screen pen's toolbar
// is the recording bar too; Keepnear says the state, "bar rec …").
enum RecItem { rTime, rPause, rStop, rStart, rCancel, rCount };
int g_rec = 0;  // 0 not recording, 1 ready (start / cancel), 2 counting down, 3 recording
int g_recCount = 0;
int g_recMs = 0;              // recorded time when Keepnear last said it
ULONGLONG g_recAt = 0;        // …and when that was here
bool g_recPaused = false;
int recNowMs() { return g_recPaused ? g_recMs : g_recMs + static_cast<int>(GetTickCount64() - g_recAt); }
constexpr size_t kMaxSlots = 8;  // the common slots under the groups
enum BarAct { xUndo, xRedo, xClear, xBoard, xSpot, xShot, xLib, xMore };

struct BarItem {
  int kind = 0, arg = 0;
  D2D1_RECT_F r{};
};

std::vector<BarItem> g_barItems;
std::vector<std::pair<D2D1_POINT_2F, D2D1_POINT_2F>> g_barSeps;
float g_bk = 1, g_barW = 0, g_barH = 0;
bool g_barSmall = false, g_barMoving = false;
int g_barHover = -1, g_barPress = -1, g_slotDrag = -1;
POINT g_barFrom{}, g_barGrab{};
Com<ID2D1HwndRenderTarget> g_brt;
HWND g_tip = nullptr, g_toast = nullptr;
std::wstring g_tipText, g_toastText, g_toastAct;
bool g_toastUndo = false;  // its action is undo here (not Keepnear's)
constexpr UINT_PTR kTimerTip = 21, kTimerToast = 22, kTimerHold = 23;
bool groupish(int kind) { return kind == bGroup || kind == bColor || kind == bLook; }

void useSlot(const std::string& id) {
  setMode(true);
  if (g_selected) select(0);
  if (isStampId(id)) {
    g_barStamp = id;
    emit("bar stamp " + id.substr(6));
  } else if (bubbleOf(id) >= 0) {
    g_bubble = bubbleOf(id);
    g_tool = kBubble;
    emit("quick bubble " + std::to_string(g_bubble));
  } else {
    const int t = toolIndex(id);
    if (t < 0) return;
    takeTool(t);
    emit("quick tool " + id);
  }
  if (g_bar) InvalidateRect(g_bar, nullptr, FALSE);
}

void layoutBar() {
  g_barItems.clear();
  g_barSeps.clear();
  const float cell = 30, gap = 4, pad = 6;
  if (g_barSmall && g_rec == 3) {
    // Folded while recording: the recording's part only, and the pen.
    g_barItems.push_back({bRec, rTime, D2D1::RectF(6, 6, 76, 38)});
    g_barItems.push_back({bRec, rPause, D2D1::RectF(80, 6, 112, 38)});
    g_barItems.push_back({bRec, rStop, D2D1::RectF(116, 6, 164, 38)});
    g_barItems.push_back({bFold, 0, D2D1::RectF(170, 4, 204, 40)});
    g_barW = 210;
    g_barH = 44;
    return;
  }
  if (g_barSmall) {
    BarItem it;
    it.kind = bFold;
    it.r = D2D1::RectF(4, 4, 40, 40);
    g_barItems.push_back(it);
    g_barW = g_barH = 44;
    return;
  }
  // Each part: its items in pairs (upright: a row of two; flat: a column).
  std::vector<std::vector<BarItem>> parts(4);
  parts[0] = {{bMode, 1}, {bMode, 0}};
  for (int g = 0; g < 9; ++g) parts[1].push_back({bGroup, g});
  parts[1].push_back({bColor, 0});
  parts[1].push_back({bLook, 0});
  for (int i = 0; i < static_cast<int>(g_slots.size()) && i < static_cast<int>(kMaxSlots); ++i) parts[2].push_back({bSlot, i});
  if (g_slots.size() < kMaxSlots) parts[2].push_back({bAdd, 0});
  for (int a : {xUndo, xRedo, xClear, xBoard, xSpot, xShot, xLib, xMore}) parts[3].push_back({bAct, a});
  float x = pad, y = pad;
  if (g_barVert) {
    g_barItems.push_back({bGrip, 0, D2D1::RectF(pad, pad, pad + 2 * cell + gap - 18, pad + 16)});
    g_barItems.push_back({bFold, 0, D2D1::RectF(pad + 2 * cell + gap - 16, pad, pad + 2 * cell + gap, pad + 16)});
    y += 20;
    if (g_rec) {
      // The recording's part, red, at the top.
      const float w = 2 * cell + gap;
      if (g_rec == 1) {
        g_barItems.push_back({bRec, rStart, D2D1::RectF(pad, y, pad + w, y + 30)});
        g_barItems.push_back({bRec, rCancel, D2D1::RectF(pad, y + 34, pad + w, y + 58)});
        y += 62;
      } else if (g_rec == 2) {
        g_barItems.push_back({bRec, rCount, D2D1::RectF(pad, y, pad + w, y + 34)});
        y += 38;
      } else {
        g_barItems.push_back({bRec, rTime, D2D1::RectF(pad, y, pad + w, y + 24)});
        g_barItems.push_back({bRec, rPause, D2D1::RectF(pad, y + 28, pad + cell, y + 28 + cell)});
        g_barItems.push_back({bRec, rStop, D2D1::RectF(pad + cell + gap, y + 28, pad + w, y + 28 + cell)});
        y += 28 + cell + 4;
      }
      g_barSeps.push_back({D2D1::Point2F(pad + 2, y), D2D1::Point2F(pad + w - 2, y)});
      y += 5;
    }
    for (size_t p = 0; p < parts.size(); ++p) {
      const auto& part = parts[p];
      for (size_t i = 0; i < part.size(); ++i) {
        BarItem it = part[i];
        const float ix = pad + (i % 2) * (cell + gap), iy = y + (i / 2) * (cell + gap);
        it.r = D2D1::RectF(ix, iy, ix + cell, iy + cell);
        g_barItems.push_back(it);
      }
      y += ((part.size() + 1) / 2) * (cell + gap);
      g_barSeps.push_back({D2D1::Point2F(pad + 2, y), D2D1::Point2F(pad + 2 * cell + gap - 2, y)});
      y += 5;
    }
    if (!g_rec) {
      g_barItems.push_back({bEnd, 0, D2D1::RectF(pad, y, pad + 2 * cell + gap, y + 26)});
      y += 26;
    }
    y += pad;
    g_barW = pad * 2 + 2 * cell + gap;
    g_barH = y;
  } else {
    g_barItems.push_back({bGrip, 0, D2D1::RectF(pad, pad, pad + 14, pad + 2 * cell + gap - 18)});
    g_barItems.push_back({bFold, 0, D2D1::RectF(pad, pad + 2 * cell + gap - 16, pad + 14, pad + 2 * cell + gap)});
    x += 18;
    if (g_rec) {
      // The recording's part, red, at the left.
      const float h2 = 2 * cell + gap;
      if (g_rec == 1) {
        g_barItems.push_back({bRec, rStart, D2D1::RectF(x, pad, x + 76, pad + cell)});
        g_barItems.push_back({bRec, rCancel, D2D1::RectF(x, pad + cell + gap, x + 76, pad + h2)});
        x += 80;
      } else if (g_rec == 2) {
        g_barItems.push_back({bRec, rCount, D2D1::RectF(x, pad, x + 50, pad + h2)});
        x += 54;
      } else {
        g_barItems.push_back({bRec, rTime, D2D1::RectF(x, pad, x + 2 * cell + gap, pad + cell)});
        g_barItems.push_back({bRec, rPause, D2D1::RectF(x, pad + cell + gap, x + cell, pad + h2)});
        g_barItems.push_back({bRec, rStop, D2D1::RectF(x + cell + gap, pad + cell + gap, x + 2 * cell + gap, pad + h2)});
        x += 2 * cell + gap + 4;
      }
      g_barSeps.push_back({D2D1::Point2F(x, pad + 2), D2D1::Point2F(x, pad + h2 - 2)});
      x += 5;
    }
    for (size_t p = 0; p < parts.size(); ++p) {
      const auto& part = parts[p];
      for (size_t i = 0; i < part.size(); ++i) {
        BarItem it = part[i];
        const float ix = x + (i / 2) * (cell + gap), iy = pad + (i % 2) * (cell + gap);
        it.r = D2D1::RectF(ix, iy, ix + cell, iy + cell);
        g_barItems.push_back(it);
      }
      x += ((part.size() + 1) / 2) * (cell + gap);
      g_barSeps.push_back({D2D1::Point2F(x, pad + 2), D2D1::Point2F(x, pad + 2 * cell + gap - 2)});
      x += 5;
    }
    if (!g_rec) {
      g_barItems.push_back({bEnd, 0, D2D1::RectF(x, pad, x + 40, pad + 2 * cell + gap)});
      x += 40;
    }
    x += pad;
    g_barW = x;
    g_barH = pad * 2 + 2 * cell + gap;
  }
}

std::wstring barTip(const BarItem& it) {
  switch (it.kind) {
    case bGrip: return L"";
    case bFold: return qLabel(L_fold);
    case bMode: return qLabel(it.arg ? L_draw : L_operate);
    case bSlot: return it.arg < static_cast<int>(g_slots.size()) ? slotName(g_slots[it.arg].id) : L"";
    case bAdd: return qLabel(L_addSlot);
    case bGroup: return slotName(groupFace(it.arg)) + L"  \u00B7  " + qLabel(L_holdMore);
    case bColor: return qLabel(L_color) + L"  \u00B7  " + qLabel(L_holdMore);
    case bLook: return qLabel(L_size) + L" \u00B7 " + qLabel(L_fillHead) + L"  \u00B7  " + qLabel(L_holdMore);
    case bEnd: return qLabel(L_end);
    case bRec:
      switch (it.arg) {
        case rPause: return qLabel(g_recPaused ? L_recResume : L_recPause);
        case rStop: return qLabel(L_recStop) + L"  (Ctrl+Shift+R)";
        case rStart: return qLabel(L_recStart);
        case rCancel: return qLabel(L_cancel);
        default: return L"";
      }
    case bAct:
      switch (it.arg) {
        case xUndo: return qLabel(L_undo);
        case xRedo: return qLabel(L_redo);
        case xClear: return qLabel(L_clear);
        case xBoard: return qLabel(L_board);
        case xSpot: return qLabel(L_spot);
        case xShot: return qLabel(L_shot);
        case xLib: return qLabel(L_library);
        case xMore: return qLabel(L_moreMenu);
      }
  }
  return L"";
}

void paintBar() {
  if (!g_bar) return;
  RECT rc;
  GetClientRect(g_bar, &rc);
  const D2D1_SIZE_U size = D2D1::SizeU(static_cast<UINT32>(rc.right), static_cast<UINT32>(rc.bottom));
  if (g_brt) {
    const auto cur = g_brt->GetPixelSize();
    if (cur.width != size.width || cur.height != size.height) g_brt->Resize(size);
  } else {
    g_d2d->CreateHwndRenderTarget(D2D1::RenderTargetProperties(D2D1_RENDER_TARGET_TYPE_DEFAULT, D2D1::PixelFormat(), 96, 96),
                                  D2D1::HwndRenderTargetProperties(g_bar, size), g_brt.put());
    g_barGen = ++g_rtSerial;
  }
  if (!g_brt) return;
  const float k = g_bk;
  const float oldK = g_qk;
  g_qk = k;
  g_drawRt = g_brt.p;
  g_drawGen = g_barGen;
  followFace();
  g_brt->BeginDraw();
  g_brt->Clear(D2D1::ColorF(1, 1, 1, 1));
  Com<ID2D1SolidColorBrush> ink, white, cellBg, hoverBg, blue, line, red, redBg, grip;
  g_brt->CreateSolidColorBrush(D2D1::ColorF(0x33415C), ink.put());
  g_brt->CreateSolidColorBrush(D2D1::ColorF(1, 1, 1, 1), white.put());
  g_brt->CreateSolidColorBrush(D2D1::ColorF(0xF5F7FC), cellBg.put());
  g_brt->CreateSolidColorBrush(D2D1::ColorF(0xE3EBFF), hoverBg.put());
  g_brt->CreateSolidColorBrush(D2D1::ColorF(0x2F6BFF), blue.put());
  g_brt->CreateSolidColorBrush(D2D1::ColorF(0xD7DDEA), line.put());
  g_brt->CreateSolidColorBrush(D2D1::ColorF(0xD14343), red.put());
  g_brt->CreateSolidColorBrush(D2D1::ColorF(0xFDECEC), redBg.put());
  g_brt->CreateSolidColorBrush(D2D1::ColorF(0x9AA6BF), grip.put());
  if (ink && white && cellBg && hoverBg && blue && line && red && redBg && grip) {
    g_brt->DrawRectangle(D2D1::RectF(0.5f, 0.5f, rc.right - 0.5f, rc.bottom - 0.5f), line.p, 1);
    for (const auto& [a, b] : g_barSeps) g_brt->DrawLine(D2D1::Point2F(a.x * k, a.y * k), D2D1::Point2F(b.x * k, b.y * k), line.p, 1);
    {
      // The recording's part: one light red block behind it.
      bool any = false;
      D2D1_RECT_F u{};
      for (const auto& it : g_barItems) {
        if (it.kind != bRec) continue;
        u = any ? D2D1::RectF(std::min(u.left, it.r.left), std::min(u.top, it.r.top), std::max(u.right, it.r.right), std::max(u.bottom, it.r.bottom)) : it.r;
        any = true;
      }
      if (any) g_brt->FillRoundedRectangle(D2D1::RoundedRect(D2D1::RectF((u.left - 3) * k, (u.top - 3) * k, (u.right + 3) * k, (u.bottom + 3) * k), 8 * k, 8 * k), redBg.p);
    }
    for (size_t i = 0; i < g_barItems.size(); ++i) {
      const auto& it = g_barItems[i];
      const auto r = D2D1::RectF(it.r.left * k, it.r.top * k, it.r.right * k, it.r.bottom * k);
      const bool hov = static_cast<int>(i) == g_barHover;
      const float cx = (r.left + r.right) / 2, cy = (r.top + r.bottom) / 2;
      switch (it.kind) {
        case bGrip: {
          // Six dots: hold here to move the toolbar.
          for (int a = -1; a <= 1; ++a) {
            for (int b = -1; b <= 1; b += 2) {
              const float dx = g_barVert ? a * 5 * k : b * 2.5f * k, dy = g_barVert ? b * 2.5f * k : a * 5 * k;
              g_brt->FillEllipse(D2D1::Ellipse(D2D1::Point2F(cx + dx, cy + dy), 1.4f * k, 1.4f * k), grip.p);
            }
          }
          break;
        }
        case bFold: {
          if (g_barSmall) {
            g_brt->FillEllipse(D2D1::Ellipse(D2D1::Point2F(cx, cy), 17 * k, 17 * k), hov ? blue.p : ink.p);
            QItem pen;
            pen.kind = qTool;
            pen.arg = kPen;
            qIcon(pen, r, white.p, true);
          } else {
            const float u = 3.5f * k;
            // ^ (upright) or < (flat): fold it away.
            if (g_barVert) {
              g_brt->DrawLine(D2D1::Point2F(cx - u, cy + u / 2), D2D1::Point2F(cx, cy - u / 2), hov ? blue.p : grip.p, 1.6f * k);
              g_brt->DrawLine(D2D1::Point2F(cx, cy - u / 2), D2D1::Point2F(cx + u, cy + u / 2), hov ? blue.p : grip.p, 1.6f * k);
            } else {
              g_brt->DrawLine(D2D1::Point2F(cx + u / 2, cy - u), D2D1::Point2F(cx - u / 2, cy), hov ? blue.p : grip.p, 1.6f * k);
              g_brt->DrawLine(D2D1::Point2F(cx - u / 2, cy), D2D1::Point2F(cx + u / 2, cy + u), hov ? blue.p : grip.p, 1.6f * k);
            }
          }
          break;
        }
        case bRec: {
          switch (it.arg) {
            case rTime: {
              // A red dot (grey while paused) and the time.
              const int sec = recNowMs() / 1000;
              wchar_t t[16];
              if (sec >= 3600) {
                std::swprintf(t, 16, L"%d:%02d:%02d", sec / 3600, sec / 60 % 60, sec % 60);
              } else {
                std::swprintf(t, 16, L"%02d:%02d", sec / 60, sec % 60);
              }
              Com<ID2D1SolidColorBrush> dot;
              g_brt->CreateSolidColorBrush(g_recPaused ? D2D1::ColorF(0x9AA5BA) : D2D1::ColorF(0xE5484D), dot.put());
              const float dx = r.left + 9 * k;
              if (dot) g_brt->FillEllipse(D2D1::Ellipse(D2D1::Point2F(dx, cy), 4.5f * k, 4.5f * k), dot.p);
              qWord(t, D2D1::RectF(dx + 6 * k, r.top, r.right, r.bottom), red.p, 13 * k);
              break;
            }
            case rPause:
              if (hov) g_brt->FillRoundedRectangle(D2D1::RoundedRect(r, 7 * k, 7 * k), white.p);
              if (!fontIcon(g_recPaused ? "play" : "pause", r, red.p)) qWord(g_recPaused ? L"\u25B6" : L"\u275A\u275A", r, red.p, 11 * k);
              break;
            case rStop:
            case rStart:
              g_brt->FillRoundedRectangle(D2D1::RoundedRect(r, 7 * k, 7 * k), red.p);
              if (it.arg == rStop && (r.right - r.left) < 40 * k) {
                if (!fontIcon("stop", r, white.p)) qWord(L"\u25A0", r, white.p, 12 * k);
              } else {
                qWord(qLabel(it.arg == rStop ? L_recStop : L_recStart).c_str(), r, white.p, 12 * k);
              }
              break;
            case rCancel:
              qWord(qLabel(L_cancel).c_str(), r, hov ? red.p : ink.p, 12 * k, false);
              break;
            case rCount: {
              const std::wstring n = std::to_wstring(g_recCount);
              qWord(n.c_str(), r, red.p, 20 * k);
              break;
            }
          }
          break;
        }
        case bEnd: {
          g_brt->FillRoundedRectangle(D2D1::RoundedRect(r, 7 * k, 7 * k), hov ? red.p : redBg.p);
          if (g_barVert) {
            qWord(qLabel(L_end).c_str(), r, hov ? white.p : red.p, 12 * k);
          } else {
            if (!fontIcon("close", r, hov ? white.p : red.p)) {
              QItem x;
              x.kind = qTool;
              x.arg = kCross;
              qIcon(x, r, hov ? white.p : red.p, false);
            }
          }
          break;
        }
        default: {
          bool lit = false;
          if (it.kind == bMode) lit = it.arg ? g_draw : !g_draw;
          if (it.kind == bSlot && it.arg < static_cast<int>(g_slots.size())) lit = g_draw && slotLit(g_slots[it.arg].id);
          if (it.kind == bGroup) lit = g_draw && groupOf(currentSlotId()) == it.arg && groupFace(it.arg) == currentSlotId();
          if (it.kind == bAct) lit = (it.arg == xBoard && g_board != 0) || (it.arg == xSpot && g_highlight);
          const bool dragging = it.kind == bSlot && it.arg == g_slotDrag;
          if (it.kind != bColor) {
            g_brt->FillRoundedRectangle(D2D1::RoundedRect(r, 7 * k, 7 * k), lit ? blue.p : hov || dragging ? hoverBg.p : cellBg.p);
          }
          if (dragging) g_brt->DrawRoundedRectangle(D2D1::RoundedRect(r, 7 * k, 7 * k), blue.p, 1.5f * k);
          ID2D1SolidColorBrush* pen = lit ? white.p : ink.p;
          QItem q;
          switch (it.kind) {
            case bMode: {
              // 「画 | 操作」: words, smaller when they are long.
              const std::wstring w = qLabel(it.arg ? L_swDraw : L_swOperate);
              float sz = 12 * k;
              const float room = (r.right - r.left) - 4 * k;
              float wide = 0;
              for (wchar_t ch : w) wide += ch >= 0x2E80 ? 1.0f : 0.56f;
              if (wide * sz > room && wide > 0) sz = std::max(7 * k, room / wide);
              qWord(w.c_str(), r, pen, sz);
              break;
            }
            case bSlot:
              if (it.arg < static_cast<int>(g_slots.size())) {
                slotIcon(g_slots[it.arg].id, r, pen, lit);
                if (g_slots[it.arg].kept) {
                  // Kept: a small star in its corner.
                  Com<IDWriteTextFormat> sf;
                  g_dw->CreateTextFormat(L"Segoe MDL2 Assets", nullptr, DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL,
                                         8 * k, L"", sf.put());
                  Com<ID2D1SolidColorBrush> st;
                  g_brt->CreateSolidColorBrush(D2D1::ColorF(0xF5A623), st.put());
                  const wchar_t g = 0xE735;
                  if (sf && st) g_brt->DrawText(&g, 1, sf.p, D2D1::RectF(r.right - 10 * k, r.top + 1 * k, r.right, r.top + 11 * k), st.p);
                }
              }
              break;
            case bGroup:
              slotIcon(groupFace(it.arg), r, pen, lit);
              if (kGroups[it.arg].size() > 1 || it.arg == kGroupStamp || it.arg == kGroupEraser) moreCorner(r, pen, k);
              break;
            case bAdd:
              if (!fontIcon("add", r, grip.p)) qWord(L"+", r, grip.p, 18 * k, false);
              break;
            case bColor: {
              // The colour in use (a hold: the others).
              if (hov) g_brt->FillRoundedRectangle(D2D1::RoundedRect(r, 7 * k, 7 * k), hoverBg.p);
              Com<ID2D1SolidColorBrush> c, ring;
              g_brt->CreateSolidColorBrush(colorOf(g_color), c.put());
              g_brt->CreateSolidColorBrush(D2D1::ColorF(0xC9D1E0), ring.put());
              if (c) g_brt->FillEllipse(D2D1::Ellipse(D2D1::Point2F(cx, cy), 9 * k, 9 * k), c.p);
              if (ring) g_brt->DrawEllipse(D2D1::Ellipse(D2D1::Point2F(cx, cy), 9 * k, 9 * k), ring.p, 1.5f * k);
              moreCorner(r, ink.p, k);
              break;
            }
            case bLook: {
              q.kind = qLevel;
              q.arg = g_level;
              qIcon(q, r, pen, lit);
              {
                // The fill in use: a small square in the corner (hollow /
                // see-through / solid).
                const auto sq = D2D1::RectF(r.right - 12 * k, r.bottom - 12 * k, r.right - 4 * k, r.bottom - 4 * k);
                if (g_fill) {
                  const float o = pen->GetOpacity();
                  pen->SetOpacity(o * (g_fill == 1 ? 0.35f : 1.0f));
                  g_brt->FillRectangle(sq, pen);
                  pen->SetOpacity(o);
                }
                g_brt->DrawRectangle(sq, pen, 1.2f * k);
              }
              moreCorner(D2D1::RectF(r.left, r.top, r.right - 10 * k, r.bottom), pen, k);
              break;
            }
            case bAct: {
              q.kind = qAct;
              switch (it.arg) {
                case xUndo: q.arg = aUndo; break;
                case xRedo: q.arg = aRedo; break;
                case xClear: q.arg = aClear; break;
                case xBoard: q.arg = aBoard; break;
                case xShot: q.arg = aShot; break;
                default: q.arg = -1; break;
              }
              const bool on = !((it.arg == xUndo && sheet().undo.empty()) || (it.arg == xRedo && sheet().redo.empty()) ||
                                (it.arg == xClear && sheet().marks.empty()));
              const float o = pen->GetOpacity();
              if (!on) pen->SetOpacity(0.3f);
              // Keepnear's own icons (as its other toolbars have them).
              const char* key = it.arg == xUndo ? "undo" : it.arg == xRedo ? "redo" : it.arg == xClear ? "clear" : it.arg == xBoard ? "board"
                              : it.arg == xSpot ? "spot" : it.arg == xShot ? "shot" : it.arg == xLib ? "library" : "more";
              if (fontIcon(key, r, pen)) {
              } else if (q.arg >= 0) {
                qIcon(q, r, pen, lit);
              } else if (it.arg == xSpot) {
                g_brt->DrawEllipse(D2D1::Ellipse(D2D1::Point2F(cx, cy), 7 * k, 7 * k), pen, 1.6f * k);
                g_brt->FillEllipse(D2D1::Ellipse(D2D1::Point2F(cx, cy), 2.5f * k, 2.5f * k), pen);
              } else if (it.arg == xLib) {
                // The icon library: four little squares.
                for (int a = 0; a < 2; ++a) {
                  for (int b = 0; b < 2; ++b) {
                    const float l = cx - 7 * k + a * 8 * k, t = cy - 7 * k + b * 8 * k;
                    g_brt->DrawRoundedRectangle(D2D1::RoundedRect(D2D1::RectF(l, t, l + 6 * k, t + 6 * k), 1.5f * k, 1.5f * k), pen, 1.4f * k);
                  }
                }
              } else if (it.arg == xMore) {
                for (int a = -1; a <= 1; ++a) g_brt->FillEllipse(D2D1::Ellipse(D2D1::Point2F(cx + a * 5 * k, cy), 1.7f * k, 1.7f * k), pen);
              }
              pen->SetOpacity(o);
              break;
            }
          }
        }
      }
    }
  }
  static int retried = 0;
  if (const HRESULT hr = g_brt->EndDraw(); FAILED(hr)) {
    char b[64];
    std::snprintf(b, sizeof b, "toolbar paint failed %08lx", static_cast<unsigned long>(hr));
    logLine(b);
    g_brt.reset();
    if (retried++ < 3 && g_bar) InvalidateRect(g_bar, nullptr, FALSE);
  } else {
    retried = 0;
  }
  g_qk = oldK;
}

int barAt(int x, int y) {
  const float fx = x / g_bk, fy = y / g_bk;
  for (size_t i = 0; i < g_barItems.size(); ++i) {
    const auto& r = g_barItems[i].r;
    if (fx >= r.left && fx <= r.right && fy >= r.top && fy <= r.bottom) return static_cast<int>(i);
  }
  return -1;
}

// The toolbar's window size and shape for its layout (its corner [at]).
void placeBar(int x, int y) {
  if (!g_bar) return;
  layoutBar();
  const int w = static_cast<int>(g_barW * g_bk), h = static_cast<int>(g_barH * g_bk);
  MONITORINFO mi{};
  mi.cbSize = sizeof mi;
  GetMonitorInfoW(MonitorFromPoint(POINT{x + w / 2, y + 10}, MONITOR_DEFAULTTONEAREST), &mi);
  x = std::clamp(x, static_cast<int>(mi.rcWork.left), std::max(static_cast<int>(mi.rcWork.left), static_cast<int>(mi.rcWork.right) - w));
  y = std::clamp(y, static_cast<int>(mi.rcWork.top), std::max(static_cast<int>(mi.rcWork.top), static_cast<int>(mi.rcWork.bottom) - h));
  SetWindowPos(g_bar, HWND_TOPMOST, x, y, w, h, SWP_NOACTIVATE);
  HRGN rgn = g_barSmall ? CreateEllipticRgn(0, 0, w + 1, h + 1) : CreateRoundRectRgn(0, 0, w + 1, h + 1, static_cast<int>(16 * g_bk), static_cast<int>(16 * g_bk));
  SetWindowRgn(g_bar, rgn, TRUE);
  InvalidateRect(g_bar, nullptr, FALSE);
}

void tellBarPlace() {
  RECT r;
  GetWindowRect(g_bar, &r);
  char b[96];
  std::snprintf(b, sizeof b, "bar place %ld %ld %d %d", r.left, r.top, g_barVert ? 1 : 0, g_barSmall ? 1 : 0);
  emit(b);
  // Where it is now (a recording leaves clicks on it out).
  std::snprintf(b, sizeof b, "bar rect %ld %ld %ld %ld", r.left, r.top, r.right, r.bottom);
  emit(b);
}

bool askClear() {
  const std::wstring q = qLabel(L_clearAsk);
  return MessageBoxW(g_bar, q.c_str(), qLabel(L_clear).c_str(), MB_YESNO | MB_ICONQUESTION | MB_TOPMOST | MB_SETFOREGROUND) == IDYES;
}

// A short name by the toolbar (after a moment over a button).
LRESULT CALLBACK tipProc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
  if (msg == WM_PAINT) {
    PAINTSTRUCT ps;
    HDC dc = BeginPaint(h, &ps);
    RECT rc;
    GetClientRect(h, &rc);
    HBRUSH bg = CreateSolidBrush(h == g_toast ? RGB(0x33, 0x41, 0x5C) : RGB(0x26, 0x2F, 0x40));
    FillRect(dc, &rc, bg);
    DeleteObject(bg);
    SetBkMode(dc, TRANSPARENT);
    HFONT f = CreateFontW(-static_cast<int>(13 * g_bk), 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
    HGDIOBJ old = SelectObject(dc, f);
    RECT tr = rc;
    InflateRect(&tr, -static_cast<int>(8 * g_bk), 0);
    SetTextColor(dc, RGB(255, 255, 255));
    const std::wstring& t = h == g_toast ? g_toastText : g_tipText;
    DrawTextW(dc, t.c_str(), static_cast<int>(t.size()), &tr, DT_SINGLELINE | DT_VCENTER | DT_LEFT | DT_NOPREFIX);
    if (h == g_toast && !g_toastAct.empty()) {
      SetTextColor(dc, RGB(0x8D, 0xB4, 0xFF));
      DrawTextW(dc, g_toastAct.c_str(), static_cast<int>(g_toastAct.size()), &tr, DT_SINGLELINE | DT_VCENTER | DT_RIGHT | DT_NOPREFIX);
    }
    SelectObject(dc, old);
    DeleteObject(f);
    EndPaint(h, &ps);
    return 0;
  }
  if (msg == WM_MOUSEACTIVATE) return MA_NOACTIVATE;
  if (msg == WM_LBUTTONDOWN && h == g_toast) {
    if (g_toastUndo) {
      command("undo");
    } else if (!g_toastAct.empty()) {
      emit("bar toastact");
    }
    ShowWindow(g_toast, SW_HIDE);
    return 0;
  }
  return DefWindowProcW(h, msg, wp, lp);
}

HWND makeTipWindow() {
  static bool reg = false;
  if (!reg) {
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof wc;
    wc.hInstance = g_inst;
    wc.lpfnWndProc = tipProc;
    wc.lpszClassName = L"LocalRollPenTip";
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    RegisterClassExW(&wc);
    reg = true;
  }
  HWND h = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, L"LocalRollPenTip", L"", WS_POPUP, 0, 0, 10, 10, nullptr, nullptr,
                           g_inst, nullptr);
  if (h) SetWindowDisplayAffinity(h, WDA_EXCLUDEFROMCAPTURE);
  return h;
}

// Shows [h] with [text] beside the toolbar item rect [r] (screen pixels).
void showBeside(HWND h, const std::wstring& text, const RECT& r, int extra = 0) {
  if (!h) return;
  HDC dc = GetDC(h);
  HFONT f = CreateFontW(-static_cast<int>(13 * g_bk), 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
  HGDIOBJ old = SelectObject(dc, f);
  SIZE sz{};
  GetTextExtentPoint32W(dc, text.c_str(), static_cast<int>(text.size()), &sz);
  SelectObject(dc, old);
  DeleteObject(f);
  ReleaseDC(h, dc);
  const int w = sz.cx + static_cast<int>(16 * g_bk) + extra, ht = static_cast<int>(26 * g_bk);
  MONITORINFO mi{};
  mi.cbSize = sizeof mi;
  GetMonitorInfoW(MonitorFromRect(&r, MONITOR_DEFAULTTONEAREST), &mi);
  RECT bar;
  GetWindowRect(g_bar, &bar);
  int x, y;
  if (g_barVert) {
    x = bar.right + static_cast<int>(6 * g_bk);
    if (x + w > mi.rcWork.right) x = bar.left - static_cast<int>(6 * g_bk) - w;
    y = (r.top + r.bottom) / 2 - ht / 2;
  } else {
    y = bar.bottom + static_cast<int>(6 * g_bk);
    if (y + ht > mi.rcWork.bottom) y = bar.top - static_cast<int>(6 * g_bk) - ht;
    x = (r.left + r.right) / 2 - w / 2;
  }
  x = std::max(static_cast<int>(mi.rcWork.left), std::min(x, static_cast<int>(mi.rcWork.right) - w));
  SetWindowPos(h, HWND_TOPMOST, x, y, w, ht, SWP_NOACTIVATE | SWP_SHOWWINDOW);
  HRGN rgn = CreateRoundRectRgn(0, 0, w + 1, ht + 1, static_cast<int>(8 * g_bk), static_cast<int>(8 * g_bk));
  SetWindowRgn(h, rgn, TRUE);
  InvalidateRect(h, nullptr, TRUE);
}

// A mark deleted (any way but the eraser): said by the toolbar, with undo.
void sayDeleted() {
  if (!g_bar || !g_toast) return;
  g_toastText = qLabel(L_deleted);
  g_toastAct = qLabel(L_undo);
  g_toastUndo = true;
  RECT r;
  GetWindowRect(g_bar, &r);
  showBeside(g_toast, g_toastText + L"     " + g_toastAct, r, static_cast<int>(10 * g_bk));
  SetTimer(g_msg, kTimerToast, 5000, nullptr);
}

RECT barItemScreen(int i) {
  RECT w;
  GetWindowRect(g_bar, &w);
  const auto& r = g_barItems[i].r;
  return RECT{w.left + static_cast<LONG>(r.left * g_bk), w.top + static_cast<LONG>(r.top * g_bk), w.left + static_cast<LONG>(r.right * g_bk),
              w.top + static_cast<LONG>(r.bottom * g_bk)};
}

// A group's others (or the colours / thickness and fill) beside it.
void openBarFly(int i) {
  if (i < 0 || i >= static_cast<int>(g_barItems.size())) return;
  const BarItem it = g_barItems[i];
  const RECT r = barItemScreen(i);
  if (it.kind == bGroup) {
    g_qGroup = it.arg;
    openQuickPanel(4, POINT{r.left, r.top}, &r);
  } else if (it.kind == bColor) {
    openQuickPanel(5, POINT{r.left, r.top}, &r);
  } else if (it.kind == bLook) {
    openQuickPanel(1, POINT{r.left, r.top}, &r);
  }
}

// Small, flat or upright (chosen from the fold arrow's panel).
void barShape(int t) {
  if (t == tSmallBar) {
    g_barSmall = true;
  } else {
    g_barSmall = false;
    g_barVert = t == tUpright;
  }
  RECT r;
  GetWindowRect(g_bar, &r);
  placeBar(r.left, r.top);
  tellBarPlace();
  InvalidateRect(g_bar, nullptr, FALSE);
}

void barClick(int i, POINT screen) {
  const BarItem it = g_barItems[i];
  switch (it.kind) {
    case bFold:
      if (g_barSmall) {
        // The small round button: the toolbar back as it was.
        g_barSmall = false;
        RECT r;
        GetWindowRect(g_bar, &r);
        placeBar(r.left, r.top);
        tellBarPlace();
      } else {
        // Small, flat or upright: a short list.
        const RECT r = barItemScreen(i);
        openQuickPanel(6, POINT{r.left, r.top}, &r);
      }
      break;
    case bMode:
      setMode(it.arg != 0);
      break;
    case bSlot:
      if (it.arg < static_cast<int>(g_slots.size())) useSlot(g_slots[it.arg].id);
      break;
    case bAdd: {
      const RECT r = barItemScreen(i);
      g_libReplace = -1;
      openQuickPanel(3, POINT{r.left, r.top}, &r);
      break;
    }
    case bGroup: {
      const std::string id = groupFace(it.arg);
      if (it.arg == kGroupEraser && g_selected) {
        // The delete group with a mark chosen: that mark goes.
        command("delete");
        break;
      }
      if (id.empty()) {
        emit("bar stamps");
      } else {
        useSlot(id);
      }
      break;
    }
    case bColor:
      // The colour in use on the chosen mark; nothing chosen: the others.
      if (Mark* s = findMark(g_selected)) {
        remember();
        s->argb = g_color;
        render();
        emitState();
      } else {
        openBarFly(i);
      }
      break;
    case bLook:
      // Thickness and fill in use on the chosen mark; nothing chosen: choose.
      if (findMark(g_selected)) {
        applyLevel();
        chooseFill(g_fill);
      } else {
        openBarFly(i);
      }
      break;
    case bEnd:
      emit("bar end");
      break;
    case bRec:
      switch (it.arg) {
        case rTime:
          // Folded: the whole toolbar back.
          if (g_barSmall) {
            g_barSmall = false;
            RECT r;
            GetWindowRect(g_bar, &r);
            placeBar(r.left, r.top);
            tellBarPlace();
          }
          break;
        case rPause: emit("bar rec pause"); break;
        case rStop: emit("bar rec stop"); break;
        case rStart: emit("bar rec go"); break;
        case rCancel: emit("bar rec cancel"); break;
        default: break;
      }
      break;
    case bAct:
      switch (it.arg) {
        case xUndo:
          command("undo");
          break;
        case xRedo:
          command("redo");
          break;
        case xClear:
          if (askClear()) command("clear");
          break;
        case xBoard:
          emit("quick board");
          break;
        case xSpot:
          emit("quick spot");
          break;
        case xShot:
          emit("quick shot");
          break;
        case xLib:
        case xMore: {
          const RECT r = barItemScreen(i);
          g_libReplace = -1;
          openQuickPanel(it.arg == xLib ? 3 : 2, POINT{r.left, r.top}, &r);
          break;
        }
      }
      break;
  }
  (void)screen;
  InvalidateRect(g_bar, nullptr, FALSE);
}

// Right click on a common slot: off the toolbar, or something else there.
void slotMenu(int slot, POINT at) {
  HMENU m = CreatePopupMenu();
  AppendMenuW(m, MF_STRING, 1, qLabel(L_unpin).c_str());
  AppendMenuW(m, MF_STRING, 2, qLabel(L_swap).c_str());
  const bool kept = slot < static_cast<int>(g_slots.size()) && g_slots[slot].kept;
  AppendMenuW(m, MF_STRING, 3, qLabel(kept ? L_unkeep : L_keep).c_str());
  SetForegroundWindow(g_bar);
  const int v = TrackPopupMenu(m, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, at.x, at.y, 0, g_bar, nullptr);
  DestroyMenu(m);
  if (slot >= static_cast<int>(g_slots.size())) return;
  if (v == 1) emit("bar unpin " + g_slots[slot].id);
  if (v == 3) emit(std::string(g_slots[slot].kept ? "bar unfix " : "bar fix ") + g_slots[slot].id);
  if (v == 2) {
    for (size_t i = 0; i < g_barItems.size(); ++i) {
      if (g_barItems[i].kind == bSlot && g_barItems[i].arg == slot) {
        const RECT r = barItemScreen(static_cast<int>(i));
        openQuickPanel(3, POINT{r.left, r.top}, &r);
        g_libReplace = slot;
        break;
      }
    }
  }
}

LRESULT CALLBACK barProc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
  switch (msg) {
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;
    case WM_PAINT: {
      PAINTSTRUCT ps;
      BeginPaint(h, &ps);
      paintBar();
      EndPaint(h, &ps);
      return 0;
    }
    case WM_ERASEBKGND:
      return 1;
    case WM_SETCURSOR:
      SetCursor(LoadCursorW(nullptr, g_barHover >= 0 && g_barHover < static_cast<int>(g_barItems.size()) && g_barItems[g_barHover].kind == bGrip
                                         ? IDC_SIZEALL
                                         : IDC_ARROW));
      return TRUE;
    case WM_MOUSEMOVE: {
      TRACKMOUSEEVENT t{sizeof t, TME_LEAVE, h, 0};
      TrackMouseEvent(&t);
      POINT sp;
      GetCursorPos(&sp);
      if (g_barMoving) {
        SetWindowPos(h, HWND_TOPMOST, sp.x - g_barGrab.x, sp.y - g_barGrab.y, 0, 0, SWP_NOSIZE | SWP_NOACTIVATE);
        return 0;
      }
      const int x = static_cast<short>(LOWORD(lp)), y = static_cast<short>(HIWORD(lp));
      if (g_barPress >= 0 && g_barPress < static_cast<int>(g_barItems.size()) && g_barItems[g_barPress].kind == bSlot && g_slotDrag < 0 &&
          (std::abs(sp.x - g_barFrom.x) > 6 || std::abs(sp.y - g_barFrom.y) > 6)) {
        g_slotDrag = g_barItems[g_barPress].arg;
        InvalidateRect(h, nullptr, FALSE);
      }
      const int i = barAt(x, y);
      if (i != g_barHover) {
        g_barHover = i;
        InvalidateRect(h, nullptr, FALSE);
        ShowWindow(g_tip, SW_HIDE);
        KillTimer(g_msg, kTimerTip);
        if (i >= 0 && g_barPress < 0) SetTimer(g_msg, kTimerTip, 450, nullptr);
      }
      return 0;
    }
    case WM_MOUSELEAVE:
      if (!g_barMoving && g_barPress < 0) {
        g_barHover = -1;
        ShowWindow(g_tip, SW_HIDE);
        KillTimer(g_msg, kTimerTip);
        InvalidateRect(h, nullptr, FALSE);
      }
      return 0;
    case WM_LBUTTONDOWN: {
      closeQuick();
      ShowWindow(g_tip, SW_HIDE);
      const int i = barAt(static_cast<short>(LOWORD(lp)), static_cast<short>(HIWORD(lp)));
      if (i < 0) return 0;
      SetCapture(h);
      GetCursorPos(&g_barFrom);
      if (g_barItems[i].kind == bGrip || (g_barSmall && g_barItems[i].kind == bFold)) {
        RECT r;
        GetWindowRect(h, &r);
        g_barGrab = POINT{g_barFrom.x - r.left, g_barFrom.y - r.top};
        g_barMoving = g_barItems[i].kind == bGrip;
      }
      g_barPress = i;
      // The small round button moves too (a click opens it).
      if (g_barSmall) g_barMoving = true;
      // A group / colour / thickness held: its others open.
      if (!g_barSmall && groupish(g_barItems[i].kind)) SetTimer(g_msg, kTimerHold, 350, nullptr);
      return 0;
    }
    case WM_LBUTTONUP: {
      KillTimer(g_msg, kTimerHold);
      ReleaseCapture();
      POINT sp;
      GetCursorPos(&sp);
      const bool moved = std::abs(sp.x - g_barFrom.x) > 4 || std::abs(sp.y - g_barFrom.y) > 4;
      const int pressed = g_barPress;
      g_barPress = -1;
      if (g_barMoving) {
        g_barMoving = false;
        if (g_barSmall && !moved && pressed >= 0 && pressed < static_cast<int>(g_barItems.size())) {
          barClick(pressed, sp);
          return 0;
        }
        // By a left / right edge: upright; by the top / bottom: flat.
        RECT r;
        GetWindowRect(h, &r);
        MONITORINFO mi{};
        mi.cbSize = sizeof mi;
        GetMonitorInfoW(MonitorFromRect(&r, MONITOR_DEFAULTTONEAREST), &mi);
        const int edge = static_cast<int>(90 * g_bk);
        const bool side = r.left - mi.rcWork.left < edge || mi.rcWork.right - r.right < edge;
        const bool topBottom = r.top - mi.rcWork.top < edge || mi.rcWork.bottom - r.bottom < edge;
        if (!g_barSmall) {
          if (side && !g_barVert) g_barVert = true;
          else if (topBottom && !side && g_barVert) g_barVert = false;
        }
        placeBar(r.left, r.top);
        tellBarPlace();
        return 0;
      }
      if (g_slotDrag >= 0) {
        const int from = g_slotDrag;
        g_slotDrag = -1;
        const int i = barAt(static_cast<short>(LOWORD(lp)), static_cast<short>(HIWORD(lp)));
        if (i >= 0 && g_barItems[i].kind == bSlot && g_barItems[i].arg != from) {
          emit("bar move " + std::to_string(from) + " " + std::to_string(g_barItems[i].arg));
        }
        InvalidateRect(h, nullptr, FALSE);
        return 0;
      }
      const int i = barAt(static_cast<short>(LOWORD(lp)), static_cast<short>(HIWORD(lp)));
      if (i >= 0 && i == pressed && i < static_cast<int>(g_barItems.size())) barClick(i, sp);
      return 0;
    }
    case WM_RBUTTONUP: {
      const int i = barAt(static_cast<short>(LOWORD(lp)), static_cast<short>(HIWORD(lp)));
      if (i >= 0 && groupish(g_barItems[i].kind)) {
        ShowWindow(g_tip, SW_HIDE);
        openBarFly(i);
        return 0;
      }
      if (i >= 0 && g_barItems[i].kind == bSlot) {
        POINT sp;
        GetCursorPos(&sp);
        slotMenu(g_barItems[i].arg, sp);
      }
      return 0;
    }
    default:
      return DefWindowProcW(h, msg, wp, lp);
  }
}

void showBar(int x, int y, bool vert, bool folded) {
  POINT c;
  GetCursorPos(&c);
  g_bk = dpiScaleAt(x >= -30000 ? POINT{x + 10, y + 10} : c);
  g_barVert = vert;
  g_barSmall = folded;
  if (!g_bar) {
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof wc;
    wc.hInstance = g_inst;
    wc.lpfnWndProc = barProc;
    wc.lpszClassName = L"LocalRollPenBar";
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    // No system shadow: Windows draws it apart and it would be recorded.
    wc.style = 0;
    RegisterClassExW(&wc);
    g_bar = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, L"LocalRollPenBar", L"Keepnear pen", WS_POPUP, 0, 0, 10, 10, nullptr,
                            nullptr, g_inst, nullptr);
    if (!g_bar) {
      logLine("toolbar: no window");
      return;
    }
    // The person's tool only: never in a recording.
    SetWindowDisplayAffinity(g_bar, WDA_EXCLUDEFROMCAPTURE);
    g_tip = makeTipWindow();
    g_toast = makeTipWindow();
  }
  layoutBar();
  if (x < -30000) {
    // First time: by the left edge of the screen in use, a little down.
    MONITORINFO mi{};
    mi.cbSize = sizeof mi;
    GetMonitorInfoW(MonitorFromPoint(c, MONITOR_DEFAULTTONEAREST), &mi);
    x = mi.rcWork.left + static_cast<int>(10 * g_bk);
    y = mi.rcWork.top + static_cast<int>(80 * g_bk);
  }
  placeBar(x, y);
  ShowWindow(g_bar, SW_SHOWNOACTIVATE);
  logLine("toolbar shown");
}

// ------------------------------------------------- typing in place
// Words for a text or a bubble: a box where they go (Chinese input and
// all); Ctrl+Enter, Esc or a click elsewhere: done. A number's words
// (g_typeNote): Ctrl+Enter or a click elsewhere: kept; Esc: dropped.
WNDPROC g_typeOld = nullptr;
// g_typeFor: the mark whose words change (0: a new text at g_typeAt).
POINT g_typeAt{};
constexpr UINT kTypeDone = WM_APP + 9;
HFONT g_typeFont = nullptr;

void addTextMark(long x, long y, const std::wstring& words);
void setMarkWords(int id, const std::wstring& words);
void setMarkNote(int id, const std::wstring& words);

void finishTyping(bool keep) {
  if (!g_typeHost) return;
  const bool note = g_typeNote;
  g_typeNote = false;
  std::wstring words;
  if (keep && g_typeEdit) {
    const int n = GetWindowTextLengthW(g_typeEdit);
    words.resize(static_cast<size_t>(n) + 1);
    GetWindowTextW(g_typeEdit, words.data(), n + 1);
    words.resize(static_cast<size_t>(n));
    // Lines with "\r\n" become "\n".
    words.erase(std::remove(words.begin(), words.end(), L'\r'), words.end());
  }
  HWND hst = g_typeHost;
  g_typeHost = nullptr;
  g_typeEdit = nullptr;
  DestroyWindow(hst);
  if (g_typeFont) {
    DeleteObject(g_typeFont);
    g_typeFont = nullptr;
  }
  if (note) render();  // its label back (if shown)
  if (!keep) return;
  if (note) {
    setMarkNote(g_typeFor, words);
  } else if (g_typeFor) {
    setMarkWords(g_typeFor, words);
  } else if (!words.empty()) {
    addTextMark(g_typeAt.x, g_typeAt.y, words);
  }
  if (g_autoReturn && !g_typeFor) setMode(false);
}

LRESULT CALLBACK typeEditProc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
  const bool ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
  if (msg == WM_KEYDOWN && wp == VK_RETURN && ctrl) {
    PostMessageW(g_msg, kTypeDone, 1, 0);
    return 0;
  }
  if (msg == WM_KEYDOWN && wp == VK_ESCAPE) {
    // Words of a text / bubble: kept; a number's: dropped.
    PostMessageW(g_msg, kTypeDone, g_typeNote ? 0 : 1, 0);
    return 0;
  }
  if (msg == WM_CHAR && (wp == 10 || wp == 27 || (wp == 13 && ctrl))) return 0;
  if (msg == WM_KILLFOCUS) PostMessageW(g_msg, kTypeDone, 1, 0);
  return CallWindowProcW(g_typeOld, h, msg, wp, lp);
}

LRESULT CALLBACK typeHostProc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
  if (msg == WM_CTLCOLOREDIT) {
    SetBkColor(reinterpret_cast<HDC>(wp), RGB(255, 255, 255));
    return reinterpret_cast<LRESULT>(GetStockObject(WHITE_BRUSH));
  }
  if (msg == WM_PAINT) {
    PAINTSTRUCT ps;
    HDC dc = BeginPaint(h, &ps);
    RECT rc;
    GetClientRect(h, &rc);
    HBRUSH bg = CreateSolidBrush(RGB(0xF3, 0xF6, 0xFC));
    FillRect(dc, &rc, bg);
    DeleteObject(bg);
    HBRUSH frame = CreateSolidBrush(RGB(0x2F, 0x6B, 0xFF));
    FrameRect(dc, &rc, frame);
    DeleteObject(frame);
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB(0x6B, 0x7A, 0x99));
    HFONT f = CreateFontW(-static_cast<int>(11.5f * g_bk), 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
    HGDIOBJ old = SelectObject(dc, f);
    RECT tr{rc.left + static_cast<LONG>(8 * g_bk), rc.bottom - static_cast<LONG>(20 * g_bk), rc.right - static_cast<LONG>(6 * g_bk), rc.bottom - 2};
    const std::wstring hint = qLabel(g_typeNote ? L_noteHint : L_typeHint);
    DrawTextW(dc, hint.c_str(), static_cast<int>(hint.size()), &tr, DT_SINGLELINE | DT_VCENTER | DT_LEFT | DT_NOPREFIX);
    SelectObject(dc, old);
    DeleteObject(f);
    EndPaint(h, &ps);
    return 0;
  }
  return DefWindowProcW(h, msg, wp, lp);
}

void startTyping(POINT at, int markId, const std::wstring& words) {
  const bool note = g_typeNote;
  g_typeNote = false;
  finishTyping(true);
  g_typeNote = note;
  g_typeFor = markId;
  g_typeAt = at;
  g_bk = dpiScaleAt(at);
  static bool reg = false;
  if (!reg) {
    WNDCLASSEXW wc{};
    wc.cbSize = sizeof wc;
    wc.hInstance = g_inst;
    wc.lpfnWndProc = typeHostProc;
    wc.lpszClassName = L"LocalRollPenType";
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    RegisterClassExW(&wc);
    reg = true;
  }
  const int w = static_cast<int>(380 * g_bk), h = static_cast<int>(112 * g_bk);
  MONITORINFO mi{};
  mi.cbSize = sizeof mi;
  GetMonitorInfoW(MonitorFromPoint(at, MONITOR_DEFAULTTONEAREST), &mi);
  const int x = std::max(static_cast<int>(mi.rcWork.left), std::min(static_cast<int>(at.x), static_cast<int>(mi.rcWork.right) - w));
  const int y = std::max(static_cast<int>(mi.rcWork.top), std::min(static_cast<int>(at.y), static_cast<int>(mi.rcWork.bottom) - h));
  g_typeHost = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW, L"LocalRollPenType", L"", WS_POPUP, x, y, w, h, nullptr, nullptr, g_inst, nullptr);
  if (!g_typeHost) return;
  SetWindowDisplayAffinity(g_typeHost, WDA_EXCLUDEFROMCAPTURE);
  const int m = static_cast<int>(6 * g_bk);
  g_typeEdit = CreateWindowExW(0, L"EDIT", L"", WS_CHILD | WS_VISIBLE | ES_MULTILINE | ES_AUTOVSCROLL | ES_WANTRETURN | WS_VSCROLL, m, m, w - 2 * m,
                               h - 2 * m - static_cast<int>(18 * g_bk), g_typeHost, nullptr, g_inst, nullptr);
  g_typeFont = CreateFontW(-static_cast<int>(16 * g_bk), 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
  SendMessageW(g_typeEdit, WM_SETFONT, reinterpret_cast<WPARAM>(g_typeFont), TRUE);
  std::wstring shown;
  for (wchar_t c : words) {
    if (c == L'\n') shown += L"\r\n";
    else shown += c;
  }
  SetWindowTextW(g_typeEdit, shown.c_str());
  SendMessageW(g_typeEdit, EM_SETSEL, 0, -1);
  g_typeOld = reinterpret_cast<WNDPROC>(SetWindowLongPtrW(g_typeEdit, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(typeEditProc)));
  ShowWindow(g_typeHost, SW_SHOW);
  SetForegroundWindow(g_typeHost);
  SetFocus(g_typeEdit);
  logLine(g_typeNote ? "typing: a number's words" : markId ? "typing: change words" : "typing: new text");
}

// A number's words: the box just to its right.
void startNote(int id) {
  const Mark* m = findMark(id);
  if (!m || m->tool != kNumber || m->pts.empty()) return;
  const auto c = transformOf(*m).TransformPoint(m->pts[0]);
  const float r = m->size * 0.45f * m->scale;
  const std::wstring words = m->note;
  g_typeNote = true;
  startTyping(POINT{static_cast<LONG>(c.x + r + 10), static_cast<LONG>(c.y - r)}, id, words);
  render();  // its label away while the words box is there
}

void setMarkNote(int id, const std::wstring& words) {
  Mark* m = findMark(id);
  if (!m || m->tool != kNumber || words == m->note) return;
  remember();
  RECT before = areaOf(*m);
  m->note = words;
  RECT after = areaOf(*m);
  UnionRect(&before, &before, &after);
  render(&before);
  emitState();
  logLine(words.empty() ? "number words removed" : "number words set");
}

void addTextMark(long x, long y, const std::wstring& words) {
  if (words.empty()) return;
  remember();
  Mark m = newMark(kText, D2D1::Point2F(static_cast<float>(x), static_cast<float>(y)));
  m.text = words;
  m.doneAt = GetTickCount64();
  sheet().marks.push_back(m);
  // Typed: chosen, like any other mark.
  select(m.id);
  render();
  emitState();
}

void setMarkWords(int id, const std::wstring& words) {
  Mark* m = findMark(id);
  if (m && ((m->tool == kText && !words.empty()) || m->tool == kBubble) && words != m->text) {
    remember();
    RECT before = areaOf(*m);
    m->text = words;
    RECT after = areaOf(*m);
    UnionRect(&before, &before, &after);
    render(&before);
    emitState();
  }
}

void command(const std::string& line) {
  const auto sp = line.find(' ');
  const std::string cmd = line.substr(0, sp);
  const std::string arg = sp == std::string::npos ? "" : line.substr(sp + 1);
  if (cmd == "quit") {
    PostQuitMessage(0);
  } else if (cmd == "watch") {
    // watch <hwnd> <ms> [<hwnd> <ms> …]: Keepnear's windows to check.
    std::vector<Watch> ws;
    const char* p = arg.c_str();
    char* end = nullptr;
    for (;;) {
      const long long h = std::strtoll(p, &end, 10);
      if (end == p) break;
      p = end;
      const long ms = std::strtol(p, &end, 10);
      if (end == p) break;
      p = end;
      if (h != 0) ws.push_back({reinterpret_cast<HWND>(static_cast<INT_PTR>(h)), static_cast<DWORD>(ms < 300 ? 300 : ms)});
    }
    std::lock_guard<std::mutex> lock(g_watchLock);
    g_watch = ws;
  } else if (cmd == "notetext") {
    // notetext <text>\t<reopen>\t<end> (UTF-8)
    const auto a = arg.find('\t'), b = a == std::string::npos ? a : arg.find('\t', a + 1);
    if (b != std::string::npos) {
      g_noteText = wide(arg.substr(0, a));
      g_noteReopen = wide(arg.substr(a + 1, b - a - 1));
      g_noteEnd = wide(arg.substr(b + 1));
    }
  } else if (cmd == "ping") {
    // Keepnear checks this helper still answers (else it closes it, so the
    // mouse is never left caught by a screen-wide window).
    emit("pong");
  } else if (cmd == "own") {
    g_own = reinterpret_cast<HWND>(static_cast<INT_PTR>(std::strtoll(arg.c_str(), nullptr, 10)));
    HWND fg = GetForegroundWindow();
    if (!g_lock && fg && fg != g_own && !isShell(fg)) g_page = GetAncestor(fg, GA_ROOT);
    render();
    emitState();
  } else if (cmd == "lock") {
    // lock <hwnd>: the marks stay on this window's page; lock 0: free again.
    HWND h = reinterpret_cast<HWND>(static_cast<INT_PTR>(std::strtoll(arg.c_str(), nullptr, 10)));
    g_lock = (h && IsWindow(h)) ? h : nullptr;
    logLine("lock " + pageName(g_lock));
    if (g_lock && g_perWindow) switchPage(g_lock);
  } else if (cmd == "page") {
    if (g_perWindow) switchPage(pageKeyFor(reinterpret_cast<HWND>(static_cast<INT_PTR>(std::strtoll(arg.c_str(), nullptr, 10)))));
  } else if (cmd == "pages") {
    const bool per = arg == "window";
    if (g_quick) InvalidateRect(g_quick, nullptr, FALSE);
    if (per != g_perWindow) {
      g_perWindow = per;
      // One layer: the marks of the page in use stay on it.
      if (!per && g_page != nullptr) {
        g_pages[nullptr] = g_pages[g_page];
        switchPage(nullptr);
      } else if (per && g_lock) {
        switchPage(g_lock);
      } else if (per) {
        HWND fg = GetForegroundWindow();
        fg = fg ? GetAncestor(fg, GA_ROOT) : nullptr;
        if (fg && fg != g_own && pidOf(fg) != GetCurrentProcessId()) {
          g_pages[pageKeyFor(fg)] = g_pages[g_page];
          switchPage(pageKeyFor(fg));
        }
      }
      emitState();
    }
  } else if (cmd == "report") {
    // A recording keeps the marks apart: write out every change from now.
    g_report = arg == "1";
    g_reported.clear();
    g_lastBoard = 0;
    g_reportDirty = g_report;
  } else if (cmd == "capture") {
    // "capture 0": the marks stay out of screen recordings (drawn in later).
    const BOOL ok = SetWindowDisplayAffinity(g_layer, arg == "0" ? WDA_EXCLUDEFROMCAPTURE : WDA_NONE);
    emit(std::string("capture ") + (ok ? "ok" : "fail"));
  } else if (cmd == "mode") {
    setMode(arg == "draw");
  } else if (cmd == "tool") {
    const std::wstring w = wide(arg);
    for (int i = 0; i < kToolCount; ++i) {
      if (w == kToolNames[i]) takeTool(i);
    }
    if (g_tool != kSelect && g_selected) select(0);
  } else if (cmd == "stamp") {
    // "stamp <aspect> <upright 0/1> <base64 PNG>"
    const size_t sp = arg.find(' ');
    const size_t sp2 = sp == std::string::npos ? sp : arg.find(' ', sp + 1);
    if (sp2 != std::string::npos) {
      auto pic = decodeStamp(arg.substr(sp2 + 1), static_cast<float>(std::atof(arg.substr(0, sp).c_str())));
      if (pic) {
        pic->no = ++g_stampNo;
        g_stamp = pic;
        g_stampNoTurn = arg.substr(sp + 1, sp2 - sp - 1) == "1";
      }
    }
  } else if (cmd == "candle") {
    const size_t sp = arg.find(' ');
    if (sp != std::string::npos) {
      g_up = static_cast<UINT32>(std::strtoul(arg.substr(0, sp).c_str(), nullptr, 16));
      const std::string rest = arg.substr(sp + 1);
      const size_t sp2 = rest.find(' ');
      g_down = static_cast<UINT32>(std::strtoul(rest.substr(0, sp2).c_str(), nullptr, 16));
      g_candleKind = sp2 == std::string::npos ? 0 : std::clamp(std::atoi(rest.substr(sp2 + 1).c_str()), 0, 4);
    }
  } else if (cmd == "color") {
    g_color = static_cast<UINT32>(std::strtoul(arg.c_str(), nullptr, 16));
    if (Mark* s = findMark(g_selected)) {
      remember();
      s->argb = g_color;
      render();
      emitState();
    }
  } else if (cmd == "iconfont") {
    loadIconFont(wide(arg));
    if (g_bar) InvalidateRect(g_bar, nullptr, FALSE);
  } else if (cmd == "iconmap") {
    setIconCodes(arg);
    if (g_bar) InvalidateRect(g_bar, nullptr, FALSE);
  } else if (cmd == "words") {
    // A bubble's words: their own colour (0: as its edge); the chosen
    // bubble too.
    g_wordArgb = static_cast<UINT32>(std::strtoul(arg.c_str(), nullptr, 16));
    if (Mark* s = findMark(g_selected); s && s->tool == kBubble && s->textArgb != g_wordArgb) {
      remember();
      s->textArgb = g_wordArgb;
      render();
    }
    emitState();
    if (g_quick) InvalidateRect(g_quick, nullptr, FALSE);
  } else if (cmd == "level") {
    g_level = std::clamp(std::atoi(arg.c_str()), 0, 2);
    applyLevel();
  } else if (cmd == "fill") {
    chooseFill(std::atoi(arg.c_str()));
  } else if (cmd == "bubble") {
    g_bubble = std::clamp(std::atoi(arg.c_str()), 0, 4);
    if (Mark* sel = findMark(g_selected); sel && sel->tool == kBubble && sel->bubble != g_bubble) {
      remember();
      RECT before = areaOf(*sel);
      sel->bubble = g_bubble;
      RECT after = areaOf(*sel);
      UnionRect(&before, &before, &after);
      render(&before);
      emitState();
    }
  } else if (cmd == "labels") {
    g_labels.clear();
    size_t at = 0;
    while (at <= arg.size()) {
      const size_t tab = arg.find('\t', at);
      g_labels.push_back(wide(arg.substr(at, tab == std::string::npos ? std::string::npos : tab - at)));
      if (tab == std::string::npos) break;
      at = tab + 1;
    }
  } else if (cmd == "undo" || cmd == "redo") {
    auto& s = sheet();
    auto& from = cmd == "undo" ? s.undo : s.redo;
    auto& to = cmd == "undo" ? s.redo : s.undo;
    if (!from.empty()) {
      to.push_back(s.marks);
      s.marks = from.back();
      from.pop_back();
      g_selected = 0;
      g_lastMade = 0;
      render();
    }
    emitState();
  } else if (cmd == "clear") {
    if (!sheet().marks.empty()) {
      remember();
      sheet().marks.clear();
      g_selected = 0;
      g_lastMade = 0;
      render();
    }
    emitState();
  } else if (cmd == "delete") {
    deleteSelected();
  } else if (cmd == "renumber") {
    if (hasNumbers()) {
      remember();
      int n = 1;
      for (auto& m : sheet().marks) {
        if (m.tool == kNumber) m.number = n++;
      }
      render();
    }
    emitState();
  } else if (cmd == "newpage") {
    auto& p = page();
    p.sheets.emplace_back();
    p.cur = static_cast<int>(p.sheets.size()) - 1;
    g_selected = 0;
    render();
    emitState();
  } else if (cmd == "prevpage" || cmd == "nextpage") {
    auto& p = page();
    p.cur = std::clamp(p.cur + (cmd == "prevpage" ? -1 : 1), 0, static_cast<int>(p.sheets.size()) - 1);
    g_selected = 0;
    render();
    emitState();
  } else if (cmd == "board") {
    g_board = arg == "white" ? 1 : arg == "black" ? 2 : 0;
    POINT c;
    GetCursorPos(&c);
    MONITORINFO mi{};
    mi.cbSize = sizeof mi;
    GetMonitorInfoW(MonitorFromPoint(c, MONITOR_DEFAULTTONEAREST), &mi);
    g_boardRect = mi.rcMonitor;
    render();
    if (g_quick) InvalidateRect(g_quick, nullptr, FALSE);  // its tick shown at once
  } else if (cmd == "highlight") {
    g_highlight = arg == "1";
    if (g_highlight) {
      moveSpot();
    } else {
      ShowWindow(g_spot, SW_HIDE);
    }
  } else if (cmd == "fade") {
    g_fade = arg == "1";
    if (g_quick) InvalidateRect(g_quick, nullptr, FALSE);  // its tick shown at once
  } else if (cmd == "autoreturn") {
    g_autoReturn = arg == "1";
    if (g_quick) InvalidateRect(g_quick, nullptr, FALSE);  // its tick shown at once
  } else if (cmd == "pendraw") {
    g_penDraw = arg == "1";
  } else if (cmd == "togglekey") {
    g_toggleKey = std::atoi(arg.c_str());
    g_keyHeld = false;
  } else if (cmd == "text") {
    // text <x> <y> <words>
    char* end = nullptr;
    const long x = std::strtol(arg.c_str(), &end, 10);
    const long y = std::strtol(end, &end, 10);
    while (end && *end == ' ') ++end;
    addTextMark(x, y, fromWire(wide(end ? std::string(end) : std::string())));
  } else if (cmd == "retext") {
    // retext <id> <words>
    char* end = nullptr;
    const int id = static_cast<int>(std::strtol(arg.c_str(), &end, 10));
    while (end && *end == ' ') ++end;
    setMarkWords(id, fromWire(wide(end ? std::string(end) : std::string())));
  } else if (cmd == "bar") {
    // bar show <x> <y> <upright 0/1> <small 0/1> (x -99999: first time) | bar hide
    if (arg.rfind("show", 0) == 0) {
      int x = -99999, y = -99999, v = 1, sm = 0;
      std::sscanf(arg.c_str() + 4, "%d %d %d %d", &x, &y, &v, &sm);
      showBar(x, y, v != 0, sm != 0);
    } else if (arg == "hide" && g_bar) {
      DestroyWindow(g_bar);
      g_bar = nullptr;
      g_brt.reset();
    } else if (arg.rfind("rec", 0) == 0) {
      // bar rec off|ready|count <n>|on <ms> <paused 0/1>
      char st[16] = {};
      int a = 0, b = 0;
      std::sscanf(arg.c_str() + 3, "%15s %d %d", st, &a, &b);
      const std::string what = st;
      const int was = g_rec;
      g_rec = what == "ready" ? 1 : what == "count" ? 2 : what == "on" ? 3 : 0;
      if (g_rec == 2) g_recCount = a;
      if (g_rec == 3) {
        g_recMs = a;
        g_recAt = GetTickCount64();
        g_recPaused = b != 0;
      }
      if (g_bar) {
        if (was != g_rec) {
          RECT r;
          GetWindowRect(g_bar, &r);
          placeBar(r.left, r.top);
          tellBarPlace();
        }
        InvalidateRect(g_bar, nullptr, FALSE);
      }
    }
  } else if (cmd == "slots" || cmd == "library") {
    // slots <id>|<name>\t…: the toolbar's common slots; library: the
    // stamps offered in the icon library.
    std::vector<NamedId> v;
    size_t at = 0;
    while (at < arg.size()) {
      const size_t tab = arg.find('\t', at);
      const std::string one = arg.substr(at, tab == std::string::npos ? std::string::npos : tab - at);
      const size_t bar = one.find('|');
      if (!one.empty()) {
        const bool kept = one[0] == '!';
        const std::string id = one.substr(kept ? 1 : 0, bar == std::string::npos ? std::string::npos : bar - (kept ? 1 : 0));
        v.push_back({id, bar == std::string::npos ? L"" : wide(one.substr(bar + 1)), kept});
      }
      if (tab == std::string::npos) break;
      at = tab + 1;
    }
    (cmd == "slots" ? g_slots : g_libStamps) = v;
    if (cmd == "slots" && g_bar) {
      RECT r;
      GetWindowRect(g_bar, &r);
      placeBar(r.left, r.top);
    }
    if (g_quick) {
      // The icon library open: its stars as they are now.
      layoutQuick();
      InvalidateRect(g_quick, nullptr, FALSE);
    }
  } else if (cmd == "icon") {
    // icon <id> <aspect> <base64 PNG>: a stamp's small picture
    const size_t sp = arg.find(' ');
    const size_t sp2 = sp == std::string::npos ? sp : arg.find(' ', sp + 1);
    if (sp2 != std::string::npos) {
      auto pic = decodeStamp(arg.substr(sp2 + 1), static_cast<float>(std::atof(arg.substr(sp + 1, sp2 - sp - 1).c_str())));
      if (pic) g_icons[arg.substr(0, sp)] = pic;
      if (g_bar) InvalidateRect(g_bar, nullptr, FALSE);
    }
  } else if (cmd == "toast") {
    // toast <words>\t<action>: a short note by the toolbar (its action
    // clicked: "bar toastact").
    const size_t tab = arg.find('\t');
    g_toastText = wide(arg.substr(0, tab));
    g_toastAct = tab == std::string::npos ? L"" : wide(arg.substr(tab + 1));
    g_toastUndo = false;
    if (g_bar && g_toast) {
      RECT r;
      GetWindowRect(g_bar, &r);
      showBeside(g_toast, g_toastText + L"     " + g_toastAct, r, static_cast<int>(10 * g_bk));
      SetTimer(g_msg, kTimerToast, 5000, nullptr);
    }
  } else if (cmd == "border") {
    if (arg == "off") {
      showFrame(nullptr);
    } else {
      long v[4] = {};
      char* p = const_cast<char*>(arg.c_str());
      for (auto& x : v) x = std::strtol(p, &p, 10);
      RECT r{v[0], v[1], v[0] + v[2], v[1] + v[3]};
      showFrame(&r);
    }
  } else if (cmd == "probe") {
    // probe <x> <y>: the layer's pixel there (checks drawing works).
    char* p = const_cast<char*>(arg.c_str());
    const long x = std::strtol(p, &p, 10) - g_virt.left, y = std::strtol(p, &p, 10) - g_virt.top;
    const long w = g_virt.right - g_virt.left, h = g_virt.bottom - g_virt.top;
    GdiFlush();
    char b[64];
    std::snprintf(b, sizeof b, "pixel %08X", x >= 0 && y >= 0 && x < w && y < h && g_bits ? g_bits[y * w + x] : 0u);
    emit(b);
  } else if (cmd == "visible") {
    g_visible = arg == "1";
    render();
  } else if (cmd == "noteall") {
    g_noteAll = arg == "1";
    render();
    emitState();
  } else if (cmd == "barstamp") {
    // The stamp in use is this slot id (chosen in Keepnear's library).
    g_barStamp = arg;
    if (g_bar) InvalidateRect(g_bar, nullptr, FALSE);
  } else if (cmd == "layer") {
    // Only the window: the marks, what is reported, recordings stay.
    if (g_layer) ShowWindow(g_layer, arg == "1" ? SW_SHOWNOACTIVATE : SW_HIDE);
    if (arg == "1") render();
    logLine(arg == "1" ? "layer shown again" : "layer hidden for a while");
  } else if (cmd == "faces") {
    setFaces(arg);
  }
}

// The pointer on a number with words (drawing or not: then the layer
// lets clicks through, so where the pointer is is looked at): its words
// shown while it is there.
void noteHover() {
  static int n = 0;
  if (++n % 3) return;
  int now = 0;
  if (g_visible && !g_noteAll) {
    POINT sp{};
    if (GetCursorPos(&sp)) {
      const auto p = D2D1::Point2F(static_cast<float>(sp.x), static_cast<float>(sp.y));
      const auto& ms = sheet().marks;
      for (auto it = ms.rbegin(); it != ms.rend(); ++it) {
        if (it->tool == kNumber && !it->note.empty() && hits(*it, p, 4)) {
          now = it->id;
          break;
        }
      }
    }
  }
  if (now == g_hoverNote) return;
  const int was = g_hoverNote;
  g_hoverNote = now;
  for (int id : {was, now}) {
    if (const Mark* m = findMark(id)) {
      RECT a = areaOf(*m);
      render(&a);
    }
  }
}

LRESULT CALLBACK msgProc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
  if (msg == kCmd) {
    auto* s = reinterpret_cast<std::string*>(lp);
    command(*s);
    delete s;
    if (g_bar) InvalidateRect(g_bar, nullptr, FALSE);
    return 0;
  }
  if (msg == kQuit) {
    PostQuitMessage(0);
    return 0;
  }
  if (msg == kTypeDone) {
    finishTyping(wp != 0);
    return 0;
  }
  if (msg == WM_TIMER && wp == kTimerTip) {
    KillTimer(g_msg, kTimerTip);
    if (g_bar && g_barHover >= 0 && g_barHover < static_cast<int>(g_barItems.size()) && !g_quick) {
      g_tipText = barTip(g_barItems[g_barHover]);
      if (!g_tipText.empty()) showBeside(g_tip, g_tipText, barItemScreen(g_barHover));
    }
    return 0;
  }
  if (msg == WM_TIMER && wp == kTimerToast) {
    KillTimer(g_msg, kTimerToast);
    if (g_toast) ShowWindow(g_toast, SW_HIDE);
    return 0;
  }
  if (msg == kHung) {
    // Let go of the mouse first, then say so.
    logLine("keepnear window not answering: pen let go");
    setMode(false);
    showNote();
    return 0;
  }
  if (msg == kAlive) {
    logLine("keepnear window answers again");
    if (g_note) DestroyWindow(g_note);
    return 0;
  }
  if (msg == WM_TIMER && wp == kTimerCursor) {
    moveSpot();
    return 0;
  }
  if (msg == WM_TIMER && wp == kTimerTick && g_frameShown) {
    // The red frame breathes (slowly brighter and dimmer), so it is seen.
    const double t = static_cast<double>(GetTickCount64() % 1600) / 1600.0;
    BLENDFUNCTION bf{AC_SRC_OVER, 0, static_cast<BYTE>(110 + 145 * (0.5 + 0.5 * std::cos(t * 2 * 3.14159265))), AC_SRC_ALPHA};
    UpdateLayeredWindow(g_frame, nullptr, nullptr, nullptr, nullptr, nullptr, 0, &bf, ULW_ALPHA);
  }
  if (msg == WM_TIMER && wp == kTimerTick && g_perWindow && g_page && IsWindow(g_page) && g_drag == kNone) {
    // Marks on a window go with it: moved when it moves, hidden while it
    // is minimised.
    Page& p = page();
    const bool iconic = IsIconic(g_page) != 0;
    if (iconic != p.hidden) {
      p.hidden = iconic;
      render();
    }
    RECT r{};
    if (!iconic && GetWindowRect(g_page, &r)) {
      if (p.known && (r.left != p.at.left || r.top != p.at.top)) {
        const float dx = static_cast<float>(r.left - p.at.left), dy = static_cast<float>(r.top - p.at.top);
        auto shiftAll = [&](std::vector<Mark>& ms) {
          for (auto& m : ms) {
            m.dx += dx;
            m.dy += dy;
          }
        };
        for (auto& sh : p.sheets) {
          shiftAll(sh.marks);
          for (auto& u : sh.undo) shiftAll(u);
          for (auto& u : sh.redo) shiftAll(u);
        }
        render();
      }
      p.at = r;
      p.known = true;
    }
  }
  if (msg == WM_TIMER && wp == kTimerTick && g_heldOn && GetTickCount64() >= g_heldUntil) fireHeld();
  if (msg == WM_TIMER && wp == kTimerTick && g_editId && GetTickCount64() >= g_editAt) askEdit();
  if (msg == WM_TIMER && wp == kTimerTick && g_pinFire && GetTickCount64() >= g_pinAt) {
    if (Mark* m = findMark(g_pinFire)) {
      m->noteShown = !m->noteShown;
      RECT a = areaOf(*m);
      render(&a);
      emitState();
      logLine(m->noteShown ? "number words kept showing" : "number words hidden");
    }
    g_pinFire = 0;
  }
  if (msg == WM_TIMER && wp == kTimerTick) noteHover();
  if (msg == WM_TIMER && wp == kTimerTick && g_rec == 3 && !g_recPaused && g_bar) {
    // The recording's time on the toolbar, each second.
    static int shown = -1;
    const int sec = recNowMs() / 1000;
    if (sec != shown) {
      shown = sec;
      InvalidateRect(g_bar, nullptr, FALSE);
    }
  }
  if (msg == WM_TIMER && wp == kTimerHold) {
    KillTimer(g_msg, kTimerHold);
    const int i = g_barPress;
    if (i >= 0 && i < static_cast<int>(g_barItems.size()) && groupish(g_barItems[i].kind) && !g_barMoving && (GetKeyState(VK_LBUTTON) & 0x8000)) {
      // Held: the others open; letting go is then no click.
      g_barPress = -1;
      ReleaseCapture();
      ShowWindow(g_tip, SW_HIDE);
      openBarFly(i);
    }
    return 0;
  }
  if (msg == WM_TIMER && wp == kTimerTick) {
    // The toolbar stays above the drawing layer.
    static int raise = 0;
    if (g_bar && ++raise % 25 == 0 && !g_barMoving) SetWindowPos(g_bar, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    // Hold Ctrl while drawing: the mouse goes through for that moment.
    if (g_draw && g_drag == kNone) {
      const bool ctrl = (GetAsyncKeyState(VK_CONTROL) & 0x8000) != 0;
      if (ctrl != g_pass) {
        g_pass = ctrl;
        setPassThrough();
        render();
      }
    }
    // Fading marks.
    const ULONGLONG now = GetTickCount64();
    bool any = false, gone = false;
    for (auto& [w, p] : g_pages) {
      for (auto& s : p.sheets) {
        auto& ms = s.marks;
        for (const auto& m : ms) {
          if (m.fades && m.doneAt && now - m.doneAt > 3000) any = true;
        }
        const auto before = ms.size();
        ms.erase(std::remove_if(ms.begin(), ms.end(), [now](const Mark& m) { return m.fades && m.doneAt && now - m.doneAt > 3500; }),
                 ms.end());
        if (ms.size() != before) gone = true;
      }
    }
    if (any || gone) render();
    if (gone) emitState();
    if (g_report && g_reportDirty && (++g_reportTick % 2) == 0) reportDiff();
    return 0;
  }
  return DefWindowProcW(h, msg, wp, lp);
}

}  // namespace

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE, PWSTR, int) {
  CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  g_inst = inst;
  // Real pixels on every screen (matches LocalRoll's window places).
  using SetCtx = BOOL(WINAPI*)(HANDLE);
  auto setCtx = reinterpret_cast<SetCtx>(reinterpret_cast<void*>(GetProcAddress(GetModuleHandleW(L"user32.dll"), "SetProcessDpiAwarenessContext")));
  if (!setCtx || !setCtx(reinterpret_cast<HANDLE>(static_cast<INT_PTR>(-4)))) SetProcessDPIAware();

  if (FAILED(D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, g_d2d.put())) ||
      FAILED(DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory), reinterpret_cast<IUnknown**>(g_dw.put())))) {
    emit("error no Direct2D");
    return 1;
  }

  g_virt = RECT{GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN), 0, 0};
  g_virt.right = g_virt.left + GetSystemMetrics(SM_CXVIRTUALSCREEN);
  g_virt.bottom = g_virt.top + GetSystemMetrics(SM_CYVIRTUALSCREEN);
  const int w = g_virt.right - g_virt.left, h = g_virt.bottom - g_virt.top;

  WNDCLASSEXW wc{};
  wc.cbSize = sizeof wc;
  wc.hInstance = inst;
  wc.lpfnWndProc = msgProc;
  wc.lpszClassName = L"LocalRollPenMsg";
  RegisterClassExW(&wc);
  g_msg = CreateWindowExW(0, wc.lpszClassName, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr, inst, nullptr);

  wc.lpfnWndProc = layerProc;
  wc.lpszClassName = L"LocalRollPenLayer";
  wc.hCursor = LoadCursorW(nullptr, IDC_CROSS);
  RegisterClassExW(&wc);
  g_layer = CreateWindowExW(WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT, wc.lpszClassName,
                            L"LocalRoll pen", WS_POPUP, g_virt.left, g_virt.top, w, h, nullptr, nullptr, inst, nullptr);

  wc.lpfnWndProc = DefWindowProcW;
  wc.lpszClassName = L"LocalRollPenSpot";
  RegisterClassExW(&wc);
  g_spot = CreateWindowExW(WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT, wc.lpszClassName,
                           L"", WS_POPUP, 0, 0, 10, 10, nullptr, nullptr, inst, nullptr);
  g_frame = CreateWindowExW(WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT, wc.lpszClassName,
                            L"", WS_POPUP, 0, 0, 10, 10, nullptr, nullptr, inst, nullptr);
  if (!g_layer || !g_spot || !g_frame || !g_msg) {
    emit("error no window");
    return 1;
  }
  // The frame is for the person only, never in a recording.
  SetWindowDisplayAffinity(g_frame, WDA_EXCLUDEFROMCAPTURE);
  makeSpot();

  // The layer's pixels.
  HDC screen = GetDC(nullptr);
  g_dc = CreateCompatibleDC(screen);
  ReleaseDC(nullptr, screen);
  BITMAPINFO bi{};
  bi.bmiHeader.biSize = sizeof bi.bmiHeader;
  bi.bmiHeader.biWidth = w;
  bi.bmiHeader.biHeight = -h;
  bi.bmiHeader.biPlanes = 1;
  bi.bmiHeader.biBitCount = 32;
  void* bits = nullptr;
  g_dib = CreateDIBSection(g_dc, &bi, DIB_RGB_COLORS, &bits, nullptr, 0);
  if (!g_dib) {
    emit("error no memory");
    return 1;
  }
  g_bits = static_cast<UINT32*>(bits);
  g_oldBmp = SelectObject(g_dc, g_dib);
  D2D1_RENDER_TARGET_PROPERTIES props = D2D1::RenderTargetProperties(
      D2D1_RENDER_TARGET_TYPE_DEFAULT, D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED));
  if (FAILED(g_d2d->CreateDCRenderTarget(&props, g_rt.put()))) {
    emit("error no render target");
    return 1;
  }
  g_mainGen = ++g_rtSerial;
  render();
  ShowWindow(g_layer, SW_SHOWNOACTIVATE);

  g_hook = SetWindowsHookExW(WH_MOUSE_LL, mouseHook, inst, 0);
  g_keys = SetWindowsHookExW(WH_KEYBOARD_LL, keyHook, inst, 0);
  g_fgHook = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND, nullptr, onForeground, 0, 0,
                             WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS);
  SetTimer(g_msg, kTimerTick, 40, nullptr);
  SetTimer(g_msg, kTimerCursor, 15, nullptr);
  std::thread(watchLoop).detach();

  char b[96];
  std::snprintf(b, sizeof b, "ready %ld %ld %d %d", g_virt.left, g_virt.top, w, h);
  emit(b);

  // Commands from LocalRoll, one per line; end of input ends the pen.
  std::thread([] {
    std::string line;
    while (std::getline(std::cin, line)) {
      while (!line.empty() && (line.back() == '\r' || line.back() == '\n')) line.pop_back();
      PostMessageW(g_msg, kCmd, 0, reinterpret_cast<LPARAM>(new std::string(line)));
    }
    PostMessageW(g_msg, kQuit, 0, 0);
  }).detach();

  MSG msg;
  while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
    TranslateMessage(&msg);
    DispatchMessageW(&msg);
  }
  if (g_hook) UnhookWindowsHookEx(g_hook);
  if (g_keys) UnhookWindowsHookEx(g_keys);
  if (g_fgHook) UnhookWinEvent(g_fgHook);
  g_rt.reset();
  SelectObject(g_dc, g_oldBmp);
  DeleteObject(g_dib);
  DeleteDC(g_dc);
  DestroyWindow(g_layer);
  DestroyWindow(g_spot);
  DestroyWindow(g_frame);
  std::_Exit(0);
}
