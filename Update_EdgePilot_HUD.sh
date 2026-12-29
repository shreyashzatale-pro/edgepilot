#!/bin/bash
# EdgePilot 1.2 visual-feedback update; no network, sudo, permission database edits or external services.
set -euo pipefail
umask 077
[[ "$(uname -s)" == Darwin ]] || { echo "Run this script on your Mac, not Linux."; exit 1; }
APP="$HOME/Library/Application Support/EdgePilot"
BUNDLE="$APP/EdgePilot.app"
CFG="$APP/config.conf"
CLI="$HOME/.local/bin/edgepilot"
LABEL="local.edgepilot.gestures"
SERVICE="gui/$(id -u)/$LABEL"
LOGIN="$HOME/Library/LaunchAgents/$LABEL.plist"
BACKUP="$APP/hud-backup-v11"
MODE="${1:-repair}"
for f in "$APP/native.m" "$APP/gesture.h" "$CFG" "$CLI" "$APP/service.plist" "$BUNDLE/Contents/Info.plist"; do
 [[ -f "$f" ]] || { echo "Expected EdgePilot file missing: $f"; exit 1; }
done
ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$BUNDLE/Contents/Info.plist")"
[[ "$ID" == "$LABEL" ]] || { echo "Unexpected app identifier. Nothing changed."; exit 1; }
stop_old(){
  launchctl bootout "$SERVICE" >/dev/null 2>&1 || true
  sleep 1
  if pgrep -x edgepilot-engine >/dev/null; then
    echo "Another EdgePilot process is running. Stop foreground EdgePilot with Ctrl+C or quit the existing app, then rerun."
    pgrep -fl edgepilot-engine || true
    exit 1
  fi
}
verify_config(){ "$BUNDLE/Contents/MacOS/edgepilot-engine" "$CFG" check; }
if [[ "$MODE" == rollback ]]; then
  [[ -f "$BACKUP/native.m" && -d "$BACKUP/EdgePilot.app" && -f "$BACKUP/edgepilot" && -f "$BACKUP/service.plist" ]] || { echo "No complete repair backup found."; exit 1; }
  stop_old
  # Restore only this app and its launcher. Keep the user's current config.conf.
  rm -rf -- "$BUNDLE"
  /usr/bin/ditto "$BACKUP/EdgePilot.app" "$BUNDLE"
  cp -p "$BACKUP/native.m" "$APP/native.m"
  cp -p "$BACKUP/edgepilot" "$CLI"
  cp -p "$BACKUP/service.plist" "$APP/service.plist"
  rm -f "$LOGIN"
  if [[ -f "$BACKUP/login.plist" ]]; then mkdir -p "$HOME/Library/LaunchAgents"; cp -p "$BACKUP/login.plist" "$LOGIN"; fi
  verify_config
  echo "Original software restored. Existing config.conf was not changed. Original login configuration restored; process remains stopped for safety."
  exit 0
fi
[[ "$MODE" == repair ]] || { echo "Usage: bash Update_EdgePilot_HUD.sh [repair|rollback]"; exit 2; }
if [[ -f "$BACKUP/native.m" ]] && grep -q 'EdgePilot 1.2 startup' "$APP/native.m"; then
  echo "Repair already installed. Starting and verifying the existing version."
  exec "$CLI" autostart on
fi
[[ ! -e "$BACKUP" ]] || { echo "A repair backup already exists. Use rollback or inspect it before replacing it."; exit 1; }
# Validate we are replacing only the original native source or the exact previous permission patch.
HASH="$(shasum -a 256 "$APP/native.m" | awk '{print $1}')"
case "$HASH" in
 f67004ce98c5db464cac48e78d3af6d6b71d54969f8843929f2c95de9dbe271e) ;;
 *) echo "Your native.m differs from the known EdgePilot 1.1 source. No files changed. Send: shasum -a 256 \"$APP/native.m\""; exit 1;;
esac
if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find clang >/dev/null 2>&1; then echo "Existing Apple Command Line Tools required. No changes made."; exit 1; fi
echo "Known EdgePilot source verified. Compiling in a temporary directory first."
BUILD="$(mktemp -d "$APP/.repair-build.XXXXXX")"
trap 'rm -rf -- "$BUILD"' EXIT
BEFORE="$(shasum -a 256 "$CFG" | awk '{print $1}')"
cp "$APP/gesture.h" "$BUILD/gesture.h"
cp "$CFG" "$BUILD/config.conf"
/usr/bin/ditto "$BUNDLE" "$BUILD/EdgePilot.app"
cat > "$BUILD/native.m" <<'EDGEPILOT_NATIVE_V12'
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hidsystem/ev_keymap.h>
#import <CoreAudio/CoreAudio.h>
#import <AudioToolbox/AudioHardwareService.h>
#import <sys/file.h>
#import <fcntl.h>
#import <unistd.h>
#import <dlfcn.h>
#import <pthread.h>
#import <time.h>
#import <stddef.h>
#import "gesture.h"

typedef CFTypeRef Device;
typedef int (*FrameCallback)(Device,const void *,int,double,int);
typedef CFArrayRef (*CreateList)(void);
typedef Device (*CreateDefault)(void);
typedef bool (*IsBuiltIn)(Device);
typedef void (*RegisterFrame)(Device,FrameCallback);
typedef void (*StartDevice)(Device,int);
// Known 64-bit MultitouchSupport layout. Private ABI; not guaranteed by Apple.
typedef struct {
    int32_t frame;
    double time;
    int32_t path,state,finger,hand;
    float x,y,vx,vy,z;
    int32_t reserved;
    float angle,majorAxis,minorAxis,absX,absY,absVX,absVY;
    int32_t r1,r2;
    float density;
} Contact;
_Static_assert(sizeof(Contact)==96,"Unexpected struct size");
_Static_assert(offsetof(Contact,x)==32,"Unexpected coordinate offset");

static Config config;
static Gesture gesture;
static pthread_mutex_t lock=PTHREAD_MUTEX_INITIALIZER;
static BOOL probing=NO;
static double lastPrint=0;
static int lastProbeCount=-1;
static Device device;
static CFArrayRef retainedList;
static double clockNow(void) {
    struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);
    return t.tv_sec+t.tv_nsec*1e-9;
}
static NSString *actionName(Action a) {
    switch(a){case VOL:return @"volume";case BRIGHT:return @"brightness";case KEYLIGHT:return @"keyboard";case MEDIA:return @"media";case MUTE:return @"mute";case PLAY:return @"play";case NEXT:return @"next";case PREV:return @"previous";default:return @"off";}
}
static Action parseAction(NSString *s) {
    for(int i=OFF;i<=PREV;i++)if([s isEqualToString:actionName((Action)i)])return (Action)i;
    return -1;
}
static BOOL readConfig(NSString *file,Config *c) {
    NSError *error=nil;
    NSString *text=[NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:&error];
    if(!text){fprintf(stderr,"Cannot read config: %s\n",error.localizedDescription.UTF8String);return NO;}
    NSArray *zones=@[@"left",@"right",@"top",@"bottom",@"top_left",@"top_right",@"bottom_left",@"bottom_right"];
    NSCharacterSet *ws=[NSCharacterSet whitespaceAndNewlineCharacterSet];
    int lineno=0;
    for(NSString *raw in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        lineno++;
        NSString *line=[[raw componentsSeparatedByString:@"#"][0] stringByTrimmingCharactersInSet:ws];
        if(line.length==0)continue;
        NSArray *parts=[line componentsSeparatedByString:@"="];
        if(parts.count!=2){fprintf(stderr,"Invalid config line %d\n",lineno);return NO;}
        NSString *key=[parts[0] stringByTrimmingCharactersInSet:ws];
        NSString *val=[parts[1] stringByTrimmingCharactersInSet:ws];
        NSUInteger idx=[zones indexOfObject:key];
        if(idx!=NSNotFound){
            Action a=parseAction(val);
            if((int)a<0||(idx<4&&a!=OFF&&!isSlide(a))||(idx>=4&&isSlide(a))){fprintf(stderr,"Invalid mapping for %s\n",key.UTF8String);return NO;}
            c->mapping[idx]=a;continue;
        }
        if([key isEqualToString:@"modifier"]){
            if(![val isEqualToString:@"none"]&&![val isEqualToString:@"shift"]){fprintf(stderr,"modifier must be none or shift\n");return NO;}
            c->shift=[val isEqualToString:@"shift"];continue;
        }
        NSScanner *scanner=[NSScanner scannerWithString:val];double v;
        if(![scanner scanDouble:&v]||!scanner.isAtEnd||!isfinite(v)){fprintf(stderr,"Invalid value on line %d\n",lineno);return NO;}
        if([key isEqualToString:@"edge_width"]&&v>=.04&&v<=.2)c->edge=v;
        else if([key isEqualToString:@"corner_width"]&&v>=.06&&v<=.20)c->corner=v;
        else if([key isEqualToString:@"step"]&&v>=.02&&v<=.18)c->step=v;
        else if([key isEqualToString:@"arm_distance"]&&v>=.02&&v<=.13)c->arm=v;
        else if([key isEqualToString:@"repeat_interval"]&&v>=.07&&v<=.5)c->repeat=v;
        else if([key isEqualToString:@"fingers"]&& (v==1||v==2))c->fingers=(int)v;
        else if([key isEqualToString:@"tap_time"]&&v>=.1&&v<=.4)c->tapTime=v;
        else if([key isEqualToString:@"double_tap_interval"]&&v>=.15&&v<=.65)c->doubleTime=v;
        else {fprintf(stderr,"Unknown key or out-of-range setting: %s\n",key.UTF8String);return NO;}
    }return YES;
}
// EdgePilot 1.1: direct hardware controls, with explicitly authorized event fallback.
// Compact, click-through feedback panel; no synthetic keyboard events or input capture.
@interface EPFeedbackView : NSView
@property(nonatomic,copy) NSString *titleText;
@property(nonatomic,copy) NSString *detailText;
@property(nonatomic,copy) NSString *valueText;
@property(nonatomic) CGFloat level;
@property(nonatomic) BOOL failed;
@end
@implementation EPFeedbackView
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSRect bounds=self.bounds;
    [[NSColor colorWithWhite:.095 alpha:.96] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(bounds,1,1) xRadius:15 yRadius:15] fill];
    [[NSColor colorWithWhite:.35 alpha:.65] setStroke];
    NSBezierPath *border=[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(bounds,1.5,1.5) xRadius:14 yRadius:14];
    border.lineWidth=1;[border stroke];
    NSColor *accent=self.failed?[NSColor colorWithRed:1 green:.58 blue:.39 alpha:1]:[NSColor colorWithRed:.30 green:.84 blue:.75 alpha:1];
    NSDictionary *titleAttrs=@{NSFontAttributeName:[NSFont systemFontOfSize:15 weight:NSFontWeightSemibold],NSForegroundColorAttributeName:NSColor.whiteColor};
    NSMutableParagraphStyle *right=[[NSMutableParagraphStyle alloc] init];right.alignment=NSTextAlignmentRight;
    NSDictionary *valueAttrs=@{NSFontAttributeName:[NSFont monospacedDigitSystemFontOfSize:14 weight:NSFontWeightMedium],NSForegroundColorAttributeName:accent,NSParagraphStyleAttributeName:right};
    NSDictionary *detailAttrs=@{NSFontAttributeName:[NSFont systemFontOfSize:11],NSForegroundColorAttributeName:[NSColor colorWithWhite:.74 alpha:1]};
    [self.titleText drawInRect:NSMakeRect(17,64,174,21) withAttributes:titleAttrs];
    [self.valueText drawInRect:NSMakeRect(192,64,bounds.size.width-209,21) withAttributes:valueAttrs];
    [self.detailText drawInRect:NSMakeRect(17,13,bounds.size.width-34,16) withAttributes:detailAttrs];
    CGFloat barWidth=bounds.size.width-34;
    [[NSColor colorWithWhite:.23 alpha:1] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(17,40,barWidth,7) xRadius:3.5 yRadius:3.5] fill];
    if(self.level>=0){
        CGFloat w=barWidth*fmin(1,fmax(0,self.level));
        if(w>=1){[accent setFill];[[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(17,40,w,7) xRadius:fmin(3.5,w/2) yRadius:3.5] fill];}
    }else{
        [accent setFill];[[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(17,40,36,7) xRadius:3.5 yRadius:3.5] fill];
    }
}
@end

static NSPanel *feedbackPanel;
static EPFeedbackView *feedbackView;
static NSTimer *feedbackTimer;
static NSUInteger feedbackGeneration;
static BOOL hudEnabled=YES;
static float feedbackLevel=-1.0f;
static NSString *feedbackValue=nil;
static NSString *feedbackDetail=nil;
static NSString *displayAction(Action a) {
    switch(a){
        case VOL:return @"Volume";
        case BRIGHT:return @"Display brightness";
        case KEYLIGHT:return @"Keyboard backlight";
        case MUTE:return @"Mute";
        case PLAY:return @"Play / pause";
        case MEDIA:return @"Track control";
        case NEXT:return @"Next track";
        case PREV:return @"Previous track";
        default:return @"EdgePilot";
    }
}
static void showFeedback(NSString *title,NSString *value,NSString *detail,float level,BOOL failed){
    if(!hudEnabled)return;
    if(!feedbackPanel){
        feedbackPanel=[[NSPanel alloc] initWithContentRect:NSMakeRect(0,0,320,96)
            styleMask:NSWindowStyleMaskBorderless|NSWindowStyleMaskNonactivatingPanel
            backing:NSBackingStoreBuffered defer:NO];
        feedbackPanel.opaque=NO;feedbackPanel.backgroundColor=NSColor.clearColor;
        feedbackPanel.hasShadow=YES;feedbackPanel.ignoresMouseEvents=YES;
        feedbackPanel.hidesOnDeactivate=NO;feedbackPanel.movable=NO;
        feedbackPanel.level=NSFloatingWindowLevel;
        feedbackPanel.collectionBehavior=NSWindowCollectionBehaviorCanJoinAllSpaces|NSWindowCollectionBehaviorFullScreenAuxiliary|NSWindowCollectionBehaviorTransient;
        feedbackView=[[EPFeedbackView alloc] initWithFrame:NSMakeRect(0,0,320,96)];
        feedbackPanel.contentView=feedbackView;
    }
    feedbackGeneration++;
    [feedbackTimer invalidate];feedbackTimer=nil;
    feedbackView.titleText=title;feedbackView.valueText=value;feedbackView.detailText=detail;
    feedbackView.level=level;feedbackView.failed=failed;
    [feedbackView setNeedsDisplay:YES];
    NSScreen *screen=NSScreen.mainScreen?:NSScreen.screens.firstObject;
    if(!screen)return;
    NSRect frame=screen.visibleFrame;
    [feedbackPanel setFrameOrigin:NSMakePoint(NSMidX(frame)-160,NSMinY(frame)+36)];
    BOOL wasVisible=feedbackPanel.isVisible;
    feedbackPanel.alphaValue=wasVisible?1.0:0.0;
    [feedbackPanel orderFrontRegardless];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx){
        ctx.duration=.14;[[feedbackPanel animator] setAlphaValue:1.0];
    } completionHandler:nil];
    NSUInteger generation=feedbackGeneration;
    feedbackTimer=[NSTimer scheduledTimerWithTimeInterval:1.15 repeats:NO block:^(NSTimer *timer){
        (void)timer;
        if(generation!=feedbackGeneration)return;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx){
            ctx.duration=.23;[[feedbackPanel animator] setAlphaValue:0.0];
        } completionHandler:^{
            if(generation==feedbackGeneration)[feedbackPanel orderOut:nil];
        }];
    }];
}
static void showResult(Action a,int direction,BOOL ok){
    NSString *value=feedbackValue;
    NSString *detail=feedbackDetail;
    if(!ok){value=@"Unavailable";detail=@"Control not supported or permission denied";}
    else {
        if(!value)value=feedbackLevel>=0?[NSString stringWithFormat:@"%.0f%%",100*feedbackLevel]:(a==PLAY?@"Requested":(a==MEDIA||a==NEXT||a==PREV?(direction>0?@"Next":@"Previous"):(direction>0?@"Up":@"Down")));
        if(!detail)detail=@"Action requested";
    }
    showFeedback(displayAction(a),value,detail,ok?feedbackLevel:-1,!ok);
}

static NSString *mediaPreference=@"system";
static BOOL verboseAction=NO;
static unsigned warnedActions=0, reportedActions=0;

static float clampLevel(float v,float floor) { return fminf(1.0f,fmaxf(floor,v)); }

static AudioDeviceID outputDevice(void) {
    AudioDeviceID deviceID=kAudioObjectUnknown;
    UInt32 size=sizeof(deviceID);
    AudioObjectPropertyAddress addr={kAudioHardwarePropertyDefaultOutputDevice,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    if(AudioObjectGetPropertyData(kAudioObjectSystemObject,&addr,0,NULL,&size,&deviceID)!=noErr)return kAudioObjectUnknown;
    return deviceID;
}
static BOOL readAudio(AudioDeviceID d,AudioObjectPropertyAddress *a,void *value,UInt32 len,BOOL writable) {
    if(d==kAudioObjectUnknown||!AudioObjectHasProperty(d,a))return NO;
    Boolean canSet=false;
    if(writable&&(AudioObjectIsPropertySettable(d,a,&canSet)!=noErr||!canSet))return NO;
    UInt32 size=len;
    return AudioObjectGetPropertyData(d,a,0,NULL,&size,value)==noErr&&size==len;
}
static BOOL volumeAddress(AudioDeviceID d,AudioObjectPropertyAddress *a,Float32 *v) {
    *a=(AudioObjectPropertyAddress){kAudioHardwareServiceDeviceProperty_VirtualMainVolume,kAudioDevicePropertyScopeOutput,kAudioObjectPropertyElementMain};
    if(readAudio(d,a,v,sizeof(*v),YES)&&isfinite(*v))return YES;
    a->mSelector=kAudioDevicePropertyVolumeScalar;
    return readAudio(d,a,v,sizeof(*v),YES)&&isfinite(*v);
}
static BOOL directVolume(int dir,BOOL change) {
    AudioDeviceID d=outputDevice();
    AudioObjectPropertyAddress a;Float32 value;
    if(!volumeAddress(d,&a,&value))return NO;
    if(change){
        Float32 next=clampLevel(value+(dir>0?.0625f:-.0625f),0);
        if(AudioObjectSetPropertyData(d,&a,0,NULL,sizeof(next),&next)!=noErr)return NO;
        feedbackLevel=next;feedbackDetail=@"Output level requested";
        if(verboseAction)printf("Native volume: %.0f%% -> %.0f%% (requested)\n",100*value,100*next);
    }return YES;
}
static BOOL directMute(BOOL change) {
    AudioDeviceID d=outputDevice();
    AudioObjectPropertyAddress a={kAudioDevicePropertyMute,kAudioDevicePropertyScopeOutput,kAudioObjectPropertyElementMain};
    UInt32 value=0;
    if(!readAudio(d,&a,&value,sizeof(value),YES))return NO;
    if(change){
        UInt32 next=value?0:1;
        if(AudioObjectSetPropertyData(d,&a,0,NULL,sizeof(next),&next)!=noErr)return NO;
        feedbackValue=next?@"Muted":@"Unmuted";feedbackDetail=@"Output mute requested";
        if(verboseAction)printf("Native mute: %s (requested)\n",next?"on":"off");
    }return YES;
}

typedef int (*DisplayGet)(CGDirectDisplayID,float *);
typedef int (*DisplaySet)(CGDirectDisplayID,float);
static DisplayGet getDisplayBrightness;
static DisplaySet setDisplayBrightness;
static BOOL displayLoaded=NO;
static CGDirectDisplayID internalDisplay(void) {
    CGDirectDisplayID ids[16];uint32_t count=0;
    if(CGGetOnlineDisplayList(16,ids,&count)!=kCGErrorSuccess)return 0;
    for(uint32_t i=0;i<count;i++)if(CGDisplayIsBuiltin(ids[i]))return ids[i];
    return 0;
}
static BOOL directBrightness(int dir,BOOL change) {
    if(!displayLoaded){
        displayLoaded=YES;
        void *h=dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",RTLD_LAZY|RTLD_LOCAL);
        if(h){getDisplayBrightness=(DisplayGet)dlsym(h,"DisplayServicesGetBrightness");setDisplayBrightness=(DisplaySet)dlsym(h,"DisplayServicesSetBrightness");}
    }
    if(!getDisplayBrightness||!setDisplayBrightness)return NO;
    CGDirectDisplayID d=internalDisplay();float value=0;
    if(!d||getDisplayBrightness(d,&value)!=0||!isfinite(value)||value<0||value>1)return NO;
    if(change){
        float next=clampLevel(value+(dir>0?.0625f:-.0625f),.03f);
        if(setDisplayBrightness(d,next)!=0)return NO;
        feedbackLevel=next;feedbackDetail=@"Display level requested";
        if(verboseAction)printf("Built-in display brightness: %.0f%% -> %.0f%% (requested)\n",100*value,100*next);
    }return YES;
}

// Private CoreBrightness client: feature-test at runtime. No forced permissions.
@protocol EPKbdClient <NSObject>
- (NSArray<NSNumber *> *)copyKeyboardBacklightIDs;
- (BOOL)isKeyboardBuiltIn:(uint64_t)keyboard;
- (float)brightnessForKeyboard:(uint64_t)keyboard;
- (BOOL)setBrightness:(float)brightness forKeyboard:(uint64_t)keyboard;
@end
static id<EPKbdClient> keyboardClient;
static BOOL keyboardLoaded=NO;
static BOOL directKeyboard(int dir,BOOL change) {
    @try {
        if(!keyboardLoaded){
            keyboardLoaded=YES;
            void *h=dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness",RTLD_LAZY|RTLD_LOCAL);
            Class cls=h?NSClassFromString(@"KeyboardBrightnessClient"):Nil;
            if(cls)keyboardClient=(id<EPKbdClient>)[[cls alloc] init];
        }
        id<EPKbdClient> c=keyboardClient;
        if(!c||![c respondsToSelector:@selector(copyKeyboardBacklightIDs)]||
            ![c respondsToSelector:@selector(brightnessForKeyboard:)]||
            ![c respondsToSelector:@selector(setBrightness:forKeyboard:)])return NO;
        NSArray<NSNumber *> *ids=[c copyKeyboardBacklightIDs];
        if(![ids isKindOfClass:[NSArray class]]||!ids.count)return NO;
        NSNumber *selected=ids.firstObject;
        if([c respondsToSelector:@selector(isKeyboardBuiltIn:)]){
            selected=nil;
            for(NSNumber *n in ids)if([n isKindOfClass:[NSNumber class]]&&[c isKeyboardBuiltIn:n.unsignedLongLongValue]){selected=n;break;}
            if(!selected)return NO;
        }
        if(![selected isKindOfClass:[NSNumber class]])return NO;
        uint64_t ident=selected.unsignedLongLongValue;
        float value=[c brightnessForKeyboard:ident];
        if(!isfinite(value)||value<0||value>1)return NO;
        if(change){
            float next=clampLevel(value+(dir>0?.0625f:-.0625f),0);
            if(![c setBrightness:next forKeyboard:ident])return NO;
            feedbackLevel=next;feedbackDetail=@"Backlight level requested";
            if(verboseAction)printf("Native keyboard backlight: %.0f%% -> %.0f%% (requested)\n",100*value,100*next);
        }return YES;
    }@catch(NSException *e){
        (void)e;return NO;
    }
}

// Optional per-player Apple Events fallback. Only runs a fixed command against a
// player the user has chosen, which must already be running. macOS enforces consent.
static BOOL playerAction(Action a,int dir) {
    NSString *bundle=nil;
    if([mediaPreference isEqualToString:@"music"])bundle=@"com.apple.Music";
    if([mediaPreference isEqualToString:@"spotify"])bundle=@"com.spotify.client";
    if(!bundle||![NSRunningApplication runningApplicationsWithBundleIdentifier:bundle].count)return NO;
    NSString *command=(a==PLAY)?@"playpause":((a==NEXT||(a==MEDIA&&dir>0))?@"next track":@"previous track");
    NSString *source=[NSString stringWithFormat:@"with timeout of 5 seconds\n tell application id \"%@\" to %@\nend timeout",bundle,command];
    NSDictionary *error=nil;
    NSAppleScript *script=[[NSAppleScript alloc] initWithSource:source];
    NSAppleEventDescriptor *result=[script executeAndReturnError:&error];
    if(!result){
        if(verboseAction)fprintf(stderr,"Player automation unavailable: %s\n",[[error objectForKey:NSAppleScriptErrorMessage] description].UTF8String ?: "unknown error");
        return NO;
    }
    if(verboseAction)printf("Requested %s in %s\n",command.UTF8String,bundle.UTF8String);
    return YES;
}

// Never post a synthetic key unless the OS reports explicit posting permission.
static BOOL sendSpecialKey(int key) {
    if(!CGPreflightPostEventAccess())return NO;
    for(int down=1;down>=0;down--){
        NSInteger flags=down?0xa00:0xb00;
        NSEvent *e=[NSEvent otherEventWithType:NSEventTypeSystemDefined location:NSZeroPoint
            modifierFlags:(NSEventModifierFlags)flags timestamp:0 windowNumber:0 context:nil
            subtype:8 data1:((key<<16)|flags) data2:-1];
        if(!e.CGEvent)return NO;
        CGEventPost(kCGHIDEventTap,e.CGEvent);
    }
    if(verboseAction)puts("Authorized media-key event posted; verify that macOS or the player responds.");
    return YES;
}
static BOOL doAction(Action a,int direction) {
    feedbackLevel=-1;feedbackValue=nil;feedbackDetail=nil;
    int k=-1;BOOL up=direction>0,ok=NO;
    switch(a){
        case VOL:ok=directVolume(direction,YES);k=up?NX_KEYTYPE_SOUND_UP:NX_KEYTYPE_SOUND_DOWN;break;
        case BRIGHT:ok=directBrightness(direction,YES);k=up?NX_KEYTYPE_BRIGHTNESS_UP:NX_KEYTYPE_BRIGHTNESS_DOWN;break;
        case KEYLIGHT:ok=directKeyboard(direction,YES);k=up?NX_KEYTYPE_ILLUMINATION_UP:NX_KEYTYPE_ILLUMINATION_DOWN;break;
        case MEDIA:k=up?NX_KEYTYPE_NEXT:NX_KEYTYPE_PREVIOUS;break;
        case MUTE:ok=directMute(YES);k=NX_KEYTYPE_MUTE;break;
        case PLAY:k=NX_KEYTYPE_PLAY;break;
        case NEXT:k=NX_KEYTYPE_NEXT;break;
        case PREV:k=NX_KEYTYPE_PREVIOUS;break;
        default:return NO;
    }
    BOOL media=(a==MEDIA||a==PLAY||a==NEXT||a==PREV);
    if(media&&![mediaPreference isEqualToString:@"system"])ok=playerAction(a,direction);
    else if(!ok&&k>=0)ok=sendSpecialKey(k);
    if(ok&&!verboseAction&&!(reportedActions&(1u<<(unsigned)a))){
        reportedActions|=1u<<(unsigned)a;
        printf("First action accepted: %s (verify the actual device response).\n",actionName(a).UTF8String);fflush(stdout);
    }
    if(!ok){
        unsigned bit=1u<<(unsigned)a;
        if(verboseAction||!(warnedActions&bit)){
            fprintf(stderr,"Action '%s' unavailable: hardware control unsupported, player not running/authorized, or event posting not granted. Other gestures remain active.\n",actionName(a).UTF8String);
            warnedActions|=bit;
        }
    }
    if(!verboseAction)showResult(a,direction,ok);
    return ok;
}

static void printCapabilities(void){
    printf("Native volume=%s; mute=%s; display=%s; keyboard=%s; system event posting=%s; media target=%s\n",
           directVolume(1,NO)?"available":"unavailable",
           directMute(NO)?"available":"unavailable",
           directBrightness(1,NO)?"available":"unavailable",
           directKeyboard(1,NO)?"available":"unavailable",
           CGPreflightPostEventAccess()?"authorized":"not authorized",
           mediaPreference.UTF8String);
    fflush(stdout);
}
static int frameCallback(Device d,const void *raw,int count,double ts,int frame) {
    (void)d;(void)ts;(void)frame;
    if(count<0||count>16||(!raw&&count))return 0;
    pthread_mutex_lock(&lock);
    int n=0;double x=0,y=0,now=clockNow();BOOL valid=YES;
    const unsigned char *bytes=raw;
    for(int i=0;i<count;i++){
        Contact p;memcpy(&p,bytes+i*sizeof(Contact),sizeof(Contact));
        if(p.state<0||p.state>7){valid=NO;break;}
        if(p.state!=3&&p.state!=4)continue;
        if(!isfinite(p.x)||!isfinite(p.y)||p.x<0||p.x>1||p.y<0||p.y>1){valid=NO;break;}
        n++;x+=p.x;y+=p.y;
    }
    if(!valid){gesture.blocked=true;pthread_mutex_unlock(&lock);return 0;}
    if(n){x/=n;y/=n;}
    if(probing&&(n!=lastProbeCount||(n&&now-lastPrint>.25))){
        printf("active=%d x=%.3f y=%.3f\n",n,x,y);fflush(stdout);lastPrint=now;lastProbeCount=n;
    }
    BOOL modifierOK=!config.shift||(CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState)&kCGEventFlagMaskShift);
    Result r=sample(&gesture,&config,n,x,y,now,modifierOK);
    pthread_mutex_unlock(&lock);
    if(r.action!=OFF&&!probing)dispatch_async(dispatch_get_main_queue(),^{@autoreleasepool {doAction(r.action,r.direction);}});
    if(r.action!=OFF&&probing)printf("gesture: %s %s\n",actionName(r.action).UTF8String,r.direction>0?"+":"-");
    return 0;
}
int main(int argc,const char *argv[]) {
    @autoreleasepool {
        NSString *file=argc>=2?@(argv[1]):[[NSBundle.mainBundle.bundlePath stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"config.conf"];
        NSString *mode=argc>=3?@(argv[2]):@"run";
        config=defaults();gesture=newGesture();
        if(!readConfig(file,&config))return 2;
        NSString *mediaFile=[[file stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"media-target.conf"];
        NSString *choice=[[NSString stringWithContentsOfFile:mediaFile encoding:NSUTF8StringEncoding error:NULL] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if([@[@"system",@"music",@"spotify"] containsObject:choice?:@""])mediaPreference=choice;
        NSString *hudFile=[[file stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"hud.conf"];
        NSString *hudChoice=[[NSString stringWithContentsOfFile:hudFile encoding:NSUTF8StringEncoding error:NULL] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        hudEnabled=![hudChoice isEqualToString:@"off"];
        if([mode isEqualToString:@"hud-preview"]){
            [NSApplication sharedApplication];[NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
            hudEnabled=YES;
            showFeedback(@"Volume",@"62%",@"Animation preview • no setting changed",.62,NO);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),dispatch_get_main_queue(),^{[NSApp terminate:nil];});
            [NSApp run];return 0;
        }
        if([mode isEqualToString:@"check"]){puts("Configuration OK");return 0;}
        if([mode isEqualToString:@"diagnose"]){printCapabilities();return 0;}
        if([mode isEqualToString:@"authorize"]){
            [NSApplication sharedApplication];
            [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
            BOOL granted=CGPreflightPostEventAccess()||CGRequestPostEventAccess();
            NSAlert *alert=[[NSAlert alloc] init];
            alert.messageText=granted?@"Event posting is authorized":@"Event posting is not authorized yet";
            alert.informativeText=granted?@"Restart EdgePilot and test media keys.":@"Hardware gestures can still work. You can choose Music or Spotify automation instead of granting broad access.";
            [NSApp activateIgnoringOtherApps:YES];[alert runModal];
            return granted?0:3;
        }
        probing=[mode isEqualToString:@"probe"];
        if([mode isEqualToString:@"test"]){
            if(argc<4)return 2;Action a=parseAction(@(argv[3]));if((int)a<0||a==OFF)return 2;
            [NSApplication sharedApplication];[NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
            verboseAction=YES;
            return doAction(a,argc>=5&&!strcmp(argv[4],"down")?-1:1)?0:5;
        }
        if(!probing&&![mode isEqualToString:@"run"])return 2;
        // A single real gesture process. Probe never sends actions.
        if(!probing){
            NSString *lockFile=[[file stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"engine.lock"];
            int fd=open(lockFile.fileSystemRepresentation,O_CREAT|O_RDWR,0600);
            if(fd<0||flock(fd,LOCK_EX|LOCK_NB)!=0){fprintf(stderr,"Another EdgePilot run is active or the lock is unavailable.\n");return 6;}
            // Keep the descriptor open during the lifetime of the engine.
        }
        void *framework=dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport",RTLD_LAZY|RTLD_LOCAL);
        if(!framework){fprintf(stderr,"MultitouchSupport is unavailable on this macOS build.\n");return 4;}
        CreateList createList=(CreateList)dlsym(framework,"MTDeviceCreateList");
        CreateDefault createDefault=(CreateDefault)dlsym(framework,"MTDeviceCreateDefault");
        IsBuiltIn builtIn=(IsBuiltIn)dlsym(framework,"MTDeviceIsBuiltIn");
        RegisterFrame reg=(RegisterFrame)dlsym(framework,"MTRegisterContactFrameCallback");
        StartDevice start=(StartDevice)dlsym(framework,"MTDeviceStart");
        if(!reg||!start){fprintf(stderr,"Trackpad functions are unavailable.\n");return 4;}
        if(createList&&builtIn){
            retainedList=createList();
            if(retainedList)for(CFIndex i=0;i<CFArrayGetCount(retainedList);i++){
                Device candidate=CFArrayGetValueAtIndex(retainedList,i);
                if(builtIn(candidate)){device=candidate;break;}
            }
        }
        if(!device&&createDefault)device=createDefault();
        if(!device){fprintf(stderr,"No supported trackpad detected.\n");return 4;}
        // Initialize AppKit before sending native media-key events.
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:probing?NSApplicationActivationPolicyProhibited:NSApplicationActivationPolicyAccessory];
        if(!probing){printf("EdgePilot 1.2 startup: event posting=%s; media target=%s; hardware controls tested on first gesture.\n",CGPreflightPostEventAccess()?"authorized":"not authorized",mediaPreference.UTF8String);fflush(stdout);}
        reg(device,frameCallback);start(device,0);
        printf("EdgePilot %s. %s\n",probing?"probe":"running",probing?"Touch coordinates are printed locally; no key events will be posted.":"Press Ctrl+C to stop if running in Terminal.");
        fflush(stdout);
        [NSApp run];
    }return 0;
}
EDGEPILOT_NATIVE_V12
cat > "$BUILD/edgepilot" <<'EDGEPILOT_CLI_V12'
#!/bin/bash
set -euo pipefail
umask 077
APP="$HOME/Library/Application Support/EdgePilot"
BUNDLE="$APP/EdgePilot.app"
ENGINE="$BUNDLE/Contents/MacOS/edgepilot-engine"
CONFIG="$APP/config.conf"
LABEL="local.edgepilot.gestures"
DOMAIN="gui/$(id -u)"
SERVICE="$DOMAIN/$LABEL"
PLIST="$APP/service.plist"
LOGIN_PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
check(){ "$ENGINE" "$CONFIG" check; }
stop(){ launchctl bootout "$SERVICE" >/dev/null 2>&1 || true; }
status(){
  local job state pid
  if ! job="$(launchctl print "$SERVICE" 2>/dev/null)"; then echo "Not loaded"; return 1; fi
  state="$(printf '%s\n' "$job" | awk '/^[[:space:]]*state = /{print;exit}')"
  pid="$(printf '%s\n' "$job" | awk '/^[[:space:]]*pid = /{print;exit}')"
  printf '%s\n' "$state" "$pid"
  printf '%s\n' "$job" | awk '/last exit code = /{print;exit}'
  [[ "$state" == *"state = running" && -n "$pid" ]]
}
start(){
  check
  if launchctl print "$SERVICE" >/dev/null 2>&1; then
    launchctl kickstart "$SERVICE" || true
  elif [[ -f "$LOGIN_PLIST" ]]; then launchctl bootstrap "$DOMAIN" "$LOGIN_PLIST"
  else launchctl bootstrap "$DOMAIN" "$PLIST"; fi
  sleep 3
  if status; then echo "EdgePilot background process running. Test a physical edge gesture."
  else echo "EdgePilot did not stay running. Recent diagnostics:"; tail -n 8 "$APP/edgepilot-error.log" 2>/dev/null || true; return 1; fi
}
case "${1:-help}" in
 run) check; exec "$ENGINE" "$CONFIG" run;;
 probe) check; echo "Probe mode posts no keys. Press Ctrl+C to stop."; exec "$ENGINE" "$CONFIG" probe;;
 test) shift; exec "$ENGINE" "$CONFIG" test "$@";;
 check) check;;
 start) start;;
 stop) stop; echo "Background service stopped. A foreground run must be stopped with Ctrl+C.";;
 restart) stop; start;;
 status) status;;
 verify) status || true; echo "Login startup: $([[ -f "$LOGIN_PLIST" ]] && echo enabled || echo disabled)"; echo "Recent background startup/actions:"; tail -n 15 "$APP/edgepilot.log" "$APP/edgepilot-error.log" 2>/dev/null || true;;
 hud-preview) exec "$ENGINE" "$CONFIG" hud-preview;;
 hud)
  case "${2:-}" in
    on|off) printf '%s\n' "$2" > "$APP/hud.conf"; echo "HUD $2. Restart EdgePilot to apply.";;
    *) echo "Usage: edgepilot hud on|off"; exit 2;;
  esac;;
 diagnose) exec "$ENGINE" "$CONFIG" diagnose;;
 authorize-media) open -n "$BUNDLE" --args "$CONFIG" authorize;;
 media-app)
  case "${2:-}" in
    music|spotify|system) printf '%s\n' "$2" > "$APP/media-target.conf"; echo "Media target saved: $2. Restart to apply. Player must be running; approve target-specific Automation if asked.";;
    *) echo "Usage: edgepilot media-app system|music|spotify"; exit 2;;
  esac;;
 logs) tail -n 25 "$APP/edgepilot.log" "$APP/edgepilot-error.log" 2>/dev/null || true;;
 settings) cat "$CONFIG";;
 edit) /usr/bin/nano "$CONFIG"; check; echo "Run edgepilot restart, or stop and rerun your foreground process.";;
 set)
  [[ $# -eq 3 ]] || { echo "Usage: edgepilot set KEY VALUE"; exit 2; }
  key="$2"; value="$3"
  [[ "$key" =~ ^[a-z_]+$ && "$value" =~ ^[a-z0-9.]+$ ]] || { echo "Invalid key/value"; exit 2; }
  temp="$(mktemp "$APP/config.XXXXXX")"
  trap 'rm -f "$temp"' EXIT
  awk -v key="$key" -v value="$value" 'BEGIN{found=0} $0 ~ "^"key"=" {print key"="value;found=1;next} {print} END{if(!found) print key"="value}' "$CONFIG" > "$temp"
  "$ENGINE" "$temp" check
  mv "$temp" "$CONFIG"
  echo "Saved $key=$value. Restart a running EdgePilot process to apply."
  ;;
 autostart)
  case "${2:-}" in
   on) stop; mkdir -p "$HOME/Library/LaunchAgents"; cp "$PLIST" "$LOGIN_PLIST"; start;;
   off) stop; rm -f "$LOGIN_PLIST"; echo "Login startup disabled, background service stopped.";;
   *) echo "Usage: edgepilot autostart on|off"; exit 2;;
  esac;;
 folder) open "$APP";;
 size) du -sh "$APP" "$HOME/.local/bin/edgepilot";;
 uninstall)
  stop; rm -f "$LOGIN_PLIST"
  echo "Remove the EdgePilot folder and CLI? Type YES to confirm."
  read -r answer
  if [[ "$answer" == YES ]]; then rm -rf -- "$APP"; rm -f "$HOME/.local/bin/edgepilot"; echo "Removed EdgePilot. Revoke its Accessibility permission in System Settings if present."; fi
  ;;
 help|*)
  cat <<'HELP'
EdgePilot — physical trackpad edge controls
  edgepilot probe              Test trackpad recognition; no actions
  edgepilot test volume up     Test an individual native media key
  edgepilot test brightness down
  edgepilot test keyboard up   Hardware/macOS support may vary
  edgepilot run                Run in Terminal; Ctrl+C stops
  edgepilot start / stop       Run or stop in the background
  edgepilot status / logs      Check background operation
  edgepilot hud-preview       Preview animation without changing settings
  edgepilot hud on|off         Enable or disable animation (restart)
  edgepilot verify / diagnose  Background log / read-only foreground capability test
  edgepilot media-app music    Optional targeted Music (or spotify/system) control
  edgepilot authorize-media    Explicit OS request for system media-key posting
  edgepilot settings / edit    View or edit configuration
  edgepilot set right volume   Set option; restart to apply
  edgepilot set step 0.03      Increase sensitivity
  edgepilot set modifier shift Require Shift for gestures
  edgepilot set fingers 2      Try two-finger gesture mode
  edgepilot autostart on|off   Optional login startup
  edgepilot folder / size      Inspect installation and actual disk use
  edgepilot uninstall          Remove after confirmation
HELP
  ;;
esac
EDGEPILOT_CLI_V12
# Preserve the original application bundle identity and arguments; add player-consent explanation.
P="$BUILD/EdgePilot.app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 1.2' "$P"
/usr/libexec/PlistBuddy -c 'Set :CFBundleShortVersionString 1.2' "$P"
/usr/libexec/PlistBuddy -c 'Delete :NSAppleEventsUsageDescription' "$P" 2>/dev/null || true
/usr/libexec/PlistBuddy -c 'Add :NSAppleEventsUsageDescription string EdgePilot uses your chosen music player to perform play pause and track switching only.' "$P"
/usr/bin/plutil -lint "$P"
xcrun clang -std=gnu11 -O2 -fobjc-arc -fblocks -mmacosx-version-min=13.0 \
 -framework Foundation -framework AppKit -framework ApplicationServices -framework IOKit \
 -framework CoreAudio -framework AudioToolbox \
 "$BUILD/native.m" -o "$BUILD/EdgePilot.app/Contents/MacOS/edgepilot-engine"
/usr/bin/codesign --force --sign - "$BUILD/EdgePilot.app"
/usr/bin/codesign --verify --strict "$BUILD/EdgePilot.app"
"$BUILD/EdgePilot.app/Contents/MacOS/edgepilot-engine" "$BUILD/config.conf" check
bash -n "$BUILD/edgepilot"
# Make sure gesture configuration was not edited during compilation.
[[ "$(shasum -a 256 "$CFG" | awk '{print $1}')" == "$BEFORE" ]] || { echo "Config changed during build; retry."; exit 1; }
stop_old
mkdir "$BACKUP"
/usr/bin/ditto "$BUNDLE" "$BACKUP/EdgePilot.app"
cp -p "$APP/native.m" "$APP/service.plist" "$CFG" "$BACKUP/"
cp -p "$CLI" "$BACKUP/edgepilot"
if [[ -f "$LOGIN" ]]; then cp -p "$LOGIN" "$BACKUP/login.plist"; fi
echo "Original build backed up."
# Prepare the replacement; rollback is available if this stage fails.
rm -rf -- "$BUNDLE"
mv "$BUILD/EdgePilot.app" "$BUNDLE"
cp "$BUILD/native.m" "$APP/native.m"
cp "$BUILD/edgepilot" "$CLI"
chmod 700 "$CLI"
verify_config
AFTER="$(shasum -a 256 "$CFG" | awk '{print $1}')"
[[ "$BEFORE" == "$AFTER" ]] || { echo "Unexpected config change; inspect backup before continuing."; exit 1; }
echo "Config checksum unchanged: $AFTER"
# Retain old logs in backup and begin a clean diagnostic log.
for file in edgepilot.log edgepilot-error.log; do
  if [[ -f "$APP/$file" ]]; then mv "$APP/$file" "$BACKUP/$file"; fi
done
echo "Enabling automatic startup. No permission reset is performed."
if "$CLI" autostart on; then
  "$CLI" verify
  echo "Test the right-edge volume slide now. The click-through HUD should appear on recognized gestures. Use edgepilot hud-preview to test the animation without changing a setting."
else
  "$CLI" verify
  echo "Repair installed but background startup failed. Share this fresh output; do not change privacy settings."
  exit 1
fi
