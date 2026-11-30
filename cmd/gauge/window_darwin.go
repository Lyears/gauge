//go:build darwin && cgo && !purego

package main

/*
#cgo CFLAGS: -mmacosx-version-min=10.13 -x objective-c
#cgo LDFLAGS: -framework Cocoa -framework WebKit

#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static WKWebView *gaugeFindWebViewInView(NSView *view) {
	if (!view) {
		return nil;
	}
	if ([view isKindOfClass:[WKWebView class]]) {
		return (WKWebView *)view;
	}
	for (NSView *sub in [view subviews]) {
		WKWebView *found = gaugeFindWebViewInView(sub);
		if (found) {
			return found;
		}
	}
	return nil;
}

static WKWebView *gaugeFindWebView(NSWindow *window) {
	if (!window) {
		return nil;
	}
	SEL webViewSel = NSSelectorFromString(@"webView");
	if ([window respondsToSelector:webViewSel]) {
		id candidate = ((id (*)(id, SEL))objc_msgSend)(window, webViewSel);
		if ([candidate isKindOfClass:[WKWebView class]]) {
			return (WKWebView *)candidate;
		}
	}
	return gaugeFindWebViewInView([window contentView]);
}

// Disables WebKit's default 60fps cap on ProMotion displays so scrolling and
// popover animations run at native 120Hz. Missing SPI degrades cleanly to a no-op.
static int gaugeDisable60FPSCapOnPreferences(WKPreferences *prefs) {
	if (!prefs) {
		return 0;
	}
	NSString *targetKey = @"PreferPageRenderingUpdatesNear60FPSEnabled";
	SEL keySel = NSSelectorFromString(@"key");

	struct {
		NSString *listSelName;
		NSString *setSelName;
	} variants[2] = {
		{ @"_features", @"_setEnabled:forFeature:" },
		{ @"_experimentalFeatures", @"_setEnabled:forExperimentalFeature:" },
	};

	Class prefsClass = [WKPreferences class];
	for (int i = 0; i < 2; i++) {
		SEL listSel = NSSelectorFromString(variants[i].listSelName);
		SEL setSel = NSSelectorFromString(variants[i].setSelName);
		if (![prefsClass respondsToSelector:listSel] || ![prefs respondsToSelector:setSel]) {
			continue;
		}
		NSArray *features = ((id (*)(id, SEL))objc_msgSend)(prefsClass, listSel);
		if (![features isKindOfClass:[NSArray class]]) {
			continue;
		}
		for (id feature in features) {
			if (![feature respondsToSelector:keySel]) {
				continue;
			}
			id key = ((id (*)(id, SEL))objc_msgSend)(feature, keySel);
			if ([key isKindOfClass:[NSString class]] && [(NSString *)key isEqualToString:targetKey]) {
				((void (*)(id, SEL, BOOL, id))objc_msgSend)(prefs, setSel, NO, feature);
				return 1;
			}
		}
	}
	return 0;
}

static int gaugeDisableWebViewOverscroll(WKWebView *webView) {
	if (!webView) {
		return 0;
	}
	webView.allowsBackForwardNavigationGestures = NO;
	webView.allowsMagnification = NO;

	int applied = 0;
	NSString *selectors[3] = {
		@"_setRubberBandingEnabled:",
		@"_setAlwaysBounceVertical:",
		@"_setAlwaysBounceHorizontal:",
	};
	for (int i = 0; i < 3; i++) {
		SEL sel = NSSelectorFromString(selectors[i]);
		if ([webView respondsToSelector:sel]) {
			((void (*)(id, SEL, BOOL))objc_msgSend)(webView, sel, NO);
			applied++;
		}
	}
	return applied;
}

static NSWindowCollectionBehavior gaugePopoverCollectionBehavior(void) {
	return NSWindowCollectionBehaviorCanJoinAllSpaces |
		NSWindowCollectionBehaviorFullScreenAuxiliary |
		NSWindowCollectionBehaviorStationary |
		NSWindowCollectionBehaviorIgnoresCycle;
}

// Enforces fullscreen-space overlay behavior and disables DocumentWindow
// zoom/fade animation so the menubar popover snaps cleanly.
static int gaugeEnforcePopoverWindowProperties(NSWindow *window, BOOL invalidateShadow) {
	if (!window) {
		return 0;
	}
	NSWindowCollectionBehavior desired = gaugePopoverCollectionBehavior();
	BOOL changed = NO;
	if ([window collectionBehavior] != desired) {
		[window setCollectionBehavior:desired];
		changed = YES;
	}
	if ([window animationBehavior] != NSWindowAnimationBehaviorNone) {
		[window setAnimationBehavior:NSWindowAnimationBehaviorNone];
		changed = YES;
	}
	if (invalidateShadow || changed) {
		[window invalidateShadow];
	}
	return 1;
}

static int gaugeEnsurePopoverWindowProperties(void *nsWindowPtr) {
	if (!nsWindowPtr || ![NSThread isMainThread]) {
		return 0;
	}
	@autoreleasepool {
		NSWindow *window = (__bridge NSWindow *)nsWindowPtr;
		return gaugeEnforcePopoverWindowProperties(window, NO);
	}
}

static int gaugeConfigurePopoverWebView(void *nsWindowPtr, int *refreshUnlockedOut, int *overscrollAppliedOut) {
	if (refreshUnlockedOut) *refreshUnlockedOut = 0;
	if (overscrollAppliedOut) *overscrollAppliedOut = 0;
	if (!nsWindowPtr || ![NSThread isMainThread]) {
		return 0;
	}
	@autoreleasepool {
		NSWindow *window = (__bridge NSWindow *)nsWindowPtr;
		gaugeEnforcePopoverWindowProperties(window, YES);
		WKWebView *webView = gaugeFindWebView(window);
		if (!webView) {
			return 0;
		}
		int unlocked = gaugeDisable60FPSCapOnPreferences(webView.configuration.preferences);
		int overscroll = gaugeDisableWebViewOverscroll(webView);
		if (refreshUnlockedOut) *refreshUnlockedOut = unlocked;
		if (overscrollAppliedOut) *overscrollAppliedOut = overscroll;
		return 1;
	}
}

static void gaugeActivateApp(void) {
	if ([NSApp respondsToSelector:@selector(activate)]) {
		[NSApp activate];
	} else {
		[NSApp activateIgnoringOtherApps:YES];
	}
}

static BOOL gaugeShouldSkipActivation(BOOL isVisible, BOOL appActive, BOOL winKey) {
	return !isVisible || (appActive && winKey);
}

// Activates the accessory app using macOS 14+ Cooperative Activation (with legacy fallback)
// and orders the popover front cleanly.
static int gaugeActivatePopover(void *nsWindowPtr) {
	if (!nsWindowPtr || ![NSThread isMainThread]) {
		return 0;
	}
	@autoreleasepool {
		NSWindow *window = (__bridge NSWindow *)nsWindowPtr;
		gaugeEnforcePopoverWindowProperties(window, NO);
		if ([window isVisible] && [NSApp isActive] && [window isKeyWindow]) {
			return 0;
		}
		gaugeActivateApp();
		[window makeKeyAndOrderFront:nil];
		return 1;
	}
}

static int gaugeActivatePopoverIfVisible(void *nsWindowPtr) {
	if (!nsWindowPtr || ![NSThread isMainThread]) {
		return 0;
	}
	@autoreleasepool {
		NSWindow *window = (__bridge NSWindow *)nsWindowPtr;
		if (gaugeShouldSkipActivation([window isVisible], [NSApp isActive], [window isKeyWindow])) {
			return 0;
		}
		gaugeActivateApp();
		[window makeKeyAndOrderFront:nil];
		return 1;
	}
}

static int gaugeReadBoolSelector(id obj, NSString *selName) {
	if (!obj) {
		return -1;
	}
	SEL sel = NSSelectorFromString(selName);
	if (![obj respondsToSelector:sel]) {
		return -1;
	}
	return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel) ? 1 : 0;
}

static int gaugeRead60FPSCapOnPreferences(WKPreferences *prefs) {
	if (!prefs) {
		return -1;
	}
	NSString *targetKey = @"PreferPageRenderingUpdatesNear60FPSEnabled";
	SEL keySel = NSSelectorFromString(@"key");
	struct {
		NSString *listSelName;
		NSString *isSelName;
	} variants[2] = {
		{ @"_features", @"_isEnabledForFeature:" },
		{ @"_experimentalFeatures", @"_isEnabledForExperimentalFeature:" },
	};
	Class prefsClass = [WKPreferences class];
	for (int i = 0; i < 2; i++) {
		SEL listSel = NSSelectorFromString(variants[i].listSelName);
		SEL isSel = NSSelectorFromString(variants[i].isSelName);
		if (![prefsClass respondsToSelector:listSel] || ![prefs respondsToSelector:isSel]) {
			continue;
		}
		NSArray *features = ((id (*)(id, SEL))objc_msgSend)(prefsClass, listSel);
		if (![features isKindOfClass:[NSArray class]]) {
			continue;
		}
		for (id feature in features) {
			if (![feature respondsToSelector:keySel]) {
				continue;
			}
			id key = ((id (*)(id, SEL))objc_msgSend)(feature, keySel);
			if ([key isKindOfClass:[NSString class]] && [(NSString *)key isEqualToString:targetKey]) {
				return ((BOOL (*)(id, SEL, id))objc_msgSend)(prefs, isSel, feature) ? 1 : 0;
			}
		}
	}
	return -1;
}

static void gaugeProbe60FPSCapToggle(int *beforeOut, int *afterOut, int *okOut) {
	@autoreleasepool {
		WKPreferences *prefs = [[WKPreferences alloc] init];
		*beforeOut = gaugeRead60FPSCapOnPreferences(prefs);
		*okOut = gaugeDisable60FPSCapOnPreferences(prefs);
		*afterOut = gaugeRead60FPSCapOnPreferences(prefs);
		[prefs release];
	}
}

static void gaugeProbeWebViewOverscrollDisable(
	int *rbBefore, int *rbAfter,
	int *bvBefore, int *bvAfter,
	int *bhBefore, int *bhAfter,
	int *appliedOut
) {
	@autoreleasepool {
		WKWebView *webView = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 320, 240)];
		*rbBefore = gaugeReadBoolSelector(webView, @"_rubberBandingEnabled");
		*bvBefore = gaugeReadBoolSelector(webView, @"_alwaysBounceVertical");
		*bhBefore = gaugeReadBoolSelector(webView, @"_alwaysBounceHorizontal");
		*appliedOut = gaugeDisableWebViewOverscroll(webView);
		*rbAfter = gaugeReadBoolSelector(webView, @"_rubberBandingEnabled");
		*bvAfter = gaugeReadBoolSelector(webView, @"_alwaysBounceVertical");
		*bhAfter = gaugeReadBoolSelector(webView, @"_alwaysBounceHorizontal");
		[webView release];
	}
}

static void gaugeProbeActivationSelectors(int *appRespondsOut, int *winRespondsOut) {
	BOOL hasActivate = [[NSApplication class] instancesRespondToSelector:@selector(activate)] ||
		[[NSApplication class] instancesRespondToSelector:@selector(activateIgnoringOtherApps:)];
	*appRespondsOut = hasActivate ? 1 : 0;
	*winRespondsOut = [[NSWindow class] instancesRespondToSelector:@selector(makeKeyAndOrderFront:)] ? 1 : 0;
}

static void gaugeProbePopoverWindowProperties(
	int *animNoneOut,
	int *hasAllSpacesOut,
	int *hasFullScreenAuxOut,
	int *hasStationaryOut,
	int *hasIgnoresCycleOut,
	int *hiddenActivateOut
) {
	@autoreleasepool {
		NSWindow *w = [[NSWindow alloc]
			initWithContentRect:NSMakeRect(0, 0, 372, 480)
			styleMask:NSWindowStyleMaskBorderless
			backing:NSBackingStoreBuffered
			defer:NO];
		// Start with Wails' default FullScreenPrimary to verify replacement.
		[w setCollectionBehavior:NSWindowCollectionBehaviorFullScreenPrimary];
		[w setAnimationBehavior:NSWindowAnimationBehaviorDocumentWindow];
		gaugeEnforcePopoverWindowProperties(w, YES);

		NSWindowCollectionBehavior cb = [w collectionBehavior];
		*animNoneOut = ([w animationBehavior] == NSWindowAnimationBehaviorNone) ? 1 : 0;
		*hasAllSpacesOut = ((cb & NSWindowCollectionBehaviorCanJoinAllSpaces) != 0) ? 1 : 0;
		*hasFullScreenAuxOut = ((cb & NSWindowCollectionBehaviorFullScreenAuxiliary) != 0 &&
			(cb & NSWindowCollectionBehaviorFullScreenPrimary) == 0) ? 1 : 0;
		*hasStationaryOut = ((cb & NSWindowCollectionBehaviorStationary) != 0) ? 1 : 0;
		*hasIgnoresCycleOut = ((cb & NSWindowCollectionBehaviorIgnoresCycle) != 0) ? 1 : 0;
		*hiddenActivateOut = gaugeActivatePopoverIfVisible((__bridge void *)w);
		[w release];
	}
}

static int gaugeProbeShouldSkipActivation(int isVisible, int appActive, int winKey) {
	return gaugeShouldSkipActivation(isVisible != 0, appActive != 0, winKey != 0) ? 1 : 0;
}
*/
import "C"

import (
	"sync/atomic"
	"time"
	"unsafe"

	"github.com/wailsapp/wails/v3/pkg/application"
	"github.com/wailsapp/wails/v3/pkg/events"
)

func configureNativePopoverWebView(nativeWindow unsafe.Pointer) (found, refreshUnlocked bool, overscrollApplied int) {
	if nativeWindow == nil {
		return false, false, 0
	}
	var unlocked, overscroll C.int
	ok := C.gaugeConfigurePopoverWebView(nativeWindow, &unlocked, &overscroll)
	return ok != 0, unlocked != 0, int(overscroll)
}

func ensureNativePopoverWindowProperties(nativeWindow unsafe.Pointer) bool {
	if nativeWindow == nil {
		return false
	}
	return C.gaugeEnsurePopoverWindowProperties(nativeWindow) != 0
}

func activateNativePopover(nativeWindow unsafe.Pointer) bool {
	if nativeWindow == nil {
		return false
	}
	return C.gaugeActivatePopover(nativeWindow) != 0
}

func activateNativePopoverIfVisible(nativeWindow unsafe.Pointer) bool {
	if nativeWindow == nil {
		return false
	}
	return C.gaugeActivatePopoverIfVisible(nativeWindow) != 0
}

func probeHighRefreshRateToggle() (before, after int, ok bool) {
	var b, a, o C.int
	C.gaugeProbe60FPSCapToggle(&b, &a, &o)
	return int(b), int(a), o != 0
}

type overscrollProbeResult struct {
	rubberBandBefore, rubberBandAfter int
	bounceVBefore, bounceVAfter       int
	bounceHBefore, bounceHAfter       int
	applied                           int
}

func probeWebViewOverscrollDisable() overscrollProbeResult {
	var rbB, rbA, bvB, bvA, bhB, bhA, applied C.int
	C.gaugeProbeWebViewOverscrollDisable(&rbB, &rbA, &bvB, &bvA, &bhB, &bhA, &applied)
	return overscrollProbeResult{
		rubberBandBefore: int(rbB),
		rubberBandAfter:  int(rbA),
		bounceVBefore:    int(bvB),
		bounceVAfter:     int(bvA),
		bounceHBefore:    int(bhB),
		bounceHAfter:     int(bhA),
		applied:          int(applied),
	}
}

func probeActivationSelectors() (appResponds, winResponds bool) {
	var appOK, winOK C.int
	C.gaugeProbeActivationSelectors(&appOK, &winOK)
	return appOK != 0, winOK != 0
}

type popoverWindowProbeResult struct {
	animNone       bool
	hasAllSpaces   bool
	hasFullScreen  bool
	hasStationary  bool
	hasIgnoreCycle bool
	hiddenActivate bool
}

func probePopoverWindowProperties() popoverWindowProbeResult {
	var animNone, allSpaces, fullScreen, stationary, ignoreCycle, hiddenAct C.int
	C.gaugeProbePopoverWindowProperties(&animNone, &allSpaces, &fullScreen, &stationary, &ignoreCycle, &hiddenAct)
	return popoverWindowProbeResult{
		animNone:       animNone != 0,
		hasAllSpaces:   allSpaces != 0,
		hasFullScreen:  fullScreen != 0,
		hasStationary:  stationary != 0,
		hasIgnoreCycle: ignoreCycle != 0,
		hiddenActivate: hiddenAct != 0,
	}
}

func probeShouldSkipActivation(isVisible, appActive, winKey bool) bool {
	b2i := func(v bool) C.int {
		if v {
			return 1
		}
		return 0
	}
	return C.gaugeProbeShouldSkipActivation(b2i(isVisible), b2i(appActive), b2i(winKey)) != 0
}

func attachPopoverWebViewConfig(app *application.App, popover *application.WebviewWindow) func() {
	var done atomic.Bool
	applyNow := func() {
		if popover == nil {
			return
		}
		nw := popover.NativeWindow()
		if nw == nil {
			return
		}
		if done.Load() {
			ensureNativePopoverWindowProperties(nw)
			return
		}
		found, _, _ := configureNativePopoverWebView(nw)
		if found {
			done.Store(true)
		}
	}
	tryConfigure := func() {
		application.InvokeAsync(applyNow)
	}
	app.Event.OnApplicationEvent(events.Common.ApplicationStarted, func(*application.ApplicationEvent) {
		tryConfigure()
	})
	popover.OnWindowEvent(events.Common.WindowShow, func(*application.WindowEvent) {
		tryConfigure()
	})
	return applyNow
}

var popoverPresentGen atomic.Uint64

func presentPopover(tray *application.SystemTray, popover *application.WebviewWindow, ensureConfigured func(), followUpDelay time.Duration) {
	if tray == nil || popover == nil {
		return
	}
	gen := popoverPresentGen.Add(1)
	application.InvokeAsync(func() {
		if ensureConfigured != nil {
			ensureConfigured()
		}
		tray.ShowWindow()
		// tray.ShowWindow already positions and orders front; ensure macOS 14+
		// cooperative activation only if the window is not already active + key.
		activateNativePopoverIfVisible(popover.NativeWindow())
	})
	if followUpDelay > 0 {
		time.AfterFunc(followUpDelay, func() {
			if popoverPresentGen.Load() != gen {
				return
			}
			application.InvokeAsync(func() {
				if popoverPresentGen.Load() != gen {
					return
				}
				activateNativePopoverIfVisible(popover.NativeWindow())
			})
		})
	}
}
