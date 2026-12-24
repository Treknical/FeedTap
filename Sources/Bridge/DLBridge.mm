// FeedTap — DeckLink Obj-C++ bridge.
//
// The DeckLink SDK is pure C++ (COM-style IUnknown refcounting on macOS, backed
// by a CFPlugin that Desktop Video installs at /Library/Frameworks/DeckLinkAPI.framework).
// This file compiles the SDK's `DeckLinkAPIDispatch.cpp` and the C++ interface
// calls into the app; Swift sees a plain Obj-C surface via DLBridge.h.
//
// Thread model: DeckLink delivers frames on its internal thread. We hand them
// to our delegate on a dedicated serial dispatch queue. The delegate must
// finish using the bytes before returning — we copy on the DeckLink thread
// into a reusable ring buffer so the SDK's frame object can be released
// immediately.

#import "DLBridge.h"
#import <Foundation/Foundation.h>

NSNotificationName const DLDiagnosticNotification = @"DLDiagnosticNotification";

// Log to NSLog, append to ~/Library/Logs/FeedTap.log, and post a notification
// so the app UI can show the message. Call from any thread.
static void sdiLogRaw(NSString *msg);
static void sdiLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1,2);
static void sdiLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    sdiLogRaw(msg);
}
extern "C" void DLDiagnosticLog(NSString *msg) { sdiLogRaw(msg); }

static void sdiLogRaw(NSString *msg) {
    NSLog(@"[feedtap] %@", msg);
    static dispatch_once_t once;
    static NSString *logPath;
    dispatch_once(&once, ^{
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        logPath = [dir stringByAppendingPathComponent:@"FeedTap.log"];
    });
    static dispatch_queue_t q;
    static dispatch_once_t qonce;
    dispatch_once(&qonce, ^{ q = dispatch_queue_create("dev.iantech.feedtap.log", DISPATCH_QUEUE_SERIAL); });
    NSString *stamped = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg];
    dispatch_async(q, ^{
        FILE *f = fopen(logPath.fileSystemRepresentation, "a");
        if (f) { fputs(stamped.UTF8String, f); fclose(f); }
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter]
            postNotificationName:DLDiagnosticNotification object:nil
                        userInfo:@{@"msg": msg}];
    });
}

#include "DeckLinkAPI.h"
// Older IIDs so we can fall back if the installed Desktop Video framework
// predates our build SDK (16.6) and doesn't recognise the current IID.
#include "DeckLinkAPIVideoInput_v10_11.h"
#include "DeckLinkAPIVideoInput_v11_4.h"
#include "DeckLinkAPIVideoInput_v11_5_1.h"
#include "DeckLinkAPIVideoInput_v14_2_1.h"
#include "DeckLinkAPIVideoInput_v15_3_1.h"
#include "DeckLinkAPIVideoOutput_v10_11.h"
#include "DeckLinkAPIVideoOutput_v11_4.h"
#include "DeckLinkAPIVideoOutput_v14_2_1.h"
#include "DeckLinkAPIVideoOutput_v15_3_1.h"
#include <atomic>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

#pragma mark - utilities

static std::string cfToStd(CFStringRef s) {
    if (!s) return "";
    CFIndex len = CFStringGetLength(s);
    CFIndex max = CFStringGetMaximumSizeForEncoding(len, kCFStringEncodingUTF8) + 1;
    std::string out(max, '\0');
    if (CFStringGetCString(s, &out[0], max, kCFStringEncodingUTF8)) {
        out.resize(strlen(out.c_str()));
        return out;
    }
    return "";
}

static NSString *nsFromCF(CFStringRef s) {
    return s ? [NSString stringWithString:(__bridge NSString *)s] : nil;
}

template <typename T> static void safeRelease(T*& p) { if (p) { p->Release(); p = nullptr; } }

#pragma mark - DLDeviceInfo

@implementation DLDeviceInfo
@end

#pragma mark - private helpers forward-declared

@class DLManager;
static NSArray<NSString *> *connectionNames(IDeckLink *dev, bool input);
static int64_t nthConnectionBit(IDeckLink *dev, bool input, int index);

// Physical-device identifier. Some BMD devices (profile-based) enumerate as
// multiple IDeckLink pointers — one may support only input, another only
// output — all sharing the same topological ID. We use this to find the
// sibling that actually supports the direction the caller asked for.
static int64_t topologicalID(IDeckLink *dev) {
    if (!dev) return 0;
    IDeckLinkProfileAttributes *attrs = nullptr;
    if (dev->QueryInterface(IID_IDeckLinkProfileAttributes, (void **)&attrs) != S_OK || !attrs) {
        return 0;
    }
    int64_t id_ = 0;
    attrs->GetInt(BMDDeckLinkTopologicalID, &id_);
    attrs->Release();
    return id_;
}

// Return the IDeckLink pointer among `pool` that shares `chosen`'s topological
// ID AND successfully QueryInterface's `iid`. Prefers `chosen` itself if it
// matches. Returns nullptr if none in the group supports the interface.
// Caller must Release() the returned interface-pointed object (via the out
// param pattern) — here we return the raw IDeckLink and let the caller do
// QueryInterface again, so no extra refcount bookkeeping is needed.
// Historical IIDs for IDeckLinkInput / IDeckLinkOutput. The IID changes each
// time BMD cuts a new SDK major version, even when the method vtable is
// unchanged. If the installed Desktop Video framework on the target machine
// is older than our build SDK (16.6), QueryInterface for the current IID
// returns E_NOINTERFACE and we have to try the version the framework knows.
// The framework hands back a pointer to the same underlying object; the
// methods we call (SetCallback / EnableVideoInput / StartStreams /
// StopStreams / DisableVideoInput for input, and EnableVideoOutput /
// StartScheduledPlayback / ScheduleVideoFrame / etc. for output) have been
// at the same vtable slots since 10.x, so the cast is safe for our usage.
// REFIID on macOS is `const CFUUIDBytes&`, so we can't put IID values in a
// plain array — use an array of pointers to the per-version IID globals and
// dereference when passing to QueryInterface.
static const CFUUIDBytes *const kInputIIDs[] = {
    &IID_IDeckLinkInput,
    &IID_IDeckLinkInput_v15_3_1,
    &IID_IDeckLinkInput_v14_2_1,
    &IID_IDeckLinkInput_v11_5_1,
    &IID_IDeckLinkInput_v11_4,
    &IID_IDeckLinkInput_v10_11,
};
static const CFUUIDBytes *const kOutputIIDs[] = {
    &IID_IDeckLinkOutput,
    &IID_IDeckLinkOutput_v15_3_1,
    &IID_IDeckLinkOutput_v14_2_1,
    &IID_IDeckLinkOutput_v11_4,
    &IID_IDeckLinkOutput_v10_11,
};
static constexpr size_t kInputIIDCount  = sizeof(kInputIIDs)  / sizeof(kInputIIDs[0]);
static constexpr size_t kOutputIIDCount = sizeof(kOutputIIDs) / sizeof(kOutputIIDs[0]);

static void *queryAnyVersion(IDeckLink *d, const CFUUIDBytes *const *iids, size_t n) {
    for (size_t i = 0; i < n; ++i) {
        void *out = nullptr;
        if (d->QueryInterface(*iids[i], &out) == S_OK && out) return out;
    }
    return nullptr;
}

static bool supportsInput(IDeckLink *d) {
    void *p = queryAnyVersion(d, kInputIIDs, kInputIIDCount);
    if (p) { ((IUnknown *)p)->Release(); return true; }
    return false;
}
static bool supportsOutput(IDeckLink *d) {
    void *p = queryAnyVersion(d, kOutputIIDs, kOutputIIDCount);
    if (p) { ((IUnknown *)p)->Release(); return true; }
    return false;
}
// Caller owns the returned pointer (must Release).
static IDeckLinkInput *acquireInput(IDeckLink *d) {
    return (IDeckLinkInput *)queryAnyVersion(d, kInputIIDs, kInputIIDCount);
}
static IDeckLinkOutput *acquireOutput(IDeckLink *d) {
    return (IDeckLinkOutput *)queryAnyVersion(d, kOutputIIDs, kOutputIIDCount);
}

static IDeckLink *resolveSubDeviceFor(IDeckLink *chosen,
                                      const std::vector<IDeckLink *> &pool,
                                      bool wantInput)
{
    if (!chosen) return nullptr;
    auto tryIt = [&](IDeckLink *d) {
        return wantInput ? supportsInput(d) : supportsOutput(d);
    };
    if (tryIt(chosen)) return chosen;
    // Prefer siblings sharing the same topological ID.
    int64_t topo = topologicalID(chosen);
    if (topo != 0) {
        for (auto *d : pool) {
            if (d == chosen) continue;
            if (topologicalID(d) == topo && tryIt(d)) return d;
        }
    }
    // Last-resort: scan the whole pool. Safe when there's only one physical
    // device; a reasonable guess otherwise.
    for (auto *d : pool) {
        if (d == chosen) continue;
        if (tryIt(d)) return d;
    }
    return nullptr;
}

#pragma mark - InputCallback (C++ side)

class InputCallback : public IDeckLinkInputCallback {
public:
    InputCallback(DLManager *owner, dispatch_queue_t q) : owner_(owner), queue_(q) {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, LPVOID*) override { return E_NOINTERFACE; }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++ref_; }
    ULONG STDMETHODCALLTYPE Release() override {
        int32_t r = --ref_;
        if (r == 0) delete this;
        return r;
    }

    HRESULT STDMETHODCALLTYPE VideoInputFormatChanged(
        BMDVideoInputFormatChangedEvents,
        IDeckLinkDisplayMode *newMode,
        BMDDetectedVideoInputFormatFlags) override;

    HRESULT STDMETHODCALLTYPE VideoInputFrameArrived(
        IDeckLinkVideoInputFrame *frame,
        IDeckLinkAudioInputPacket *) override;

    void setInput(IDeckLinkInput *inp) { input_ = inp; }
    void setCurrentMode(BMDDisplayMode m) { currentMode_ = m; }

private:
    __weak DLManager *owner_;
    dispatch_queue_t queue_;
    IDeckLinkInput *input_ = nullptr; // not retained; outer owns
    BMDDisplayMode currentMode_ = bmdModeUnknown;
    std::atomic<int32_t> ref_{1};
};

#pragma mark - OutputCallback (C++ side)

class OutputCallback : public IDeckLinkVideoOutputCallback {
public:
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, LPVOID*) override { return E_NOINTERFACE; }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++ref_; }
    ULONG STDMETHODCALLTYPE Release() override {
        int32_t r = --ref_;
        if (r == 0) delete this;
        return r;
    }
    HRESULT STDMETHODCALLTYPE ScheduledFrameCompleted(IDeckLinkVideoFrame *frame,
                                                      BMDOutputFrameCompletionResult) override {
        if (frame) frame->Release();
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE ScheduledPlaybackHasStopped() override { return S_OK; }
private:
    std::atomic<int32_t> ref_{1};
};

#pragma mark - DLManager

@interface DLManager () {
    std::mutex _mutex;
    std::vector<IDeckLink *> _devices;         // every IDeckLink from the iterator (owns refs)
    std::vector<IDeckLink *> _logicalDevices;  // one representative per physical device (aliases into _devices)

    IDeckLinkInput *_input;
    InputCallback *_inputCb;
    dispatch_queue_t _frameQueue;

    IDeckLinkOutput *_output;
    OutputCallback *_outputCb;
    int64_t _outputFrameCount;
    BMDTimeValue _outputFrameDuration;
    BMDTimeScale _outputTimeScale;
    int _outputWidth;
    int _outputHeight;

    NSString *_loadError;
    BOOL _available;
}
@end

@implementation DLManager

+ (instancetype)shared {
    static DLManager *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[DLManager alloc] init]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _frameQueue = dispatch_queue_create("dev.iantech.feedtap.frames",
                                            DISPATCH_QUEUE_SERIAL);
        _outputTimeScale = 60000;
        _outputFrameDuration = 1001;
        [self enumerateDevices];
    }
    return self;
}

- (void)dealloc {
    [self stopCapture];
    [self stopOutput];
    std::lock_guard<std::mutex> lk(_mutex);
    for (auto *d : _devices) if (d) d->Release();
    _devices.clear();
}

- (BOOL)available { return _available; }
- (nullable NSString *)loadError { return _loadError; }

#pragma mark enumerate

- (void)enumerateDevices {
    for (auto *d : _devices) if (d) d->Release();
    _devices.clear();
    _logicalDevices.clear();

    IDeckLinkIterator *it = CreateDeckLinkIteratorInstance();
    if (!it) {
        _available = NO;
        _loadError = @"DeckLink framework not found. Install Blackmagic Desktop Video from blackmagicdesign.com.";
        return;
    }
    _available = YES;
    _loadError = nil;

    IDeckLink *d = nullptr;
    while (it->Next(&d) == S_OK) {
        _devices.push_back(d);
    }
    it->Release();

    // Collapse profile-split sub-devices (same topological ID) into one
    // logical entry. Devices with topo == 0 (older SDK / no attribute) are
    // treated as unique.
    std::vector<int64_t> seen;
    for (auto *dev : _devices) {
        int64_t topo = topologicalID(dev);
        if (topo != 0) {
            if (std::find(seen.begin(), seen.end(), topo) != seen.end()) continue;
            seen.push_back(topo);
        }
        _logicalDevices.push_back(dev);
    }

    // Report installed Desktop Video version so we can compare it against
    // our build SDK (16.6).
    IDeckLinkAPIInformation *apiInfo = CreateDeckLinkAPIInformationInstance();
    if (apiInfo) {
        CFStringRef ver = nullptr;
        apiInfo->GetString(BMDDeckLinkAPIVersion, &ver);
        sdiLog(@"Desktop Video API version: %@ (SDK-built=16.6)",
              ver ? (__bridge NSString *)ver : @"?");
        if (ver) CFRelease(ver);
        apiInfo->Release();
    } else {
        sdiLog(@"Desktop Video API version: (CreateDeckLinkAPIInformationInstance returned null)");
    }

    // Per-IID diagnostic dump. Visible in Console.app (filter "sdi-scope")
    // or in the Terminal when running the binary directly.
    const char *inputLabels[]  = { "16.6-current", "15.3.1", "14.2.1", "11.5.1", "11.4", "10.11" };
    const char *outputLabels[] = { "16.6-current", "15.3.1", "14.2.1", "11.4",   "10.11" };
    for (size_t i = 0; i < _devices.size(); ++i) {
        IDeckLink *d = _devices[i];
        CFStringRef nm = nullptr;
        d->GetDisplayName(&nm);
        NSMutableString *inHits  = [NSMutableString string];
        NSMutableString *outHits = [NSMutableString string];
        for (size_t k = 0; k < kInputIIDCount; ++k) {
            void *tmp = nullptr;
            if (d->QueryInterface(*kInputIIDs[k], &tmp) == S_OK && tmp) {
                [inHits appendFormat:@"%s%s", inHits.length ? "," : "", inputLabels[k]];
                ((IUnknown *)tmp)->Release();
            }
        }
        for (size_t k = 0; k < kOutputIIDCount; ++k) {
            void *tmp = nullptr;
            if (d->QueryInterface(*kOutputIIDs[k], &tmp) == S_OK && tmp) {
                [outHits appendFormat:@"%s%s", outHits.length ? "," : "", outputLabels[k]];
                ((IUnknown *)tmp)->Release();
            }
        }
        // Model name (hardware identifier, distinct from display name).
        CFStringRef mn = nullptr;
        d->GetModelName(&mn);
        // Attribute-based direction query — independent of IDeckLinkInput/Output
        // interface availability. If VideoInputConnections > 0 but input=[none]
        // above, that's a smoking gun: device knows it has input but no IDeckLinkInput
        // IID matches.
        int64_t inConns = -1, outConns = -1;
        IDeckLinkProfileAttributes *attrs = nullptr;
        if (d->QueryInterface(IID_IDeckLinkProfileAttributes, (void **)&attrs) == S_OK && attrs) {
            attrs->GetInt(BMDDeckLinkVideoInputConnections,  &inConns);
            attrs->GetInt(BMDDeckLinkVideoOutputConnections, &outConns);
            attrs->Release();
        }
        sdiLog(@"device[%zu] display=\"%@\" model=\"%@\" topo=0x%llx "
              @"input=[%@] output=[%@] attrInConns=0x%llx attrOutConns=0x%llx",
              i,
              nm ? (__bridge NSString *)nm : @"?",
              mn ? (__bridge NSString *)mn : @"?",
              (unsigned long long)topologicalID(d),
              inHits.length ? inHits : @"none",
              outHits.length ? outHits : @"none",
              (unsigned long long)inConns, (unsigned long long)outConns);
        if (nm) CFRelease(nm);
        if (mn) CFRelease(mn);
    }
    sdiLog(@"enumerated %zu raw / %zu logical devices; DeckLinkAPI framework present=%d",
          _devices.size(), _logicalDevices.size(), _available);
}

- (NSArray<DLDeviceInfo *> *)listDevices {
    std::lock_guard<std::mutex> lk(_mutex);
    [self enumerateDevices];

    NSMutableArray<DLDeviceInfo *> *out = [NSMutableArray array];
    for (auto *dev : _logicalDevices) {
        DLDeviceInfo *info = [[DLDeviceInfo alloc] init];
        CFStringRef name = nullptr;
        if (dev->GetDisplayName(&name) == S_OK && name) {
            info.name = nsFromCF(name);
            CFRelease(name);
        } else {
            info.name = @"DeckLink Device";
        }
        // Query capabilities from whichever sub-device in the topo group
        // actually supports that direction.
        IDeckLink *inDev  = resolveSubDeviceFor(dev, _devices, /*wantInput=*/true);
        IDeckLink *outDev = resolveSubDeviceFor(dev, _devices, /*wantInput=*/false);
        info.inputConnections  = inDev  ? connectionNames(inDev,  true)  : @[];
        info.outputConnections = outDev ? connectionNames(outDev, false) : @[];
        [out addObject:info];
    }
    return out;
}

#pragma mark capture

- (BOOL)startCaptureWithDeviceIndex:(NSInteger)deviceIdx
                    connectionIndex:(NSInteger)connectionIdx
                              error:(NSError **)error
{
    std::lock_guard<std::mutex> lk(_mutex);
    if (_input) {
        if (error) *error = [NSError errorWithDomain:@"DLBridge" code:1
                                            userInfo:@{NSLocalizedDescriptionKey:@"capture already running"}];
        return NO;
    }
    if (_logicalDevices.empty()) [self enumerateDevices];
    if (deviceIdx < 0 || deviceIdx >= (NSInteger)_logicalDevices.size()) {
        if (error) *error = [NSError errorWithDomain:@"DLBridge" code:2
                                            userInfo:@{NSLocalizedDescriptionKey:@"deviceIdx out of range"}];
        return NO;
    }
    IDeckLink *dev = resolveSubDeviceFor(_logicalDevices[deviceIdx], _devices, /*wantInput=*/true);
    IDeckLinkInput *input = dev ? acquireInput(dev) : nullptr;
    if (!dev || !input) {
        CFStringRef nm = nullptr;
        _logicalDevices[deviceIdx]->GetDisplayName(&nm);
        NSString *who = nm ? (__bridge_transfer NSString *)nm : @"device";
        NSString *msg = [NSString stringWithFormat:
            @"'%@' does not expose IDeckLinkInput (any version). Try updating "
            @"Blackmagic Desktop Video on this Mac.", who];
        sdiLog(@"startCapture: %@ — resolveSubDevice=%p acquireInput=%p",
              msg, dev, input);
        if (error) *error = [NSError errorWithDomain:@"DLBridge" code:3
                                            userInfo:@{NSLocalizedDescriptionKey: msg}];
        return NO;
    }
    sdiLog(@"startCapture: acquired IDeckLinkInput* = %p on dev=%p", input, dev);
    // Pick the Nth available video input (SDI vs HDMI vs Component etc.) —
    // index matches the order returned by connectionNames(dev, true).
    IDeckLinkConfiguration *conf = nullptr;
    if (dev->QueryInterface(IID_IDeckLinkConfiguration, (void **)&conf) == S_OK && conf) {
        int64_t bit = nthConnectionBit(dev, true, (int)connectionIdx);
        if (bit != 0) {
            conf->SetInt(bmdDeckLinkConfigVideoInputConnection, bit);
            sdiLog(@"startCapture: input connection idx=%ld bit=0x%llx",
                   (long)connectionIdx, (unsigned long long)bit);
        }
        conf->Release();
    }

    // Only request format auto-detect if the device actually supports it.
    // Devices without this capability may accept the flag but never deliver
    // frames when the signal doesn't match the hard-coded display mode.
    bool supportsDetect = false;
    IDeckLinkProfileAttributes *a = nullptr;
    if (dev->QueryInterface(IID_IDeckLinkProfileAttributes, (void **)&a) == S_OK && a) {
        bool flag = false;
        if (a->GetFlag(BMDDeckLinkSupportsInputFormatDetection, &flag) == S_OK) {
            supportsDetect = flag;
        }
        a->Release();
    }
    BMDVideoInputFlags enableFlags = supportsDetect
        ? bmdVideoInputEnableFormatDetection
        : bmdVideoInputFlagDefault;
    HRESULT evi = input->EnableVideoInput(bmdModeHD1080p5994, bmdFormat8BitYUV, enableFlags);
    sdiLog(@"EnableVideoInput(1080p59.94 8bitYUV, detect=%d) -> 0x%x",
          (int)supportsDetect, (unsigned)evi);
    if (evi != S_OK) {
        input->Release();
        if (error) *error = [NSError errorWithDomain:@"DLBridge" code:4
                                            userInfo:@{NSLocalizedDescriptionKey:
                [NSString stringWithFormat:@"EnableVideoInput failed (0x%x)", (unsigned)evi]}];
        return NO;
    }

    auto *cb = new InputCallback(self, _frameQueue);
    cb->setInput(input);
    cb->setCurrentMode(bmdModeHD1080p5994);  // matches our initial EnableVideoInput
    input->SetCallback(cb);

    HRESULT ss = input->StartStreams();
    sdiLog(@"StartStreams -> 0x%x", (unsigned)ss);
    if (ss != S_OK) {
        input->SetCallback(nullptr);
        cb->Release();
        input->DisableVideoInput();
        input->Release();
        if (error) *error = [NSError errorWithDomain:@"DLBridge" code:5
                                            userInfo:@{NSLocalizedDescriptionKey:
                [NSString stringWithFormat:@"StartStreams failed (0x%x)", (unsigned)ss]}];
        return NO;
    }

    _input = input;
    _inputCb = cb;
    (void)connectionIdx;
    return YES;
}

- (void)stopCapture {
    std::lock_guard<std::mutex> lk(_mutex);
    if (!_input) return;
    _input->StopStreams();
    _input->SetCallback(nullptr);
    _input->DisableVideoInput();
    safeRelease(_inputCb);
    safeRelease(_input);
}

#pragma mark output

- (BOOL)startOutputWithDeviceIndex:(NSInteger)deviceIdx
                   connectionIndex:(NSInteger)connectionIdx
                             width:(NSInteger)width
                            height:(NSInteger)height
                             error:(NSError **)error
{
    std::lock_guard<std::mutex> lk(_mutex);
    if (_output) {
        if (error) *error = [NSError errorWithDomain:@"DLBridge" code:10
                                            userInfo:@{NSLocalizedDescriptionKey:@"output already running"}];
        return NO;
    }
    if (_logicalDevices.empty()) [self enumerateDevices];
    if (deviceIdx < 0 || deviceIdx >= (NSInteger)_logicalDevices.size()) {
        if (error) *error = [NSError errorWithDomain:@"DLBridge" code:11
                                            userInfo:@{NSLocalizedDescriptionKey:@"deviceIdx out of range"}];
        return NO;
    }
    IDeckLink *dev = resolveSubDeviceFor(_logicalDevices[deviceIdx], _devices, /*wantInput=*/false);
    IDeckLinkOutput *output = dev ? acquireOutput(dev) : nullptr;
    if (!dev || !output) {
        if (error) *error = [NSError errorWithDomain:@"DLBridge" code:12
                                            userInfo:@{NSLocalizedDescriptionKey:@"device does not support output"}];
        return NO;
    }
    IDeckLinkConfiguration *conf = nullptr;
    if (dev->QueryInterface(IID_IDeckLinkConfiguration, (void **)&conf) == S_OK && conf) {
        int64_t bit = nthConnectionBit(dev, false, (int)connectionIdx);
        if (bit != 0) {
            conf->SetInt(bmdDeckLinkConfigVideoOutputConnection, bit);
        }
        conf->Release();
    }

    BMDDisplayMode mode = bmdModeHD1080p5994;
    if (width == 1280 && height == 720) mode = bmdModeHD720p5994;
    if (width == 3840 && height == 2160) mode = bmdMode4K2160p5994;

    if (output->EnableVideoOutput(mode, bmdVideoOutputFlagDefault) != S_OK) {
        output->Release();
        if (error) *error = [NSError errorWithDomain:@"DLBridge" code:13
                                            userInfo:@{NSLocalizedDescriptionKey:@"EnableVideoOutput failed"}];
        return NO;
    }

    auto *cb = new OutputCallback();
    output->SetScheduledFrameCompletionCallback(cb);
    output->StartScheduledPlayback(0, _outputTimeScale, 1.0);

    _output = output;
    _outputCb = cb;
    _outputFrameCount = 0;
    _outputWidth = (int)width;
    _outputHeight = (int)height;
    (void)connectionIdx;
    return YES;
}

- (void)stopOutput {
    std::lock_guard<std::mutex> lk(_mutex);
    if (!_output) return;
    _output->StopScheduledPlayback(0, nullptr, _outputTimeScale);
    _output->SetScheduledFrameCompletionCallback(nullptr);
    _output->DisableVideoOutput();
    safeRelease(_outputCb);
    safeRelease(_output);
}

- (void)pushFrameBytes:(const void *)bytes
             byteCount:(NSUInteger)byteCount
                 width:(NSInteger)width
                height:(NSInteger)height
{
    std::lock_guard<std::mutex> lk(_mutex);
    if (!_output) return;
    NSUInteger expected = (NSUInteger)width * (NSUInteger)height * 2; // UYVY
    if (byteCount < expected) return;

    IDeckLinkMutableVideoFrame *frame = nullptr;
    if (_output->CreateVideoFrame((int)width, (int)height, (int)width * 2,
                                  bmdFormat8BitYUV, bmdFrameFlagDefault, &frame) != S_OK) {
        return;
    }
    IDeckLinkVideoBuffer *buffer = nullptr;
    if (frame->QueryInterface(IID_IDeckLinkVideoBuffer, (void **)&buffer) == S_OK && buffer) {
        if (buffer->StartAccess(bmdBufferAccessWrite) == S_OK) {
            void *dst = nullptr;
            if (buffer->GetBytes(&dst) == S_OK && dst) {
                std::memcpy(dst, bytes, expected);
            }
            buffer->EndAccess(bmdBufferAccessWrite);
        }
        buffer->Release();
    }
    BMDTimeValue when = (BMDTimeValue)_outputFrameCount * _outputFrameDuration;
    _outputFrameCount++;
    HRESULT hr = _output->ScheduleVideoFrame(frame, when, _outputFrameDuration, _outputTimeScale);
    if (hr != S_OK) frame->Release();
}

@end

#pragma mark - InputCallback impl (after @implementation so DLManager is visible)

HRESULT InputCallback::VideoInputFormatChanged(
    BMDVideoInputFormatChangedEvents events,
    IDeckLinkDisplayMode *newMode,
    BMDDetectedVideoInputFormatFlags detectedFlags)
{
    if (!input_ || !newMode) return S_OK;
    BMDDisplayMode m = newMode->GetDisplayMode();
    long w = newMode->GetWidth();
    long h = newMode->GetHeight();

    // Only react to real mode/colorspace changes. The SDK can fire this
    // callback for other reasons (field-dominance updates, timing jitter);
    // reconfiguring in response to those causes an infinite restart loop.
    if (!(events & (bmdVideoInputDisplayModeChanged | bmdVideoInputColorspaceChanged))) {
        return S_OK;
    }
    // Suppress duplicates — a single 1080i detect can fire the callback
    // dozens of times with the same mode.
    if (m == currentMode_) return S_OK;

    // Our Metal pipeline only decodes 8-bit UYVY. Always request that: the
    // DeckLink driver downconverts 10-bit YCbCr / RGB signals on the fly.
    // (If a future version wants native 10-bit, add a v210 decoder kernel.)
    BMDPixelFormat pf = bmdFormat8BitYUV;
    sdiLog(@"VideoInputFormatChanged events=0x%x mode=0x%x (%ldx%ld) pf=0x%x — reconfiguring",
           (unsigned)events, (unsigned)m, w, h, (unsigned)pf);

    input_->StopStreams();
    HRESULT evi = input_->EnableVideoInput(m, pf, bmdVideoInputEnableFormatDetection);
    if (evi != S_OK) {
        sdiLog(@"re-EnableVideoInput failed 0x%x", (unsigned)evi);
        return S_OK;
    }
    HRESULT ss = input_->StartStreams();
    sdiLog(@"re-StartStreams -> 0x%x", (unsigned)ss);
    if (ss == S_OK) currentMode_ = m;
    return S_OK;
}

HRESULT InputCallback::VideoInputFrameArrived(IDeckLinkVideoInputFrame *frame,
                                              IDeckLinkAudioInputPacket *)
{
    // DeckLink delivers frames on an internal thread with no autorelease pool.
    // Without this wrapper, every NSData / NSString etc. created here would
    // accumulate until the thread's root pool drains (effectively never),
    // causing the ~10-minute "memory leak" leading to a freeze.
    @autoreleasepool {
    if (!frame) return S_OK;
    // Log the first frame and then every 300th (~5 sec at 59.94fps) so we can
    // confirm frames are actually flowing and see if "no source" is set.
    static std::atomic<uint64_t> gFrameCount{0};
    uint64_t n = gFrameCount.fetch_add(1);
    BMDFrameFlags fl = frame->GetFlags();
    if (n == 0 || (n % 300) == 0) {
        sdiLog(@"VideoInputFrameArrived #%llu w=%ld h=%ld stride=%ld flags=0x%x nosrc=%d",
              (unsigned long long)n, frame->GetWidth(), frame->GetHeight(),
              frame->GetRowBytes(), (unsigned)fl,
              (fl & bmdFrameHasNoInputSource) ? 1 : 0);
    }
    if (fl & bmdFrameHasNoInputSource) return S_OK;

    long w = frame->GetWidth();
    long h = frame->GetHeight();
    long stride = frame->GetRowBytes();

    IDeckLinkVideoBuffer *buffer = nullptr;
    if (frame->QueryInterface(IID_IDeckLinkVideoBuffer, (void **)&buffer) != S_OK || !buffer) {
        return S_OK;
    }
    NSData *data = nil;
    if (buffer->StartAccess(bmdBufferAccessRead) == S_OK) {
        void *src = nullptr;
        if (buffer->GetBytes(&src) == S_OK && src) {
            size_t sz = (size_t)stride * (size_t)h;
            data = [NSData dataWithBytes:src length:sz];
        }
        buffer->EndAccess(bmdBufferAccessRead);
    }
    buffer->Release();
    if (!data) return S_OK;

    DLManager *owner = owner_;
    __weak DLManager *weakOwner = owner;
    dispatch_async(queue_, ^{
        DLManager *strongOwner = weakOwner;
        if (!strongOwner) return;
        id<DLCaptureDelegate> del = strongOwner.delegate;
        if (!del) return;
        [del capture:strongOwner
                 didReceiveFrameBytes:data.bytes
                 byteCount:data.length
                 width:w
                 height:h
                 stride:stride
                 pixelFormat:DLPixelFormatUYVY];
    });
    return S_OK;
    } // @autoreleasepool
}

#pragma mark - connection enumeration

// Return the BMDVideoConnection bit corresponding to the Nth available port
// on `dev` in the specified direction. 0 if out of range. Order matches
// connectionNames() (SDI, HDMI, Optical, Component, Composite, S-Video).
static int64_t nthConnectionBit(IDeckLink *dev, bool input, int index) {
    IDeckLinkProfileAttributes *attrs = nullptr;
    if (dev->QueryInterface(IID_IDeckLinkProfileAttributes, (void **)&attrs) != S_OK || !attrs) {
        return 0;
    }
    int64_t mask = 0;
    attrs->GetInt(input ? BMDDeckLinkVideoInputConnections : BMDDeckLinkVideoOutputConnections, &mask);
    attrs->Release();
    static const int64_t ordered[] = {
        bmdVideoConnectionSDI, bmdVideoConnectionHDMI, bmdVideoConnectionOpticalSDI,
        bmdVideoConnectionComponent, bmdVideoConnectionComposite, bmdVideoConnectionSVideo
    };
    int count = 0;
    for (int64_t bit : ordered) {
        if (mask & bit) {
            if (count == index) return bit;
            ++count;
        }
    }
    return 0;
}

static NSArray<NSString *> *connectionNames(IDeckLink *dev, bool input) {
    IDeckLinkProfileAttributes *attrs = nullptr;
    if (dev->QueryInterface(IID_IDeckLinkProfileAttributes, (void **)&attrs) != S_OK || !attrs) {
        return @[@"SDI 1"];
    }
    int64_t mask = 0;
    BMDDeckLinkAttributeID attrId = input ? BMDDeckLinkVideoInputConnections
                                          : BMDDeckLinkVideoOutputConnections;
    attrs->GetInt(attrId, &mask);
    attrs->Release();

    NSMutableArray<NSString *> *list = [NSMutableArray array];
    struct Pair { int64_t bit; const char *name; };
    static const Pair pairs[] = {
        { bmdVideoConnectionSDI,        "SDI" },
        { bmdVideoConnectionHDMI,       "HDMI" },
        { bmdVideoConnectionOpticalSDI, "Optical SDI" },
        { bmdVideoConnectionComponent,  "Component" },
        { bmdVideoConnectionComposite,  "Composite" },
        { bmdVideoConnectionSVideo,     "S-Video" }
    };
    int sdiCount = 0;
    for (auto &p : pairs) {
        if (mask & p.bit) {
            NSString *label;
            if (p.bit == bmdVideoConnectionSDI) {
                sdiCount++;
                label = [NSString stringWithFormat:@"SDI %d", sdiCount];
            } else {
                label = [NSString stringWithUTF8String:p.name];
            }
            [list addObject:label];
        }
    }
    if (list.count == 0) [list addObject:@"SDI 1"];
    return list;
}
