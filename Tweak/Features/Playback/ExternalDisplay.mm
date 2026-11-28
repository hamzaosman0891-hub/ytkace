#import "../../YTKACE.h"
#import "../../Runtime/Hooking.h"
#import "../../Runtime/Localization.h"
#import "../../Runtime/Preferences.h"

#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdatomic.h>

// External display playback, like VLC.
//
// YouTube already ships a full-screen HDMI player (YTHDMIServiceImpl): it puts
// the video rendering view in its own window on the external UIScreen and leaves
// the controls on the phone. It is behind a server flag that is off. Turning it
// on gives glasses and monitors the video alone instead of a mirrored phone UI.
//
// Locking the phone sends YouTube to the background, and its player then stops
// the video track (only PiP is exempt). While the video is on an external
// screen, the background handlers that stop video are skipped, the way VLC
// keeps its video output alive when it plays on an external screen. If the
// screen goes away while the app is still in the background, the skipped
// handlers run then, so playback falls back to normal background audio.

static atomic_bool YTKACEExternalVideoOnScreen;
static const void *YTKACEExternalPlaceholderKey = &YTKACEExternalPlaceholderKey;

static BOOL YTKACEExternalDisplayEnabled(void) {
    return YTKACEFeatureEnabled(YTKACEExternalDisplayKey);
}

static BOOL YTKACEExternalVideoActive(void) {
    return YTKACEExternalDisplayEnabled() && atomic_load(&YTKACEExternalVideoOnScreen);
}

static id YTKACEExternalIvar(id object, const char *name) {
    if (object == nil) return nil;
    Ivar ivar = class_getInstanceVariable(object_getClass(object), name);
    if (ivar == NULL) return nil;
    const char *type = ivar_getTypeEncoding(ivar);
    if (type == NULL || type[0] != '@') return nil;
    return object_getIvar(object, ivar);
}

static id YTKACEExternalCall(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (object == nil || ![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

#pragma mark - Skipped background handlers

static NSMutableArray<dispatch_block_t> *YTKACEExternalDeferred(void) {
    static NSMutableArray<dispatch_block_t> *blocks;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ blocks = [NSMutableArray array]; });
    return blocks;
}

static void YTKACEExternalDefer(id receiver, SEL selector, IMP original) {
    if (receiver == nil || original == NULL) return;
    __weak id weakReceiver = receiver;
    dispatch_block_t block = ^{
        id strongReceiver = weakReceiver;
        if (strongReceiver != nil) ((void (*)(id, SEL))original)(strongReceiver, selector);
    };
    @synchronized (YTKACEExternalDeferred()) {
        [YTKACEExternalDeferred() addObject:block];
    }
}

static NSArray<dispatch_block_t> *YTKACEExternalTakeDeferred(void) {
    @synchronized (YTKACEExternalDeferred()) {
        NSArray<dispatch_block_t> *blocks = [YTKACEExternalDeferred() copy];
        [YTKACEExternalDeferred() removeAllObjects];
        return blocks;
    }
}

static void YTKACEExternalRunDeferredIfBackground(void) {
    NSArray<dispatch_block_t> *blocks = YTKACEExternalTakeDeferred();
    if (blocks.count == 0) return;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateBackground) return;
    for (dispatch_block_t block in blocks) block();
}

// Every handler below has the signature -(void)handler.
#define YTKACE_EXTERNAL_BACKGROUND_HOOK(name)                                  \
    static IMP YTKACEExternalOrig##name;                                       \
    static void YTKACEExternal##name(id self, SEL _cmd) {                      \
        if (YTKACEExternalVideoActive()) {                                     \
            YTKACEExternalDefer(self, _cmd, YTKACEExternalOrig##name);         \
            return;                                                            \
        }                                                                      \
        ((void (*)(id, SEL))YTKACEExternalOrig##name)(self, _cmd);             \
    }

// YouTube's own handling: pause unbackgroundable videos, stop the player.
YTKACE_EXTERNAL_BACKGROUND_HOOK(LocalPlaybackBackground)
YTKACE_EXTERNAL_BACKGROUND_HOOK(MaybeStopBackground)
YTKACE_EXTERNAL_BACKGROUND_HOOK(UnbackgroundableVideo)
// Player: drop the video track renderer in the background.
YTKACE_EXTERNAL_BACKGROUND_HOOK(QueuePlayerBackground)
YTKACE_EXTERNAL_BACKGROUND_HOOK(HAMPlayerBackground)
YTKACE_EXTERNAL_BACKGROUND_HOOK(AVPlayerBackground)
// Rendering: stop enqueueing and decoding frames.
YTKACE_EXTERNAL_BACKGROUND_HOOK(SBDLBackground)
YTKACE_EXTERNAL_BACKGROUND_HOOK(DecoderResignActive)
YTKACE_EXTERNAL_BACKGROUND_HOOK(RenderLoopBackground)
YTKACE_EXTERNAL_BACKGROUND_HOOK(MetalViewBackground)
YTKACE_EXTERNAL_BACKGROUND_HOOK(IOSurfaceViewBackground)
YTKACE_EXTERNAL_BACKGROUND_HOOK(AutocropViewBackground)

static IMP YTKACEExternalOrigCurrentlyBackgroundable;
static BOOL YTKACEExternalCurrentlyBackgroundable(id self, SEL _cmd) {
    if (YTKACEExternalVideoActive()) return YES;
    return ((BOOL (*)(id, SEL))YTKACEExternalOrigCurrentlyBackgroundable)(self, _cmd);
}

static IMP YTKACEExternalOrigPlaybackBackgroundable;
static BOOL YTKACEExternalPlaybackBackgroundable(id self, SEL _cmd) {
    if (YTKACEExternalVideoActive()) return YES;
    return ((BOOL (*)(id, SEL))YTKACEExternalOrigPlaybackBackgroundable)(self, _cmd);
}

#pragma mark - Feature flags

static IMP YTKACEExternalOrigHotConfig;
static BOOL YTKACEExternalHotConfig(id self, SEL _cmd) {
    if (YTKACEExternalDisplayEnabled()) return YES;
    return ((BOOL (*)(id, SEL))YTKACEExternalOrigHotConfig)(self, _cmd);
}

static IMP YTKACEExternalOrigUserDefaultsFullscreen;
static BOOL YTKACEExternalUserDefaultsFullscreen(id self, SEL _cmd) {
    if (YTKACEExternalDisplayEnabled()) return YES;
    return ((BOOL (*)(id, SEL))YTKACEExternalOrigUserDefaultsFullscreen)(self, _cmd);
}

static IMP YTKACEExternalOrigSettingsFullscreen;
static BOOL YTKACEExternalSettingsFullscreen(id self, SEL _cmd) {
    if (YTKACEExternalDisplayEnabled()) return YES;
    return ((BOOL (*)(id, SEL))YTKACEExternalOrigSettingsFullscreen)(self, _cmd);
}

#pragma mark - Phone placeholder

static void YTKACEExternalShowPlaceholder(id playbackController, BOOL show) {
    UIView *playerView = YTKACEExternalCall(playbackController, @"playerView");
    if (![playerView isKindOfClass:UIView.class]) return;
    UIView *placeholder = objc_getAssociatedObject(playerView, YTKACEExternalPlaceholderKey);
    if (!show) {
        [placeholder removeFromSuperview];
        objc_setAssociatedObject(playerView, YTKACEExternalPlaceholderKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if (placeholder.superview == playerView) return;

    UIStackView *stack = [[UIStackView alloc] initWithFrame:playerView.bounds];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.distribution = UIStackViewDistributionFill;
    stack.spacing = 8.0;
    stack.userInteractionEnabled = NO;
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:34.0
                                                        weight:UIImageSymbolWeightRegular];
    UIImageView *icon = [[UIImageView alloc] initWithImage:
        [UIImage systemImageNamed:@"display" withConfiguration:config]];
    icon.tintColor = [UIColor colorWithWhite:1.0 alpha:0.85];

    UILabel *label = [UILabel new];
    label.text = YTKACELocalized(@"Playing on external display");
    label.textColor = [UIColor colorWithWhite:1.0 alpha:0.85];
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    label.textAlignment = NSTextAlignmentCenter;
    label.numberOfLines = 2;

    [stack addArrangedSubview:icon];
    [stack addArrangedSubview:label];

    // Below the overlay (controls) so they stay usable.
    UIView *overlay = YTKACEExternalCall(playerView, @"overlayView");
    if ([overlay isKindOfClass:UIView.class] && overlay.superview == playerView) {
        [playerView insertSubview:stack belowSubview:overlay];
    } else {
        [playerView addSubview:stack];
    }
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:playerView.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:playerView.centerYAnchor],
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:playerView.leadingAnchor constant:16.0],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:playerView.trailingAnchor constant:-16.0],
    ]];
    objc_setAssociatedObject(playerView, YTKACEExternalPlaceholderKey, stack,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - HDMI service

static NSHashTable *YTKACEExternalServices(void) {
    static NSHashTable *services;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ services = [NSHashTable weakObjectsHashTable]; });
    return services;
}

static __weak id YTKACEExternalLastPlaybackController;

static void YTKACEExternalRemember(id service, id playbackController) {
    if (service != nil) [YTKACEExternalServices() addObject:service];
    if (playbackController != nil) YTKACEExternalLastPlaybackController = playbackController;
}

static void YTKACEExternalRefreshState(void) {
    BOOL onScreen = NO;
    for (id service in YTKACEExternalServices().allObjects) {
        UIView *renderingView = YTKACEExternalIvar(service, "_renderingView");
        UIWindow *window = YTKACEExternalIvar(service, "_secondWindow");
        if ([renderingView isKindOfClass:UIView.class] &&
            [window isKindOfClass:UIWindow.class] &&
            renderingView.window == window && !window.hidden &&
            window.screen != UIScreen.mainScreen) {
            onScreen = YES;
            break;
        }
    }
    atomic_store(&YTKACEExternalVideoOnScreen, onScreen);
}

static IMP YTKACEExternalOrigPrepare;
static void YTKACEExternalPrepare(id self, SEL _cmd) {
    YTKACEExternalRemember(self, nil);
    ((void (*)(id, SEL))YTKACEExternalOrigPrepare)(self, _cmd);
}

static IMP YTKACEExternalOrigEnable;
static void YTKACEExternalEnable(id self, SEL _cmd, id playbackController) {
    YTKACEExternalRemember(self, playbackController);
    ((void (*)(id, SEL, id))YTKACEExternalOrigEnable)(self, _cmd, playbackController);
}

static IMP YTKACEExternalOrigMirror;
static BOOL YTKACEExternalMirror(id self, SEL _cmd, id view, id playbackController) {
    YTKACEExternalRemember(self, playbackController);
    BOOL mirroring = ((BOOL (*)(id, SEL, id, id))YTKACEExternalOrigMirror)(
        self, _cmd, view, playbackController);
    UIWindow *window = YTKACEExternalIvar(self, "_secondWindow");
    if ([window isKindOfClass:UIWindow.class]) {
        window.backgroundColor = UIColor.blackColor;
        window.rootViewController.view.backgroundColor = UIColor.blackColor;
    }
    YTKACEExternalRefreshState();
    if (atomic_load(&YTKACEExternalVideoOnScreen)) {
        YTKACEExternalShowPlaceholder(playbackController, YES);
    }
    return mirroring;
}

static IMP YTKACEExternalOrigStop;
static void YTKACEExternalStop(id self, SEL _cmd) {
    id playbackController = YTKACEExternalIvar(self, "_playbackController");
    ((void (*)(id, SEL))YTKACEExternalOrigStop)(self, _cmd);
    YTKACEExternalShowPlaceholder(playbackController, NO);
    YTKACEExternalRefreshState();
}

// YouTube only starts mirroring when a video activates. Connecting glasses
// during a video should move it right away, as VLC does.
static void YTKACEExternalStartForCurrentVideo(void) {
    if (!YTKACEExternalDisplayEnabled() || UIScreen.screens.count < 2) return;
    id playbackController = YTKACEExternalLastPlaybackController;
    if (playbackController == nil) return;
    SEL enable = NSSelectorFromString(@"enableHDMIPlayback:");
    for (id service in YTKACEExternalServices().allObjects) {
        if (YTKACEExternalIvar(service, "_secondWindow") != nil) continue;
        if (![service respondsToSelector:enable]) continue;
        ((void (*)(id, SEL, id))objc_msgSend)(service, enable, playbackController);
    }
}

static void YTKACEExternalObserveScreens(void) {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIScreenDidConnectNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
        // Let YouTube record the new screen first.
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACEExternalStartForCurrentVideo();
        });
    }];
    [center addObserverForName:UIScreenDidDisconnectNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
        dispatch_async(dispatch_get_main_queue(), ^{
            YTKACEExternalRefreshState();
            if (!atomic_load(&YTKACEExternalVideoOnScreen)) {
                YTKACEExternalRunDeferredIfBackground();
            }
        });
    }];
    [center addObserverForName:UIApplicationWillEnterForegroundNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(__unused NSNotification *note) {
        // The foreground handlers undo anything the skipped ones would have done.
        (void)YTKACEExternalTakeDeferred();
    }];
}

#pragma mark - Install

static void YTKACEExternalHookVoid(NSString *cls, NSString *sel, IMP replacement, IMP *original) {
    YTKACEInstallInstanceHook(cls, sel, replacement, original);
}

void YTKACEInstallExternalDisplayHooks(void) {
    YTKACEInstallInstanceHook(@"YTHotConfig", @"iosClientGlobalConfigFullscreenHdmiHamplayer",
                              (IMP)YTKACEExternalHotConfig, &YTKACEExternalOrigHotConfig);
    YTKACEInstallInstanceHook(@"YTUserDefaults", @"fullscreenPlaybackOnExternalScreenEnabled",
                              (IMP)YTKACEExternalUserDefaultsFullscreen,
                              &YTKACEExternalOrigUserDefaultsFullscreen);
    YTKACEInstallInstanceHook(@"YTSettingsImpl", @"fullscreenPlaybackOnExternalScreenEnabled",
                              (IMP)YTKACEExternalSettingsFullscreen,
                              &YTKACEExternalOrigSettingsFullscreen);

    YTKACEInstallInstanceHook(@"YTHDMIServiceImpl", @"prepareIfNeeded",
                              (IMP)YTKACEExternalPrepare, &YTKACEExternalOrigPrepare);
    YTKACEInstallInstanceHook(@"YTHDMIServiceImpl", @"enableHDMIPlayback:",
                              (IMP)YTKACEExternalEnable, &YTKACEExternalOrigEnable);
    YTKACEInstallInstanceHook(@"YTHDMIServiceImpl", @"setViewToMirror:playbackController:",
                              (IMP)YTKACEExternalMirror, &YTKACEExternalOrigMirror);
    YTKACEInstallInstanceHook(@"YTHDMIServiceImpl", @"stopMirroring",
                              (IMP)YTKACEExternalStop, &YTKACEExternalOrigStop);

    YTKACEInstallInstanceHook(@"YTSingleVideoController", @"isCurrentlyBackgroundable",
                              (IMP)YTKACEExternalCurrentlyBackgroundable,
                              &YTKACEExternalOrigCurrentlyBackgroundable);
    YTKACEInstallInstanceHook(@"YTLocalPlaybackController", @"isPlaybackBackgroundable",
                              (IMP)YTKACEExternalPlaybackBackgroundable,
                              &YTKACEExternalOrigPlaybackBackgroundable);

    YTKACEExternalHookVoid(@"YTLocalPlaybackController", @"appDidEnterBackground",
                           (IMP)YTKACEExternalLocalPlaybackBackground,
                           &YTKACEExternalOrigLocalPlaybackBackground);
    YTKACEExternalHookVoid(@"YTLocalPlaybackController", @"maybeStopBackgroundPlayback",
                           (IMP)YTKACEExternalMaybeStopBackground,
                           &YTKACEExternalOrigMaybeStopBackground);
    YTKACEExternalHookVoid(@"YTSingleVideoController", @"appDidEnterBackgroundWithUnbackgroundableVideo",
                           (IMP)YTKACEExternalUnbackgroundableVideo,
                           &YTKACEExternalOrigUnbackgroundableVideo);
    YTKACEExternalHookVoid(@"MLHAMQueuePlayer", @"appDidEnterBackground",
                           (IMP)YTKACEExternalQueuePlayerBackground,
                           &YTKACEExternalOrigQueuePlayerBackground);
    YTKACEExternalHookVoid(@"HAMPlayer", @"appDidEnterBackground",
                           (IMP)YTKACEExternalHAMPlayerBackground,
                           &YTKACEExternalOrigHAMPlayerBackground);
    YTKACEExternalHookVoid(@"MLAVPlayer", @"appDidEnterBackground",
                           (IMP)YTKACEExternalAVPlayerBackground,
                           &YTKACEExternalOrigAVPlayerBackground);
    YTKACEExternalHookVoid(@"HAMSBDLSampleBufferRenderingView", @"appDidEnterBackground",
                           (IMP)YTKACEExternalSBDLBackground,
                           &YTKACEExternalOrigSBDLBackground);
    YTKACEExternalHookVoid(@"HAMVideoDecoderSampleBufferSource", @"appWillResignActive",
                           (IMP)YTKACEExternalDecoderResignActive,
                           &YTKACEExternalOrigDecoderResignActive);
    YTKACEExternalHookVoid(@"HAMRenderLoop", @"appDidEnterBackground",
                           (IMP)YTKACEExternalRenderLoopBackground,
                           &YTKACEExternalOrigRenderLoopBackground);
    YTKACEExternalHookVoid(@"HAMMetalPixelBufferRenderingView", @"appDidEnterBackground",
                           (IMP)YTKACEExternalMetalViewBackground,
                           &YTKACEExternalOrigMetalViewBackground);
    YTKACEExternalHookVoid(@"HAMIOSurfaceMainThreadRenderingView", @"appDidEnterBackground",
                           (IMP)YTKACEExternalIOSurfaceViewBackground,
                           &YTKACEExternalOrigIOSurfaceViewBackground);
    YTKACEExternalHookVoid(@"MLHAMAutocropRenderingView", @"appDidEnterBackground",
                           (IMP)YTKACEExternalAutocropViewBackground,
                           &YTKACEExternalOrigAutocropViewBackground);

    YTKACEExternalObserveScreens();
}
