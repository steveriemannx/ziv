// Native macOS window shim over the frozen C contract in `window.h`.
//
// Threading and ownership:
// - Every entry point in this file is main-thread only. AppKit objects are ARC
//   managed; the C handle (`struct ZivMacWindow`) owns one `__bridge_retained`
//   reference to `ZivMacWindowState`, which in turn owns the NSWindow, the
//   custom NSView and the malloc'ed RGBA8888 framebuffer.
// - The callback context and function pointer are borrowed from the caller and
//   never retained or invoked after `destroy`. Callbacks run synchronously on
//   the main thread from inside `run` (or from a resize notification delivered
//   by AppKit while the run loop is active). A callback may call `stop`,
//   `frame`, `present` and `set_title`; it must not call `destroy`, `create` or
//   `run` reentrantly.
// - `pixels` is owned by `ZivMacWindowState`. It is replaced (or freed) by a
//   resize, backing-scale change, or `teardown`/`destroy`; every observer gets
//   the new pointer through a RESIZE/SCALE event, and the old pointer must not
//   be used afterwards. `drawRect:` creates a temporary non-owning CGImage over
//   the pointer for the duration of the draw on the main thread, so there is
//   no use-after-free window between presentation and reallocation.
// - The framebuffer is top-left-origin RGBA8888 (R,G,B,A bytes, 8 bits each)
//   with tightly packed rows (`stride == width * 4`). The alpha byte is ignored
//   when drawing: output is opaque (CGImageAlphaNoneSkipLast), so hosts that
//   always write alpha = 255 and hosts that leave alpha uninitialized both
//   produce the intended opaque pixels.
// - Logical event coordinates are points in the content view with a top-left
//   origin (`NSView.isFlipped == YES`), matching the header contract. Retina
//   backing dimensions are derived from the view's backing conversion and
//   `NSWindow.backingScaleFactor`.

#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>

#include "window.h"

#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

@class ZivMacWindowState;

// ---------------------------------------------------------------------------
// Global state and small helpers
// ---------------------------------------------------------------------------

// Main-thread-only diagnostic buffer returned by `ziv_mac_window_last_error`.
// Cleared at the start of each `create`; only failures write to it.
static char g_last_error[512];

static void ZivSetError(const char *format, ...) __attribute__((format(printf, 1, 2)));
static void ZivSetError(const char *format, ...) {
    va_list args;
    va_start(args, format);
    vsnprintf(g_last_error, sizeof(g_last_error), format, args);
    va_end(args);
}

static NSString *ZivStringFromUTF8(const char *text) {
    if (text == NULL) return @"";
    NSString *string = [NSString stringWithUTF8String:text];
    return string != nil ? string : @"";
}

static uint32_t ZivModifiersFromFlags(NSEventModifierFlags flags) {
    uint32_t modifiers = 0;
    if (flags & NSEventModifierFlagShift) modifiers |= ZIV_MAC_MODIFIER_SHIFT;
    if (flags & NSEventModifierFlagControl) modifiers |= ZIV_MAC_MODIFIER_CONTROL;
    if (flags & NSEventModifierFlagOption) modifiers |= ZIV_MAC_MODIFIER_OPTION;
    if (flags & NSEventModifierFlagCommand) modifiers |= ZIV_MAC_MODIFIER_COMMAND;
    // Caps Lock, Function and numeric-pad flags have no bit in the C contract;
    // characters already reflect Caps Lock and keyboard layout.
    return modifiers;
}

static uint32_t ZivButtonFromEventNumber(NSInteger buttonNumber) {
    switch (buttonNumber) {
        case 0:
            return ZIV_MAC_BUTTON_PRIMARY;
        case 1:
            return ZIV_MAC_BUTTON_SECONDARY;
        case 2:
            return ZIV_MAC_BUTTON_MIDDLE;
        default:
            return ZIV_MAC_BUTTON_OTHER;
    }
}

// Virtual key codes that either have a named meaning in the adapter or produce
// private-use/control characters rather than committed text. Text is omitted
// from KEY_DOWN for these keys; the key code alone still identifies them.
static BOOL ZivKeyCodeIsNonText(uint32_t keyCode) {
    switch (keyCode) {
        // Return, Tab, Delete/Backspace, Escape, keypad Enter, Home, Page Up,
        // Forward Delete, End, Page Down, arrows. (Space is printable and keeps
        // its " " text; the adapter still maps its virtual key code as named.)
        case 36:
        case 48:
        case 51:
        case 53:
        case 76:
        case 115:
        case 116:
        case 117:
        case 119:
        case 121:
        case 123:
        case 124:
        case 125:
        case 126:
        // F1 through F20.
        case 122:
        case 120:
        case 99:
        case 118:
        case 96:
        case 97:
        case 98:
        case 100:
        case 101:
        case 109:
        case 103:
        case 111:
        case 105:
        case 107:
        case 113:
        case 106:
        case 64:
        case 79:
        case 80:
        case 90:
        // Keypad Clear and Help/Insert produce AppKit private-use characters.
        case 71:
        case 114:
            return YES;
        default:
            return NO;
    }
}

static BOOL ZivStringIsPrintableText(NSString *string) {
    if (string == nil || string.length == 0) return NO;
    for (NSUInteger i = 0; i < string.length; i++) {
        unichar character = [string characterAtIndex:i];
        if (character < 0x20 || character == 0x7F) return NO;
        // AppKit function keys and dead keys use the BMP private-use area.
        if (character >= 0xE000 && character <= 0xF8FF) return NO;
    }
    return YES;
}

static NSString *ZivStringFromTextInput(id value) {
    if ([value isKindOfClass:[NSAttributedString class]]) {
        return [(NSAttributedString *)value string];
    }
    if ([value isKindOfClass:[NSString class]]) {
        return (NSString *)value;
    }
    return nil;
}

static void ZivPostWakeEvent(void) {
    // `NSApplication stop:` only sets a flag; an event is required to make the
    // event loop's next `nextEventMatchingMask:` call return.
    NSEvent *event = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                        location:NSZeroPoint
                                   modifierFlags:0
                                       timestamp:0
                                    windowNumber:0
                                         context:nil
                                         subtype:0
                                           data1:0
                                           data2:0];
    if (event != nil) {
        [NSApp postEvent:event atStart:NO];
    }
}

static NSMenu *ZivCreateMainMenu(void) {
    NSString *processName = NSProcessInfo.processInfo.processName;
    NSString *appName = processName != nil ? processName : @"Application";

    NSMenu *mainMenu = [[NSMenu alloc] initWithTitle:@"Main Menu"];

    NSMenuItem *appMenuItem = [[NSMenuItem alloc] initWithTitle:appName action:NULL keyEquivalent:@""];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:appName];
    NSMenuItem *hideItem = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Hide %@", appName]
                                                      action:@selector(hide:)
                                               keyEquivalent:@"h"];
    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"Quit %@", appName]
                                                      action:@selector(terminate:)
                                               keyEquivalent:@"q"];
    [appMenu addItem:hideItem];
    [appMenu addItem:quitItem];
    appMenuItem.submenu = appMenu;
    [mainMenu addItem:appMenuItem];

    NSMenuItem *windowMenuItem = [[NSMenuItem alloc] initWithTitle:@"Window" action:NULL keyEquivalent:@""];
    NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    NSMenuItem *minimizeItem = [[NSMenuItem alloc] initWithTitle:@"Minimize"
                                                          action:@selector(performMiniaturize:)
                                                   keyEquivalent:@"m"];
    NSMenuItem *closeItem = [[NSMenuItem alloc] initWithTitle:@"Close"
                                                       action:@selector(performClose:)
                                                keyEquivalent:@"w"];
    [windowMenu addItem:minimizeItem];
    [windowMenu addItem:closeItem];
    windowMenuItem.submenu = windowMenu;
    [mainMenu addItem:windowMenuItem];
    NSApp.windowsMenu = windowMenu;

    return mainMenu;
}

static void ZivEnsureApplication(void) {
    static BOOL applicationInitialized = NO;
    if (applicationInitialized) return;
    applicationInitialized = YES;

    NSApplication *app = [NSApplication sharedApplication];
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    if (app.mainMenu == nil) {
        app.mainMenu = ZivCreateMainMenu();
    }
    [app finishLaunching];
}

static void ZivActivateApplication(void) {
    if (@available(macOS 14.0, *)) {
        [NSApp activate];
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
    }
}

// ---------------------------------------------------------------------------
// View interface and state interface
// ---------------------------------------------------------------------------

@interface ZivMacView : NSView <NSTextInputClient>
@property (nonatomic, weak) ZivMacWindowState *state;
- (void)cancelPressedPointers;
@end

@interface ZivMacWindowState : NSObject <NSWindowDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) ZivMacView *view;
@property (nonatomic, assign) void *context;
@property (nonatomic, assign) ZivMacEventFn onEvent;
@property (nonatomic, assign) uint8_t *pixels;
@property (nonatomic, assign) uint32_t pixelWidth;
@property (nonatomic, assign) uint32_t pixelHeight;
@property (nonatomic, assign) uint32_t stride;
@property (nonatomic, assign) double logicalWidth;
@property (nonatomic, assign) double logicalHeight;
@property (nonatomic, assign) double scale;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL stopRequested;
@property (nonatomic, assign) BOOL closed;
@property (nonatomic, assign) BOOL destroying;
@property (nonatomic, assign) BOOL ready;

- (BOOL)setupWithTitle:(const char *)title
                 width:(uint32_t)width
                height:(uint32_t)height
               context:(void *)context
               onEvent:(ZivMacEventFn)onEvent;
- (BOOL)syncFramebufferWithEvents:(BOOL)emitEvents;
- (void)emitEvent:(const ZivMacEvent *)event;
- (void)emitText:(NSString *)text;
- (void)emitCompositionPhase:(uint32_t)phase text:(NSString *)text;
- (void)requestStop;
- (void)runLoop;
- (void)present;
- (void)teardown;
@end

// ---------------------------------------------------------------------------
// Custom content view
// ---------------------------------------------------------------------------

@implementation ZivMacView {
    NSTrackingArea *_trackingArea;
    uint64_t _pressedMouseButtons; // bit N == NSEvent.buttonNumber
    NSPoint _lastPointerLocation;
    BOOL _hasMarkedText;
    NSString *_markedText;
    BOOL _interpretingKeyEvent;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self != nil) {
        _lastPointerLocation = NSZeroPoint;
    }
    return self;
}

- (BOOL)isFlipped {
    // Top-left logical coordinates for drawing and input conversion.
    return YES;
}

- (BOOL)isOpaque {
    return YES;
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_trackingArea != nil) {
        [self removeTrackingArea:_trackingArea];
        _trackingArea = nil;
    }
    NSTrackingAreaOptions options = NSTrackingMouseMoved
                                  | NSTrackingActiveInKeyWindow
                                  | NSTrackingInVisibleRect;
    NSTrackingArea *area = [[NSTrackingArea alloc] initWithRect:NSZeroRect
                                                        options:options
                                                          owner:self
                                                       userInfo:nil];
    if (area != nil) {
        [self addTrackingArea:area];
        _trackingArea = area;
    }
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (self.window != nil) {
        self.window.acceptsMouseMovedEvents = YES;
        [self updateTrackingAreas];
    }
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    ZivMacWindowState *state = self.state;
    if (state != nil && state.ready && !state.destroying) {
        [state syncFramebufferWithEvents:YES];
    }
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    // Sync here as well as in `windowDidResize:` so the framebuffer matches the
    // view before any delegate callback can observe it. The state deduplicates
    // repeated geometry notifications.
    ZivMacWindowState *state = self.state;
    if (state != nil && state.ready && !state.destroying) {
        [state syncFramebufferWithEvents:YES];
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    if (context == NULL) return;

    const CGRect bounds = NSRectToCGRect(self.bounds);
    CGContextSaveGState(context);

    // Leave no undefined pixels if the framebuffer is temporarily unavailable
    // (for example a zero-sized window or a failed allocation).
    CGContextSetRGBFillColor(context, 0.0, 0.0, 0.0, 1.0);
    CGContextFillRect(context, bounds);

    ZivMacWindowState *state = self.state;
    if (state != nil && !state.destroying && state.pixels != NULL && state.pixelWidth > 0 && state.pixelHeight > 0) {
        const size_t byteCount = (size_t)state.stride * (size_t)state.pixelHeight;
        // Non-owning provider: the image is created, drawn and released inside
        // this main-thread draw call, so `state.pixels` cannot be reallocated
        // while the image references it.
        CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, state.pixels, byteCount, NULL);
        if (provider != NULL) {
            CGColorSpaceRef colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            if (colorSpace != NULL) {
                // RGBA bytes in memory, alpha ignored (opaque output).
                CGBitmapInfo bitmapInfo = CGBitmapInfoMake(kCGImageAlphaNoneSkipLast,
                                                           kCGImageComponentInteger,
                                                           kCGImageByteOrder32Big,
                                                           kCGImagePixelFormatPacked);
                CGImageRef image = CGImageCreate(state.pixelWidth,
                                                 state.pixelHeight,
                                                 8,
                                                 32,
                                                 state.stride,
                                                 colorSpace,
                                                 bitmapInfo,
                                                 provider,
                                                 NULL,
                                                 false,
                                                 kCGRenderingIntentDefault);
                if (image != NULL) {
                    CGContextSetInterpolationQuality(context, kCGInterpolationNone);
                    // In a flipped view the context's y axis points down.
                    // Flip back around the view's horizontal midline so row 0
                    // of the CGImage appears at the top of the view.
                    CGContextTranslateCTM(context, bounds.origin.x, bounds.origin.y + bounds.size.height);
                    CGContextScaleCTM(context, 1.0, -1.0);
                    CGContextDrawImage(context,
                                       CGRectMake(0.0, 0.0, bounds.size.width, bounds.size.height),
                                       image);
                    CGImageRelease(image);
                }
                CGColorSpaceRelease(colorSpace);
            }
            CGDataProviderRelease(provider);
        }
    }

    CGContextRestoreGState(context);
}

// ---- Pointer input --------------------------------------------------------

- (void)emitPointerKind:(uint32_t)kind
                  point:(NSPoint)point
                 button:(uint32_t)button
              modifiers:(uint32_t)modifiers {
    ZivMacWindowState *state = self.state;
    if (state == nil || state.destroying) return;
    _lastPointerLocation = point;
    ZivMacEvent event = {0};
    event.kind = kind;
    event.modifiers = modifiers;
    event.button = button;
    event.x = (double)point.x;
    event.y = (double)point.y;
    event.scale = state.scale > 0.0 ? state.scale : 1.0;
    [state emitEvent:&event];
}

- (NSPoint)pointerPointForEvent:(NSEvent *)event {
    // The view is flipped, so this is already a top-left-origin logical point.
    return [self convertPoint:event.locationInWindow fromView:nil];
}

// The callbacks identify the button, so do not depend solely on
// `event.buttonNumber` (synthesized right-mouse events, for example, report 0).
// `buttonNumber` is used as the tracking key and maps to the C button value.
- (void)handleMouseDown:(NSEvent *)event buttonNumber:(NSInteger)buttonNumber {
    [self.window makeFirstResponder:self];
    if (buttonNumber >= 0 && buttonNumber < 64) {
        _pressedMouseButtons |= (1ULL << (NSUInteger)buttonNumber);
    }
    [self emitPointerKind:ZIV_MAC_EVENT_POINTER_DOWN
                    point:[self pointerPointForEvent:event]
                   button:ZivButtonFromEventNumber(buttonNumber)
                modifiers:ZivModifiersFromFlags(event.modifierFlags)];
}

- (void)handleMouseUp:(NSEvent *)event buttonNumber:(NSInteger)buttonNumber {
    if (buttonNumber >= 0 && buttonNumber < 64) {
        _pressedMouseButtons &= ~(1ULL << (NSUInteger)buttonNumber);
    }
    [self emitPointerKind:ZIV_MAC_EVENT_POINTER_UP
                    point:[self pointerPointForEvent:event]
                   button:ZivButtonFromEventNumber(buttonNumber)
                modifiers:ZivModifiersFromFlags(event.modifierFlags)];
}

- (void)handleMouseDrag:(NSEvent *)event buttonNumber:(NSInteger)buttonNumber {
    [self emitPointerKind:ZIV_MAC_EVENT_POINTER_MOVE
                    point:[self pointerPointForEvent:event]
                   button:ZivButtonFromEventNumber(buttonNumber)
                modifiers:ZivModifiersFromFlags(event.modifierFlags)];
}

- (void)mouseDown:(NSEvent *)event {
    [self handleMouseDown:event buttonNumber:0];
}

- (void)rightMouseDown:(NSEvent *)event {
    [self handleMouseDown:event buttonNumber:1];
}

- (void)otherMouseDown:(NSEvent *)event {
    NSInteger number = event.buttonNumber;
    if (number < 2) number = 2;
    [self handleMouseDown:event buttonNumber:number];
}

- (void)mouseUp:(NSEvent *)event {
    [self handleMouseUp:event buttonNumber:0];
}

- (void)rightMouseUp:(NSEvent *)event {
    [self handleMouseUp:event buttonNumber:1];
}

- (void)otherMouseUp:(NSEvent *)event {
    NSInteger number = event.buttonNumber;
    if (number < 2) number = 2;
    [self handleMouseUp:event buttonNumber:number];
}

- (void)mouseDragged:(NSEvent *)event {
    [self handleMouseDrag:event buttonNumber:0];
}

- (void)rightMouseDragged:(NSEvent *)event {
    [self handleMouseDrag:event buttonNumber:1];
}

- (void)otherMouseDragged:(NSEvent *)event {
    NSInteger number = event.buttonNumber;
    if (number < 2) number = 2;
    [self handleMouseDrag:event buttonNumber:number];
}

- (void)mouseMoved:(NSEvent *)event {
    // A hover move has no pressed button; the contract requires one of the four
    // button values, so report the primary button as the neutral value.
    [self emitPointerKind:ZIV_MAC_EVENT_POINTER_MOVE
                    point:[self pointerPointForEvent:event]
                   button:ZIV_MAC_BUTTON_PRIMARY
                modifiers:ZivModifiersFromFlags(event.modifierFlags)];
}

- (void)cancelPressedPointers {
    uint64_t pressed = _pressedMouseButtons;
    _pressedMouseButtons = 0;
    if (pressed == 0) return;

    ZivMacWindowState *state = self.state;
    if (state == nil || state.destroying) return;
    const NSPoint point = _lastPointerLocation;
    const uint32_t modifiers = ZivModifiersFromFlags(NSEvent.modifierFlags);
    for (NSUInteger i = 0; i < 64; i++) {
        if ((pressed & (1ULL << i)) != 0) {
            [self emitPointerKind:ZIV_MAC_EVENT_POINTER_CANCEL
                            point:point
                           button:ZivButtonFromEventNumber((NSInteger)i)
                        modifiers:modifiers];
        }
    }
}

- (void)scrollWheel:(NSEvent *)event {
    ZivMacWindowState *state = self.state;
    if (state == nil || state.destroying) return;

    const NSPoint point = [self pointerPointForEvent:event];
    _lastPointerLocation = point;

    double deltaX = (double)event.scrollingDeltaX;
    double deltaY = (double)event.scrollingDeltaY;
    if (!event.hasPreciseScrollingDeltas) {
        // Line-based wheel deltas are converted to approximate logical points.
        deltaX *= 12.0;
        deltaY *= 12.0;
    }
    if (!isfinite(deltaX)) deltaX = 0.0;
    if (!isfinite(deltaY)) deltaY = 0.0;

    ZivMacEvent zivEvent = {0};
    zivEvent.kind = ZIV_MAC_EVENT_SCROLL;
    zivEvent.modifiers = ZivModifiersFromFlags(event.modifierFlags);
    zivEvent.button = ZIV_MAC_BUTTON_PRIMARY;
    zivEvent.x = (double)point.x;
    zivEvent.y = (double)point.y;
    zivEvent.delta_x = deltaX;
    zivEvent.delta_y = deltaY;
    zivEvent.scale = state.scale > 0.0 ? state.scale : 1.0;
    [state emitEvent:&zivEvent];
}

// ---- Keyboard input and text input client ---------------------------------

- (void)keyDown:(NSEvent *)event {
    ZivMacWindowState *state = self.state;
    if (state == nil || state.destroying) return;

    const uint32_t modifiers = ZivModifiersFromFlags(event.modifierFlags);
    const uint32_t keyCode = (uint32_t)event.keyCode;

    ZivMacEvent zivEvent = {0};
    zivEvent.kind = ZIV_MAC_EVENT_KEY_DOWN;
    zivEvent.modifiers = modifiers;
    zivEvent.key_code = keyCode;
    zivEvent.repeat = event.isARepeat ? 1u : 0u;
    zivEvent.scale = state.scale > 0.0 ? state.scale : 1.0;

    // Borrow `textData` for the callback only; precise lifetime keeps the
    // bytes alive until the synchronous callback below has returned.
    NSData * __attribute__((objc_precise_lifetime)) textData = nil;
    if ((modifiers & (ZIV_MAC_MODIFIER_COMMAND | ZIV_MAC_MODIFIER_CONTROL)) == 0
        && !ZivKeyCodeIsNonText(keyCode)) {
        NSString *characters = event.characters;
        if (ZivStringIsPrintableText(characters)) {
            NSData *encoded = [characters dataUsingEncoding:NSUTF8StringEncoding];
            if (encoded != nil && encoded.length > 0) {
                textData = encoded;
                zivEvent.text = (const char *)textData.bytes;
                zivEvent.text_len = (size_t)textData.length;
            }
        }
    }

    [state emitEvent:&zivEvent];

    if (state.destroying || state.closed || state.stopRequested) return;

    // Feed the event through AppKit's text input machinery for composition and
    // IME commit. Plain typing also reaches `insertText:` during this call; it
    // is intentionally suppressed there because KEY_DOWN already carries the
    // committed characters. Command/control shortcuts are not interpreted as
    // text input.
    if ((modifiers & (ZIV_MAC_MODIFIER_COMMAND | ZIV_MAC_MODIFIER_CONTROL)) == 0) {
        _interpretingKeyEvent = YES;
        [self interpretKeyEvents:@[event]];
        _interpretingKeyEvent = NO;
    }
}

- (void)keyUp:(NSEvent *)event {
    ZivMacWindowState *state = self.state;
    if (state == nil || state.destroying) return;

    ZivMacEvent zivEvent = {0};
    zivEvent.kind = ZIV_MAC_EVENT_KEY_UP;
    zivEvent.modifiers = ZivModifiersFromFlags(event.modifierFlags);
    zivEvent.key_code = (uint32_t)event.keyCode;
    zivEvent.repeat = 0;
    zivEvent.scale = state.scale > 0.0 ? state.scale : 1.0;
    [state emitEvent:&zivEvent];
}

// NSTextInputClient

- (void)insertText:(id)string replacementRange:(NSRange)replacementRange {
    (void)replacementRange;
    ZivMacWindowState *state = self.state;
    if (state == nil || state.destroying) return;

    NSString *text = ZivStringFromTextInput(string);
    if (text == nil) text = @"";

    const BOOL wasMarked = _hasMarkedText;
    if (wasMarked) {
        _hasMarkedText = NO;
        _markedText = nil;
        // End the composition first. The committed characters follow as a TEXT
        // event, so consumers never see the same text twice in one payload.
        [state emitCompositionPhase:ZIV_MAC_COMPOSITION_COMMIT text:@""];
    }

    if (text.length == 0) return;

    if (wasMarked || !_interpretingKeyEvent) {
        // IME commits, dictation, paste and other non-key commits deliver their
        // committed text as a TEXT event. Plain key-down typing is already
        // delivered on the KEY_DOWN event and is not duplicated here.
        [state emitText:text];
    }
}

- (void)setMarkedText:(id)string
        selectedRange:(NSRange)selectedRange
     replacementRange:(NSRange)replacementRange {
    (void)selectedRange;
    (void)replacementRange;
    ZivMacWindowState *state = self.state;
    if (state == nil || state.destroying) return;

    NSString *text = ZivStringFromTextInput(string);
    if (text == nil || text.length == 0) {
        if (_hasMarkedText) {
            _hasMarkedText = NO;
            _markedText = nil;
            [state emitCompositionPhase:ZIV_MAC_COMPOSITION_CANCEL text:@""];
        }
        return;
    }

    _markedText = [text copy];
    const BOOL wasMarked = _hasMarkedText;
    _hasMarkedText = YES;
    [state emitCompositionPhase:(wasMarked ? ZIV_MAC_COMPOSITION_UPDATE : ZIV_MAC_COMPOSITION_START)
                           text:_markedText];
}

- (void)unmarkText {
    ZivMacWindowState *state = self.state;
    if (!_hasMarkedText || state == nil || state.destroying) return;
    _hasMarkedText = NO;
    _markedText = nil;
    [state emitCompositionPhase:ZIV_MAC_COMPOSITION_CANCEL text:@""];
}

- (BOOL)hasMarkedText {
    return _hasMarkedText;
}

- (NSRange)markedRange {
    if (!_hasMarkedText || _markedText == nil) return NSMakeRange(NSNotFound, 0);
    return NSMakeRange(0, _markedText.length);
}

- (NSRange)selectedRange {
    // The host owns the document text; the shim has no editable text storage of
    // its own. Report a zero-length selection at the start.
    return NSMakeRange(0, 0);
}

- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)range
                                                 actualRange:(NSRangePointer)actualRange {
    (void)range;
    if (actualRange != NULL) *actualRange = NSMakeRange(NSNotFound, 0);
    return nil;
}

- (NSArray<NSAttributedStringKey> *)validAttributesForMarkedText {
    return @[];
}

- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRangePointer)actualRange {
    if (actualRange != NULL) *actualRange = range;
    // Place the IME candidate window near the top-left of the content view in
    // screen coordinates.
    NSRect viewRect = NSMakeRect(0.0, 0.0, 1.0, 18.0);
    NSRect windowRect = [self convertRect:viewRect toView:nil];
    NSWindow *window = self.window;
    if (window == nil) return NSZeroRect;
    return [window convertRectToScreen:windowRect];
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point {
    (void)point;
    return 0;
}

- (void)doCommandBySelector:(SEL)selector {
    // The virtual key is already delivered as KEY_DOWN. Swallow command
    // selectors so AppKit does not beep for unhandled editing commands.
    (void)selector;
}

@end

// ---------------------------------------------------------------------------
// Window state / delegate
// ---------------------------------------------------------------------------

@implementation ZivMacWindowState

- (instancetype)init {
    self = [super init];
    if (self != nil) {
        _scale = 1.0;
    }
    return self;
}

- (void)dealloc {
    free(_pixels);
    _pixels = NULL;
}

- (BOOL)setupWithTitle:(const char *)title
                 width:(uint32_t)width
                height:(uint32_t)height
               context:(void *)context
               onEvent:(ZivMacEventFn)onEvent {
    self.context = context;
    self.onEvent = onEvent;

    NSWindowStyleMask style = NSWindowStyleMaskTitled
                            | NSWindowStyleMaskClosable
                            | NSWindowStyleMaskMiniaturizable
                            | NSWindowStyleMaskResizable;
    NSRect contentRect = NSMakeRect(0.0, 0.0, (CGFloat)width, (CGFloat)height);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:contentRect
                                                   styleMask:style
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    if (window == nil) {
        ZivSetError("failed to create NSWindow");
        return NO;
    }
    // The shim owns the window through its strong property; closing must not
    // balance that reference with an extra release.
    window.releasedWhenClosed = NO;
    window.title = ZivStringFromUTF8(title);
    window.acceptsMouseMovedEvents = YES;

    ZivMacView *view = [[ZivMacView alloc] initWithFrame:NSMakeRect(0.0, 0.0, (CGFloat)width, (CGFloat)height)];
    if (view == nil) {
        [window close];
        ZivSetError("failed to create NSView");
        return NO;
    }
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    view.state = self;
    self.window = window;
    self.view = view;
    window.contentView = view;
    window.initialFirstResponder = view;

    [window center];

    // Order the window front before the initial allocation so AppKit has
    // attached it to its screen and `backingScaleFactor`/`convertRectToBacking:`
    // report final values. The delegate is not installed yet, so no callback
    // can run before `create` returns the handle.
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:view];

    if (![self syncFramebufferWithEvents:NO]) {
        [self teardown];
        return NO;
    }

    // A requested positive window must produce a drawable framebuffer during
    // create so the host can render before entering `run`.
    if (width > 0 && height > 0 && (self.pixelWidth == 0 || self.pixelHeight == 0)) {
        ZivSetError("window created without a drawable framebuffer");
        [self teardown];
        return NO;
    }

    [self syncFramebufferWithEvents:NO]; // final scale after ordering front
    if (width > 0 && height > 0 && (self.pixelWidth == 0 || self.pixelHeight == 0)) {
        ZivSetError("window created without a drawable framebuffer");
        [self teardown];
        return NO;
    }

    window.delegate = self;
    self.ready = YES;
    ZivActivateApplication();
    return YES;
}

- (void)emitEvent:(const ZivMacEvent *)event {
    if (event == NULL || self.destroying || self.onEvent == NULL) return;
    self.onEvent(self.context, event);
}

- (void)emitText:(NSString *)text {
    if (text == nil || text.length == 0) return;
    NSData * __attribute__((objc_precise_lifetime)) data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (data == nil || data.length == 0) return;

    ZivMacEvent event = {0};
    event.kind = ZIV_MAC_EVENT_TEXT;
    event.text = (const char *)data.bytes;
    event.text_len = (size_t)data.length;
    event.scale = self.scale > 0.0 ? self.scale : 1.0;
    [self emitEvent:&event];
}

- (void)emitCompositionPhase:(uint32_t)phase text:(NSString *)text {
    NSData * __attribute__((objc_precise_lifetime)) data =
        (text.length > 0) ? [text dataUsingEncoding:NSUTF8StringEncoding] : nil;

    ZivMacEvent event = {0};
    event.kind = ZIV_MAC_EVENT_COMPOSITION;
    event.phase = phase;
    if (data != nil && data.length > 0) {
        event.text = (const char *)data.bytes;
        event.text_len = (size_t)data.length;
    }
    event.scale = self.scale > 0.0 ? self.scale : 1.0;
    [self emitEvent:&event];
}

- (BOOL)syncFramebufferWithEvents:(BOOL)emitEvents {
    if (self.destroying) return NO;
    NSWindow *window = self.window;
    ZivMacView *view = self.view;
    if (window == nil || view == nil) return NO;

    const NSSize logicalSize = view.bounds.size;
    double newLogicalWidth = (double)logicalSize.width;
    double newLogicalHeight = (double)logicalSize.height;
    if (!isfinite(newLogicalWidth) || newLogicalWidth < 0.0) newLogicalWidth = 0.0;
    if (!isfinite(newLogicalHeight) || newLogicalHeight < 0.0) newLogicalHeight = 0.0;

    double newScale = (double)window.backingScaleFactor;
    if (!isfinite(newScale) || newScale <= 0.0) newScale = 1.0;

    const NSRect backingRect = [view convertRectToBacking:view.bounds];
    double backingWidth = (double)backingRect.size.width;
    double backingHeight = (double)backingRect.size.height;
    if (!isfinite(backingWidth) || backingWidth < 0.0) backingWidth = 0.0;
    if (!isfinite(backingHeight) || backingHeight < 0.0) backingHeight = 0.0;

    uint32_t newPixelWidth = 0;
    uint32_t newPixelHeight = 0;
    BOOL dimensionsInvalid = NO;
    if (backingWidth >= 0.5 && backingHeight >= 0.5) {
        const double roundedWidth = floor(backingWidth + 0.5);
        const double roundedHeight = floor(backingHeight + 0.5);
        // Stride is `pixelWidth * 4` in a uint32_t and the total size must fit
        // a size_t; reject absurd sizes rather than overflowing.
        if (roundedWidth > (double)(UINT32_MAX / 4u) || roundedHeight > (double)UINT32_MAX) {
            dimensionsInvalid = YES;
        } else {
            newPixelWidth = (uint32_t)roundedWidth;
            newPixelHeight = (uint32_t)roundedHeight;
        }
    }

    BOOL allocationFailed = NO;
    if (dimensionsInvalid) {
        allocationFailed = YES;
        ZivSetError("framebuffer dimensions overflow (%g x %g backing points)", backingWidth, backingHeight);
        free(self.pixels);
        self.pixels = NULL;
        self.pixelWidth = 0;
        self.pixelHeight = 0;
        self.stride = 0;
    } else if (newPixelWidth == 0 || newPixelHeight == 0) {
        // Zero or sub-pixel-sized views have no drawable; `frame` returns NULL.
        if (self.pixels != NULL) {
            free(self.pixels);
            self.pixels = NULL;
        }
        self.pixelWidth = 0;
        self.pixelHeight = 0;
        self.stride = 0;
    } else if (newPixelWidth != self.pixelWidth || newPixelHeight != self.pixelHeight || self.pixels == NULL) {
        const uint32_t newStride = newPixelWidth * 4u;
        const size_t newSize = (size_t)newStride * (size_t)newPixelHeight;
        const size_t oldSize = (size_t)self.stride * (size_t)self.pixelHeight;
        BOOL sizeOK = YES;
        if (newStride != 0 && (size_t)newPixelHeight > SIZE_MAX / (size_t)newStride) {
            sizeOK = NO;
        }
        if (!sizeOK) {
            allocationFailed = YES;
            ZivSetError("framebuffer allocation overflow (%u x %u)", newPixelWidth, newPixelHeight);
            free(self.pixels);
            self.pixels = NULL;
            self.pixelWidth = 0;
            self.pixelHeight = 0;
            self.stride = 0;
        } else {
            uint8_t *newPixels = (uint8_t *)realloc(self.pixels, newSize);
            if (newPixels == NULL) {
                allocationFailed = YES;
                ZivSetError("failed to allocate %zu-byte framebuffer for %ux%u pixels",
                            newSize, newPixelWidth, newPixelHeight);
                free(self.pixels);
                self.pixels = NULL;
                self.pixelWidth = 0;
                self.pixelHeight = 0;
                self.stride = 0;
            } else {
                if (newSize > oldSize) {
                    memset(newPixels + oldSize, 0, newSize - oldSize);
                }
                self.pixels = newPixels;
                self.pixelWidth = newPixelWidth;
                self.pixelHeight = newPixelHeight;
                self.stride = newStride;
            }
        }
    }

    const BOOL sizeChanged = fabs(newLogicalWidth - self.logicalWidth) > 1e-6
                          || fabs(newLogicalHeight - self.logicalHeight) > 1e-6;
    const BOOL scaleChanged = fabs(newScale - self.scale) > 1e-6;

    self.logicalWidth = newLogicalWidth;
    self.logicalHeight = newLogicalHeight;
    self.scale = newScale;

    if (emitEvents && (sizeChanged || scaleChanged)) {
        if (sizeChanged) {
            ZivMacEvent event = {0};
            event.kind = ZIV_MAC_EVENT_RESIZE;
            event.width = newLogicalWidth;
            event.height = newLogicalHeight;
            event.pixel_width = self.pixelWidth;
            event.pixel_height = self.pixelHeight;
            event.scale = newScale;
            [self emitEvent:&event];
        }
        if (scaleChanged && !self.destroying) {
            ZivMacEvent event = {0};
            event.kind = ZIV_MAC_EVENT_SCALE;
            event.width = newLogicalWidth;
            event.height = newLogicalHeight;
            event.pixel_width = self.pixelWidth;
            event.pixel_height = self.pixelHeight;
            event.scale = newScale;
            [self emitEvent:&event];
        }
    }

    if (!allocationFailed) {
        // Do not leave a stale resize allocation error behind after a later
        // successful allocation. Create failures set their own message.
        g_last_error[0] = '\0';
    }
    return !allocationFailed;
}

- (void)requestStop {
    if (self.destroying) return;
    self.stopRequested = YES;
    if (self.running) {
        [NSApp stop:nil];
        ZivPostWakeEvent();
    }
}

- (void)runLoop {
    if (self.destroying || self.closed || self.stopRequested) return;
    if (![NSThread isMainThread]) return;

    self.running = YES;
    [NSApp run];
    self.running = NO;
}

- (void)present {
    if (self.destroying) return;
    if (![NSThread isMainThread]) return;
    if (self.pixels == NULL || self.pixelWidth == 0 || self.pixelHeight == 0) return;
    ZivMacView *view = self.view;
    if (view == nil) return;
    view.needsDisplay = YES;
}

- (void)teardown {
    if (self.destroying) return;
    self.destroying = YES;
    const BOOL wasRunning = self.running;
    self.stopRequested = YES;

    NSWindow *window = self.window;
    ZivMacView *view = self.view;
    if (view != nil) {
        [view cancelPressedPointers];
        view.state = nil;
    }
    if (window != nil) {
        window.delegate = nil;
    }
    self.window = nil;
    self.view = nil;
    if (window != nil) {
        [window close];
    }
    if (wasRunning) {
        [NSApp stop:nil];
        ZivPostWakeEvent();
    }

    free(self.pixels);
    self.pixels = NULL;
    self.pixelWidth = 0;
    self.pixelHeight = 0;
    self.stride = 0;
    self.logicalWidth = 0.0;
    self.logicalHeight = 0.0;
    self.scale = 1.0;
}

// ---- NSWindowDelegate ------------------------------------------------------

- (void)windowDidResize:(NSNotification *)notification {
    (void)notification;
    if (!self.destroying) {
        [self syncFramebufferWithEvents:YES];
    }
}

- (void)windowDidEndLiveResize:(NSNotification *)notification {
    (void)notification;
    if (!self.destroying) {
        [self syncFramebufferWithEvents:YES];
    }
}

- (void)windowDidChangeBackingProperties:(NSNotification *)notification {
    (void)notification;
    if (!self.destroying) {
        [self syncFramebufferWithEvents:YES];
    }
}

- (void)windowDidChangeScreen:(NSNotification *)notification {
    (void)notification;
    if (!self.destroying) {
        [self syncFramebufferWithEvents:YES];
    }
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    if (!self.destroying) {
        [self.view cancelPressedPointers];
    }
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    if (self.destroying || self.closed) return;
    self.closed = YES;

    if (self.view != nil) {
        [self.view cancelPressedPointers];
    }

    ZivMacEvent event = {0};
    event.kind = ZIV_MAC_EVENT_CLOSE;
    event.scale = self.scale > 0.0 ? self.scale : 1.0;
    [self emitEvent:&event];

    self.stopRequested = YES;
    if (self.running) {
        [NSApp stop:nil];
        ZivPostWakeEvent();
    }
}

@end

// ---------------------------------------------------------------------------
// Frozen C API
// ---------------------------------------------------------------------------

struct ZivMacWindow {
    // +1 ownership transfer from `ZivMacWindowState`; released in `destroy`.
    void *state;
};

ZivMacWindow *ziv_mac_window_create(
    const char *title,
    uint32_t width_points,
    uint32_t height_points,
    void *context,
    ZivMacEventFn on_event) {
    g_last_error[0] = '\0';

    if (![NSThread isMainThread]) {
        ZivSetError("ziv_mac_window_create must be called on the main thread");
        return NULL;
    }

    @autoreleasepool {
        ZivEnsureApplication();

        ZivMacWindowState *state = [[ZivMacWindowState alloc] init];
        if (state == nil) {
            ZivSetError("failed to allocate window state");
            return NULL;
        }
        if (![state setupWithTitle:title
                             width:width_points
                            height:height_points
                           context:context
                           onEvent:on_event]) {
            return NULL;
        }

        ZivMacWindow *handle = (ZivMacWindow *)calloc(1, sizeof(ZivMacWindow));
        if (handle == NULL) {
            [state teardown];
            ZivSetError("failed to allocate window handle");
            return NULL;
        }
        handle->state = (__bridge_retained void *)state;
        return handle;
    }
}

void ziv_mac_window_destroy(ZivMacWindow *window) {
    if (window == NULL) return;
    if (![NSThread isMainThread]) return;

    ZivMacWindowState *state = (__bridge_transfer ZivMacWindowState *)window->state;
    window->state = NULL;
    if (state != nil) {
        [state teardown];
        state = nil; // ARC releases the transferred reference here
    }
    free(window);
}

void ziv_mac_window_run(ZivMacWindow *window) {
    if (window == NULL || window->state == NULL) return;
    ZivMacWindowState *state = (__bridge ZivMacWindowState *)window->state;
    [state runLoop];
}

void ziv_mac_window_stop(ZivMacWindow *window) {
    if (window == NULL || window->state == NULL) return;
    ZivMacWindowState *state = (__bridge ZivMacWindowState *)window->state;
    [state requestStop];
}

uint8_t *ziv_mac_window_frame(
    ZivMacWindow *window,
    uint32_t *out_pixel_width,
    uint32_t *out_pixel_height,
    uint32_t *out_stride,
    float *out_scale) {
    if (out_pixel_width != NULL) *out_pixel_width = 0;
    if (out_pixel_height != NULL) *out_pixel_height = 0;
    if (out_stride != NULL) *out_stride = 0;
    if (out_scale != NULL) *out_scale = 0.0f;

    if (window == NULL || window->state == NULL) return NULL;
    ZivMacWindowState *state = (__bridge ZivMacWindowState *)window->state;
    if (state.destroying) return NULL;

    if (out_scale != NULL) {
        *out_scale = (state.scale > 0.0 && isfinite(state.scale)) ? (float)state.scale : 1.0f;
    }
    if (state.pixels == NULL || state.pixelWidth == 0 || state.pixelHeight == 0) {
        return NULL;
    }

    if (out_pixel_width != NULL) *out_pixel_width = state.pixelWidth;
    if (out_pixel_height != NULL) *out_pixel_height = state.pixelHeight;
    if (out_stride != NULL) *out_stride = state.stride;
    return state.pixels;
}

void ziv_mac_window_present(ZivMacWindow *window) {
    if (window == NULL || window->state == NULL) return;
    ZivMacWindowState *state = (__bridge ZivMacWindowState *)window->state;
    [state present];
}

void ziv_mac_window_set_title(ZivMacWindow *window, const char *title) {
    if (window == NULL || window->state == NULL) return;
    if (![NSThread isMainThread]) return;
    ZivMacWindowState *state = (__bridge ZivMacWindowState *)window->state;
    if (state.destroying) return;
    NSWindow *nsWindow = state.window;
    if (nsWindow == nil) return;
    nsWindow.title = ZivStringFromUTF8(title);
}

const char *ziv_mac_window_last_error(void) {
    return g_last_error;
}

size_t ziv_mac_clipboard_read(char *buffer, size_t capacity) {
    if (![NSThread isMainThread]) return 0;
    if (buffer == NULL || capacity == 0) return 0;
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    NSString *string = [pasteboard stringForType:NSPasteboardTypeString];
    if (string == nil) return 0;
    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding];
    if (data == nil || data.length == 0) return 0;
    size_t length = data.length;
    if (length > capacity) length = capacity;
    if (length > 0) memcpy(buffer, data.bytes, length);
    return length;
}

void ziv_mac_clipboard_write(const char *text, size_t length) {
    if (![NSThread isMainThread]) return;
    NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
    [pasteboard clearContents];
    if (text == NULL || length == 0) return;
    NSData *data = [NSData dataWithBytes:text length:length];
    NSString *string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (string != nil) {
        [pasteboard setString:string forType:NSPasteboardTypeString];
    }
}
