#import "Trackpad.h"
#import <dlfcn.h>
#include <atomic>
#include <cmath>
#include <mutex>

// Private SPI. Load on demand so keyboard/Dock launching survive changes to it.
// Consume only four-contact geometry on the built-in trackpad. Nothing is saved.
namespace {
using Device = const void *;
struct Contact {
    int32_t frame;
    double timestamp;
    int32_t identity,phase,finger,hand;
    float x,y;
    unsigned char rest[56];
};
static_assert(sizeof(Contact)==96 && offsetof(Contact,x)==32);
using FrameFn = void(*)(Device,const Contact *,int,double,int);
struct TrackpadAPI {
    void *lib = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LOCAL|RTLD_LAZY);
    template<class T> T sym(const char *s) {return lib?reinterpret_cast<T>(dlsym(lib,s)):nullptr;}
    CFArrayRef (*list)() = sym<decltype(list)>("MTDeviceCreateList");
    bool (*builtIn)(Device) = sym<decltype(builtIn)>("MTDeviceIsBuiltIn");
    void (*add)(Device,FrameFn) = sym<decltype(add)>("MTRegisterContactFrameCallback");
    void (*remove)(Device,FrameFn) = sym<decltype(remove)>("MTUnregisterContactFrameCallback");
    int (*start)(Device,int) = sym<decltype(start)>("MTDeviceStart");
    int (*stop)(Device) = sym<decltype(stop)>("MTDeviceStop");
    bool (*running)(Device) = sym<decltype(running)>("MTDeviceIsRunning");
    bool valid() const {return list && builtIn && add && remove && start && stop && running;}
};
static TrackpadAPI& api() {static TrackpadAPI a;return a;}
std::atomic<Device> current{nullptr};
std::atomic_bool tracking{false};
std::mutex callbackLock;
void (^notify)(double,double,double);

void frame(Device dev,const Contact *contacts,int count,double,int) {
    if (dev!=current.load() || (count<4 && !tracking.load())) return;
    double sx=0,sy=0,s2=0;
    int n=0;
    if (contacts && count>=4 && count<=10) {
        for(int i=0;i<count;++i) {
            const auto &c=contacts[i];
            if (c.phase<3 || c.phase>5) continue;
            if (!(c.x>=-0.02 && c.x<=1.02 && c.y>=-0.02 && c.y<=1.02)) continue;
            double x=c.x,y=c.y*0.65;
            sx+=x; sy+=y; s2+=x*x+y*y; ++n;
        }
    }
    if (!tracking.exchange(n==4) && n!=4) return;
    double x=sx/4, y=sy/4;
    double radius=n==4 ? sqrt(fmax(0,s2/4-x*x-y*y)) : 0;
    std::lock_guard guard(callbackLock);
    if (notify && dev==current.load()) notify(radius,x,y);
}
}

void LDStopPinch(void) {
    Device dev=current.exchange(nullptr);
    if(!dev) return;
    {
        std::lock_guard guard(callbackLock);
        notify=nil;
        tracking=false;
    }
    api().remove(dev,frame);
    api().stop(dev);
    CFRelease(dev);
}

BOOL LDStartPinch(void (^callback)(double,double,double)) {
    LDStopPinch();
    auto &a=api();
    if (!a.valid()) return NO;
    CFArrayRef devices=a.list();
    if (!devices) return NO;
    for (CFIndex i=0;i<CFArrayGetCount(devices);++i) {
        auto dev=CFArrayGetValueAtIndex(devices,i);
        if (!dev || !a.builtIn(dev)) continue;
        CFRetain(dev);
        {
            std::lock_guard guard(callbackLock);
            notify=[callback copy];
            current=dev;
        }
        a.add(dev,frame);
        a.start(dev,0);
        if (a.running(dev)) break;
        LDStopPinch();
    }
    CFRelease(devices);
    return current.load()!=nullptr;
}
