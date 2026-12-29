#!/bin/bash
# EdgePilot local installer; no downloads, sudo, telemetry or external services.
set -euo pipefail
umask 077
if [[ "$(uname -s)" != Darwin ]]; then echo "This installer must be run on macOS."; exit 1; fi
if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find clang >/dev/null 2>&1; then
  echo "Apple Command Line Tools required. If you choose to install them, run:"
  echo "    xcode-select --install"
  echo "They may require significant storage. Re-run this installer when complete."
  exit 1
fi
APP="$HOME/Library/Application Support/EdgePilot"
BUNDLE="$APP/EdgePilot.app"
BIN="$HOME/.local/bin"
BUILD="$(mktemp -d)"
trap 'rm -rf -- "$BUILD"' EXIT
echo "Building the native EdgePilot utility on your Mac…"
cat > "$BUILD/gesture.h" <<'EDGEPILOT_C_HEADER'
#ifndef EDGEPILOT_GESTURE_H
#define EDGEPILOT_GESTURE_H
#include <math.h>
#include <stdbool.h>
#include <string.h>

typedef enum { OFF, VOL, BRIGHT, KEYLIGHT, MEDIA, MUTE, PLAY, NEXT, PREV } Action;
typedef enum { LEFT, RIGHT, TOP, BOTTOM, NW, NE, SW, SE, NO_ZONE } Zone;
typedef struct {
    Action mapping[8];
    double edge, corner, step, arm, repeat, tapTime, doubleTime;
    int fingers;
    bool shift;
} Config;
typedef struct {
    bool inGesture, blocked, armed;
    Zone zone, lastTapZone;
    double x0, y0, initialTime, lastAxis, lastEmit, lastTap, maxMotion;
} Gesture;
typedef struct { Action action; int direction; } Result;
static inline Config defaults(void) {
    return (Config){{BRIGHT,VOL,KEYLIGHT,MEDIA,OFF,MUTE,OFF,PLAY},.10,.115,.05,.035,.10,.22,.36,1,false};
}
static inline Gesture newGesture(void) {
    Gesture g={0}; g.zone=g.lastTapZone=NO_ZONE; g.lastTap=-100; g.lastEmit=-100; return g;
}
static inline Zone zoneAt(const Config *c,double x,double y) {
    bool left=x<=c->corner, right=x>=1-c->corner;
    bool top=y>=1-c->corner, bottom=y<=c->corner;
    if(left&&top)return NW;
    if(right&&top)return NE;
    if(left&&bottom)return SW;
    if(right&&bottom)return SE;
    if(x<=c->edge)return LEFT;
    if(x>=1-c->edge)return RIGHT;
    if(y>=1-c->edge)return TOP;
    if(y<=c->edge)return BOTTOM;
    return NO_ZONE;
}
static inline bool nearEdge(const Config *c,Zone z,double x,double y) {
    double limit=c->edge+.045;
    switch(z){case LEFT:return x<=limit;case RIGHT:return x>=1-limit;case TOP:return y>=1-limit;case BOTTOM:return y<=limit;default:return false;}
}
static inline bool isSlide(Action a) {return a==VOL||a==BRIGHT||a==KEYLIGHT||a==MEDIA;}
static inline Result sample(Gesture *g,const Config *c,int n,double x,double y,double t,bool modifierOK) {
    Result no={OFF,0};
    if(n==0) {
        if(g->inGesture && !g->blocked && g->zone>=NW && g->zone<=SE && g->maxMotion<.025 && t-g->initialTime<=c->tapTime) {
            Action a=c->mapping[g->zone];
            if(a!=OFF && !isSlide(a) && g->lastTapZone==g->zone && t-g->lastTap<=c->doubleTime && t-g->lastTap>=.045) {
                g->lastTapZone=NO_ZONE;g->lastTap=-100;g->inGesture=false;g->blocked=false;
                return (Result){a,1};
            }
            g->lastTapZone=g->zone;g->lastTap=t;
        } else if(g->inGesture || g->blocked) {
            g->lastTapZone=NO_ZONE;g->lastTap=-100;
        }
        g->inGesture=false;g->blocked=false;g->armed=false;g->zone=NO_ZONE;return no;
    }
    if(g->blocked)return no;
    if(!g->inGesture && n<c->fingers && modifierOK)return no;
    if(n!=c->fingers||!modifierOK||!isfinite(x)||!isfinite(y)||x<0||x>1||y<0||y>1) {g->blocked=true;return no;}
    if(!g->inGesture) {
        g->inGesture=true;g->armed=false;g->zone=zoneAt(c,x,y);g->x0=x;g->y0=y;g->initialTime=t;g->maxMotion=0;g->lastEmit=-100;
        g->lastAxis=(g->zone==LEFT||g->zone==RIGHT)?y:x;
        if(g->zone==NO_ZONE||c->mapping[g->zone]==OFF)g->blocked=true;
        return no;
    }
    double dx=x-g->x0,dy=y-g->y0;
    g->maxMotion=fmax(g->maxMotion,hypot(dx,dy));
    if(g->zone>=NW && g->zone<=SE) {
        if(g->maxMotion>.035)g->blocked=true;
        return no;
    }
    if(!nearEdge(c,g->zone,x,y)) {g->blocked=true;return no;}
    bool vert=g->zone==LEFT||g->zone==RIGHT;
    double axis=vert?y:x, along=vert?dy:dx,cross=vert?dx:dy;
    Action a=c->mapping[g->zone];
    if(!isSlide(a)){g->blocked=true;return no;}
    if(!g->armed) {
        if(fabs(cross)>.045 && fabs(cross)>fabs(along)){g->blocked=true;return no;}
        if(fabs(along)<c->arm||fabs(along)<fabs(cross)*1.5)return no;
        g->armed=true;
    }
    double delta=axis-g->lastAxis;
    if(fabs(delta)<c->step || t-g->lastEmit<c->repeat)return no;
    g->lastAxis=axis;g->lastEmit=t;
    if(a==MEDIA)g->blocked=true;
    return (Result){a,delta>0?1:-1};
}
#endif
EDGEPILOT_C_HEADER
cat > "$BUILD/native.m" <<'EDGEPILOT_OBJC'
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hidsystem/ev_keymap.h>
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
static BOOL accessible(BOOL prompt){
    NSDictionary *options=@{(__bridge NSString *)kAXTrustedCheckOptionPrompt:@(prompt)};
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)options);
}
static void sendSpecialKey(int key) {
    for(int down=1;down>=0;down--){
        NSInteger flags=down?0xa00:0xb00;
        NSEvent *e=[NSEvent otherEventWithType:NSEventTypeSystemDefined location:NSZeroPoint
            modifierFlags:(NSEventModifierFlags)flags timestamp:0 windowNumber:0 context:nil
            subtype:8 data1:((key<<16)|flags) data2:-1];
        if(e.CGEvent)CGEventPost(kCGHIDEventTap,e.CGEvent);
    }
}
static void doAction(Action a,int direction) {
    int k=-1;BOOL up=direction>0;
    switch(a){
        case VOL:k=up?NX_KEYTYPE_SOUND_UP:NX_KEYTYPE_SOUND_DOWN;break;
        case BRIGHT:k=up?NX_KEYTYPE_BRIGHTNESS_UP:NX_KEYTYPE_BRIGHTNESS_DOWN;break;
        case KEYLIGHT:k=up?NX_KEYTYPE_ILLUMINATION_UP:NX_KEYTYPE_ILLUMINATION_DOWN;break;
        case MEDIA:k=up?NX_KEYTYPE_NEXT:NX_KEYTYPE_PREVIOUS;break;
        case MUTE:k=NX_KEYTYPE_MUTE;break;
        case PLAY:k=NX_KEYTYPE_PLAY;break;
        case NEXT:k=NX_KEYTYPE_NEXT;break;
        case PREV:k=NX_KEYTYPE_PREVIOUS;break;
        default:return;
    }
    sendSpecialKey(k);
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
    if(r.action!=OFF&&!probing)dispatch_async(dispatch_get_main_queue(),^{doAction(r.action,r.direction);});
    if(r.action!=OFF&&probing)printf("gesture: %s %s\n",actionName(r.action).UTF8String,r.direction>0?"+":"-");
    return 0;
}
int main(int argc,const char *argv[]) {
    @autoreleasepool {
        if(argc<3){fprintf(stderr,"Usage: engine CONFIG run|probe|check|test ACTION [up|down]\n");return 2;}
        config=defaults();gesture=newGesture();
        if(!readConfig(@(argv[1]),&config))return 2;
        NSString *mode=@(argv[2]);
        if([mode isEqualToString:@"check"]){puts("Configuration OK");return 0;}
        probing=[mode isEqualToString:@"probe"];
        if(!probing&&!accessible(YES)){
            fprintf(stderr,"Accessibility permission required. In System Settings > Privacy & Security > Accessibility, enable EdgePilot or Terminal if prompted, then try again.\n");return 3;
        }
        if([mode isEqualToString:@"test"]){
            if(argc<4)return 2;Action a=parseAction(@(argv[3]));if((int)a<0||a==OFF)return 2;
            doAction(a,argc>=5&&!strcmp(argv[4],"down")?-1:1);puts("Requested media-key event.");return 0;
        }
        if(!probing&&![mode isEqualToString:@"run"])return 2;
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
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        reg(device,frameCallback);start(device,0);
        printf("EdgePilot %s. %s\n",probing?"probe":"running",probing?"Touch coordinates are printed locally; no key events will be posted.":"Press Ctrl+C to stop if running in Terminal.");
        fflush(stdout);
        [NSApp run];
    }return 0;
}
EDGEPILOT_OBJC
cat > "$BUILD/config.conf" <<'EDGEPILOT_CONFIG'
# EdgePilot configuration. Restart after changing values.
# Edges: volume, brightness, keyboard, media, off.
# Corners: mute, play, next, previous, off.
left=brightness
right=volume
top=keyboard
bottom=media
top_left=off
top_right=mute
bottom_left=off
bottom_right=play
# Normalized trackpad coordinates: 0.10 means outer 10%.
edge_width=0.10
corner_width=0.115
# Smaller step = more adjustments for the same travel (0.02–0.18).
step=0.05
arm_distance=0.035
repeat_interval=0.10
# 1 finger is default. Try 2 fingers or require Shift for fewer accidents.
fingers=1
modifier=none
tap_time=0.22
double_tap_interval=0.36
EDGEPILOT_CONFIG
cat > "$BUILD/edgepilot" <<'EDGEPILOT_WRAPPER'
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
start(){
  check
  if launchctl print "$SERVICE" >/dev/null 2>&1; then
    launchctl kickstart "$SERVICE" || true
  elif [[ -f "$LOGIN_PLIST" ]]; then launchctl bootstrap "$DOMAIN" "$LOGIN_PLIST"
  else launchctl bootstrap "$DOMAIN" "$PLIST"; fi
  sleep 1
  echo "Background service requested. Check status and logs to verify that it is running."
}
case "${1:-help}" in
 run) check; exec "$ENGINE" "$CONFIG" run;;
 probe) check; echo "Probe mode posts no keys. Press Ctrl+C to stop."; exec "$ENGINE" "$CONFIG" probe;;
 test) shift; exec "$ENGINE" "$CONFIG" test "$@";;
 check) check;;
 start) start;;
 stop) stop; echo "Background service stopped. A foreground run must be stopped with Ctrl+C.";;
 restart) stop; start;;
 status) launchctl print "$SERVICE" 2>/dev/null | grep -E 'state =|pid =|last exit code =|program =' || echo "Not loaded";;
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
EDGEPILOT_WRAPPER
mkdir -p "$BUILD/EdgePilot.app/Contents/MacOS"
cat > "$BUILD/EdgePilot.app/Contents/Info.plist" <<'INFO'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>edgepilot-engine</string>
<key>CFBundleIdentifier</key><string>local.edgepilot.gestures</string>
<key>CFBundleName</key><string>EdgePilot</string>
<key>CFBundleDisplayName</key><string>EdgePilot</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1.0</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
INFO
xcrun clang -std=gnu11 -O2 -fobjc-arc -fblocks -mmacosx-version-min=13.0 \
 -framework Foundation -framework AppKit -framework ApplicationServices -framework IOKit \
 "$BUILD/native.m" -o "$BUILD/EdgePilot.app/Contents/MacOS/edgepilot-engine"
/usr/bin/codesign --force --sign - "$BUILD/EdgePilot.app"
"$BUILD/EdgePilot.app/Contents/MacOS/edgepilot-engine" "$BUILD/config.conf" check
# Stop only this utility's job, never any other application.
launchctl bootout "gui/$(id -u)/local.edgepilot.gestures" 2>/dev/null || true
mkdir -p "$APP" "$BIN"
chmod 700 "$APP"
if [[ -e "$BUNDLE" ]]; then
  # Build has already succeeded. Preserve the configuration and replace our own bundle only.
  rm -rf -- "$BUNDLE"
fi
mv "$BUILD/EdgePilot.app" "$BUNDLE"
if [[ ! -f "$APP/config.conf" ]]; then cp "$BUILD/config.conf" "$APP/config.conf"; fi
cp "$BUILD/native.m" "$BUILD/gesture.h" "$APP/"
cp "$BUILD/edgepilot" "$BIN/edgepilot"
chmod 700 "$BIN/edgepilot"
# plist values safely encoded without requiring Python.
P="$APP/service.plist"
rm -f "$P"
/usr/libexec/PlistBuddy -c 'Add :Label string local.edgepilot.gestures' "$P"
/usr/libexec/PlistBuddy -c 'Add :ProgramArguments array' "$P"
/usr/libexec/PlistBuddy -c "Add :ProgramArguments:0 string '$BUNDLE/Contents/MacOS/edgepilot-engine'" "$P"
/usr/libexec/PlistBuddy -c "Add :ProgramArguments:1 string '$APP/config.conf'" "$P"
/usr/libexec/PlistBuddy -c 'Add :ProgramArguments:2 string run' "$P"
/usr/libexec/PlistBuddy -c 'Add :RunAtLoad bool true' "$P"
/usr/libexec/PlistBuddy -c "Add :StandardOutPath string '$APP/edgepilot.log'" "$P"
/usr/libexec/PlistBuddy -c "Add :StandardErrorPath string '$APP/edgepilot-error.log'" "$P"
if [[ -f "$HOME/Library/LaunchAgents/local.edgepilot.gestures.plist" ]]; then
    cp "$P" "$HOME/Library/LaunchAgents/local.edgepilot.gestures.plist"
fi
echo "Installed. No background process started automatically."
echo "Add this to the CURRENT Terminal session:"
echo '  export PATH="$HOME/.local/bin:$PATH"'
echo "Then run: edgepilot probe"
echo "After confirming touch coordinates, run: edgepilot test volume up"
echo "Then run: edgepilot run"
echo "Use System Settings > Privacy & Security > Accessibility to approve EdgePilot if asked."
echo "Do not disable SIP or Gatekeeper."
echo "Actual installation size:"
du -sh "$APP" "$BIN/edgepilot"
