// @windowkit/appkit accessibility.mm — an NSAccessibility tree for a window
// whose contents nobody in AppKit can describe.
//
// A createWindow2 window's content view is one layer-hosting CALBackendView:
// everything in it is drawn by the renderer, controls included (bezels are
// images), so AppKit has no NSButton or NSTextField to report and an AX
// client sees an empty AXWindow. The renderer knows the tree, but it cannot
// answer an AX question when it is asked: AppKit asks on the main thread,
// synchronously, dozens of reads for one VoiceOver step, and the renderer's
// JS is on a worker (threaded mode) or is the thing the main thread is busy
// running (pump mode, where AX requests arrive inside pump2()).
//
// So the renderer *pushes* — a diff of its tree, per window — and this file
// keeps a mirror of NSAccessibilityElements that answers every question from
// what was last pushed. The design record is react-x11's
// design/architecture/macos-accessibility.md; what matters here:
//
//   - The mirror is written only on the UI thread, by axUpdate's command
//     (CALOnUI), and read only there, by AppKit. No lock: a read never sees
//     half an update, and a focus notification queued after an update is
//     posted after it, so a client that reads the focused element on hearing
//     of it reads the new state.
//   - Frames arrive in points, top-left, relative to the content view (which
//     is flipped, so that is its own coordinate space), and become screen
//     rects when AppKit asks. A window moved, resized or dragged to another
//     display needs no push.
//   - Actions are requests. accessibilityPerformPress and its siblings
//     return YES at once and emit `ax-action`; whether anything happened is
//     the renderer's to decide, and the outcome arrives with the next push,
//     whose derived notifications tell the client to read again.
//   - Notifications are derived here, from the difference between what an
//     element held and what the update brings — value, title, selection,
//     text selection, expansion, creation, destruction, layout — except
//     focus and announcements, which the renderer sends as verbs because
//     their order relative to the update is its decision.
//   - The view is ignored (isAccessibilityElement NO), so the window's
//     children in the tree a client sees are the mirror's top-level
//     elements; the renderer's <window> node is the NSWindow itself. An
//     element the renderer marks `ignored` (an unlabelled layout box) is kept
//     in the mirror, so ids and parents keep their shape, and is skipped the
//     way AppKit skips an ignored view: its children are promoted.
//
// Verbs (JS -> bridge), each a command:
//   axUpdate(win, { root: [ids], focused, nodes: [...], removed: [ids] })
//   axFocusChanged(win, id)
//   axAnnounce(win, text, assertive) -> boolean (whether anybody listens)
//   axClear(win)
// Reads, answered from published state without a hop:
//   axActive(win) -> boolean   a client read this window's mirror lately
//   axListening() -> boolean   VoiceOver is on, or any window was read lately
// Events (bridge -> JS):
//   ax-action { handle?, windowNumber, id, action, value?, start?, length? }
//   ax-wanted { handle?, windowNumber }   a read after a quiet spell
// Test hooks (in-process, no Accessibility permission needed), answering
// through the same legacy attribute API an AX client's requests land on:
//   axRead(win, id, attribute, parameter?) / axNames(win, id) /
//   axPerform(win, id, action) / axSet(win, id, attribute, value) /
//   axHitTest(win, x, y) / axFocused(win)

#import <Cocoa/Cocoa.h>
#include <napi.h>
#include <objc/runtime.h>
#include <pthread.h>

#include <atomic>
#include <cmath>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

#include "channel.h"

// backend.mm's: the handle a worker's window carries, onto an event.
void CALAddWindowHandle(CALEvent& ev, NSWindow* win);

// ---------------------------------------------------------------------------
// what one node is, as pushed
// ---------------------------------------------------------------------------

enum : uint32_t {
  kAXPress = 1 << 0,
  kAXIncrement = 1 << 1,
  kAXDecrement = 1 << 2,
  kAXSetValue = 1 << 3,
  kAXFocus = 1 << 4,
  kAXShowMenu = 1 << 5,
  kAXCancel = 1 << 6,
  kAXExpand = 1 << 7,
  kAXSelect = 1 << 8,
  kAXScroll = 1 << 9,
};

struct AXLine {
  NSUInteger start = 0, length = 0;  // UTF-16 units
  double x = 0, y = 0, w = 0, h = 0;
  // x of each boundary start..start+length, for the focused control only
  std::vector<double> stops;
};

struct AXSpec {
  uint32_t id = 0, parent = 0;
  std::vector<uint32_t> children;
  NSString* role = nil;
  NSString* subrole = nil;
  NSString* roleDescription = nil;
  NSString* label = nil;
  NSString* help = nil;
  NSString* identifier = nil;
  NSString* placeholder = nil;
  NSString* valueDescription = nil;
  int valueKind = 0;  // 0 none, 1 number, 2 string
  double valueNumber = 0;
  NSString* valueString = nil;
  bool hasRange = false;
  double min = 0, max = 0;
  bool enabled = true, focused = false, focusable = false, selected = false,
       required = false, ignored = false, header = false;
  int expanded = -1;  // -1: not expandable
  uint32_t actions = 0;
  double x = 0, y = 0, w = 0, h = 0;
  // tables, outlines, lists: -1 where not said
  int rowIndex = -1, columnIndex = -1, rowCount = -1, columnCount = -1,
      level = -1;
  // text: a field's or a label's characters, and the focused control's
  // geometry
  bool hasText = false, multiline = false, editable = false;
  NSRange selection = {0, 0};
  std::vector<AXLine> lines;
};

static NSString* AXStr(Napi::Object o, const char* k) {
  if (!o.Has(k)) return nil;
  Napi::Value v = o.Get(k);
  if (!v.IsString()) return nil;
  std::u16string s = v.As<Napi::String>().Utf16Value();
  if (s.empty()) return nil;
  return [NSString stringWithCharacters:(const unichar*)s.data() length:s.size()];
}

static double AXNum(Napi::Object o, const char* k, double d) {
  if (!o.Has(k)) return d;
  Napi::Value v = o.Get(k);
  return v.IsNumber() ? v.As<Napi::Number>().DoubleValue() : d;
}

static bool AXBool(Napi::Object o, const char* k, bool d) {
  if (!o.Has(k)) return d;
  Napi::Value v = o.Get(k);
  return v.IsBoolean() ? v.As<Napi::Boolean>().Value() : d;
}

static std::vector<uint32_t> AXIds(Napi::Value v) {
  std::vector<uint32_t> out;
  if (!v.IsArray()) return out;
  Napi::Array a = v.As<Napi::Array>();
  out.reserve(a.Length());
  for (uint32_t i = 0; i < a.Length(); i++) {
    Napi::Value e = a.Get(i);
    if (e.IsNumber()) out.push_back(e.As<Napi::Number>().Uint32Value());
  }
  return out;
}

static AXSpec ParseSpec(Napi::Object o) {
  AXSpec s;
  s.id = (uint32_t)AXNum(o, "id", 0);
  s.parent = (uint32_t)AXNum(o, "parent", 0);
  s.children = AXIds(o.Get("children"));
  s.role = AXStr(o, "role") ?: NSAccessibilityGroupRole;
  s.subrole = AXStr(o, "subrole");
  s.roleDescription = AXStr(o, "roleDescription");
  s.label = AXStr(o, "label");
  s.help = AXStr(o, "help");
  s.identifier = AXStr(o, "identifier");
  s.placeholder = AXStr(o, "placeholder");
  s.valueDescription = AXStr(o, "valueDescription");
  if (o.Has("value")) {
    Napi::Value v = o.Get("value");
    if (v.IsNumber()) {
      s.valueKind = 1;
      s.valueNumber = v.As<Napi::Number>().DoubleValue();
    } else if (v.IsString()) {
      s.valueKind = 2;
      std::u16string u = v.As<Napi::String>().Utf16Value();
      s.valueString = [NSString stringWithCharacters:(const unichar*)u.data()
                                              length:u.size()];
    }
  }
  if (o.Has("min") && o.Get("min").IsNumber() && o.Has("max") &&
      o.Get("max").IsNumber()) {
    s.hasRange = true;
    s.min = AXNum(o, "min", 0);
    s.max = AXNum(o, "max", 0);
  }
  s.enabled = AXBool(o, "enabled", true);
  s.focused = AXBool(o, "focused", false);
  s.focusable = AXBool(o, "focusable", false);
  s.selected = AXBool(o, "selected", false);
  s.required = AXBool(o, "required", false);
  s.ignored = AXBool(o, "ignored", false);
  s.header = AXBool(o, "header", false);
  if (o.Has("expanded") && o.Get("expanded").IsBoolean())
    s.expanded = o.Get("expanded").As<Napi::Boolean>().Value() ? 1 : 0;
  s.actions = (uint32_t)AXNum(o, "actions", 0);
  s.x = AXNum(o, "x", 0);
  s.y = AXNum(o, "y", 0);
  s.w = AXNum(o, "width", 0);
  s.h = AXNum(o, "height", 0);
  s.rowIndex = (int)AXNum(o, "rowIndex", -1);
  s.columnIndex = (int)AXNum(o, "columnIndex", -1);
  s.rowCount = (int)AXNum(o, "rowCount", -1);
  s.columnCount = (int)AXNum(o, "columnCount", -1);
  s.level = (int)AXNum(o, "level", -1);
  if (o.Has("text") && o.Get("text").IsObject()) {
    Napi::Object t = o.Get("text").As<Napi::Object>();
    s.hasText = true;
    s.multiline = AXBool(t, "multiline", false);
    s.editable = AXBool(t, "editable", false);
    double start = std::max(0.0, AXNum(t, "selectionStart", 0));
    double end = std::max(start, AXNum(t, "selectionEnd", start));
    s.selection = NSMakeRange((NSUInteger)start, (NSUInteger)(end - start));
    if (t.Has("lines") && t.Get("lines").IsArray()) {
      Napi::Array lines = t.Get("lines").As<Napi::Array>();
      for (uint32_t i = 0; i < lines.Length(); i++) {
        if (!lines.Get(i).IsObject()) continue;
        Napi::Object l = lines.Get(i).As<Napi::Object>();
        AXLine line;
        line.start = (NSUInteger)std::max(0.0, AXNum(l, "start", 0));
        line.length = (NSUInteger)std::max(0.0, AXNum(l, "length", 0));
        line.x = AXNum(l, "x", 0);
        line.y = AXNum(l, "y", 0);
        line.w = AXNum(l, "width", 0);
        line.h = AXNum(l, "height", 0);
        if (l.Has("stops") && l.Get("stops").IsArray()) {
          Napi::Array st = l.Get("stops").As<Napi::Array>();
          line.stops.reserve(st.Length());
          for (uint32_t k = 0; k < st.Length(); k++) {
            Napi::Value e = st.Get(k);
            line.stops.push_back(e.IsNumber() ? e.As<Napi::Number>().DoubleValue() : 0);
          }
        }
        s.lines.push_back(std::move(line));
      }
    }
  }
  return s;
}

static bool SameStr(NSString* a, NSString* b) {
  return a == b || [a isEqualToString:b];
}

static NSString* TextOf(const AXSpec& s) {
  return s.valueKind == 2 ? s.valueString : nil;
}

static bool SameValue(const AXSpec& a, const AXSpec& b) {
  if (a.valueKind != b.valueKind) return false;
  if (a.valueKind == 1) return a.valueNumber == b.valueNumber;
  if (a.valueKind == 2) return SameStr(a.valueString, b.valueString);
  return true;
}

// ---------------------------------------------------------------------------
// the mirror and its elements
// ---------------------------------------------------------------------------

@class CALAXMirror;

@interface CALAXElement : NSAccessibilityElement {
 @public
  AXSpec spec_;
  __weak CALAXMirror* mirror_;
  NSArray* columns_;          // a table's synthesized AXColumns
  uint64_t columnsVersion_;   // the mirror version they were built at
}
@end

// A table column, which the renderer's tree has no node for: VoiceOver's
// table navigation reads AXColumns, and Chromium synthesizes them the same
// way, from the cells' column indices.
@interface CALAXColumn : NSAccessibilityElement {
 @public
  __weak CALAXElement* table_;
  NSInteger index_;
}
@end

@interface CALAXMirror : NSObject {
 @public
  std::unordered_map<uint32_t, CALAXElement*> elements_;
  std::vector<uint32_t> roots_;
  uint32_t focused_;
  __weak NSWindow* window_;
  uint64_t version_;
  bool menuOpen_;
}
@end

@implementation CALAXMirror
@end

static char kMirrorKey;

static CALAXMirror* MirrorOf(NSWindow* win, bool make) {
  if (!win) return nil;
  CALAXMirror* m = objc_getAssociatedObject(win, &kMirrorKey);
  if (!m && make) {
    m = [[CALAXMirror alloc] init];
    m->window_ = win;
    m->focused_ = 0;
    m->version_ = 0;
    m->menuOpen_ = false;
    objc_setAssociatedObject(win, &kMirrorKey, m, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
  }
  return m;
}

// ---- published state: who is listening -----------------------------------
//
// A read of a window's mirror is the one signal every AX client gives, and
// the renderer's listening gate asks for it from a worker without a hop. The
// global answer adds VoiceOver's own switch, observed through NSWorkspace.

static const double kQuietSeconds = 5;

static std::mutex& gReadMu = *new std::mutex;
static std::unordered_map<long, double>& gLastRead =
    *new std::unordered_map<long, double>;  // windowNumber -> monotonic seconds
static std::atomic<double> gAnyRead{-1e9};
static std::atomic<bool> gVoiceOver{false};
static id gVoiceOverObserver = nil;

static double Now() {
  return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
}

@interface CALAXVoiceOverObserver : NSObject
@end
@implementation CALAXVoiceOverObserver
- (void)observeValueForKeyPath:(NSString*)path
                      ofObject:(id)object
                        change:(NSDictionary*)change
                       context:(void*)context {
  (void)path; (void)object; (void)change; (void)context;
  gVoiceOver = NSWorkspace.sharedWorkspace.isVoiceOverEnabled;
}
@end

// On the UI thread, once.
static void ObserveVoiceOver() {
  if (gVoiceOverObserver) return;
  gVoiceOverObserver = [[CALAXVoiceOverObserver alloc] init];
  [NSWorkspace.sharedWorkspace addObserver:gVoiceOverObserver
                                forKeyPath:@"voiceOverEnabled"
                                   options:NSKeyValueObservingOptionInitial
                                   context:nullptr];
}

// On the UI thread: an AX client read something of this window's mirror.
// The first read after a quiet spell asks the renderer for a fresh push —
// the mirror may be minutes old — and is answered from it meanwhile.
static void NoteRead(CALAXMirror* m) {
  NSWindow* win = m ? m->window_ : nil;
  if (!win) return;
  double now = Now();
  long number = (long)win.windowNumber;
  bool stale;
  {
    std::lock_guard<std::mutex> l(gReadMu);
    auto it = gLastRead.find(number);
    stale = it == gLastRead.end() || now - it->second > kQuietSeconds;
    gLastRead[number] = now;
  }
  gAnyRead = now;
  if (stale && CALListening()) {
    CALEvent ev("ax-wanted");
    ev.Num("windowNumber", (double)number);
    CALAddWindowHandle(ev, win);
    CALEmit(std::move(ev));
  }
}

// ---- element lookup --------------------------------------------------------

static CALAXElement* ElementById(CALAXMirror* m, uint32_t id) {
  if (!m) return nil;
  auto it = m->elements_.find(id);
  return it == m->elements_.end() ? nil : it->second;
}

static NSView* ViewOf(CALAXMirror* m) {
  return m ? m->window_.contentView : nil;
}

// Elements for ids, in order, skipping any the mirror does not hold.
static NSArray* ElementsFor(CALAXMirror* m, const std::vector<uint32_t>& ids) {
  NSMutableArray* out = [NSMutableArray arrayWithCapacity:ids.size()];
  for (uint32_t id : ids) {
    CALAXElement* e = ElementById(m, id);
    if (e) [out addObject:e];
  }
  return out;
}

// Points relative to the content view's top-left -> screen (bottom-left,
// y up), through the view and the window as they are now.
static NSRect ToScreen(CALAXMirror* m, NSRect r) {
  NSView* view = ViewOf(m);
  NSWindow* win = m ? m->window_ : nil;
  if (!view || !win) return NSZeroRect;
  return [win convertRectToScreen:[view convertRect:r toView:nil]];
}

static NSPoint FromScreen(CALAXMirror* m, NSPoint p) {
  NSView* view = ViewOf(m);
  NSWindow* win = m ? m->window_ : nil;
  if (!view || !win) return NSZeroPoint;
  NSRect r = [win convertRectFromScreen:NSMakeRect(p.x, p.y, 0, 0)];
  return [view convertPoint:r.origin fromView:nil];
}

static bool IsTableLike(NSString* role) {
  return [role isEqualToString:NSAccessibilityTableRole] ||
         [role isEqualToString:NSAccessibilityOutlineRole] ||
         [role isEqualToString:@"AXGrid"];
}

// The nearest table or outline above an element, in the mirror.
static CALAXElement* TableOf(CALAXElement* e) {
  CALAXMirror* m = e->mirror_;
  for (CALAXElement* p = ElementById(m, e->spec_.parent); p;
       p = ElementById(m, p->spec_.parent)) {
    if (IsTableLike(p->spec_.role)) return p;
  }
  return nil;
}

// Every descendant of a table that is one of its rows (not a nested
// table's), in tree order.
static void CollectRows(CALAXElement* e, NSMutableArray* out) {
  CALAXMirror* m = e->mirror_;
  for (uint32_t id : e->spec_.children) {
    CALAXElement* kid = ElementById(m, id);
    if (!kid) continue;
    if ([kid->spec_.role isEqualToString:NSAccessibilityRowRole]) {
      [out addObject:kid];
      // an outline's rows nest in the renderer's tree (a tree item holds
      // its group); the outline lists them flat
      CollectRows(kid, out);
    } else if (!IsTableLike(kid->spec_.role)) {
      CollectRows(kid, out);
    }
  }
}

static void CollectCells(CALAXElement* e, NSMutableArray* out) {
  CALAXMirror* m = e->mirror_;
  for (uint32_t id : e->spec_.children) {
    CALAXElement* kid = ElementById(m, id);
    if (!kid) continue;
    if ([kid->spec_.role isEqualToString:NSAccessibilityCellRole]) {
      [out addObject:kid];
    } else if (![kid->spec_.role isEqualToString:NSAccessibilityRowRole] &&
               !IsTableLike(kid->spec_.role)) {
      CollectCells(kid, out);
    }
  }
}

static NSInteger RowIndexOf(CALAXElement* cell) {
  if (cell->spec_.rowIndex >= 0) return cell->spec_.rowIndex;
  CALAXMirror* m = cell->mirror_;
  for (CALAXElement* p = ElementById(m, cell->spec_.parent); p;
       p = ElementById(m, p->spec_.parent)) {
    if ([p->spec_.role isEqualToString:NSAccessibilityRowRole])
      return std::max(0, p->spec_.rowIndex);
  }
  return 0;
}

// ---- text helpers ----------------------------------------------------------

static NSString* TextString(CALAXElement* e) {
  return TextOf(e->spec_) ?: @"";
}

static NSRange ClampRange(NSRange r, NSUInteger len) {
  NSUInteger loc = std::min(r.location, len);
  return NSMakeRange(loc, std::min(r.length, len - loc));
}

// The pushed lines, or one line the size of the element where none were.
static std::vector<AXLine> LinesOf(CALAXElement* e) {
  if (!e->spec_.lines.empty()) return e->spec_.lines;
  AXLine one;
  one.start = 0;
  one.length = TextString(e).length;
  one.x = e->spec_.x;
  one.y = e->spec_.y;
  one.w = e->spec_.w;
  one.h = e->spec_.h;
  return {one};
}

static NSInteger LineFor(const std::vector<AXLine>& lines, NSUInteger index) {
  for (size_t i = 0; i < lines.size(); i++) {
    const AXLine& l = lines[i];
    if (index >= l.start && index < l.start + l.length) return (NSInteger)i;
  }
  // past the last character: the line that ends there (the caret at the
  // end of the text), else the first line starting at it (an empty line)
  for (size_t i = 0; i < lines.size(); i++)
    if (lines[i].start == index) return (NSInteger)i;
  return lines.empty() ? 0 : (NSInteger)lines.size() - 1;
}

static double StopAt(const AXLine& l, NSUInteger index) {
  if (l.stops.empty()) return index <= l.start ? l.x : l.x + l.w;
  NSUInteger k = std::min<NSUInteger>(index - std::min(index, l.start), l.stops.size() - 1);
  return l.x + l.stops[k];
}

// ---------------------------------------------------------------------------
// CALAXElement
// ---------------------------------------------------------------------------

static void Emit(CALAXElement* e, const char* action,
                 void (^more)(CALEvent& ev) = nil) {
  CALAXMirror* m = e->mirror_;
  NSWindow* win = m ? m->window_ : nil;
  if (!win) return;
  CALEvent ev("ax-action");
  ev.Num("windowNumber", (double)win.windowNumber);
  CALAddWindowHandle(ev, win);
  ev.Num("id", e->spec_.id);
  ev.Str("action", action);
  if (more) more(ev);
  CALEmit(std::move(ev));
}

// The deepest element under a point (content coordinates), frontmost (last
// painted) first. Every child is looked into, inside its parent's rect or
// not: a tree item's group, a scrolled list's content and anything placed
// outside its parent are where they are drawn, not where their parent is.
static CALAXElement* HitIn(CALAXElement* e, NSPoint p) {
  CALAXMirror* m = e->mirror_;
  for (auto it = e->spec_.children.rbegin(); it != e->spec_.children.rend(); ++it) {
    CALAXElement* kid = ElementById(m, *it);
    if (!kid) continue;
    CALAXElement* hit = HitIn(kid, p);
    if (hit) return hit;
  }
  const AXSpec& s = e->spec_;
  bool inside = p.x >= s.x && p.x < s.x + s.w && p.y >= s.y && p.y < s.y + s.h;
  return inside && !s.ignored ? e : nil;
}

@implementation CALAXElement

- (BOOL)isAccessibilityElement { return !spec_.ignored; }

- (NSAccessibilityRole)accessibilityRole {
  NoteRead(mirror_);
  return spec_.role;
}
- (NSAccessibilitySubrole)accessibilitySubrole { return spec_.subrole; }
- (NSString*)accessibilityRoleDescription {
  if (spec_.roleDescription) return spec_.roleDescription;
  return NSAccessibilityRoleDescription(spec_.role, spec_.subrole);
}
- (NSString*)accessibilityLabel { return spec_.label; }
- (NSString*)accessibilityHelp { return spec_.help; }
- (NSString*)accessibilityIdentifier { return spec_.identifier; }
- (NSString*)accessibilityPlaceholderValue { return spec_.placeholder; }
- (NSString*)accessibilityValueDescription { return spec_.valueDescription; }

- (id)accessibilityValue {
  if (spec_.valueKind == 1) return @(spec_.valueNumber);
  if (spec_.valueKind == 2) return spec_.valueString;
  return nil;
}
- (id)accessibilityMinValue { return spec_.hasRange ? @(spec_.min) : nil; }
- (id)accessibilityMaxValue { return spec_.hasRange ? @(spec_.max) : nil; }

- (BOOL)isAccessibilityEnabled { return spec_.enabled; }
- (BOOL)isAccessibilityFocused {
  CALAXMirror* m = mirror_;
  return m && m->focused_ == spec_.id;
}
- (BOOL)isAccessibilitySelected { return spec_.selected; }
- (BOOL)isAccessibilityExpanded { return spec_.expanded == 1; }
- (BOOL)isAccessibilityDisclosed { return spec_.expanded == 1; }
- (BOOL)isAccessibilityRequired { return spec_.required; }

- (NSRect)accessibilityFrame {
  NoteRead(mirror_);
  return ToScreen(mirror_, NSMakeRect(spec_.x, spec_.y, spec_.w, spec_.h));
}

- (id)accessibilityParent {
  CALAXMirror* m = mirror_;
  CALAXElement* p = ElementById(m, spec_.parent);
  if (p) return NSAccessibilityUnignoredAncestor(p);
  NSView* view = ViewOf(m);
  return view ? NSAccessibilityUnignoredAncestor(view) : nil;
}

- (NSArray*)accessibilityChildren {
  NoteRead(mirror_);
  return NSAccessibilityUnignoredChildren(ElementsFor(mirror_, spec_.children));
}

- (id)accessibilityWindow {
  CALAXMirror* m = mirror_;
  return m ? m->window_ : nil;
}
- (id)accessibilityTopLevelUIElement { return [self accessibilityWindow]; }

- (id)accessibilityHitTest:(NSPoint)point {
  CALAXElement* hit = HitIn(self, FromScreen(mirror_, point));
  return NSAccessibilityUnignoredAncestor(hit ?: self);
}

- (id)accessibilityFocusedUIElement {
  CALAXMirror* m = mirror_;
  CALAXElement* f = m ? ElementById(m, m->focused_) : nil;
  return f ? NSAccessibilityUnignoredAncestor(f) : self;
}

// ---- actions ---------------------------------------------------------------

- (BOOL)accessibilityPerformPress {
  if (!(spec_.actions & kAXPress)) return NO;
  Emit(self, "press");
  return YES;
}
- (BOOL)accessibilityPerformIncrement {
  if (!(spec_.actions & kAXIncrement)) return NO;
  Emit(self, "increment");
  return YES;
}
- (BOOL)accessibilityPerformDecrement {
  if (!(spec_.actions & kAXDecrement)) return NO;
  Emit(self, "decrement");
  return YES;
}
- (BOOL)accessibilityPerformShowMenu {
  if (!(spec_.actions & kAXShowMenu)) return NO;
  Emit(self, "showMenu");
  return YES;
}
- (BOOL)accessibilityPerformCancel {
  if (!(spec_.actions & kAXCancel)) return NO;
  Emit(self, "cancel");
  return YES;
}
- (BOOL)accessibilityPerformPick { return [self accessibilityPerformPress]; }

- (void)setAccessibilityFocused:(BOOL)focused {
  if (!focused || !(spec_.actions & kAXFocus)) return;
  Emit(self, "focus");
}

- (void)setAccessibilityValue:(id)value {
  if (!(spec_.actions & kAXSetValue)) return;
  if ([value isKindOfClass:[NSNumber class]]) {
    double n = [value doubleValue];
    Emit(self, "setValue", ^(CALEvent& ev) { ev.Num("value", n); });
  } else if ([value isKindOfClass:[NSString class]]) {
    std::string s = [(NSString*)value UTF8String] ?: "";
    Emit(self, "setValue", ^(CALEvent& ev) { ev.Str("value", s); });
  }
}

- (void)setAccessibilitySelectedTextRange:(NSRange)range {
  if (!spec_.hasText) return;
  NSRange r = ClampRange(range, TextString(self).length);
  Emit(self, "setSelection", ^(CALEvent& ev) {
    ev.Num("start", (double)r.location);
    ev.Num("length", (double)r.length);
  });
}

- (void)setAccessibilitySelectedText:(NSString*)text {
  if (!spec_.hasText || !spec_.editable) return;
  std::string s = text.UTF8String ?: "";
  NSRange r = ClampRange(spec_.selection, TextString(self).length);
  Emit(self, "replaceText", ^(CALEvent& ev) {
    ev.Num("start", (double)r.location);
    ev.Num("length", (double)r.length);
    ev.Str("value", s);
  });
}

- (void)setAccessibilityExpanded:(BOOL)expanded {
  if (!(spec_.actions & kAXExpand)) return;
  Emit(self, expanded ? "expand" : "collapse");
}
- (void)setAccessibilityDisclosing:(BOOL)disclosing {
  [self setAccessibilityExpanded:disclosing];
}
- (void)setAccessibilitySelected:(BOOL)selected {
  if (!selected || !(spec_.actions & kAXSelect)) return;
  Emit(self, "select");
}

// ---- text ------------------------------------------------------------------

- (NSInteger)accessibilityNumberOfCharacters { return (NSInteger)TextString(self).length; }

- (NSRange)accessibilitySelectedTextRange {
  return ClampRange(spec_.selection, TextString(self).length);
}

- (NSString*)accessibilitySelectedText {
  NSString* t = TextString(self);
  return [t substringWithRange:ClampRange(spec_.selection, t.length)];
}

- (NSArray<NSValue*>*)accessibilitySelectedTextRanges {
  return @[ [NSValue valueWithRange:[self accessibilitySelectedTextRange]] ];
}

- (NSRange)accessibilityVisibleCharacterRange {
  return NSMakeRange(0, TextString(self).length);
}

- (NSInteger)accessibilityInsertionPointLineNumber {
  return LineFor(LinesOf(self), [self accessibilitySelectedTextRange].location);
}

- (NSString*)accessibilityStringForRange:(NSRange)range {
  NSString* t = TextString(self);
  return [t substringWithRange:ClampRange(range, t.length)];
}

- (NSAttributedString*)accessibilityAttributedStringForRange:(NSRange)range {
  return [[NSAttributedString alloc] initWithString:[self accessibilityStringForRange:range]];
}

- (NSInteger)accessibilityLineForIndex:(NSInteger)index {
  return LineFor(LinesOf(self), (NSUInteger)std::max<NSInteger>(0, index));
}

- (NSRange)accessibilityRangeForLine:(NSInteger)line {
  std::vector<AXLine> lines = LinesOf(self);
  if (line < 0 || line >= (NSInteger)lines.size()) return NSMakeRange(NSNotFound, 0);
  return NSMakeRange(lines[line].start, lines[line].length);
}

- (NSRange)accessibilityRangeForIndex:(NSInteger)index {
  NSString* t = TextString(self);
  if (index < 0 || (NSUInteger)index >= t.length) return NSMakeRange(NSNotFound, 0);
  return [t rangeOfComposedCharacterSequenceAtIndex:(NSUInteger)index];
}

- (NSRange)accessibilityStyleRangeForIndex:(NSInteger)index {
  (void)index;
  return NSMakeRange(0, TextString(self).length);
}

// One rect over the range: the union of each line's part of it, in screen
// coordinates. Exact where the line carries its stops (the focused
// control), the whole line's box where it does not.
- (NSRect)accessibilityFrameForRange:(NSRange)range {
  std::vector<AXLine> lines = LinesOf(self);
  NSUInteger a = range.location, b = range.location + range.length;
  NSRect out = NSZeroRect;
  bool any = false;
  for (const AXLine& l : lines) {
    NSUInteger ls = l.start, le = l.start + l.length;
    bool touches = range.length == 0 ? (a >= ls && a <= le) : (a < le && b > ls) ||
                                                                  (l.length == 0 && a == ls);
    if (!touches) continue;
    double x0 = StopAt(l, std::max(a, ls));
    double x1 = range.length == 0 ? x0 : StopAt(l, std::min(b, le));
    if (x1 < x0) std::swap(x0, x1);
    NSRect r = NSMakeRect(x0, l.y, std::max(1.0, x1 - x0), l.h);
    out = any ? NSUnionRect(out, r) : r;
    any = true;
    if (range.length == 0) break;
  }
  if (!any) return NSZeroRect;
  return ToScreen(mirror_, out);
}

- (NSRange)accessibilityRangeForPosition:(NSPoint)point {
  std::vector<AXLine> lines = LinesOf(self);
  if (lines.empty()) return NSMakeRange(NSNotFound, 0);
  NSPoint p = FromScreen(mirror_, point);
  size_t li = 0;
  for (size_t i = 0; i < lines.size(); i++) {
    li = i;
    if (p.y < lines[i].y + lines[i].h) break;
  }
  const AXLine& l = lines[li];
  NSUInteger best = l.start;
  double bestDist = INFINITY;
  for (NSUInteger k = 0; k <= l.length; k++) {
    double d = std::fabs(StopAt(l, l.start + k) - p.x);
    if (d < bestDist) {
      bestDist = d;
      best = l.start + k;
    }
  }
  NSString* t = TextString(self);
  if (best >= t.length) return NSMakeRange(t.length, 0);
  return [t rangeOfComposedCharacterSequenceAtIndex:best];
}

// ---- tables, outlines, rows, cells ----------------------------------------

- (NSArray*)accessibilityRows {
  NSMutableArray* rows = [NSMutableArray array];
  CollectRows(self, rows);
  return rows;
}
- (NSArray*)accessibilityVisibleRows { return [self accessibilityRows]; }
- (NSArray*)accessibilitySelectedRows {
  NSMutableArray* out = [NSMutableArray array];
  for (CALAXElement* row in [self accessibilityRows])
    if (row->spec_.selected) [out addObject:row];
  return out;
}
- (NSInteger)accessibilityRowCount {
  if (spec_.rowCount >= 0) return spec_.rowCount;
  return (NSInteger)[self accessibilityRows].count;
}

- (NSInteger)accessibilityColumnCount {
  if (spec_.columnCount >= 0) return spec_.columnCount;
  NSMutableArray* cells = [NSMutableArray array];
  for (CALAXElement* row in [self accessibilityRows]) CollectCells(row, cells);
  NSInteger n = 0;
  for (CALAXElement* c in cells) n = std::max<NSInteger>(n, c->spec_.columnIndex + 1);
  return n;
}

- (NSArray*)accessibilityColumns {
  CALAXMirror* m = mirror_;
  if (columns_ && m && columnsVersion_ == m->version_) return columns_;
  NSInteger n = [self accessibilityColumnCount];
  NSMutableArray* cols = [NSMutableArray arrayWithCapacity:(NSUInteger)n];
  for (NSInteger i = 0; i < n; i++) {
    CALAXColumn* c = [[CALAXColumn alloc] init];
    c->table_ = self;
    c->index_ = i;
    [cols addObject:c];
  }
  columns_ = cols;
  columnsVersion_ = m ? m->version_ : 0;
  return cols;
}
- (NSArray*)accessibilityVisibleColumns { return [self accessibilityColumns]; }

- (NSArray*)accessibilityColumnHeaderUIElements {
  // a table's header cells; a cell's own, in its column
  CALAXElement* table = IsTableLike(spec_.role) ? self : TableOf(self);
  if (!table) return nil;
  NSMutableArray* cells = [NSMutableArray array];
  for (CALAXElement* row in [table accessibilityRows]) CollectCells(row, cells);
  NSMutableArray* out = [NSMutableArray array];
  for (CALAXElement* c in cells) {
    if (!c->spec_.header) continue;
    if (table != self && c->spec_.columnIndex != spec_.columnIndex) continue;
    [out addObject:c];
  }
  return out;
}

- (id)accessibilityCellForColumn:(NSInteger)column row:(NSInteger)row {
  NSArray* rows = [self accessibilityRows];
  for (CALAXElement* r in rows) {
    NSMutableArray* cells = [NSMutableArray array];
    CollectCells(r, cells);
    for (CALAXElement* c in cells)
      if (RowIndexOf(c) == row && c->spec_.columnIndex == column) return c;
  }
  return nil;
}

- (NSRange)accessibilityRowIndexRange { return NSMakeRange((NSUInteger)RowIndexOf(self), 1); }
- (NSRange)accessibilityColumnIndexRange {
  return NSMakeRange((NSUInteger)std::max(0, spec_.columnIndex), 1);
}

- (NSInteger)accessibilityIndex {
  if (spec_.rowIndex >= 0) return spec_.rowIndex;
  // a row with no index said: its place among its table's rows
  CALAXElement* table = TableOf(self);
  NSUInteger at = table ? [[table accessibilityRows] indexOfObject:self] : NSNotFound;
  return at == NSNotFound ? 0 : (NSInteger)at;
}

- (NSInteger)accessibilityDisclosureLevel { return std::max(0, spec_.level); }
- (BOOL)isAccessibilityDisclosing { return spec_.expanded == 1; }

- (id)accessibilityDisclosedByRow {
  if (spec_.level <= 0) return nil;
  CALAXElement* table = TableOf(self);
  if (!table) return nil;
  CALAXElement* found = nil;
  for (CALAXElement* r in [table accessibilityRows]) {
    if (r == self) break;
    if (r->spec_.level == spec_.level - 1) found = r;
  }
  return found;
}

- (NSArray*)accessibilityDisclosedRows {
  CALAXElement* table = TableOf(self);
  if (!table) return nil;
  NSMutableArray* out = [NSMutableArray array];
  bool after = false;
  for (CALAXElement* r in [table accessibilityRows]) {
    if (r == self) {
      after = true;
      continue;
    }
    if (!after) continue;
    if (r->spec_.level <= spec_.level) break;
    if (r->spec_.level == spec_.level + 1) [out addObject:r];
  }
  return out;
}

- (NSArray*)accessibilitySelectedChildren {
  NSMutableArray* out = [NSMutableArray array];
  for (id kid in [self accessibilityChildren])
    if ([kid isKindOfClass:[CALAXElement class]] && ((CALAXElement*)kid)->spec_.selected)
      [out addObject:kid];
  return out;
}

// ---- what is advertised ----------------------------------------------------

- (BOOL)isAccessibilitySelectorAllowed:(SEL)sel {
  const AXSpec& s = spec_;
  NSString* role = s.role;
  bool table = IsTableLike(role);
  bool row = [role isEqualToString:NSAccessibilityRowRole];
  bool cell = [role isEqualToString:NSAccessibilityCellRole];

  if (sel == @selector(accessibilityPerformPress)) return (s.actions & kAXPress) != 0;
  // pick is a menu item's, as on an NSMenuItem: an NSButton offers press alone
  if (sel == @selector(accessibilityPerformPick))
    return (s.actions & kAXPress) != 0 && [role isEqualToString:NSAccessibilityMenuItemRole];
  if (sel == @selector(accessibilityPerformIncrement)) return (s.actions & kAXIncrement) != 0;
  if (sel == @selector(accessibilityPerformDecrement)) return (s.actions & kAXDecrement) != 0;
  if (sel == @selector(accessibilityPerformShowMenu)) return (s.actions & kAXShowMenu) != 0;
  if (sel == @selector(accessibilityPerformCancel)) return (s.actions & kAXCancel) != 0;
  if (sel == @selector(setAccessibilityFocused:)) return (s.actions & kAXFocus) != 0;
  if (sel == @selector(setAccessibilityValue:)) return (s.actions & kAXSetValue) != 0;
  if (sel == @selector(setAccessibilityExpanded:) || sel == @selector(setAccessibilityDisclosing:))
    return (s.actions & kAXExpand) != 0;
  if (sel == @selector(setAccessibilitySelected:)) return (s.actions & kAXSelect) != 0;
  if (sel == @selector(setAccessibilitySelectedTextRange:)) return s.hasText && s.editable;
  if (sel == @selector(setAccessibilitySelectedText:)) return s.hasText && s.editable;

  if (sel == @selector(accessibilityValue)) return s.valueKind != 0;
  if (sel == @selector(accessibilityMinValue) || sel == @selector(accessibilityMaxValue))
    return s.hasRange;
  if (sel == @selector(accessibilityValueDescription)) return s.valueDescription != nil;
  if (sel == @selector(accessibilityPlaceholderValue)) return s.placeholder != nil;
  if (sel == @selector(isAccessibilityExpanded)) return s.expanded >= 0 && !row;
  if (sel == @selector(isAccessibilitySelected)) return (s.actions & kAXSelect) || s.selected || row;
  if (sel == @selector(isAccessibilityRequired)) return s.required;

  if (sel == @selector(accessibilityNumberOfCharacters) ||
      sel == @selector(accessibilitySelectedTextRange) ||
      sel == @selector(accessibilitySelectedText) ||
      sel == @selector(accessibilitySelectedTextRanges) ||
      sel == @selector(accessibilityVisibleCharacterRange) ||
      sel == @selector(accessibilityInsertionPointLineNumber) ||
      sel == @selector(accessibilityStringForRange:) ||
      sel == @selector(accessibilityAttributedStringForRange:) ||
      sel == @selector(accessibilityLineForIndex:) ||
      sel == @selector(accessibilityRangeForLine:) ||
      sel == @selector(accessibilityRangeForIndex:) ||
      sel == @selector(accessibilityStyleRangeForIndex:) ||
      sel == @selector(accessibilityFrameForRange:) ||
      sel == @selector(accessibilityRangeForPosition:))
    return s.hasText;

  if (sel == @selector(accessibilityRows) || sel == @selector(accessibilityVisibleRows) ||
      sel == @selector(accessibilitySelectedRows) || sel == @selector(accessibilityRowCount) ||
      sel == @selector(accessibilityColumns) || sel == @selector(accessibilityVisibleColumns) ||
      sel == @selector(accessibilityColumnCount) ||
      sel == @selector(accessibilityCellForColumn:row:))
    return table;
  if (sel == @selector(accessibilityColumnHeaderUIElements)) return table || cell;
  if (sel == @selector(accessibilityRowIndexRange) || sel == @selector(accessibilityColumnIndexRange))
    return cell;
  if (sel == @selector(accessibilityIndex)) return row;
  if (sel == @selector(accessibilityDisclosureLevel) || sel == @selector(isAccessibilityDisclosing) ||
      sel == @selector(accessibilityDisclosedByRow) || sel == @selector(accessibilityDisclosedRows))
    return row && s.level >= 0;
  if (sel == @selector(accessibilitySelectedChildren))
    return [role isEqualToString:NSAccessibilityListRole] ||
           [role isEqualToString:NSAccessibilityTabGroupRole] ||
           [role isEqualToString:NSAccessibilityRadioGroupRole];
  return [super isAccessibilitySelectorAllowed:sel];
}

@end

@implementation CALAXColumn
- (BOOL)isAccessibilityElement { return YES; }
- (NSAccessibilityRole)accessibilityRole { return NSAccessibilityColumnRole; }
- (id)accessibilityParent { return table_; }
- (NSInteger)accessibilityIndex { return index_; }
- (id)accessibilityWindow { return [table_ accessibilityWindow]; }
- (id)accessibilityTopLevelUIElement { return [table_ accessibilityWindow]; }
- (NSArray*)accessibilityChildren {
  CALAXElement* table = table_;
  if (!table) return @[];
  NSMutableArray* cells = [NSMutableArray array];
  for (CALAXElement* row in [table accessibilityRows]) CollectCells(row, cells);
  NSMutableArray* out = [NSMutableArray array];
  for (CALAXElement* c in cells)
    if (c->spec_.columnIndex == index_) [out addObject:c];
  return out;
}
- (NSArray*)accessibilityColumnHeaderUIElements {
  NSMutableArray* out = [NSMutableArray array];
  for (CALAXElement* c in [self accessibilityChildren])
    if (c->spec_.header) [out addObject:c];
  return out;
}
- (NSRect)accessibilityFrame {
  NSRect out = NSZeroRect;
  bool any = false;
  for (CALAXElement* c in [self accessibilityChildren]) {
    NSRect r = [c accessibilityFrame];
    out = any ? NSUnionRect(out, r) : r;
    any = true;
  }
  return out;
}
@end

// ---------------------------------------------------------------------------
// the content view's half (called from CALBackendView's overrides)
// ---------------------------------------------------------------------------

NSArray* CALAXViewChildren(NSView* view) {
  CALAXMirror* m = MirrorOf(view.window, false);
  if (!m) return @[];
  NoteRead(m);
  return NSAccessibilityUnignoredChildren(ElementsFor(m, m->roots_));
}

id CALAXViewHitTest(NSView* view, NSPoint point) {
  CALAXMirror* m = MirrorOf(view.window, false);
  if (!m) return nil;
  NoteRead(m);
  NSPoint p = FromScreen(m, point);
  for (auto it = m->roots_.rbegin(); it != m->roots_.rend(); ++it) {
    CALAXElement* e = ElementById(m, *it);
    CALAXElement* hit = e ? HitIn(e, p) : nil;
    if (hit) return NSAccessibilityUnignoredAncestor(hit);
  }
  return nil;
}

id CALAXViewFocused(NSView* view) {
  CALAXMirror* m = MirrorOf(view.window, false);
  if (!m) return nil;
  NoteRead(m);
  CALAXElement* f = ElementById(m, m->focused_);
  return f ? NSAccessibilityUnignoredAncestor(f) : nil;
}

// ---------------------------------------------------------------------------
// applying an update
// ---------------------------------------------------------------------------

struct AXUpdate {
  std::vector<uint32_t> roots;
  bool hasRoots = false;
  uint32_t focused = 0;
  bool hasFocused = false;
  std::vector<AXSpec> nodes;
  std::vector<uint32_t> removed;
};

// The text edit and selection move a client would want described, from two
// states of one text element (WebKit's and Chromium's private user-info
// keys, which VoiceOver reads to echo typing and caret moves).
static NSDictionary* EditInfo(NSString* before, NSString* after) {
  before = before ?: @"";
  after = after ?: @"";
  NSUInteger bn = before.length, an = after.length, max = std::min(bn, an);
  NSUInteger prefix = 0;
  while (prefix < max && [before characterAtIndex:prefix] == [after characterAtIndex:prefix])
    prefix++;
  NSUInteger suffix = 0;
  while (suffix < max - prefix &&
         [before characterAtIndex:bn - 1 - suffix] == [after characterAtIndex:an - 1 - suffix])
    suffix++;
  NSString* removed = [before substringWithRange:NSMakeRange(prefix, bn - suffix - prefix)];
  NSString* inserted = [after substringWithRange:NSMakeRange(prefix, an - suffix - prefix)];
  NSMutableArray* changes = [NSMutableArray array];
  if (removed.length)
    [changes addObject:@{@"AXTextEditType" : @1, @"AXTextChangeValue" : removed}];
  if (inserted.length)
    [changes addObject:@{@"AXTextEditType" : @3, @"AXTextChangeValue" : inserted}];
  return @{@"AXTextStateChangeType" : @1, @"AXTextChangeValues" : changes};
}

static NSDictionary* SelectionInfo(CALAXElement* e, NSRange before, NSRange after) {
  std::vector<AXLine> lines = LinesOf(e);
  NSInteger lb = LineFor(lines, before.location), la = LineFor(lines, after.location);
  int direction = after.location < before.location   ? 3   // previous
                  : after.location > before.location ? 4   // next
                                                     : 5;  // discontiguous
  int granularity;
  if (lb != la) {
    granularity = 3;  // line
  } else {
    NSUInteger d = after.location > before.location ? after.location - before.location
                                                    : before.location - after.location;
    NSString* t = TextString(e);
    NSUInteger lo = std::min(before.location, after.location);
    NSRange one = lo < t.length ? [t rangeOfComposedCharacterSequenceAtIndex:lo]
                                : NSMakeRange(lo, 1);
    granularity = d <= one.length ? 1 : 2;  // character, word
  }
  bool extend = after.length > 0 || before.length > 0;
  return @{
    @"AXTextStateChangeType" : extend ? @3 : @2,
    @"AXTextSelectionDirection" : @(direction),
    @"AXTextSelectionGranularity" : @(granularity),
  };
}

static void Post(id element, NSString* name, NSDictionary* info = nil) {
  if (info) NSAccessibilityPostNotificationWithUserInfo(element, name, info);
  else NSAccessibilityPostNotification(element, name);
}

static void ApplyUpdate(NSWindow* win, AXUpdate& u) {
  CALAXMirror* m = MirrorOf(win, true);
  ObserveVoiceOver();
  m->version_++;
  bool layout = false;
  NSMutableArray* changed = [NSMutableArray array];

  for (uint32_t id : u.removed) {
    CALAXElement* e = ElementById(m, id);
    if (!e) continue;
    if (m->menuOpen_ && [e->spec_.role isEqualToString:NSAccessibilityMenuRole] &&
        std::find(m->roots_.begin(), m->roots_.end(), id) != m->roots_.end()) {
      Post(e, @"AXMenuClosed");
      m->menuOpen_ = false;
    }
    Post(e, NSAccessibilityUIElementDestroyedNotification);
    e->mirror_ = nil;
    m->elements_.erase(id);
    layout = true;
  }

  for (AXSpec& s : u.nodes) {
    CALAXElement* e = ElementById(m, s.id);
    if (!e) {
      e = [[CALAXElement alloc] init];
      e->mirror_ = m;
      e->spec_ = std::move(s);
      m->elements_[e->spec_.id] = e;
      Post(e, NSAccessibilityCreatedNotification);
      layout = true;
      continue;
    }
    AXSpec before = std::move(e->spec_);
    e->spec_ = std::move(s);
    const AXSpec& now = e->spec_;
    bool focused = m->focused_ == now.id;
    if (!SameValue(before, now)) {
      NSDictionary* info = nil;
      if (now.hasText && now.editable && focused)
        info = EditInfo(TextOf(before), TextOf(now));
      Post(e, NSAccessibilityValueChangedNotification, info);
    }
    if (!SameStr(before.label, now.label))
      Post(e, NSAccessibilityTitleChangedNotification);
    if (now.hasText && !NSEqualRanges(before.selection, now.selection)) {
      NSDictionary* info = focused && SameValue(before, now)
                               ? SelectionInfo(e, before.selection, now.selection)
                               : nil;
      Post(e, NSAccessibilitySelectedTextChangedNotification, info);
    }
    if (before.selected != now.selected) {
      CALAXElement* table = [now.role isEqualToString:NSAccessibilityRowRole] ? TableOf(e) : nil;
      if (table) {
        Post(table, NSAccessibilitySelectedRowsChangedNotification);
      } else {
        id parent = [e accessibilityParent];
        if (parent) Post(parent, NSAccessibilitySelectedChildrenChangedNotification);
      }
    }
    if (before.expanded != now.expanded && now.expanded >= 0 && before.expanded >= 0) {
      if ([now.role isEqualToString:NSAccessibilityRowRole])
        Post(e, now.expanded ? NSAccessibilityRowExpandedNotification
                             : NSAccessibilityRowCollapsedNotification);
      else
        Post(e, NSAccessibilityValueChangedNotification);  // AXExpanded moved
    }
    if (before.children != now.children || before.x != now.x || before.y != now.y ||
        before.w != now.w || before.h != now.h || before.ignored != now.ignored) {
      layout = true;
      if (!now.ignored) [changed addObject:e];
    }
    if (before.enabled != now.enabled || !SameStr(before.help, now.help) ||
        !SameStr(before.role, now.role) || !SameStr(before.subrole, now.subrole)) {
      [changed addObject:e];
      layout = true;
    }
  }

  if (u.hasRoots && u.roots != m->roots_) {
    m->roots_ = std::move(u.roots);
    layout = true;
  }
  if (u.hasFocused) m->focused_ = u.focused;

  // a popup whose content is a menu is announced as one opening, the way
  // an NSMenu is (HIServices' name; AppKit has no constant for it)
  if (!m->menuOpen_ && win.isVisible && !m->roots_.empty()) {
    CALAXElement* first = ElementById(m, m->roots_.front());
    if (first && [first->spec_.role isEqualToString:NSAccessibilityMenuRole]) {
      m->menuOpen_ = true;
      Post(first, @"AXMenuOpened");
    }
  }

  if (layout) {
    Post(win, NSAccessibilityLayoutChangedNotification,
         changed.count ? @{NSAccessibilityUIElementsKey : changed} : nil);
  }
}

static void ClearMirror(NSWindow* win) {
  CALAXMirror* m = MirrorOf(win, false);
  if (!m) return;
  for (auto& [id, e] : m->elements_) {
    (void)id;
    Post(e, NSAccessibilityUIElementDestroyedNotification);
    e->mirror_ = nil;
  }
  m->elements_.clear();
  m->roots_.clear();
  m->focused_ = 0;
  m->menuOpen_ = false;
  objc_setAssociatedObject(win, &kMirrorKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// ---------------------------------------------------------------------------
// verbs
// ---------------------------------------------------------------------------

// The window a verb names, resolved inside its command: a worker's handle or
// pump mode's window itself.
static bool OnWindow(Napi::Value v, const char* fn, void (^body)(NSWindow* win)) {
  id target = v.IsExternal() ? CALHandleTarget(v) : nil;
  if (!target) {
    Napi::TypeError::New(v.Env(), std::string(fn) + ": expected a createWindow2 window")
        .ThrowAsJavaScriptException();
    return false;
  }
  CALOnUI(^{
    NSWindow* win = CALResolve(target);
    if ([win isKindOfClass:[NSWindow class]]) body(win);
  });
  return true;
}

// axUpdate(win, { root, focused, nodes, removed })
static Napi::Value AXUpdateFn(const Napi::CallbackInfo& info) {
  Napi::Env env = info.Env();
  if (!info[1].IsObject()) {
    Napi::TypeError::New(env, "axUpdate: expected (window, update)").ThrowAsJavaScriptException();
    return env.Undefined();
  }
  Napi::Object o = info[1].As<Napi::Object>();
  auto u = std::make_shared<AXUpdate>();
  if (o.Has("root") && o.Get("root").IsArray()) {
    u->hasRoots = true;
    u->roots = AXIds(o.Get("root"));
  }
  if (o.Has("focused") && o.Get("focused").IsNumber()) {
    u->hasFocused = true;
    u->focused = o.Get("focused").As<Napi::Number>().Uint32Value();
  }
  if (o.Has("nodes") && o.Get("nodes").IsArray()) {
    Napi::Array a = o.Get("nodes").As<Napi::Array>();
    u->nodes.reserve(a.Length());
    for (uint32_t i = 0; i < a.Length(); i++)
      if (a.Get(i).IsObject()) u->nodes.push_back(ParseSpec(a.Get(i).As<Napi::Object>()));
  }
  u->removed = AXIds(o.Get("removed"));
  OnWindow(info[0], "axUpdate", ^(NSWindow* win) { ApplyUpdate(win, *u); });
  return env.Undefined();
}

// axFocusChanged(win, id) — after the update that carries the new focus.
static Napi::Value AXFocusChangedFn(const Napi::CallbackInfo& info) {
  uint32_t fid = info[1].IsNumber() ? info[1].As<Napi::Number>().Uint32Value() : 0;
  OnWindow(info[0], "axFocusChanged", ^(NSWindow* win) {
    CALAXMirror* m = MirrorOf(win, false);
    if (m) m->focused_ = fid;
    CALAXElement* e = ElementById(m, fid);
    id target = e ? NSAccessibilityUnignoredAncestor(e) : win;
    Post(target, NSAccessibilityFocusedUIElementChangedNotification);
  });
  return info.Env().Undefined();
}

static bool Listening() {
  return gVoiceOver.load() || Now() - gAnyRead.load() < kQuietSeconds;
}

// axAnnounce(win, text, assertive) -> whether anybody was listening
static Napi::Value AXAnnounceFn(const Napi::CallbackInfo& info) {
  Napi::Env env = info.Env();
  NSString* text = info[1].IsString()
                       ? [NSString stringWithUTF8String:info[1].As<Napi::String>().Utf8Value().c_str()]
                       : @"";
  bool assertive = info[2].IsBoolean() && info[2].As<Napi::Boolean>().Value();
  bool listening = Listening();
  if (!listening || text.length == 0) return Napi::Boolean::New(env, false);
  OnWindow(info[0], "axAnnounce", ^(NSWindow* win) {
    (void)win;
    NSAccessibilityPostNotificationWithUserInfo(
        NSApp, NSAccessibilityAnnouncementRequestedNotification, @{
          NSAccessibilityAnnouncementKey : text,
          NSAccessibilityPriorityKey :
              @(assertive ? NSAccessibilityPriorityHigh : NSAccessibilityPriorityMedium),
        });
  });
  return Napi::Boolean::New(env, true);
}

static Napi::Value AXClearFn(const Napi::CallbackInfo& info) {
  OnWindow(info[0], "axClear", ^(NSWindow* win) { ClearMirror(win); });
  return info.Env().Undefined();
}

static long WindowNumberOf(Napi::Value v) {
  if (!v.IsExternal()) return 0;
  id t = CALHandleTarget(v);
  if ([t isKindOfClass:[CALHandle class]]) return ((CALHandle*)t)->number_.load();
  if ([t isKindOfClass:[NSWindow class]] && pthread_main_np()) return (long)((NSWindow*)t).windowNumber;
  return 0;
}

// axActive(win) -> a client read this window's mirror in the last few seconds
static Napi::Value AXActiveFn(const Napi::CallbackInfo& info) {
  long number = WindowNumberOf(info[0]);
  double now = Now();
  bool active = false;
  if (number) {
    std::lock_guard<std::mutex> l(gReadMu);
    auto it = gLastRead.find(number);
    active = it != gLastRead.end() && now - it->second < kQuietSeconds;
  }
  return Napi::Boolean::New(info.Env(), active);
}

// axListening() -> VoiceOver is on, or any window was read lately
static Napi::Value AXListeningFn(const Napi::CallbackInfo& info) {
  if (pthread_main_np()) {
    // pump mode: the observer is installed with the first update; before
    // it, ask once
    if (!gVoiceOverObserver) gVoiceOver = NSWorkspace.sharedWorkspace.isVoiceOverEnabled;
  }
  return Napi::Boolean::New(info.Env(), Listening());
}

// ---------------------------------------------------------------------------
// test hooks: the legacy attribute API, which is what an AX client's
// requests land on in-process (AppKit maps each attribute to the methods
// above and asks isAccessibilitySelectorAllowed: first)
// ---------------------------------------------------------------------------

static id TargetIn(NSWindow* win, uint32_t id) {
  if (id == 0) return win;
  return ElementById(MirrorOf(win, false), id);
}

// An AX value as plain data, built on the UI thread.
struct AXPlain {
  enum Kind { kNull, kStr, kNum, kBool, kRect, kRange, kPoint, kElement, kList } kind = kNull;
  std::string s;
  double n[4] = {0, 0, 0, 0};
  std::vector<AXPlain> list;
};

static AXPlain Plain(id v, int depth = 0) {
  AXPlain p;
  if (!v) return p;
  if ([v isKindOfClass:[NSString class]]) {
    p.kind = AXPlain::kStr;
    p.s = [(NSString*)v UTF8String] ?: "";
  } else if ([v isKindOfClass:[NSAttributedString class]]) {
    p.kind = AXPlain::kStr;
    p.s = [((NSAttributedString*)v).string UTF8String] ?: "";
  } else if ([v isKindOfClass:[NSNumber class]]) {
    NSNumber* num = v;
    if (strcmp(num.objCType, @encode(BOOL)) == 0 || strcmp(num.objCType, "c") == 0) {
      p.kind = AXPlain::kBool;
      p.n[0] = num.boolValue;
    } else {
      p.kind = AXPlain::kNum;
      p.n[0] = num.doubleValue;
    }
  } else if ([v isKindOfClass:[NSValue class]]) {
    NSValue* val = v;
    const char* t = val.objCType;
    if (strcmp(t, @encode(NSRect)) == 0) {
      NSRect r = val.rectValue;
      p.kind = AXPlain::kRect;
      p.n[0] = r.origin.x; p.n[1] = r.origin.y; p.n[2] = r.size.width; p.n[3] = r.size.height;
    } else if (strcmp(t, @encode(NSRange)) == 0) {
      NSRange r = val.rangeValue;
      p.kind = AXPlain::kRange;
      p.n[0] = r.location == NSNotFound ? -1 : (double)r.location;
      p.n[1] = (double)r.length;
    } else if (strcmp(t, @encode(NSPoint)) == 0) {
      NSPoint pt = val.pointValue;
      p.kind = AXPlain::kPoint;
      p.n[0] = pt.x; p.n[1] = pt.y;
    }
  } else if ([v isKindOfClass:[CALAXElement class]]) {
    p.kind = AXPlain::kElement;
    p.n[0] = ((CALAXElement*)v)->spec_.id;
  } else if ([v isKindOfClass:[CALAXColumn class]]) {
    p.kind = AXPlain::kElement;
    p.s = "column";
    p.n[0] = (double)((CALAXColumn*)v)->index_;
  } else if ([v isKindOfClass:[NSWindow class]]) {
    p.kind = AXPlain::kElement;
    p.s = "window";
  } else if ([v isKindOfClass:[NSArray class]] && depth < 2) {
    p.kind = AXPlain::kList;
    for (id e in (NSArray*)v) p.list.push_back(Plain(e, depth + 1));
  } else {
    p.kind = AXPlain::kStr;
    p.s = [[v description] UTF8String] ?: "";
  }
  return p;
}

static Napi::Value ToJS(Napi::Env env, const AXPlain& p) {
  switch (p.kind) {
    case AXPlain::kNull: return env.Null();
    case AXPlain::kStr: return Napi::String::New(env, p.s);
    case AXPlain::kNum: return Napi::Number::New(env, p.n[0]);
    case AXPlain::kBool: return Napi::Boolean::New(env, p.n[0] != 0);
    case AXPlain::kRect: {
      Napi::Object o = Napi::Object::New(env);
      o.Set("x", p.n[0]); o.Set("y", p.n[1]); o.Set("width", p.n[2]); o.Set("height", p.n[3]);
      return o;
    }
    case AXPlain::kRange: {
      Napi::Object o = Napi::Object::New(env);
      o.Set("location", p.n[0]); o.Set("length", p.n[1]);
      return o;
    }
    case AXPlain::kPoint: {
      Napi::Object o = Napi::Object::New(env);
      o.Set("x", p.n[0]); o.Set("y", p.n[1]);
      return o;
    }
    case AXPlain::kElement: {
      Napi::Object o = Napi::Object::New(env);
      if (p.s == "window") o.Set("window", true);
      else if (p.s == "column") o.Set("column", p.n[0]);
      else o.Set("id", p.n[0]);
      return o;
    }
    case AXPlain::kList: {
      Napi::Array a = Napi::Array::New(env, p.list.size());
      for (size_t i = 0; i < p.list.size(); i++) a.Set((uint32_t)i, ToJS(env, p.list[i]));
      return a;
    }
  }
  return env.Null();
}

// A parameter for a parameterized attribute: a number, { location, length }
// or { x, y } (screen, bottom-left), or [column, row].
static id ParamFrom(Napi::Value v) {
  if (v.IsNumber()) return @(v.As<Napi::Number>().DoubleValue());
  if (v.IsArray()) {
    Napi::Array a = v.As<Napi::Array>();
    NSMutableArray* out = [NSMutableArray array];
    for (uint32_t i = 0; i < a.Length(); i++)
      [out addObject:@(a.Get(i).As<Napi::Number>().DoubleValue())];
    return out;
  }
  if (v.IsObject()) {
    Napi::Object o = v.As<Napi::Object>();
    if (o.Has("location"))
      return [NSValue valueWithRange:NSMakeRange((NSUInteger)AXNum(o, "location", 0),
                                                 (NSUInteger)AXNum(o, "length", 0))];
    if (o.Has("x")) return [NSValue valueWithPoint:NSMakePoint(AXNum(o, "x", 0), AXNum(o, "y", 0))];
  }
  if (v.IsString()) return [NSString stringWithUTF8String:v.As<Napi::String>().Utf8Value().c_str()];
  if (v.IsBoolean()) return @(v.As<Napi::Boolean>().Value());
  return nil;
}

static uint32_t IdArg(const Napi::CallbackInfo& info, size_t i) {
  return info[i].IsNumber() ? info[i].As<Napi::Number>().Uint32Value() : 0;
}

// What AppKit's AX server does with a client's request for an attribute:
// find the method the attribute names, ask isAccessibilitySelectorAllowed:,
// call it. NSAccessibilityElement answers only the method-based protocol
// in-process (the legacy accessibilityAttributeValue: family is the server's
// translation, not the element's), so the test hooks carry the same table
// for the attributes this file implements.
struct AXAttr {
  const char* name;
  SEL get;
  SEL set;
};

static const std::vector<AXAttr>& Attributes() {
  static const std::vector<AXAttr> table = {
      {"AXRole", @selector(accessibilityRole), nil},
      {"AXSubrole", @selector(accessibilitySubrole), nil},
      {"AXRoleDescription", @selector(accessibilityRoleDescription), nil},
      {"AXDescription", @selector(accessibilityLabel), nil},
      {"AXHelp", @selector(accessibilityHelp), nil},
      {"AXIdentifier", @selector(accessibilityIdentifier), nil},
      {"AXPlaceholderValue", @selector(accessibilityPlaceholderValue), nil},
      {"AXValue", @selector(accessibilityValue), @selector(setAccessibilityValue:)},
      {"AXValueDescription", @selector(accessibilityValueDescription), nil},
      {"AXMinValue", @selector(accessibilityMinValue), nil},
      {"AXMaxValue", @selector(accessibilityMaxValue), nil},
      {"AXEnabled", @selector(isAccessibilityEnabled), nil},
      {"AXFocused", @selector(isAccessibilityFocused), @selector(setAccessibilityFocused:)},
      {"AXSelected", @selector(isAccessibilitySelected), @selector(setAccessibilitySelected:)},
      {"AXExpanded", @selector(isAccessibilityExpanded), @selector(setAccessibilityExpanded:)},
      {"AXRequired", @selector(isAccessibilityRequired), nil},
      {"AXFrame", @selector(accessibilityFrame), nil},
      {"AXParent", @selector(accessibilityParent), nil},
      {"AXChildren", @selector(accessibilityChildren), nil},
      {"AXWindow", @selector(accessibilityWindow), nil},
      {"AXTopLevelUIElement", @selector(accessibilityTopLevelUIElement), nil},
      {"AXFocusedUIElement", @selector(accessibilityFocusedUIElement), nil},
      {"AXNumberOfCharacters", @selector(accessibilityNumberOfCharacters), nil},
      {"AXSelectedTextRange", @selector(accessibilitySelectedTextRange),
       @selector(setAccessibilitySelectedTextRange:)},
      {"AXSelectedText", @selector(accessibilitySelectedText), @selector(setAccessibilitySelectedText:)},
      {"AXSelectedTextRanges", @selector(accessibilitySelectedTextRanges), nil},
      {"AXVisibleCharacterRange", @selector(accessibilityVisibleCharacterRange), nil},
      {"AXInsertionPointLineNumber", @selector(accessibilityInsertionPointLineNumber), nil},
      {"AXRows", @selector(accessibilityRows), nil},
      {"AXVisibleRows", @selector(accessibilityVisibleRows), nil},
      {"AXSelectedRows", @selector(accessibilitySelectedRows), nil},
      {"AXRowCount", @selector(accessibilityRowCount), nil},
      {"AXColumns", @selector(accessibilityColumns), nil},
      {"AXVisibleColumns", @selector(accessibilityVisibleColumns), nil},
      {"AXColumnCount", @selector(accessibilityColumnCount), nil},
      {"AXColumnHeaderUIElements", @selector(accessibilityColumnHeaderUIElements), nil},
      {"AXRowIndexRange", @selector(accessibilityRowIndexRange), nil},
      {"AXColumnIndexRange", @selector(accessibilityColumnIndexRange), nil},
      {"AXIndex", @selector(accessibilityIndex), nil},
      {"AXDisclosureLevel", @selector(accessibilityDisclosureLevel), nil},
      {"AXDisclosing", @selector(isAccessibilityDisclosing), @selector(setAccessibilityDisclosing:)},
      {"AXDisclosedByRow", @selector(accessibilityDisclosedByRow), nil},
      {"AXDisclosedRows", @selector(accessibilityDisclosedRows), nil},
      {"AXSelectedChildren", @selector(accessibilitySelectedChildren), nil},
  };
  return table;
}

static const std::vector<AXAttr>& Parameterized() {
  static const std::vector<AXAttr> table = {
      {"AXLineForIndex", @selector(accessibilityLineForIndex:), nil},
      {"AXRangeForLine", @selector(accessibilityRangeForLine:), nil},
      {"AXStringForRange", @selector(accessibilityStringForRange:), nil},
      {"AXAttributedStringForRange", @selector(accessibilityAttributedStringForRange:), nil},
      {"AXBoundsForRange", @selector(accessibilityFrameForRange:), nil},
      {"AXRangeForPosition", @selector(accessibilityRangeForPosition:), nil},
      {"AXRangeForIndex", @selector(accessibilityRangeForIndex:), nil},
      {"AXStyleRangeForIndex", @selector(accessibilityStyleRangeForIndex:), nil},
      {"AXCellForColumnAndRow", @selector(accessibilityCellForColumn:row:), nil},
  };
  return table;
}

static const std::vector<AXAttr>& Actions() {
  static const std::vector<AXAttr> table = {
      {"AXPress", @selector(accessibilityPerformPress), nil},
      {"AXIncrement", @selector(accessibilityPerformIncrement), nil},
      {"AXDecrement", @selector(accessibilityPerformDecrement), nil},
      {"AXShowMenu", @selector(accessibilityPerformShowMenu), nil},
      {"AXCancel", @selector(accessibilityPerformCancel), nil},
      {"AXPick", @selector(accessibilityPerformPick), nil},
  };
  return table;
}

static const AXAttr* Find(const std::vector<AXAttr>& table, NSString* name) {
  for (const AXAttr& a : table)
    if ([name isEqualToString:@(a.name)]) return &a;
  return nullptr;
}

static bool Allowed(id el, SEL sel) {
  if (!sel || ![el respondsToSelector:sel]) return false;
  if ([el respondsToSelector:@selector(isAccessibilitySelectorAllowed:)])
    return [el isAccessibilitySelectorAllowed:sel];
  return true;
}

// Calls sel on el with up to two arguments boxed as AppKit boxes them
// (NSNumber, NSValue of a range or a point), and boxes the result the same
// way.
static id Invoke(id el, SEL sel, NSArray* args) {
  NSMethodSignature* sig = [el methodSignatureForSelector:sel];
  if (!sig) return nil;
  NSInvocation* inv = [NSInvocation invocationWithMethodSignature:sig];
  inv.selector = sel;
  inv.target = el;
  for (NSUInteger i = 0; i < args.count && i + 2 < sig.numberOfArguments; i++) {
    const char* t = [sig getArgumentTypeAtIndex:i + 2];
    id a = args[i];
    if (t[0] == '@') {
      id v = a;
      [inv setArgument:&v atIndex:i + 2];
    } else if (strcmp(t, @encode(NSRange)) == 0) {
      NSRange r = [a rangeValue];
      [inv setArgument:&r atIndex:i + 2];
    } else if (strcmp(t, @encode(NSPoint)) == 0) {
      NSPoint p = [a pointValue];
      [inv setArgument:&p atIndex:i + 2];
    } else if (strcmp(t, @encode(BOOL)) == 0) {
      BOOL b = [a boolValue];
      [inv setArgument:&b atIndex:i + 2];
    } else {
      NSInteger n = [a integerValue];
      [inv setArgument:&n atIndex:i + 2];
    }
  }
  [inv invoke];
  const char* r = sig.methodReturnType;
  if (r[0] == 'v') return nil;
  if (r[0] == '@') {
    __unsafe_unretained id out = nil;
    [inv getReturnValue:&out];
    return out;
  }
  if (strcmp(r, @encode(NSRect)) == 0) {
    NSRect v;
    [inv getReturnValue:&v];
    return [NSValue valueWithRect:v];
  }
  if (strcmp(r, @encode(NSRange)) == 0) {
    NSRange v;
    [inv getReturnValue:&v];
    return [NSValue valueWithRange:v];
  }
  if (strcmp(r, @encode(BOOL)) == 0) {
    BOOL v;
    [inv getReturnValue:&v];
    return @(v);
  }
  NSInteger v;
  [inv getReturnValue:&v];
  return @(v);
}

// axRead(win, id, attribute, parameter?) — id 0 is the window
static Napi::Value AXReadFn(const Napi::CallbackInfo& info) {
  id target = CALHandleTarget(info[0]);
  uint32_t eid = IdArg(info, 1);
  NSString* attr = [NSString stringWithUTF8String:info[2].As<Napi::String>().Utf8Value().c_str()];
  id param = info.Length() > 3 && !info[3].IsFunction() ? ParamFrom(info[3]) : nil;
  return CALAnswer(info, "axRead", ^CALValueBlock {
    NSWindow* win = CALResolve(target);
    id el = TargetIn(win, eid);
    id v = nil;
    const AXAttr* a = Find(param ? Parameterized() : Attributes(), attr);
    if (el && a && Allowed(el, a->get)) {
      NSArray* args = !param ? @[]
                      : [param isKindOfClass:[NSArray class]] ? param
                                                              : @[ param ];
      v = Invoke(el, a->get, args);
    }
    auto plain = std::make_shared<AXPlain>(Plain(v));
    return ^Napi::Value(Napi::Env e) { return ToJS(e, *plain); };
  });
}

// axNames(win, id) -> { attributes, parameterized, actions, settable }
static Napi::Value AXNamesFn(const Napi::CallbackInfo& info) {
  id target = CALHandleTarget(info[0]);
  uint32_t eid = IdArg(info, 1);
  return CALAnswer(info, "axNames", ^CALValueBlock {
    NSWindow* win = CALResolve(target);
    id el = TargetIn(win, eid);
    auto names = std::make_shared<std::vector<std::vector<std::string>>>(4);
    if (el) {
      for (const AXAttr& a : Attributes()) {
        if (Allowed(el, a.get)) (*names)[0].push_back(a.name);
        if (Allowed(el, a.set)) (*names)[3].push_back(a.name);
      }
      for (const AXAttr& a : Parameterized())
        if (Allowed(el, a.get)) (*names)[1].push_back(a.name);
      for (const AXAttr& a : Actions())
        if (Allowed(el, a.get)) (*names)[2].push_back(a.name);
    }
    return ^Napi::Value(Napi::Env e) {
      Napi::Object o = Napi::Object::New(e);
      const char* keys[] = {"attributes", "parameterized", "actions", "settable"};
      for (int k = 0; k < 4; k++) {
        Napi::Array a = Napi::Array::New(e, (*names)[k].size());
        for (size_t i = 0; i < (*names)[k].size(); i++) a.Set((uint32_t)i, (*names)[k][i]);
        o.Set(keys[k], a);
      }
      return o;
    };
  });
}

// axPerform(win, id, action) — 'AXPress', 'AXIncrement', ...
static Napi::Value AXPerformFn(const Napi::CallbackInfo& info) {
  id target = CALHandleTarget(info[0]);
  uint32_t eid = IdArg(info, 1);
  NSString* action = [NSString stringWithUTF8String:info[2].As<Napi::String>().Utf8Value().c_str()];
  return CALAnswer(info, "axPerform", ^CALValueBlock {
    id el = TargetIn(CALResolve(target), eid);
    const AXAttr* a = Find(Actions(), action);
    bool known = el && a && Allowed(el, a->get);
    if (known) Invoke(el, a->get, @[]);
    return ^Napi::Value(Napi::Env e) { return Napi::Boolean::New(e, known); };
  });
}

// axSet(win, id, attribute, value)
static Napi::Value AXSetFn(const Napi::CallbackInfo& info) {
  id target = CALHandleTarget(info[0]);
  uint32_t eid = IdArg(info, 1);
  NSString* attr = [NSString stringWithUTF8String:info[2].As<Napi::String>().Utf8Value().c_str()];
  id value = ParamFrom(info[3]);
  return CALAnswer(info, "axSet", ^CALValueBlock {
    id el = TargetIn(CALResolve(target), eid);
    const AXAttr* a = Find(Attributes(), attr);
    bool settable = el && value && a && Allowed(el, a->set);
    if (settable) Invoke(el, a->set, @[ value ]);
    return ^Napi::Value(Napi::Env e) { return Napi::Boolean::New(e, settable); };
  });
}

// axHitTest(win, x, y) — x, y in points from the content's top-left; the
// element AppKit's hit test reaches, as axRead names one
static Napi::Value AXHitTestFn(const Napi::CallbackInfo& info) {
  id target = CALHandleTarget(info[0]);
  double x = info[1].As<Napi::Number>().DoubleValue();
  double y = info[2].As<Napi::Number>().DoubleValue();
  return CALAnswer(info, "axHitTest", ^CALValueBlock {
    NSWindow* win = CALResolve(target);
    NSView* view = win.contentView;
    id hit = nil;
    if (view) {
      NSRect r = ToScreen(MirrorOf(win, true), NSMakeRect(x, y, 0, 0));
      hit = [win accessibilityHitTest:r.origin];
    }
    auto plain = std::make_shared<AXPlain>(Plain(hit));
    return ^Napi::Value(Napi::Env e) { return ToJS(e, *plain); };
  });
}

// axFocused(win) — the window's focused element, as AppKit answers it
static Napi::Value AXFocusedFn(const Napi::CallbackInfo& info) {
  id target = CALHandleTarget(info[0]);
  return CALAnswer(info, "axFocused", ^CALValueBlock {
    NSWindow* win = CALResolve(target);
    id f = [win.contentView accessibilityFocusedUIElement];
    auto plain = std::make_shared<AXPlain>(Plain(f));
    return ^Napi::Value(Napi::Env e) { return ToJS(e, *plain); };
  });
}


void InitAccessibility(Napi::Env env, Napi::Object exports) {
#define AFN(js, fn) exports.Set(js, Napi::Function::New(env, fn))
  AFN("axUpdate", AXUpdateFn);
  AFN("axFocusChanged", AXFocusChangedFn);
  AFN("axAnnounce", AXAnnounceFn);
  AFN("axClear", AXClearFn);
  AFN("axActive", AXActiveFn);
  AFN("axListening", AXListeningFn);
  AFN("axRead", AXReadFn);
  AFN("axNames", AXNamesFn);
  AFN("axPerform", AXPerformFn);
  AFN("axSet", AXSetFn);
  AFN("axHitTest", AXHitTestFn);
  AFN("axFocused", AXFocusedFn);
#undef AFN
}
