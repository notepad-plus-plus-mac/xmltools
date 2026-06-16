// XML Tools — macOS port
//
// Port of the Windows XML Tools plugin (nickgravgaard/xmltools, currently
// maintained at github.com/morbac/xmltools). The Windows plugin leans on
// MSXML (COM) for validation, XPath, and XSLT; the macOS port replaces
// that with libxml2 + libxslt (both ship in the macOS SDK).
//
// The user-visible surface matches the Windows version one-for-one:
//   * Menu with 25+ items (same structure and shortcuts where possible)
//   * Pretty-print / Linearize via QuickXml (pure C++, bundled verbatim)
//   * Current XML Path (basic + with-predicates) via QuickXml
//   * Escape / Unescape selection with per-entity toggles from Options
//   * Comment / Uncomment selection with nested-comment escape logic
//   * Validate / Check syntax / First/Previous/Next/Last error navigation
//   * Evaluate XPath expression dialog
//   * XSL Transformation dialog
//   * Options dialog (property grid-style NSOutlineView)
//   * Debug window (append-only NSTextView log)
//   * About dialog with donate / homepage links
//
// Config is persisted as JSON at
//   <NPPM_GETPLUGINSCONFIGDIR>/xmltools/xmltools.json
// (Windows uses a per-plugin INI file with the same key names; we keep
//  the same key names so both worlds read similar settings.)

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#include "QuickXml/XmlParser.h"
#include "QuickXml/XmlFormater.h"
#import <Cocoa/Cocoa.h>

#include <libxml/parser.h>
#include <libxml/xpath.h>
#include <libxml/xpathInternals.h>
#include <libxml/xmlerror.h>
#include <libxml/xmlschemas.h>
#include <libxslt/xslt.h>
#include <libxslt/xsltInternals.h>
#include <libxslt/transform.h>
#include <libxslt/xsltutils.h>

#include <algorithm>
#include <sstream>
#include <string>
#include <vector>

using QuickXml::XmlFormater;
using QuickXml::XmlFormaterParamsType;

// ---------------------------------------------------------------------------
// Plugin identification + menu indices
// ---------------------------------------------------------------------------
static const char *PLUGIN_NAME = "XML Tools";

enum MenuIdx {
    MI_ToggleCheckXML = 0,
    MI_CheckXMLNow,
    MI_Sep1,
    MI_ToggleValidation,
    MI_ValidateNow,
    MI_FirstError,
    MI_PreviousError,
    MI_NextError,
    MI_LastError,
    MI_Sep2,
    MI_ToggleCloseTag,
    MI_Sep3,
    MI_ToggleAutoXMLType,
    MI_TogglePreventXXE,
    MI_ToggleAllowHuge,
    MI_Sep4,
    MI_PrettyPrint,
    MI_PrettyPrintAttr,
    MI_PrettyPrintIndentOnly,
    MI_Linearize,
    MI_TogglePPAllFiles,
    MI_Sep5,
    MI_CurrentXPath,
    MI_CurrentXPathPredicates,
    MI_EvalXPath,
    MI_Sep6,
    MI_XSLTransform,
    MI_Sep7,
    MI_EscapeChars,
    MI_UnescapeChars,
    MI_Sep8,
    MI_CommentSel,
    MI_UncommentSel,
    MI_Sep9,
    MI_Options,
    MI_DebugWindow,
    MI_About,
    NB_FUNC   // keep last
};

static FuncItem funcItem[NB_FUNC];
static ShortcutKey *s_shortcuts[NB_FUNC];
NppData nppData;

// ---------------------------------------------------------------------------
// Config (Windows parity)
// ---------------------------------------------------------------------------
struct XmlToolsConfig {
    // Main toggles
    bool doCheckXML       = true;
    bool doValidation     = false;
    bool doCloseTag       = false;
    bool doAutoXMLType    = true;
    bool doPreventXXE     = true;
    bool doAllowHuge      = false;
    bool doPrettyPrintAllOpenFiles = false;

    // Pretty-print options
    int  formatingEngine  = 0;      // 0=QuickXml, 1=SimpleXml (not ported), 2=StringXml (not ported)
    bool ppAutoclose      = true;
    bool ensureConformity = true;
    int  maxIndentLevel   = 0;
    bool applySpacePreserve = false;

    // Options dialog: display + behavior
    int  debugLevel       = 1;
    int  errorDisplayMode = 0;      // 0=Annotation 1=Dialog 2=Both
    int  annotationsStyle = 12;
    int  annotationsHighlightStyle = 13;
    int  maxDisplayedErrors = 10;
    bool printXPathIndex  = false;
    bool displayXPathInStatusbar = true;
    std::string identityAttributes = "id;name";
    bool dumpAttributeName = false;

    // Escape/unescape toggles
    bool convertAmp   = true;
    bool convertLt    = true;
    bool convertGt    = true;
    bool convertQuote = true;
    bool convertApos  = true;

    // Toolbar icons (Windows parity: tb* keys). `tbEnabled` is the master
    // switch; each per-command flag controls whether that button appears.
    // Defaults match the Windows plugin (everything on). Changes apply on
    // next launch — the host registers plugin toolbar buttons once, at
    // NPPN_TBMODIFICATION, and offers no un-register path.
    bool tbEnabled               = true;
    bool tbCheckXML              = true;
    bool tbValidateXML           = true;
    bool tbFirstError            = true;
    bool tbPrevError             = true;
    bool tbNextError             = true;
    bool tbLastError             = true;
    bool tbPrettyPrint           = true;
    bool tbPrettyPrintIndentAttr = true;
    bool tbPrettyPrintIndentOnly = true;
    bool tbLinearize             = true;
    bool tbCurrentXMLPath        = true;
    bool tbCurrentXMLPathNS      = true;
    bool tbEvalXPath             = true;
    bool tbXSLTransform          = true;
    bool tbEscape                = true;
    bool tbUnescape              = true;
    bool tbComment               = true;
    bool tbUncomment             = true;
    bool tbOptions               = true;
};
static XmlToolsConfig g_config;

// ---------------------------------------------------------------------------
// Scintilla / NPP helpers
// ---------------------------------------------------------------------------
static intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}
static NppHandle currentScintilla() {
    int which = -1;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    return (which == 1) ? nppData._scintillaSecondHandle
                        : nppData._scintillaMainHandle;
}
static intptr_t sci(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(currentScintilla(), msg, w, l);
}

static std::string sciGetText() {
    NppHandle h = currentScintilla();
    intptr_t len = nppData._sendMessage(h, SCI_GETLENGTH, 0, 0);
    if (len <= 0) return std::string();
    std::string buf;
    buf.resize((size_t)len);
    nppData._sendMessage(h, SCI_GETTEXT, (uintptr_t)(len + 1), (intptr_t)buf.data());
    return buf;
}

static void sciSetAllText(const std::string &text) {
    NppHandle h = currentScintilla();
    nppData._sendMessage(h, SCI_BEGINUNDOACTION, 0, 0);
    nppData._sendMessage(h, SCI_SETTEXT, 0, (intptr_t)text.c_str());
    nppData._sendMessage(h, SCI_ENDUNDOACTION, 0, 0);
}

static std::string sciGetSelection(intptr_t *outStart = nullptr, intptr_t *outEnd = nullptr) {
    NppHandle h = currentScintilla();
    intptr_t s = nppData._sendMessage(h, SCI_GETSELECTIONSTART, 0, 0);
    intptr_t e = nppData._sendMessage(h, SCI_GETSELECTIONEND, 0, 0);
    if (outStart) *outStart = s;
    if (outEnd)   *outEnd = e;
    if (e <= s) return std::string();
    intptr_t len = e - s;
    std::string buf;
    buf.resize((size_t)len + 1);
    nppData._sendMessage(h, SCI_GETSELTEXT, 0, (intptr_t)buf.data());
    buf.resize(strlen(buf.c_str()));
    return buf;
}

static void sciReplaceSelection(const std::string &text, intptr_t selStart) {
    NppHandle h = currentScintilla();
    nppData._sendMessage(h, SCI_BEGINUNDOACTION, 0, 0);
    nppData._sendMessage(h, SCI_REPLACESEL, 0, (intptr_t)text.c_str());
    nppData._sendMessage(h, SCI_SETCURRENTPOS, (uintptr_t)selStart, 0);
    nppData._sendMessage(h, SCI_SETANCHOR, (uintptr_t)(selStart + (intptr_t)text.size()), 0);
    nppData._sendMessage(h, SCI_ENDUNDOACTION, 0, 0);
}

static std::string sciEOLChars() {
    NppHandle h = currentScintilla();
    intptr_t eolMode = nppData._sendMessage(h, SCI_GETEOLMODE, 0, 0);
    switch (eolMode) {
        case 0: return "\r\n";   // SC_EOL_CRLF
        case 1: return "\r";     // SC_EOL_CR
        default: return "\n";    // SC_EOL_LF
    }
}

static std::string sciTabChars() {
    NppHandle h = currentScintilla();
    intptr_t useTabs = nppData._sendMessage(h, SCI_GETUSETABS, 0, 0);
    if (useTabs) return "\t";
    intptr_t width = nppData._sendMessage(h, SCI_GETTABWIDTH, 0, 0);
    if (width < 1) width = 4;
    return std::string((size_t)width, ' ');
}

static void sciSetStatusBar(const std::string &text) {
    npp(NPPM_SETSTATUSBAR, STATUSBAR_DOC_TYPE, (intptr_t)text.c_str());
}

static void clipboardSetString(const std::string &text) {
    @autoreleasepool {
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        [pb clearContents];
        [pb setString:[NSString stringWithUTF8String:text.c_str()]
              forType:NSPasteboardTypeString];
    }
}

// ---------------------------------------------------------------------------
// Debug window (NSPanel with append-only NSTextView)
// ---------------------------------------------------------------------------
@interface XTDebugWindow : NSPanel
@property(nonatomic, strong) NSTextView *textView;
@property(nonatomic, strong) NSScrollView *scroll;
+ (instancetype)shared;
- (void)appendLine:(NSString *)line;
- (void)clearLog;
@end

@implementation XTDebugWindow
+ (instancetype)shared {
    static XTDebugWindow *w = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSRect r = NSMakeRect(0, 0, 640, 360);
        NSUInteger m = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                       NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow;
        w = [[XTDebugWindow alloc] initWithContentRect:r styleMask:m
                                               backing:NSBackingStoreBuffered defer:YES];
        w.title = @"XML Tools — Debug";
        w.floatingPanel = YES;
        w.hidesOnDeactivate = NO;
        w.releasedWhenClosed = NO;
        [w buildUI];
        [w center];
    });
    return w;
}
- (void)buildUI {
    NSView *root = self.contentView;

    _scroll = [[NSScrollView alloc] init];
    _scroll.translatesAutoresizingMaskIntoConstraints = NO;
    _scroll.hasVerticalScroller = YES;
    _scroll.hasHorizontalScroller = YES;
    _scroll.borderType = NSLineBorder;

    _textView = [[NSTextView alloc] initWithFrame:NSZeroRect];
    _textView.editable = NO;
    _textView.richText = NO;
    _textView.font = [NSFont fontWithName:@"Menlo" size:11] ?: [NSFont systemFontOfSize:11];
    _textView.horizontallyResizable = YES;
    _textView.verticallyResizable = YES;
    _textView.autoresizingMask = NSViewWidthSizable;
    _scroll.documentView = _textView;
    [root addSubview:_scroll];

    NSButton *clear = [NSButton buttonWithTitle:@"Clear" target:self action:@selector(clearLog)];
    NSButton *close = [NSButton buttonWithTitle:@"Close" target:self action:@selector(performClose:)];
    clear.translatesAutoresizingMaskIntoConstraints = NO;
    close.translatesAutoresizingMaskIntoConstraints = NO;
    close.keyEquivalent = @"\r";
    [root addSubview:clear];
    [root addSubview:close];

    [NSLayoutConstraint activateConstraints:@[
        [_scroll.topAnchor      constraintEqualToAnchor:root.topAnchor constant:10],
        [_scroll.leadingAnchor  constraintEqualToAnchor:root.leadingAnchor constant:10],
        [_scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-10],
        [_scroll.bottomAnchor   constraintEqualToAnchor:clear.topAnchor constant:-10],

        [clear.leadingAnchor    constraintEqualToAnchor:root.leadingAnchor constant:10],
        [clear.bottomAnchor     constraintEqualToAnchor:root.bottomAnchor constant:-10],
        [close.trailingAnchor   constraintEqualToAnchor:root.trailingAnchor constant:-10],
        [close.bottomAnchor     constraintEqualToAnchor:root.bottomAnchor constant:-10],
    ]];
}
- (void)appendLine:(NSString *)line {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *s = [line stringByAppendingString:@"\n"];
        NSAttributedString *a = [[NSAttributedString alloc] initWithString:s
                                                              attributes:@{NSFontAttributeName: self.textView.font}];
        [self.textView.textStorage appendAttributedString:a];
        [self.textView scrollRangeToVisible:NSMakeRange(self.textView.string.length, 0)];
    });
}
- (void)clearLog { self.textView.string = @""; }
@end

static void dbg(const std::string &msg) {
    @autoreleasepool {
        NSString *s = [NSString stringWithUTF8String:msg.c_str()];
        if (s) [[XTDebugWindow shared] appendLine:s];
    }
    NSLog(@"[xmltools] %s", msg.c_str());
}

// ---------------------------------------------------------------------------
// Config persistence (JSON)
// ---------------------------------------------------------------------------
static std::string configDir() {
    @autoreleasepool {
        // Resolve the host plugin config dir (NPPM_GETPLUGINSCONFIGDIR), namespaced
        // under an xmltools/ subfolder (survives plugin updates). Fall back to the
        // app-support base, never a hardcoded ~/.nextpad++ dot-folder.
        char buf[1024] = {0};
        npp(NPPM_GETPLUGINSCONFIGDIR, (uintptr_t)sizeof(buf), (intptr_t)buf);
        NSString *cfgRoot = (buf[0] != '\0')
            ? [NSString stringWithUTF8String:buf]
            : [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                  NSUserDomainMask, YES).firstObject
                  stringByAppendingPathComponent:@"Nextpad++/plugins/Config"];
        NSString *dir = [cfgRoot stringByAppendingPathComponent:@"xmltools"];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES
                       attributes:nil error:nil];

        // One-time migration from the old per-plugin-folder location.
        NSString *newPath = [dir stringByAppendingPathComponent:@"xmltools.json"];
        if (![fm fileExistsAtPath:newPath]) {
            for (NSString *legacy in @[@".nextpad++/plugins/xmltools/xmltools.json",
                                       @".notepad++/plugins/xmltools/xmltools.json"]) {
                NSString *old = [NSHomeDirectory() stringByAppendingPathComponent:legacy];
                if ([fm fileExistsAtPath:old]) {
                    [fm copyItemAtPath:old toPath:newPath error:nil];
                    break;
                }
            }
        }
        return std::string(dir.UTF8String);
    }
}
static std::string configPath() { return configDir() + "/xmltools.json"; }

static void saveConfig() {
    @autoreleasepool {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        #define BSAV(k, v) d[@k] = @(v)
        BSAV("doCheckXML",               g_config.doCheckXML);
        BSAV("doValidation",             g_config.doValidation);
        BSAV("doCloseTag",               g_config.doCloseTag);
        BSAV("doAutoXMLType",            g_config.doAutoXMLType);
        BSAV("doPreventXXE",             g_config.doPreventXXE);
        BSAV("doAllowHuge",              g_config.doAllowHuge);
        BSAV("doPrettyPrintAllOpenFiles", g_config.doPrettyPrintAllOpenFiles);
        BSAV("formatingEngine",          g_config.formatingEngine);
        BSAV("ppAutoclose",              g_config.ppAutoclose);
        BSAV("ensureConformity",         g_config.ensureConformity);
        BSAV("maxIndentLevel",           g_config.maxIndentLevel);
        BSAV("applySpacePreserve",       g_config.applySpacePreserve);
        BSAV("debugLevel",               g_config.debugLevel);
        BSAV("errorDisplayMode",         g_config.errorDisplayMode);
        BSAV("annotationsStyle",         g_config.annotationsStyle);
        BSAV("annotationsHighlightStyle", g_config.annotationsHighlightStyle);
        BSAV("maxDisplayedErrors",       g_config.maxDisplayedErrors);
        BSAV("printXPathIndex",          g_config.printXPathIndex);
        BSAV("displayXPathInStatusbar",  g_config.displayXPathInStatusbar);
        BSAV("dumpAttributeName",        g_config.dumpAttributeName);
        BSAV("convertAmp",               g_config.convertAmp);
        BSAV("convertLt",                g_config.convertLt);
        BSAV("convertGt",                g_config.convertGt);
        BSAV("convertQuote",             g_config.convertQuote);
        BSAV("convertApos",              g_config.convertApos);
        BSAV("tbEnabled",                g_config.tbEnabled);
        BSAV("tbCheckXML",               g_config.tbCheckXML);
        BSAV("tbValidateXML",            g_config.tbValidateXML);
        BSAV("tbFirstError",             g_config.tbFirstError);
        BSAV("tbPrevError",              g_config.tbPrevError);
        BSAV("tbNextError",              g_config.tbNextError);
        BSAV("tbLastError",              g_config.tbLastError);
        BSAV("tbPrettyPrint",            g_config.tbPrettyPrint);
        BSAV("tbPrettyPrintIndentAttr",  g_config.tbPrettyPrintIndentAttr);
        BSAV("tbPrettyPrintIndentOnly",  g_config.tbPrettyPrintIndentOnly);
        BSAV("tbLinearize",              g_config.tbLinearize);
        BSAV("tbCurrentXMLPath",         g_config.tbCurrentXMLPath);
        BSAV("tbCurrentXMLPathNS",       g_config.tbCurrentXMLPathNS);
        BSAV("tbEvalXPath",              g_config.tbEvalXPath);
        BSAV("tbXSLTransform",           g_config.tbXSLTransform);
        BSAV("tbEscape",                 g_config.tbEscape);
        BSAV("tbUnescape",               g_config.tbUnescape);
        BSAV("tbComment",                g_config.tbComment);
        BSAV("tbUncomment",              g_config.tbUncomment);
        BSAV("tbOptions",                g_config.tbOptions);
        #undef BSAV
        d[@"identityAttributes"] =
            [NSString stringWithUTF8String:g_config.identityAttributes.c_str()];

        NSError *err = nil;
        NSData *data = [NSJSONSerialization dataWithJSONObject:d
                                                       options:NSJSONWritingPrettyPrinted
                                                         error:&err];
        if (data && !err)
            [data writeToFile:[NSString stringWithUTF8String:configPath().c_str()] atomically:YES];
    }
}

static void loadConfig() {
    @autoreleasepool {
        NSString *path = [NSString stringWithUTF8String:configPath().c_str()];
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) return;
        NSError *err = nil;
        id p = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
        if (err || ![p isKindOfClass:[NSDictionary class]]) return;
        NSDictionary *d = (NSDictionary *)p;

        #define BLOAD(k, field) do { NSNumber *n = d[@k]; if ([n isKindOfClass:[NSNumber class]]) g_config.field = [n boolValue]; } while (0)
        #define ILOAD(k, field) do { NSNumber *n = d[@k]; if ([n isKindOfClass:[NSNumber class]]) g_config.field = [n intValue]; } while (0)
        BLOAD("doCheckXML",               doCheckXML);
        BLOAD("doValidation",             doValidation);
        BLOAD("doCloseTag",               doCloseTag);
        BLOAD("doAutoXMLType",            doAutoXMLType);
        BLOAD("doPreventXXE",             doPreventXXE);
        BLOAD("doAllowHuge",              doAllowHuge);
        BLOAD("doPrettyPrintAllOpenFiles", doPrettyPrintAllOpenFiles);
        ILOAD("formatingEngine",          formatingEngine);
        BLOAD("ppAutoclose",              ppAutoclose);
        BLOAD("ensureConformity",         ensureConformity);
        ILOAD("maxIndentLevel",           maxIndentLevel);
        BLOAD("applySpacePreserve",       applySpacePreserve);
        ILOAD("debugLevel",               debugLevel);
        ILOAD("errorDisplayMode",         errorDisplayMode);
        ILOAD("annotationsStyle",         annotationsStyle);
        ILOAD("annotationsHighlightStyle", annotationsHighlightStyle);
        ILOAD("maxDisplayedErrors",       maxDisplayedErrors);
        BLOAD("printXPathIndex",          printXPathIndex);
        BLOAD("displayXPathInStatusbar",  displayXPathInStatusbar);
        BLOAD("dumpAttributeName",        dumpAttributeName);
        BLOAD("convertAmp",               convertAmp);
        BLOAD("convertLt",                convertLt);
        BLOAD("convertGt",                convertGt);
        BLOAD("convertQuote",             convertQuote);
        BLOAD("convertApos",              convertApos);
        BLOAD("tbEnabled",                tbEnabled);
        BLOAD("tbCheckXML",               tbCheckXML);
        BLOAD("tbValidateXML",            tbValidateXML);
        BLOAD("tbFirstError",             tbFirstError);
        BLOAD("tbPrevError",              tbPrevError);
        BLOAD("tbNextError",              tbNextError);
        BLOAD("tbLastError",              tbLastError);
        BLOAD("tbPrettyPrint",            tbPrettyPrint);
        BLOAD("tbPrettyPrintIndentAttr",  tbPrettyPrintIndentAttr);
        BLOAD("tbPrettyPrintIndentOnly",  tbPrettyPrintIndentOnly);
        BLOAD("tbLinearize",              tbLinearize);
        BLOAD("tbCurrentXMLPath",         tbCurrentXMLPath);
        BLOAD("tbCurrentXMLPathNS",       tbCurrentXMLPathNS);
        BLOAD("tbEvalXPath",              tbEvalXPath);
        BLOAD("tbXSLTransform",           tbXSLTransform);
        BLOAD("tbEscape",                 tbEscape);
        BLOAD("tbUnescape",               tbUnescape);
        BLOAD("tbComment",                tbComment);
        BLOAD("tbUncomment",              tbUncomment);
        BLOAD("tbOptions",                tbOptions);
        #undef BLOAD
        #undef ILOAD
        NSString *idAttrs = d[@"identityAttributes"];
        if ([idAttrs isKindOfClass:[NSString class]])
            g_config.identityAttributes = idAttrs.UTF8String ?: "id;name";
    }
}

// ---------------------------------------------------------------------------
// Menu toggles — flip config + update checkmark
// ---------------------------------------------------------------------------
static void setMenuCheck(int idx, bool on) {
    int cmd = funcItem[idx]._cmdID;
    if (cmd > 0) npp(NPPM_SETMENUITEMCHECK, (uintptr_t)cmd, on ? 1 : 0);
    funcItem[idx]._init2Check = on;
}

static void toggleAndSave(int idx, bool &flag) {
    flag = !flag;
    setMenuCheck(idx, flag);
    saveConfig();
}

// ---------------------------------------------------------------------------
// Error model (used by Validate / Check Syntax + error navigation)
// ---------------------------------------------------------------------------
struct XmlErrorEntry {
    int line = 0;      // 1-based
    int column = 0;    // 1-based
    intptr_t position = -1;  // byte offset (computed from line/col)
    std::string message;
};
static std::vector<XmlErrorEntry> g_errors;
static int g_currentErrorIndex = -1;

// Convert 1-based (line,col) to Scintilla byte offset.
static intptr_t scintillaPosFromLineCol(int line, int col) {
    if (line < 1) return -1;
    NppHandle h = currentScintilla();
    intptr_t lineStart = nppData._sendMessage(h, SCI_POSITIONFROMLINE, (uintptr_t)(line - 1), 0);
    if (lineStart < 0) return -1;
    return lineStart + (col > 0 ? (col - 1) : 0);
}

static void clearErrorAnnotations() {
    NppHandle h = currentScintilla();
    nppData._sendMessage(h, SCI_ANNOTATIONCLEARALL, 0, 0);
}

static void drawErrorAnnotations() {
    NppHandle h = currentScintilla();
    nppData._sendMessage(h, SCI_ANNOTATIONCLEARALL, 0, 0);
    nppData._sendMessage(h, SCI_ANNOTATIONSETVISIBLE, 2, 0);  // ANNOTATION_BOXED
    int maxErrors = std::min((int)g_errors.size(), std::max(1, g_config.maxDisplayedErrors));
    for (int i = 0; i < maxErrors; ++i) {
        const auto &e = g_errors[i];
        if (e.line < 1) continue;
        nppData._sendMessage(h, SCI_ANNOTATIONSETTEXT,
                             (uintptr_t)(e.line - 1),
                             (intptr_t)e.message.c_str());
        nppData._sendMessage(h, SCI_ANNOTATIONSETSTYLE,
                             (uintptr_t)(e.line - 1),
                             (intptr_t)g_config.annotationsStyle);
    }
}

static void navigateToError(int idx) {
    if (idx < 0 || idx >= (int)g_errors.size()) return;
    g_currentErrorIndex = idx;
    const auto &e = g_errors[idx];
    intptr_t pos = scintillaPosFromLineCol(e.line, e.column);
    if (pos >= 0) {
        NppHandle h = currentScintilla();
        nppData._sendMessage(h, SCI_GOTOPOS, (uintptr_t)pos, 0);
        nppData._sendMessage(h, SCI_SCROLLCARET, 0, 0);
    }
    if (!e.message.empty()) sciSetStatusBar(e.message);
}

// ---------------------------------------------------------------------------
// libxml2 wrapper
// ---------------------------------------------------------------------------
static void libxmlErrorCollector(void *userData, xmlErrorPtr err) {
    auto *out = static_cast<std::vector<XmlErrorEntry> *>(userData);
    if (!err) return;
    XmlErrorEntry e;
    e.line = err->line;
    e.column = err->int2;  // column
    e.message = err->message ? err->message : "";
    // Trim trailing newline that libxml2 tends to append.
    while (!e.message.empty() && (e.message.back() == '\n' || e.message.back() == '\r'))
        e.message.pop_back();
    out->push_back(std::move(e));
}

static bool libxmlCheckSyntax(const std::string &src, std::vector<XmlErrorEntry> &errors) {
    errors.clear();
    int options = XML_PARSE_NOENT;
    if (g_config.doPreventXXE)   options |= XML_PARSE_NONET;
    if (g_config.doAllowHuge)    options |= XML_PARSE_HUGE;
    // Collect errors via the structured callback
    xmlSetStructuredErrorFunc(&errors, libxmlErrorCollector);
    xmlDocPtr doc = xmlReadMemory(src.data(), (int)src.size(), "noname.xml", nullptr, options);
    xmlSetStructuredErrorFunc(nullptr, nullptr);
    bool ok = (doc != nullptr) && errors.empty();
    if (doc) xmlFreeDoc(doc);
    return ok;
}

struct XPathResult {
    std::vector<std::string> nodeStrings;
    std::string scalarResult;      // non-node-set (bool/number/string)
    bool ok = false;
    std::string error;
};

static XPathResult libxmlEvaluateXPath(const std::string &src, const std::string &expr) {
    XPathResult r;
    std::vector<XmlErrorEntry> errs;
    xmlSetStructuredErrorFunc(&errs, libxmlErrorCollector);
    int options = XML_PARSE_NOENT;
    if (g_config.doPreventXXE) options |= XML_PARSE_NONET;
    if (g_config.doAllowHuge)  options |= XML_PARSE_HUGE;
    xmlDocPtr doc = xmlReadMemory(src.data(), (int)src.size(), "noname.xml", nullptr, options);
    if (!doc) {
        r.error = errs.empty() ? "Failed to parse document" : errs.front().message;
        xmlSetStructuredErrorFunc(nullptr, nullptr);
        return r;
    }
    xmlXPathContextPtr ctx = xmlXPathNewContext(doc);
    if (!ctx) { r.error = "Failed to create XPath context"; xmlFreeDoc(doc); xmlSetStructuredErrorFunc(nullptr, nullptr); return r; }

    // Register namespaces from the root element.
    xmlNodePtr rootN = xmlDocGetRootElement(doc);
    if (rootN) {
        for (xmlNsPtr ns = rootN->nsDef; ns; ns = ns->next) {
            if (ns->prefix && ns->href)
                xmlXPathRegisterNs(ctx, ns->prefix, ns->href);
        }
    }

    xmlXPathObjectPtr res = xmlXPathEvalExpression((const xmlChar *)expr.c_str(), ctx);
    if (!res) {
        r.error = errs.empty() ? "Invalid XPath expression" : errs.front().message;
    } else {
        r.ok = true;
        switch (res->type) {
            case XPATH_NODESET:
                if (res->nodesetval) {
                    for (int i = 0; i < res->nodesetval->nodeNr; ++i) {
                        xmlNodePtr n = res->nodesetval->nodeTab[i];
                        xmlChar *s = xmlNodeGetContent(n);
                        std::string asStr = s ? (const char *)s : "";
                        if (s) xmlFree(s);
                        // Prepend a short type tag so users see what they matched.
                        const char *tag = "NODE";
                        if (n->type == XML_ELEMENT_NODE) tag = n->name ? (const char *)n->name : "ELEM";
                        else if (n->type == XML_ATTRIBUTE_NODE) tag = "@attr";
                        else if (n->type == XML_TEXT_NODE) tag = "text";
                        else if (n->type == XML_COMMENT_NODE) tag = "comment";
                        r.nodeStrings.push_back(std::string(tag) + ": " + asStr);
                    }
                }
                break;
            case XPATH_BOOLEAN: r.scalarResult = res->boolval ? "true" : "false"; break;
            case XPATH_NUMBER:  r.scalarResult = std::to_string(res->floatval); break;
            case XPATH_STRING:  r.scalarResult = res->stringval ? (const char *)res->stringval : ""; break;
            default: break;
        }
        xmlXPathFreeObject(res);
    }
    xmlXPathFreeContext(ctx);
    xmlFreeDoc(doc);
    xmlSetStructuredErrorFunc(nullptr, nullptr);
    return r;
}

struct XsltResult {
    std::string output;
    bool ok = false;
    std::string error;
};

static XsltResult libxsltApplyStylesheet(const std::string &srcXml,
                                         const std::string &xslPath,
                                         const std::vector<std::pair<std::string, std::string>> &params) {
    XsltResult r;
    std::vector<XmlErrorEntry> errs;
    xmlSetStructuredErrorFunc(&errs, libxmlErrorCollector);
    int options = XML_PARSE_NOENT;
    if (g_config.doPreventXXE) options |= XML_PARSE_NONET;
    if (g_config.doAllowHuge)  options |= XML_PARSE_HUGE;

    xmlDocPtr doc = xmlReadMemory(srcXml.data(), (int)srcXml.size(), "noname.xml", nullptr, options);
    if (!doc) { r.error = errs.empty() ? "Failed to parse source XML" : errs.front().message;
                xmlSetStructuredErrorFunc(nullptr, nullptr); return r; }

    xsltStylesheetPtr sheet = xsltParseStylesheetFile((const xmlChar *)xslPath.c_str());
    if (!sheet) {
        r.error = errs.empty() ? "Failed to parse XSLT stylesheet" : errs.front().message;
        xmlFreeDoc(doc);
        xmlSetStructuredErrorFunc(nullptr, nullptr);
        return r;
    }

    std::vector<const char *> paramArr;
    for (auto &kv : params) {
        paramArr.push_back(kv.first.c_str());
        paramArr.push_back(kv.second.c_str());
    }
    paramArr.push_back(nullptr);

    xmlDocPtr outDoc = xsltApplyStylesheet(sheet, doc, paramArr.data());
    if (!outDoc) {
        r.error = errs.empty() ? "XSLT transformation failed" : errs.front().message;
    } else {
        xmlChar *buf = nullptr;
        int sz = 0;
        xsltSaveResultToString(&buf, &sz, outDoc, sheet);
        if (buf) {
            r.output.assign((const char *)buf, (size_t)sz);
            xmlFree(buf);
            r.ok = true;
        } else {
            r.error = "Failed to serialize XSLT result";
        }
        xmlFreeDoc(outDoc);
    }
    xsltFreeStylesheet(sheet);
    xmlFreeDoc(doc);
    xmlSetStructuredErrorFunc(nullptr, nullptr);
    return r;
}

// ---------------------------------------------------------------------------
// Pretty print / linearize (QuickXml)
// ---------------------------------------------------------------------------
static void applyFormatter(bool indentAttrs, bool indentOnly, bool linearize) {
    std::string src = sciGetText();
    if (src.empty()) return;

    XmlFormaterParamsType params;
    params.indentChars = sciTabChars();
    params.eolChars    = sciEOLChars();
    params.maxIndentLevel = (size_t)std::max(0, g_config.maxIndentLevel);
    params.ensureConformity = g_config.ensureConformity;
    params.autoCloseTags    = g_config.ppAutoclose;
    params.indentAttributes = indentAttrs;
    params.indentOnly       = indentOnly;
    params.applySpacePreserve = g_config.applySpacePreserve;

    XmlFormater f(src.data(), src.size(), params);
    std::stringstream *out = linearize ? f.linearize() : f.prettyPrint();
    if (!out) return;
    std::string result = out->str();
    sciSetAllText(result);
    dbg(linearize ? "linearized document" : "pretty-printed document");
}

static void cmdPrettyPrint()            { applyFormatter(false, false, false); }
static void cmdPrettyPrintAttr()        { applyFormatter(true,  false, false); }
static void cmdPrettyPrintIndentOnly()  { applyFormatter(false, true,  false); }
static void cmdLinearize()              { applyFormatter(false, false, true ); }

// ---------------------------------------------------------------------------
// Current XPath
// ---------------------------------------------------------------------------
static std::string computeCurrentXPath(int xpathMode) {
    std::string src = sciGetText();
    if (src.empty()) return std::string();

    XmlFormaterParamsType params = XmlFormater::getDefaultParams();
    if ((xpathMode & XPATH_MODE_KEEPIDATTRIBUTE) && !g_config.identityAttributes.empty()) {
        params.dumpIdAttributesName = g_config.dumpAttributeName;
        std::stringstream ss(g_config.identityAttributes);
        std::string tok;
        while (std::getline(ss, tok, ';'))
            if (!tok.empty()) params.identityAttribues.push_back(tok);
    }
    intptr_t pos = nppData._sendMessage(currentScintilla(), SCI_GETCURRENTPOS, 0, 0);
    XmlFormater f(src.data(), src.size(), params);
    std::stringstream *out = f.currentPath((size_t)std::max<intptr_t>(pos, 0), xpathMode);
    return out ? out->str() : std::string();
}

static void cmdCurrentXPath() {
    int mode = XPATH_MODE_BASIC;
    if (g_config.printXPathIndex) mode |= XPATH_MODE_WITHNODEINDEX;
    std::string path = computeCurrentXPath(mode);
    if (path.empty()) {
        @autoreleasepool {
            NSAlert *a = [[NSAlert alloc] init];
            a.messageText = @"Current XML Path";
            a.informativeText = @"Current node cannot be resolved.";
            [a runModal];
        }
        return;
    }
    clipboardSetString(path);
    @autoreleasepool {
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"Current XML Path";
        a.informativeText = [NSString stringWithFormat:@"%s\n\n(Path copied to clipboard)", path.c_str()];
        [a runModal];
    }
}

static void cmdCurrentXPathPredicates() {
    int mode = XPATH_MODE_WITHNAMESPACE | XPATH_MODE_WITHNODEINDEX | XPATH_MODE_KEEPIDATTRIBUTE;
    std::string path = computeCurrentXPath(mode);
    if (path.empty()) {
        @autoreleasepool {
            NSAlert *a = [[NSAlert alloc] init];
            a.messageText = @"Current XML Path with predicates";
            a.informativeText = @"Current node cannot be resolved.";
            [a runModal];
        }
        return;
    }
    clipboardSetString(path);
    @autoreleasepool {
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"Current XML Path with predicates";
        a.informativeText = [NSString stringWithFormat:@"%s\n\n(Path copied to clipboard)", path.c_str()];
        [a runModal];
    }
}

// ---------------------------------------------------------------------------
// Escape / Unescape
// ---------------------------------------------------------------------------
static void strReplaceAll(std::string &s, const char *find, const char *rep) {
    size_t findLen = strlen(find);
    size_t repLen = strlen(rep);
    if (findLen == 0) return;
    size_t pos = 0;
    while ((pos = s.find(find, pos)) != std::string::npos) {
        s.replace(pos, findLen, rep);
        pos += repLen;
    }
}

static void cmdEscapeSelection() {
    intptr_t s, e;
    std::string sel = sciGetSelection(&s, &e);
    if (sel.empty()) {
        @autoreleasepool {
            NSAlert *a = [[NSAlert alloc] init];
            a.messageText = @"XML Tools";
            a.informativeText = @"Please select text to escape.";
            [a runModal];
        }
        return;
    }
    // & must go first so we don't re-escape our own ampersands.
    if (g_config.convertAmp)   strReplaceAll(sel, "&",  "&amp;");
    if (g_config.convertApos)  strReplaceAll(sel, "'",  "&apos;");
    if (g_config.convertQuote) strReplaceAll(sel, "\"", "&quot;");
    if (g_config.convertLt)    strReplaceAll(sel, "<",  "&lt;");
    if (g_config.convertGt)    strReplaceAll(sel, ">",  "&gt;");
    sciReplaceSelection(sel, s);
}

static void cmdUnescapeSelection() {
    intptr_t s, e;
    std::string sel = sciGetSelection(&s, &e);
    if (sel.empty()) {
        @autoreleasepool {
            NSAlert *a = [[NSAlert alloc] init];
            a.messageText = @"XML Tools";
            a.informativeText = @"Please select text to unescape.";
            [a runModal];
        }
        return;
    }
    if (g_config.convertApos)  strReplaceAll(sel, "&apos;", "'");
    if (g_config.convertQuote) strReplaceAll(sel, "&quot;", "\"");
    if (g_config.convertLt)    strReplaceAll(sel, "&lt;",   "<");
    if (g_config.convertGt)    strReplaceAll(sel, "&gt;",   ">");
    // & must be last (decoding '&amp;' first would re-process '&lt;' etc.).
    if (g_config.convertAmp)   strReplaceAll(sel, "&amp;",  "&");
    sciReplaceSelection(sel, s);
}

// ---------------------------------------------------------------------------
// Comment / Uncomment selection
// Uses the same nested-comment escape scheme as the Windows version:
//   <!--       -> <!{1}**
//   -->        -> **{1}>
// Nested comments increment the counter so they round-trip.
// ---------------------------------------------------------------------------
static void cmdCommentSelection() {
    intptr_t start, end;
    std::string sel = sciGetSelection(&start, &end);
    if (sel.empty()) {
        @autoreleasepool {
            NSAlert *a = [[NSAlert alloc] init];
            a.messageText = @"XML Tools";
            a.informativeText = @"Please select text to comment.";
            [a runModal];
        }
        return;
    }
    // Bump nested comment markers so the result round-trips through uncomment.
    {   // <!{N}** -> <!{N+1}**
        size_t cur = sel.size();
        while (cur != std::string::npos && (cur = sel.rfind("<!{", cur)) != std::string::npos) {
            size_t endv = sel.find("}**", cur);
            if (endv != std::string::npos) {
                int n = atoi(sel.substr(cur + 3, endv - (cur + 3)).c_str());
                char tmp[64]; snprintf(tmp, sizeof(tmp), "<!{%d}**", n + 1);
                sel.replace(cur, (endv - cur) + 3, tmp);
            }
            if (cur == 0) break;
            --cur;
        }
    }
    {   // **{N}> -> **{N+1}>
        size_t cur = sel.size();
        while (cur != std::string::npos && (cur = sel.rfind("**{", cur)) != std::string::npos) {
            size_t endv = sel.find("}>", cur);
            if (endv != std::string::npos) {
                int n = atoi(sel.substr(cur + 3, endv - (cur + 3)).c_str());
                char tmp[64]; snprintf(tmp, sizeof(tmp), "**{%d}>", n + 1);
                sel.replace(cur, (endv - cur) + 2, tmp);
            }
            if (cur == 0) break;
            --cur;
        }
    }
    // <!-- -> <!{1}** ; --> -> **{1}>
    strReplaceAll(sel, "<!--", "<!{1}**");
    strReplaceAll(sel, "-->",  "**{1}>");
    sel = "<!--" + sel + "-->";
    sciReplaceSelection(sel, start);
}

static void cmdUncommentSelection() {
    intptr_t start, end;
    std::string sel = sciGetSelection(&start, &end);
    if (sel.empty()) {
        @autoreleasepool {
            NSAlert *a = [[NSAlert alloc] init];
            a.messageText = @"XML Tools";
            a.informativeText = @"Please select text to uncomment.";
            [a runModal];
        }
        return;
    }
    // Outer <!-- -->
    strReplaceAll(sel, "<!--", "");
    strReplaceAll(sel, "-->",  "");
    // <!{N}** -> if N==1 then <!-- else <!{N-1}**
    {
        size_t cur = sel.size();
        while (cur != std::string::npos && (cur = sel.rfind("<!{", cur)) != std::string::npos) {
            size_t endv = sel.find("}**", cur);
            if (endv != std::string::npos) {
                int n = atoi(sel.substr(cur + 3, endv - (cur + 3)).c_str());
                if (n > 1) {
                    char tmp[64]; snprintf(tmp, sizeof(tmp), "<!{%d}**", n - 1);
                    sel.replace(cur, (endv - cur) + 3, tmp);
                } else {
                    sel.replace(cur, (endv - cur) + 3, "<!--");
                }
            }
            if (cur == 0) break;
            --cur;
        }
    }
    {
        size_t cur = sel.size();
        while (cur != std::string::npos && (cur = sel.rfind("**{", cur)) != std::string::npos) {
            size_t endv = sel.find("}>", cur);
            if (endv != std::string::npos) {
                int n = atoi(sel.substr(cur + 3, endv - (cur + 3)).c_str());
                if (n > 1) {
                    char tmp[64]; snprintf(tmp, sizeof(tmp), "**{%d}>", n - 1);
                    sel.replace(cur, (endv - cur) + 2, tmp);
                } else {
                    sel.replace(cur, (endv - cur) + 2, "-->");
                }
            }
            if (cur == 0) break;
            --cur;
        }
    }
    sciReplaceSelection(sel, start);
}

// ---------------------------------------------------------------------------
// Validation / syntax check
// ---------------------------------------------------------------------------
// `manual` is true for user-invoked Check/Validate (menu or toolbar), false
// for the automatic runs fired on buffer activation. Only manual runs confirm
// success with a "No error detected." dialog — matching the Windows plugin's
// performXMLCheck(1) / XMLValidation(1), which always inform on success while
// the auto variants (informIfNoError=0) stay silent.
static void runValidation(bool syntaxOnly, bool manual) {
    std::string src = sciGetText();
    if (src.empty()) return;
    std::vector<XmlErrorEntry> errors;
    bool ok = libxmlCheckSyntax(src, errors);
    // Precompute file positions for navigation.
    for (auto &e : errors) e.position = scintillaPosFromLineCol(e.line, e.column);
    g_errors = std::move(errors);
    g_currentErrorIndex = g_errors.empty() ? -1 : 0;

    dbg(std::string(syntaxOnly ? "Syntax check: " : "Validate: ") +
        (ok ? "OK" : std::to_string(g_errors.size()) + " errors"));

    if (ok) {
        clearErrorAnnotations();  // wipe any annotations left by a prior failed run
        if (manual) {
            @autoreleasepool {
                NSAlert *a = [[NSAlert alloc] init];
                a.messageText = @"XML Tools";
                a.informativeText = @"No error detected.";
                [a addButtonWithTitle:@"OK"];
                [a runModal];
            }
        }
        return;
    }

    // Errors found — render per the configured display mode.
    if (g_config.errorDisplayMode == 0 || g_config.errorDisplayMode == 2)  // Annotation / Both
        drawErrorAnnotations();

    if (g_config.errorDisplayMode >= 1) {  // Dialog / Both
        @autoreleasepool {
            NSAlert *a = [[NSAlert alloc] init];
            a.messageText = syntaxOnly ? @"XML syntax check" : @"XML validation";
            NSMutableString *msg = [NSMutableString string];
            int n = std::min((int)g_errors.size(), std::max(1, g_config.maxDisplayedErrors));
            for (int i = 0; i < n; ++i) {
                [msg appendFormat:@"Line %d, col %d: %s\n",
                    g_errors[i].line, g_errors[i].column, g_errors[i].message.c_str()];
            }
            a.informativeText = msg;
            [a runModal];
        }
    }
    navigateToError(0);
}

static void cmdCheckXMLNow() { runValidation(true,  true); }
static void cmdValidateNow() { runValidation(false, true); }

static void cmdFirstError()    { navigateToError(g_errors.empty() ? -1 : 0); }
static void cmdLastError()     { navigateToError(g_errors.empty() ? -1 : (int)g_errors.size() - 1); }
static void cmdPreviousError() {
    if (g_errors.empty()) return;
    navigateToError(std::max(0, g_currentErrorIndex - 1));
}
static void cmdNextError() {
    if (g_errors.empty()) return;
    navigateToError(std::min((int)g_errors.size() - 1, g_currentErrorIndex + 1));
}

// ---------------------------------------------------------------------------
// XPath evaluation dialog
// ---------------------------------------------------------------------------
@interface XTXPathDialog : NSPanel <NSTableViewDataSource, NSTableViewDelegate>
@property(nonatomic, strong) NSTextField *exprField;
@property(nonatomic, strong) NSTableView *results;
@property(nonatomic, strong) NSScrollView *resultsScroll;
@property(nonatomic, strong) NSArray<NSString *> *resultStrings;
@property(nonatomic, strong) NSTextField *statusLabel;
+ (instancetype)shared;
@end

@implementation XTXPathDialog
+ (instancetype)shared {
    static XTXPathDialog *d = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSRect r = NSMakeRect(0, 0, 600, 400);
        NSUInteger m = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                       NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow;
        d = [[XTXPathDialog alloc] initWithContentRect:r styleMask:m
                                              backing:NSBackingStoreBuffered defer:YES];
        d.title = @"Evaluate XPath expression";
        d.hidesOnDeactivate = NO;
        d.releasedWhenClosed = NO;
        [d buildUI];
        [d center];
    });
    return d;
}
- (void)buildUI {
    NSView *root = self.contentView;

    NSTextField *lbl = [NSTextField labelWithString:@"XPath expression:"];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:lbl];

    _exprField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    _exprField.translatesAutoresizingMaskIntoConstraints = NO;
    _exprField.bezelStyle = NSTextFieldRoundedBezel;
    _exprField.placeholderString = @"e.g. //book[@lang='en']/title";
    [root addSubview:_exprField];

    NSButton *eval = [NSButton buttonWithTitle:@"Evaluate" target:self action:@selector(evaluate:)];
    eval.translatesAutoresizingMaskIntoConstraints = NO;
    eval.keyEquivalent = @"\r";
    [root addSubview:eval];

    _results = [[NSTableView alloc] initWithFrame:NSZeroRect];
    _results.dataSource = self;
    _results.delegate = self;
    _results.allowsMultipleSelection = NO;
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"v"];
    col.title = @"Result";
    col.width = 560;
    [_results addTableColumn:col];
    _resultsScroll = [[NSScrollView alloc] init];
    _resultsScroll.translatesAutoresizingMaskIntoConstraints = NO;
    _resultsScroll.documentView = _results;
    _resultsScroll.hasVerticalScroller = YES;
    _resultsScroll.hasHorizontalScroller = YES;
    _resultsScroll.borderType = NSLineBorder;
    [root addSubview:_resultsScroll];

    _statusLabel = [NSTextField labelWithString:@""];
    _statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _statusLabel.textColor = [NSColor secondaryLabelColor];
    [root addSubview:_statusLabel];

    [NSLayoutConstraint activateConstraints:@[
        [lbl.topAnchor       constraintEqualToAnchor:root.topAnchor constant:12],
        [lbl.leadingAnchor   constraintEqualToAnchor:root.leadingAnchor constant:12],
        [_exprField.topAnchor constraintEqualToAnchor:lbl.bottomAnchor constant:6],
        [_exprField.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12],
        [_exprField.trailingAnchor constraintEqualToAnchor:eval.leadingAnchor constant:-8],
        [eval.centerYAnchor  constraintEqualToAnchor:_exprField.centerYAnchor],
        [eval.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-12],
        [eval.widthAnchor    constraintEqualToConstant:100],
        [_resultsScroll.topAnchor constraintEqualToAnchor:_exprField.bottomAnchor constant:10],
        [_resultsScroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12],
        [_resultsScroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-12],
        [_resultsScroll.bottomAnchor constraintEqualToAnchor:_statusLabel.topAnchor constant:-8],
        [_statusLabel.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12],
        [_statusLabel.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-12],
        [_statusLabel.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-10],
    ]];
}
- (void)evaluate:(id)sender {
    std::string expr = self.exprField.stringValue.UTF8String ?: "";
    if (expr.empty()) return;
    std::string src = sciGetText();
    XPathResult r = libxmlEvaluateXPath(src, expr);
    if (!r.ok) {
        self.resultStrings = @[];
        self.statusLabel.stringValue = [NSString stringWithFormat:@"Error: %s", r.error.c_str()];
    } else if (!r.scalarResult.empty()) {
        self.resultStrings = @[ [NSString stringWithFormat:@"%s", r.scalarResult.c_str()] ];
        self.statusLabel.stringValue = @"1 scalar result";
    } else {
        NSMutableArray<NSString *> *arr = [NSMutableArray array];
        for (auto &s : r.nodeStrings)
            [arr addObject:[NSString stringWithUTF8String:s.c_str()]];
        self.resultStrings = arr;
        self.statusLabel.stringValue = [NSString stringWithFormat:@"%lu nodes matched",
                                        (unsigned long)r.nodeStrings.size()];
    }
    [self.results reloadData];
}
- (NSInteger)numberOfRowsInTableView:(NSTableView *)t { return self.resultStrings.count; }
- (id)tableView:(NSTableView *)t objectValueForTableColumn:(NSTableColumn *)c row:(NSInteger)row {
    return self.resultStrings[row];
}
@end

static void cmdEvalXPath() {
    XTXPathDialog *d = [XTXPathDialog shared];
    [d makeKeyAndOrderFront:nil];
}

// ---------------------------------------------------------------------------
// XSL Transformation dialog
// ---------------------------------------------------------------------------
@interface XTXSLTDialog : NSPanel
@property(nonatomic, strong) NSTextField *pathField;
@property(nonatomic, strong) NSTextView  *optionsField;
@property(nonatomic, strong) NSScrollView *optionsScroll;
@property(nonatomic, strong) NSButton *browseButton;
@property(nonatomic, strong) NSButton *transformButton;
+ (instancetype)shared;
@end

@implementation XTXSLTDialog
+ (instancetype)shared {
    static XTXSLTDialog *d = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSRect r = NSMakeRect(0, 0, 560, 300);
        NSUInteger m = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                       NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow;
        d = [[XTXSLTDialog alloc] initWithContentRect:r styleMask:m
                                             backing:NSBackingStoreBuffered defer:YES];
        d.title = @"XSL Transformation settings";
        d.hidesOnDeactivate = NO;
        d.releasedWhenClosed = NO;
        [d buildUI];
        [d center];
    });
    return d;
}
- (void)buildUI {
    NSView *root = self.contentView;

    _pathField = [[NSTextField alloc] initWithFrame:NSZeroRect];
    _pathField.translatesAutoresizingMaskIntoConstraints = NO;
    _pathField.bezelStyle = NSTextFieldRoundedBezel;
    _pathField.placeholderString = @"Path to XSL stylesheet…";
    [root addSubview:_pathField];

    _browseButton = [NSButton buttonWithTitle:@"…" target:self action:@selector(browse:)];
    _browseButton.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:_browseButton];

    NSTextField *help = [NSTextField wrappingLabelWithString:
        @"Select either XSL or XML. If active document is XML then select the XSL "
        "Stylesheet to use for transformation; if active document is XSL then "
        "select XML you want to transform using active XSL."];
    help.translatesAutoresizingMaskIntoConstraints = NO;
    help.textColor = [NSColor secondaryLabelColor];
    help.font = [NSFont systemFontOfSize:11];
    [root addSubview:help];

    NSTextField *opLbl = [NSTextField labelWithString:@"Options:"];
    opLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:opLbl];

    _optionsScroll = [[NSScrollView alloc] init];
    _optionsScroll.translatesAutoresizingMaskIntoConstraints = NO;
    _optionsScroll.borderType = NSLineBorder;
    _optionsScroll.hasVerticalScroller = YES;
    _optionsField = [[NSTextView alloc] initWithFrame:NSZeroRect];
    _optionsField.editable = YES;
    _optionsField.richText = NO;
    _optionsField.font = [NSFont fontWithName:@"Menlo" size:11] ?: [NSFont systemFontOfSize:11];
    _optionsField.autoresizingMask = NSViewWidthSizable;
    _optionsScroll.documentView = _optionsField;
    [root addSubview:_optionsScroll];

    NSTextField *help2 = [NSTextField wrappingLabelWithString:
        @"You can enter up to 16 options using following syntax:\n"
        "param1=123 param2='abc' param3=concat('abc','123')"];
    help2.translatesAutoresizingMaskIntoConstraints = NO;
    help2.textColor = [NSColor secondaryLabelColor];
    help2.font = [NSFont systemFontOfSize:11];
    [root addSubview:help2];

    _transformButton = [NSButton buttonWithTitle:@"Transform" target:self action:@selector(transform:)];
    _transformButton.translatesAutoresizingMaskIntoConstraints = NO;
    _transformButton.keyEquivalent = @"\r";
    [root addSubview:_transformButton];

    [NSLayoutConstraint activateConstraints:@[
        [_pathField.topAnchor    constraintEqualToAnchor:root.topAnchor constant:14],
        [_pathField.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12],
        [_pathField.trailingAnchor constraintEqualToAnchor:_browseButton.leadingAnchor constant:-6],
        [_browseButton.centerYAnchor constraintEqualToAnchor:_pathField.centerYAnchor],
        [_browseButton.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-12],
        [_browseButton.widthAnchor constraintEqualToConstant:38],

        [help.topAnchor      constraintEqualToAnchor:_pathField.bottomAnchor constant:6],
        [help.leadingAnchor  constraintEqualToAnchor:root.leadingAnchor constant:12],
        [help.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-12],

        [opLbl.topAnchor     constraintEqualToAnchor:help.bottomAnchor constant:10],
        [opLbl.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12],

        [_optionsScroll.topAnchor constraintEqualToAnchor:opLbl.bottomAnchor constant:4],
        [_optionsScroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12],
        [_optionsScroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-12],
        [_optionsScroll.heightAnchor constraintEqualToConstant:80],

        [help2.topAnchor     constraintEqualToAnchor:_optionsScroll.bottomAnchor constant:6],
        [help2.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12],
        [help2.trailingAnchor constraintEqualToAnchor:_transformButton.leadingAnchor constant:-8],

        [_transformButton.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-12],
        [_transformButton.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-12],
    ]];
}
- (void)browse:(id)sender {
    NSOpenPanel *op = [NSOpenPanel openPanel];
    op.allowedFileTypes = @[@"xsl", @"xslt", @"xml"];
    if ([op runModal] == NSModalResponseOK) {
        NSURL *u = op.URL;
        if (u) self.pathField.stringValue = u.path;
    }
}
- (void)transform:(id)sender {
    std::string xslPath = self.pathField.stringValue.UTF8String ?: "";
    if (xslPath.empty()) {
        @autoreleasepool {
            NSAlert *a = [[NSAlert alloc] init];
            a.messageText = @"XSL Transformation";
            a.informativeText = @"Please select an XSL stylesheet first.";
            [a runModal];
        }
        return;
    }
    // Parse options field (space-separated name='value' or name=value pairs).
    std::vector<std::pair<std::string, std::string>> params;
    std::string optsStr = self.optionsField.string.UTF8String ?: "";
    {
        std::string cur;
        std::vector<std::string> tokens;
        bool inQuote = false;
        char quoteCh = 0;
        for (char c : optsStr) {
            if (inQuote) {
                cur += c;
                if (c == quoteCh) inQuote = false;
            } else if (c == '\'' || c == '"') {
                cur += c;
                inQuote = true;
                quoteCh = c;
            } else if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
                if (!cur.empty()) { tokens.push_back(cur); cur.clear(); }
            } else {
                cur += c;
            }
        }
        if (!cur.empty()) tokens.push_back(cur);
        for (auto &t : tokens) {
            size_t eq = t.find('=');
            if (eq == std::string::npos) continue;
            params.emplace_back(t.substr(0, eq), t.substr(eq + 1));
        }
    }
    std::string src = sciGetText();
    XsltResult r = libxsltApplyStylesheet(src, xslPath, params);
    if (!r.ok) {
        @autoreleasepool {
            NSAlert *a = [[NSAlert alloc] init];
            a.messageText = @"XSL Transformation failed";
            a.informativeText = [NSString stringWithUTF8String:r.error.c_str()] ?: @"Unknown error";
            [a runModal];
        }
        return;
    }
    // Open the output in a new document.
    npp(NPPM_MENUCOMMAND, 0, 41006);  // IDM_FILE_NEW — creates a blank doc
    NppHandle h = currentScintilla();
    nppData._sendMessage(h, SCI_SETTEXT, 0, (intptr_t)r.output.c_str());
    [self orderOut:nil];
}
@end

static void cmdXSLTransform() {
    XTXSLTDialog *d = [XTXSLTDialog shared];
    [d makeKeyAndOrderFront:nil];
}

// ---------------------------------------------------------------------------
// Options dialog (NSOutlineView property grid)
// ---------------------------------------------------------------------------
@interface XTOptionsRow : NSObject
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSString *key;
@property(nonatomic, copy) NSString *type;    // "bool", "int", "enum", "string"
@property(nonatomic, strong) NSArray<NSString *> *enumValues;  // for enum
@property(nonatomic, strong) NSMutableArray<XTOptionsRow *> *children; // non-nil = section header
@end
@implementation XTOptionsRow @end

@interface XTOptionsDialog : NSPanel <NSOutlineViewDataSource, NSOutlineViewDelegate>
@property(nonatomic, strong) NSOutlineView *outline;
@property(nonatomic, strong) NSScrollView *scroll;
@property(nonatomic, strong) NSArray<XTOptionsRow *> *sections;
+ (instancetype)shared;
@end

@implementation XTOptionsDialog
+ (instancetype)shared {
    static XTOptionsDialog *d = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSRect r = NSMakeRect(0, 0, 620, 520);
        NSUInteger m = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                       NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow;
        d = [[XTOptionsDialog alloc] initWithContentRect:r styleMask:m
                                                backing:NSBackingStoreBuffered defer:YES];
        d.title = @"XML Tools — Options";
        d.releasedWhenClosed = NO;
        [d buildSections];
        [d buildUI];
        [d center];
    });
    return d;
}
- (XTOptionsRow *)r:(NSString *)name key:(NSString *)key type:(NSString *)t {
    XTOptionsRow *row = [[XTOptionsRow alloc] init];
    row.name = name; row.key = key; row.type = t;
    return row;
}
- (XTOptionsRow *)section:(NSString *)name children:(NSArray<XTOptionsRow *> *)kids {
    XTOptionsRow *sec = [[XTOptionsRow alloc] init];
    sec.name = name; sec.type = @"section";
    sec.children = [kids mutableCopy];
    return sec;
}
- (void)buildSections {
    self.sections = @[
        [self section:@"Options" children:@[
            [self r:@"Debug level"          key:@"debugLevel"       type:@"int"],
            ({ XTOptionsRow *r = [self r:@"Error display mode" key:@"errorDisplayMode" type:@"enum"];
               r.enumValues = @[@"Annotation", @"Dialog", @"Both"]; r; }),
            [self r:@"Annotations style"    key:@"annotationsStyle" type:@"int"],
            [self r:@"Highlighted annotations style" key:@"annotationsHighlightStyle" type:@"int"],
            [self r:@"Max displayed errors" key:@"maxDisplayedErrors" type:@"int"],
            [self r:@"Add node position in XPath" key:@"printXPathIndex" type:@"bool"],
        ]],
        [self section:@"Status bar" children:@[
            [self r:@"Display current XPath in statusbar" key:@"displayXPathInStatusbar" type:@"bool"],
            [self r:@"Identity attribute names" key:@"identityAttributes" type:@"string"],
            [self r:@"Dump attributes name" key:@"dumpAttributeName" type:@"bool"],
        ]],
        [self section:@"XML to Text conversion" children:@[
            [self r:@"& / &amp;"   key:@"convertAmp"   type:@"bool"],
            [self r:@"< / &lt;"    key:@"convertLt"    type:@"bool"],
            [self r:@"> / &gt;"    key:@"convertGt"    type:@"bool"],
            [self r:@"\" / &quot;" key:@"convertQuote" type:@"bool"],
            [self r:@"' / &apos;"  key:@"convertApos"  type:@"bool"],
        ]],
        [self section:@"Pretty print options" children:@[
            ({ XTOptionsRow *r = [self r:@"Formatting engine" key:@"formatingEngine" type:@"enum"];
               r.enumValues = @[@"QuickXml"]; r; }),   // only QuickXml ported
            [self r:@"Auto-close tags"    key:@"ppAutoclose"        type:@"bool"],
            [self r:@"Ensure conformity"  key:@"ensureConformity"   type:@"bool"],
            [self r:@"Max indent level"   key:@"maxIndentLevel"     type:@"int"],
            [self r:@"Apply xml:space=\"preserve\"" key:@"applySpacePreserve" type:@"bool"],
        ]],
        [self section:@"libxml2 Features" children:@[
            [self r:@"Prevent XXE (disable network)" key:@"doPreventXXE" type:@"bool"],
            [self r:@"Allow huge files"              key:@"doAllowHuge"  type:@"bool"],
        ]],
        [self section:@"Toolbar (applies on next launch)" children:@[
            [self r:@"Enable toolbar icons"         key:@"tbEnabled"               type:@"bool"],
            [self r:@"Check XML syntax now"         key:@"tbCheckXML"              type:@"bool"],
            [self r:@"Validate now"                 key:@"tbValidateXML"           type:@"bool"],
            [self r:@"First error"                  key:@"tbFirstError"            type:@"bool"],
            [self r:@"Previous error"               key:@"tbPrevError"             type:@"bool"],
            [self r:@"Next error"                   key:@"tbNextError"             type:@"bool"],
            [self r:@"Last error"                   key:@"tbLastError"             type:@"bool"],
            [self r:@"Pretty print"                 key:@"tbPrettyPrint"           type:@"bool"],
            [self r:@"Pretty print - indent attributes" key:@"tbPrettyPrintIndentAttr" type:@"bool"],
            [self r:@"Pretty print - indent only"   key:@"tbPrettyPrintIndentOnly" type:@"bool"],
            [self r:@"Linearize"                    key:@"tbLinearize"             type:@"bool"],
            [self r:@"Current XML Path"             key:@"tbCurrentXMLPath"        type:@"bool"],
            [self r:@"Current XML Path with predicates" key:@"tbCurrentXMLPathNS"  type:@"bool"],
            [self r:@"Evaluate XPath expression..." key:@"tbEvalXPath"             type:@"bool"],
            [self r:@"XSL Transformation..."        key:@"tbXSLTransform"          type:@"bool"],
            [self r:@"Escape characters in selection" key:@"tbEscape"              type:@"bool"],
            [self r:@"Unescape characters in selection" key:@"tbUnescape"          type:@"bool"],
            [self r:@"Comment selection"            key:@"tbComment"               type:@"bool"],
            [self r:@"Uncomment selection"          key:@"tbUncomment"             type:@"bool"],
            [self r:@"Options..."                   key:@"tbOptions"               type:@"bool"],
        ]],
    ];
}
- (void)buildUI {
    NSView *root = self.contentView;

    _scroll = [[NSScrollView alloc] init];
    _scroll.translatesAutoresizingMaskIntoConstraints = NO;
    _scroll.hasVerticalScroller = YES;
    _scroll.borderType = NSLineBorder;

    _outline = [[NSOutlineView alloc] init];
    _outline.dataSource = self;
    _outline.delegate = self;
    _outline.headerView = [[NSTableHeaderView alloc] init];
    _outline.rowSizeStyle = NSTableViewRowSizeStyleSmall;
    _outline.indentationPerLevel = 16;

    NSTableColumn *c1 = [[NSTableColumn alloc] initWithIdentifier:@"name"];
    c1.title = @"Property"; c1.width = 300;
    NSTableColumn *c2 = [[NSTableColumn alloc] initWithIdentifier:@"value"];
    c2.title = @"Value"; c2.width = 260;
    [_outline addTableColumn:c1];
    [_outline addTableColumn:c2];
    _outline.outlineTableColumn = c1;
    _scroll.documentView = _outline;
    [root addSubview:_scroll];

    NSButton *ok = [NSButton buttonWithTitle:@"OK" target:self action:@selector(commit:)];
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancel:)];
    ok.translatesAutoresizingMaskIntoConstraints = NO;
    cancel.translatesAutoresizingMaskIntoConstraints = NO;
    ok.keyEquivalent = @"\r";
    cancel.keyEquivalent = @"\e";
    [root addSubview:ok];
    [root addSubview:cancel];

    _scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [_scroll.topAnchor      constraintEqualToAnchor:root.topAnchor constant:10],
        [_scroll.leadingAnchor  constraintEqualToAnchor:root.leadingAnchor constant:10],
        [_scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-10],
        [_scroll.bottomAnchor   constraintEqualToAnchor:ok.topAnchor constant:-10],

        [ok.trailingAnchor     constraintEqualToAnchor:root.trailingAnchor constant:-12],
        [ok.bottomAnchor       constraintEqualToAnchor:root.bottomAnchor constant:-10],
        [cancel.trailingAnchor constraintEqualToAnchor:ok.leadingAnchor constant:-8],
        [cancel.bottomAnchor   constraintEqualToAnchor:root.bottomAnchor constant:-10],
    ]];

    [_outline reloadData];
    for (XTOptionsRow *sec in _sections) [_outline expandItem:sec];
}

- (void)commit:(id)sender {
    // Values are already written back as the user edits (via the cell
    // editing callbacks). Just save + close.
    saveConfig();
    // Refresh menu checkmarks in case toggles changed.
    setMenuCheck(MI_ToggleCheckXML,   g_config.doCheckXML);
    setMenuCheck(MI_ToggleValidation, g_config.doValidation);
    setMenuCheck(MI_ToggleCloseTag,   g_config.doCloseTag);
    setMenuCheck(MI_ToggleAutoXMLType, g_config.doAutoXMLType);
    setMenuCheck(MI_TogglePreventXXE, g_config.doPreventXXE);
    setMenuCheck(MI_ToggleAllowHuge,  g_config.doAllowHuge);
    setMenuCheck(MI_TogglePPAllFiles, g_config.doPrettyPrintAllOpenFiles);
    [self orderOut:nil];
}
- (void)cancel:(id)sender {
    // Reload from disk to discard in-memory edits.
    loadConfig();
    [_outline reloadData];
    [self orderOut:nil];
}

// ── NSOutlineViewDataSource ────────────────────────────────────────
- (NSInteger)outlineView:(NSOutlineView *)ov numberOfChildrenOfItem:(id)item {
    if (!item) return self.sections.count;
    XTOptionsRow *r = (XTOptionsRow *)item;
    return r.children.count;
}
- (id)outlineView:(NSOutlineView *)ov child:(NSInteger)idx ofItem:(id)item {
    if (!item) return self.sections[idx];
    return ((XTOptionsRow *)item).children[idx];
}
- (BOOL)outlineView:(NSOutlineView *)ov isItemExpandable:(id)item {
    return ((XTOptionsRow *)item).children.count > 0;
}

// ── Current config value lookup / set ─────────────────────────────
- (id)valueForKey_:(NSString *)key {
    #define GETB(k, f) if ([@k isEqualToString:key]) return @(g_config.f)
    #define GETI(k, f) if ([@k isEqualToString:key]) return @(g_config.f)
    GETB("doCheckXML", doCheckXML); GETB("doValidation", doValidation);
    GETB("doCloseTag", doCloseTag); GETB("doAutoXMLType", doAutoXMLType);
    GETB("doPreventXXE", doPreventXXE); GETB("doAllowHuge", doAllowHuge);
    GETB("ppAutoclose", ppAutoclose); GETB("ensureConformity", ensureConformity);
    GETB("applySpacePreserve", applySpacePreserve);
    GETB("printXPathIndex", printXPathIndex); GETB("displayXPathInStatusbar", displayXPathInStatusbar);
    GETB("dumpAttributeName", dumpAttributeName);
    GETB("convertAmp", convertAmp); GETB("convertLt", convertLt); GETB("convertGt", convertGt);
    GETB("convertQuote", convertQuote); GETB("convertApos", convertApos);
    GETB("tbEnabled", tbEnabled); GETB("tbCheckXML", tbCheckXML);
    GETB("tbValidateXML", tbValidateXML); GETB("tbFirstError", tbFirstError);
    GETB("tbPrevError", tbPrevError); GETB("tbNextError", tbNextError);
    GETB("tbLastError", tbLastError); GETB("tbPrettyPrint", tbPrettyPrint);
    GETB("tbPrettyPrintIndentAttr", tbPrettyPrintIndentAttr);
    GETB("tbPrettyPrintIndentOnly", tbPrettyPrintIndentOnly);
    GETB("tbLinearize", tbLinearize); GETB("tbCurrentXMLPath", tbCurrentXMLPath);
    GETB("tbCurrentXMLPathNS", tbCurrentXMLPathNS); GETB("tbEvalXPath", tbEvalXPath);
    GETB("tbXSLTransform", tbXSLTransform); GETB("tbEscape", tbEscape);
    GETB("tbUnescape", tbUnescape); GETB("tbComment", tbComment);
    GETB("tbUncomment", tbUncomment); GETB("tbOptions", tbOptions);
    GETI("debugLevel", debugLevel); GETI("errorDisplayMode", errorDisplayMode);
    GETI("annotationsStyle", annotationsStyle); GETI("annotationsHighlightStyle", annotationsHighlightStyle);
    GETI("maxDisplayedErrors", maxDisplayedErrors);
    GETI("formatingEngine", formatingEngine); GETI("maxIndentLevel", maxIndentLevel);
    #undef GETB
    #undef GETI
    if ([key isEqualToString:@"identityAttributes"])
        return [NSString stringWithUTF8String:g_config.identityAttributes.c_str()];
    return nil;
}
- (void)setValue_:(id)value forKey_:(NSString *)key {
    #define SETB(k, f) if ([@k isEqualToString:key]) { g_config.f = [value boolValue]; return; }
    #define SETI(k, f) if ([@k isEqualToString:key]) { g_config.f = [value intValue]; return; }
    SETB("doCheckXML", doCheckXML); SETB("doValidation", doValidation);
    SETB("doCloseTag", doCloseTag); SETB("doAutoXMLType", doAutoXMLType);
    SETB("doPreventXXE", doPreventXXE); SETB("doAllowHuge", doAllowHuge);
    SETB("ppAutoclose", ppAutoclose); SETB("ensureConformity", ensureConformity);
    SETB("applySpacePreserve", applySpacePreserve);
    SETB("printXPathIndex", printXPathIndex); SETB("displayXPathInStatusbar", displayXPathInStatusbar);
    SETB("dumpAttributeName", dumpAttributeName);
    SETB("convertAmp", convertAmp); SETB("convertLt", convertLt); SETB("convertGt", convertGt);
    SETB("convertQuote", convertQuote); SETB("convertApos", convertApos);
    SETB("tbEnabled", tbEnabled); SETB("tbCheckXML", tbCheckXML);
    SETB("tbValidateXML", tbValidateXML); SETB("tbFirstError", tbFirstError);
    SETB("tbPrevError", tbPrevError); SETB("tbNextError", tbNextError);
    SETB("tbLastError", tbLastError); SETB("tbPrettyPrint", tbPrettyPrint);
    SETB("tbPrettyPrintIndentAttr", tbPrettyPrintIndentAttr);
    SETB("tbPrettyPrintIndentOnly", tbPrettyPrintIndentOnly);
    SETB("tbLinearize", tbLinearize); SETB("tbCurrentXMLPath", tbCurrentXMLPath);
    SETB("tbCurrentXMLPathNS", tbCurrentXMLPathNS); SETB("tbEvalXPath", tbEvalXPath);
    SETB("tbXSLTransform", tbXSLTransform); SETB("tbEscape", tbEscape);
    SETB("tbUnescape", tbUnescape); SETB("tbComment", tbComment);
    SETB("tbUncomment", tbUncomment); SETB("tbOptions", tbOptions);
    SETI("debugLevel", debugLevel); SETI("errorDisplayMode", errorDisplayMode);
    SETI("annotationsStyle", annotationsStyle); SETI("annotationsHighlightStyle", annotationsHighlightStyle);
    SETI("maxDisplayedErrors", maxDisplayedErrors);
    SETI("formatingEngine", formatingEngine); SETI("maxIndentLevel", maxIndentLevel);
    #undef SETB
    #undef SETI
    if ([key isEqualToString:@"identityAttributes"]) {
        g_config.identityAttributes = [[value description] UTF8String] ?: "";
    }
}

// ── NSOutlineViewDelegate — custom row views ──────────────────────
- (NSView *)outlineView:(NSOutlineView *)ov viewForTableColumn:(NSTableColumn *)col item:(id)item {
    XTOptionsRow *row = (XTOptionsRow *)item;
    NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];

    NSString *colId = col.identifier;
    if ([colId isEqualToString:@"name"]) {
        NSTextField *tf = [NSTextField labelWithString:row.name];
        if ([row.type isEqualToString:@"section"]) tf.font = [NSFont boldSystemFontOfSize:11];
        tf.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:tf];
        [NSLayoutConstraint activateConstraints:@[
            [tf.leadingAnchor  constraintEqualToAnchor:cell.leadingAnchor constant:2],
            [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-2],
            [tf.centerYAnchor  constraintEqualToAnchor:cell.centerYAnchor],
        ]];
        cell.textField = tf;
        return cell;
    }

    // Value column
    if ([row.type isEqualToString:@"section"]) return cell;  // empty

    if ([row.type isEqualToString:@"bool"]) {
        NSButton *b = [NSButton checkboxWithTitle:@"" target:self action:@selector(onBoolChanged:)];
        b.state = ([[self valueForKey_:row.key] boolValue] ? NSControlStateValueOn : NSControlStateValueOff);
        b.identifier = row.key;
        b.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:b];
        [NSLayoutConstraint activateConstraints:@[
            [b.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2],
            [b.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
        ]];
        return cell;
    }
    if ([row.type isEqualToString:@"enum"]) {
        NSPopUpButton *p = [[NSPopUpButton alloc] initWithFrame:NSZeroRect];
        [p addItemsWithTitles:row.enumValues];
        int sel = [[self valueForKey_:row.key] intValue];
        if (sel >= 0 && sel < (int)row.enumValues.count) [p selectItemAtIndex:sel];
        p.target = self; p.action = @selector(onEnumChanged:);
        p.identifier = row.key;
        p.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:p];
        [NSLayoutConstraint activateConstraints:@[
            [p.leadingAnchor  constraintEqualToAnchor:cell.leadingAnchor constant:2],
            [p.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-2],
            [p.centerYAnchor  constraintEqualToAnchor:cell.centerYAnchor],
        ]];
        return cell;
    }
    // int / string — edit via text field
    NSTextField *tf = [[NSTextField alloc] initWithFrame:NSZeroRect];
    tf.translatesAutoresizingMaskIntoConstraints = NO;
    tf.identifier = row.key;
    tf.bezeled = YES;
    tf.bezelStyle = NSTextFieldSquareBezel;
    tf.target = self;
    tf.action = @selector(onStringChanged:);
    id cur = [self valueForKey_:row.key];
    tf.stringValue = ([cur isKindOfClass:[NSString class]]) ? (NSString *)cur
                                                            : [cur description] ?: @"";
    [cell addSubview:tf];
    [NSLayoutConstraint activateConstraints:@[
        [tf.leadingAnchor  constraintEqualToAnchor:cell.leadingAnchor constant:2],
        [tf.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-2],
        [tf.centerYAnchor  constraintEqualToAnchor:cell.centerYAnchor],
    ]];
    cell.textField = tf;
    return cell;
}

- (void)onBoolChanged:(NSButton *)sender {
    [self setValue_:@(sender.state == NSControlStateValueOn) forKey_:sender.identifier];
}
- (void)onEnumChanged:(NSPopUpButton *)sender {
    [self setValue_:@((int)sender.indexOfSelectedItem) forKey_:sender.identifier];
}
- (void)onStringChanged:(NSTextField *)sender {
    // For int-typed keys, NSNumber init copes with text (via intValue).
    [self setValue_:sender.stringValue forKey_:sender.identifier];
}

@end

static void cmdOptions() {
    [[XTOptionsDialog shared] makeKeyAndOrderFront:nil];
}

// ---------------------------------------------------------------------------
// Debug window / About
// ---------------------------------------------------------------------------
static void cmdDebugWindow() {
    [[XTDebugWindow shared] makeKeyAndOrderFront:nil];
}

static void cmdAbout() {
    @autoreleasepool {
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"XML Tools";
        a.informativeText =
            @"Version 1.0 (macOS port)\n\n"
            "XML engine: libxml2 + libxslt (macOS system libraries)\n\n"
            "Port of the XML Tools plugin originally written by nickgravgaard\n"
            "and maintained by morbac. macOS port reimplements the plugin\n"
            "using libxml2 for parsing/validation/XPath and libxslt for XSL\n"
            "transformations; the Windows port uses MSXML.\n\n"
            "Pretty-print engine: QuickXml (pure C++, bundled).";
        [a addButtonWithTitle:@"Visit homepage"];
        [a addButtonWithTitle:@"OK"];
        if ([a runModal] == NSAlertFirstButtonReturn) {
            NSURL *u = [NSURL URLWithString:@"https://github.com/morbac/xmltools"];
            if (u) [[NSWorkspace sharedWorkspace] openURL:u];
        }
    }
}

// ---------------------------------------------------------------------------
// Menu toggle callbacks
// ---------------------------------------------------------------------------
static void toggleCheckXML()      { toggleAndSave(MI_ToggleCheckXML,   g_config.doCheckXML); }
static void toggleValidation()    { toggleAndSave(MI_ToggleValidation, g_config.doValidation); }
static void toggleCloseTag()      { toggleAndSave(MI_ToggleCloseTag,   g_config.doCloseTag); }
static void toggleAutoXMLType()   { toggleAndSave(MI_ToggleAutoXMLType, g_config.doAutoXMLType); }
static void togglePreventXXE()    { toggleAndSave(MI_TogglePreventXXE, g_config.doPreventXXE); }
static void toggleAllowHuge()     { toggleAndSave(MI_ToggleAllowHuge,  g_config.doAllowHuge); }
static void togglePPAllFiles()    { toggleAndSave(MI_TogglePPAllFiles, g_config.doPrettyPrintAllOpenFiles); }

// ---------------------------------------------------------------------------
// Notifications — XPath status bar, auto-validation, tag auto-close
// ---------------------------------------------------------------------------

// Canonical Notepad++ LangType id for XML. Keeping the constant local
// instead of pulling in Notepad_plus_msgs.h (which the rest of this plugin
// doesn't need).
#define XT_L_XML 9

// Upper size bound for automatically running libxml2 against the current
// buffer on every caret move / buffer switch. libxml2's in-memory parser
// allocates a full DOM tree (on the order of input size, often many ×
// for error-heavy documents), so re-parsing a multi-MB buffer on each
// SCN_UPDATEUI creates a compounding allocation load that has been
// observed to crash the host after ~10 s of scrolling a large non-XML
// file. The menu commands (cmdCheckXMLNow / cmdValidateNow / XPath
// dialog) DON'T honor this cap — explicit user action means the user
// has accepted the wait.
static const intptr_t XT_AUTO_PARSE_MAX_BYTES = 2 * 1024 * 1024;

// Auto-fire paths should only engage when the current buffer is
// XML-typed AND reasonably sized. Everything else (plain text, code,
// JSONL data dumps, HTML which libxml2's strict parser rejects anyway)
// bails out cheaply. User-invoked menu commands bypass this guard.
static bool shouldAutoParseCurrentBuffer() {
    int langId = 0;
    nppData._sendMessage(nppData._nppHandle,
                         NPPM_GETCURRENTLANGTYPE, 0, (intptr_t)&langId);
    if (langId != XT_L_XML) return false;
    intptr_t len = nppData._sendMessage(currentScintilla(), SCI_GETLENGTH, 0, 0);
    if (len > XT_AUTO_PARSE_MAX_BYTES) return false;
    return true;
}

static void onUpdateUI() {
    if (!g_config.displayXPathInStatusbar) return;
    if (!shouldAutoParseCurrentBuffer()) return;
    int mode = XPATH_MODE_WITHNAMESPACE | XPATH_MODE_KEEPIDATTRIBUTE;
    if (g_config.printXPathIndex) mode |= XPATH_MODE_WITHNODEINDEX;
    std::string p = computeCurrentXPath(mode);
    if (p.empty()) p = " ";
    sciSetStatusBar(p);
}

// Auto-close tag: when user types '>' at the end of an opening tag '<foo …>',
// insert the matching '</foo>' and move the caret between them.
static void onCharAdded(int ch) {
    if (!g_config.doCloseTag || ch != '>') return;
    NppHandle h = currentScintilla();
    intptr_t pos = nppData._sendMessage(h, SCI_GETCURRENTPOS, 0, 0);
    if (pos <= 1) return;

    // Scan backwards for the matching '<' on the same line; bail on '>' or '/>'
    // to avoid closing self-closing or already-closed tags.
    intptr_t scanPos = pos - 2;  // char before the '>' we just typed
    if (scanPos >= 0) {
        char prev = (char)nppData._sendMessage(h, SCI_GETCHARAT, (uintptr_t)scanPos, 0);
        if (prev == '/' || prev == '?' || prev == '-') return;  // <tag/>, <?pi?>, <!--comment-->
    }
    intptr_t ltPos = -1;
    for (intptr_t i = pos - 2; i >= 0; --i) {
        char c = (char)nppData._sendMessage(h, SCI_GETCHARAT, (uintptr_t)i, 0);
        if (c == '>') return;      // not inside a tag
        if (c == '<') { ltPos = i; break; }
    }
    if (ltPos < 0) return;

    // Extract the tag name
    intptr_t p2 = ltPos + 1;
    if ((char)nppData._sendMessage(h, SCI_GETCHARAT, (uintptr_t)p2, 0) == '/')
        return;  // closing tag we just typed
    std::string tagName;
    while (p2 < pos - 1) {
        char c = (char)nppData._sendMessage(h, SCI_GETCHARAT, (uintptr_t)p2, 0);
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '/' || c == '>') break;
        if (c == '<' || c == '=') return;  // malformed
        tagName += c;
        ++p2;
    }
    if (tagName.empty()) return;

    std::string closer = "</" + tagName + ">";
    nppData._sendMessage(h, SCI_BEGINUNDOACTION, 0, 0);
    nppData._sendMessage(h, SCI_INSERTTEXT, (uintptr_t)pos, (intptr_t)closer.c_str());
    nppData._sendMessage(h, SCI_SETCURRENTPOS, (uintptr_t)pos, 0);
    nppData._sendMessage(h, SCI_SETANCHOR, (uintptr_t)pos, 0);
    nppData._sendMessage(h, SCI_ENDUNDOACTION, 0, 0);
}

static void onBufferActivated() {
    // Auto-validation on buffer activation — XML-typed buffers under the
    // size cap only. Without this guard, activating a multi-MB non-XML
    // buffer (a JSONL dump, a log, a minified JS bundle) would drive
    // libxml2 to parse megabytes of garbage, produce thousands of
    // errors, and render them as Scintilla annotations — a confirmed
    // host-crash path. User-invoked "Check XML syntax" / "Validate"
    // menu commands intentionally skip this guard.
    if (!shouldAutoParseCurrentBuffer()) return;
    if (g_config.doValidation) runValidation(false, false);
    else if (g_config.doCheckXML) runValidation(true, false);
}

// ---------------------------------------------------------------------------
// Toolbar icons
//
// Registered once, when the host fires NPPN_TBMODIFICATION (cmdIDs have been
// assigned to the FuncItems by then). Each button maps a menu command to a
// PNG in the plugin's install dir. We pass the bare light-mode filename; the
// host probes "<base>_dark.<ext>" automatically in dark mode (same convention
// as ComparePlus and the other shipped macOS plugins). Per-icon visibility
// honors the tb* config flags; tbEnabled is the master switch.
// ---------------------------------------------------------------------------
static void registerToolbarIcon(int menuIdx, const char *iconFile) {
    npp(NPPM_ADDTOOLBARICON_FORDARKMODE,
        (uintptr_t)funcItem[menuIdx]._cmdID,
        (intptr_t)iconFile);
}

static void handleToolbarModification() {
    if (!g_config.tbEnabled) return;
    if (g_config.tbCheckXML)              registerToolbarIcon(MI_CheckXMLNow,           "CheckXml.png");
    if (g_config.tbValidateXML)           registerToolbarIcon(MI_ValidateNow,           "ValidateXml.png");
    if (g_config.tbFirstError)            registerToolbarIcon(MI_FirstError,            "First.png");
    if (g_config.tbPrevError)             registerToolbarIcon(MI_PreviousError,         "Previous.png");
    if (g_config.tbNextError)             registerToolbarIcon(MI_NextError,             "Next.png");
    if (g_config.tbLastError)             registerToolbarIcon(MI_LastError,             "Last.png");
    if (g_config.tbPrettyPrint)           registerToolbarIcon(MI_PrettyPrint,           "PrettyPrint.png");
    if (g_config.tbPrettyPrintIndentAttr) registerToolbarIcon(MI_PrettyPrintAttr,       "PrettyPrintAttr.png");
    if (g_config.tbPrettyPrintIndentOnly) registerToolbarIcon(MI_PrettyPrintIndentOnly, "PrettyPrintIndentOnly.png");
    if (g_config.tbLinearize)             registerToolbarIcon(MI_Linearize,             "Linearize.png");
    if (g_config.tbCurrentXMLPath)        registerToolbarIcon(MI_CurrentXPath,          "CurrentXPath.png");
    if (g_config.tbCurrentXMLPathNS)      registerToolbarIcon(MI_CurrentXPathPredicates,"CurrentXPathNS.png");
    if (g_config.tbEvalXPath)             registerToolbarIcon(MI_EvalXPath,             "EvaluateXPath.png");
    if (g_config.tbXSLTransform)          registerToolbarIcon(MI_XSLTransform,          "XslTransform.png");
    if (g_config.tbEscape)                registerToolbarIcon(MI_EscapeChars,           "EscapeXml.png");
    if (g_config.tbUnescape)              registerToolbarIcon(MI_UnescapeChars,         "UnescapeXml.png");
    if (g_config.tbComment)               registerToolbarIcon(MI_CommentSel,            "Comment.png");
    if (g_config.tbUncomment)             registerToolbarIcon(MI_UncommentSel,          "Uncomment.png");
    if (g_config.tbOptions)               registerToolbarIcon(MI_Options,               "Options.png");
}

// ---------------------------------------------------------------------------
// Menu item registration
// ---------------------------------------------------------------------------
static void addItem(int idx, const char *name, PFUNCPLUGINCMD fn, bool init2Check = false,
                    ShortcutKey *sk = nullptr) {
    strncpy(funcItem[idx]._itemName, name, NPP_MENU_ITEM_SIZE - 1);
    funcItem[idx]._pFunc = fn;
    funcItem[idx]._init2Check = init2Check;
    funcItem[idx]._pShKey = sk;
}

static void addSeparator(int idx) {
    funcItem[idx]._pFunc = nullptr;
    funcItem[idx]._itemName[0] = 0;
}

static ShortcutKey *makeShortcut(unsigned char key, bool cmd, bool alt, bool shift) {
    ShortcutKey *k = new ShortcutKey();
    k->_isCtrl = false;  // macOS uses Cmd not Ctrl
    k->_isAlt  = alt;
    k->_isShift = shift;
    k->_isCmd  = cmd;
    k->_key    = key;
    return k;
}

// ---------------------------------------------------------------------------
// Plugin exports
// ---------------------------------------------------------------------------
extern "C" NPP_EXPORT void setInfo(NppData data) {
    nppData = data;
    memset(funcItem, 0, sizeof(funcItem));
    memset(s_shortcuts, 0, sizeof(s_shortcuts));

    loadConfig();

    // Build the menu
    addItem(MI_ToggleCheckXML,      "Enable XML syntax auto-check", toggleCheckXML, g_config.doCheckXML);
    addItem(MI_CheckXMLNow,         "Check XML syntax now",          cmdCheckXMLNow);
    addSeparator(MI_Sep1);
    addItem(MI_ToggleValidation,    "Enable auto-validation",        toggleValidation, g_config.doValidation);
    s_shortcuts[MI_ValidateNow]     = makeShortcut('M', true, true, true);
    addItem(MI_ValidateNow,         "Validate now",                  cmdValidateNow, false, s_shortcuts[MI_ValidateNow]);
    addItem(MI_FirstError,          "First error",                   cmdFirstError);
    addItem(MI_PreviousError,       "Previous error",                cmdPreviousError);
    addItem(MI_NextError,           "Next error",                    cmdNextError);
    addItem(MI_LastError,           "Last error",                    cmdLastError);
    addSeparator(MI_Sep2);
    addItem(MI_ToggleCloseTag,      "Tag auto-close",                toggleCloseTag, g_config.doCloseTag);
    addSeparator(MI_Sep3);
    addItem(MI_ToggleAutoXMLType,   "Set XML type automatically",    toggleAutoXMLType, g_config.doAutoXMLType);
    addItem(MI_TogglePreventXXE,    "Prevent XXE",                   togglePreventXXE, g_config.doPreventXXE);
    addItem(MI_ToggleAllowHuge,     "Allow huge files",              toggleAllowHuge, g_config.doAllowHuge);
    addSeparator(MI_Sep4);
    s_shortcuts[MI_PrettyPrint]     = makeShortcut('B', true, true, true);
    addItem(MI_PrettyPrint,         "Pretty print",                  cmdPrettyPrint, false, s_shortcuts[MI_PrettyPrint]);
    s_shortcuts[MI_PrettyPrintAttr] = makeShortcut('A', true, true, true);
    addItem(MI_PrettyPrintAttr,     "Pretty print - indent attributes", cmdPrettyPrintAttr, false, s_shortcuts[MI_PrettyPrintAttr]);
    addItem(MI_PrettyPrintIndentOnly, "Pretty print - indent only",  cmdPrettyPrintIndentOnly);
    s_shortcuts[MI_Linearize]       = makeShortcut('L', true, true, true);
    addItem(MI_Linearize,           "Linearize",                     cmdLinearize, false, s_shortcuts[MI_Linearize]);
    addItem(MI_TogglePPAllFiles,    "Apply to all open files",       togglePPAllFiles, g_config.doPrettyPrintAllOpenFiles);
    addSeparator(MI_Sep5);
    addItem(MI_CurrentXPath,        "Current XML Path",              cmdCurrentXPath);
    s_shortcuts[MI_CurrentXPathPredicates] = makeShortcut('P', true, true, true);
    addItem(MI_CurrentXPathPredicates, "Current XML Path with predicates", cmdCurrentXPathPredicates, false, s_shortcuts[MI_CurrentXPathPredicates]);
    addItem(MI_EvalXPath,           "Evaluate XPath expression...",  cmdEvalXPath);
    addSeparator(MI_Sep6);
    addItem(MI_XSLTransform,        "XSL Transformation...",         cmdXSLTransform);
    addSeparator(MI_Sep7);
    addItem(MI_EscapeChars,         "Escape characters in selection (<> -> &lt;&gt;)", cmdEscapeSelection);
    addItem(MI_UnescapeChars,       "Unescape characters in selection (&lt;&gt; -> <>)", cmdUnescapeSelection);
    addSeparator(MI_Sep8);
    s_shortcuts[MI_CommentSel]      = makeShortcut('C', true, true, true);
    addItem(MI_CommentSel,          "Comment selection",             cmdCommentSelection, false, s_shortcuts[MI_CommentSel]);
    s_shortcuts[MI_UncommentSel]    = makeShortcut('R', true, true, true);
    addItem(MI_UncommentSel,        "Uncomment selection",           cmdUncommentSelection, false, s_shortcuts[MI_UncommentSel]);
    addSeparator(MI_Sep9);
    addItem(MI_Options,             "Options...",                    cmdOptions);
    addItem(MI_DebugWindow,         "Debug window...",               cmdDebugWindow);
    addItem(MI_About,               "About XML Tools / Donate...",   cmdAbout);
}

extern "C" NPP_EXPORT const char *getName() { return PLUGIN_NAME; }

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) {
    *nbF = NB_FUNC;
    return funcItem;
}

extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    switch (n->nmhdr.code) {
        case NPPN_READY:
            dbg("Initialization finished.");
            break;
        case NPPN_TBMODIFICATION:
            handleToolbarModification();
            break;
        case NPPN_SHUTDOWN:
            saveConfig();
            // Free shortcut allocations on the way out — the host keeps
            // pointers to these through the plugin's life so we only free
            // at shutdown, not in destroyMenu.
            for (int i = 0; i < NB_FUNC; ++i)
                if (s_shortcuts[i]) { delete s_shortcuts[i]; s_shortcuts[i] = nullptr; }
            break;
        case NPPN_BUFFERACTIVATED:
            onBufferActivated();
            break;
        case SCN_UPDATEUI:
            onUpdateUI();
            break;
        case SCN_CHARADDED:
            onCharAdded(n->ch);
            break;
        default: break;
    }
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }
