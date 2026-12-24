// darko-display (MIT). "Darko Microphone": an AudioServerPlugIn (a user-space Core Audio driver, run by coreaudiod's
// sandboxed DriverHelper) with one virtual input device, 48 kHz mono Float32. Apps on this Mac record it like any
// microphone; what they hear is what Darko Host feeds it (the iPhone's voice, already decoded), and silence otherwise.
// Written from Apple's AudioServerPlugIn.h alone. No networking, no decoding, no files.
//
// Darko Host reaches it through custom properties of the device (DarkoMicFeed.h). Every write names its process
// (`inClientProcessID`), and is taken only from Darko Host: see `Callers`.
//
// Threads: the property and client calls come on any of coreaudiod's threads, and share state under `gLock`. The IO
// calls (`GetZeroTimeStamp`, `DoIOOperation`) come on real-time threads and touch atomics alone.

#include <CoreAudio/AudioServerPlugIn.h>
#include <Security/Security.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <math.h>
#include <os/log.h>
#include <pthread.h>

#include "DarkoMicFeed.h"
#include "DarkoMicRingBuffer.h"

/// Set by the build (`DARKO_BUNDLE_PREFIX`), so a fork's driver trusts the fork's own Host.
#ifndef DARKO_MIC_BUNDLE_PREFIX
#define DARKO_MIC_BUNDLE_PREFIX "com.kmedved.darko-display"
#endif
#define kPlugInBundleID DARKO_MIC_BUNDLE_PREFIX ".microphone"
#define kHostSigningID DARKO_MIC_BUNDLE_PREFIX ".host"

enum { kPlugInObject = kAudioObjectPlugInObject, kDeviceObject = 2, kStreamObject = 3 };

/// Frames between the clock's time stamps. The SDK's least is 10923; under it coreaudiod refuses the device.
#define kZeroTimeStampPeriod 16384u
#define kSafetyOffset 64u

static const AudioStreamBasicDescription kFormat = {
    .mSampleRate = DARKO_MIC_SAMPLE_RATE,
    .mFormatID = kAudioFormatLinearPCM,
    .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
    .mBytesPerPacket = sizeof(Float32),
    .mFramesPerPacket = 1,
    .mBytesPerFrame = sizeof(Float32),
    .mChannelsPerFrame = 1,
    .mBitsPerChannel = 32,
};

static AudioServerPlugInHostRef gHost;
static dispatch_queue_t gNotifications;
static os_log_t gLog;
static DarkoMicRingBuffer gRing;
/// Host clock ticks per frame, and per millisecond.
static Float64 gTicksPerFrame, gTicksPerMS;

/// The IO timeline: the host time of sample 0, and its number (a new one each time IO starts from nothing).
static _Atomic uint64_t gTimelineStart;
static _Atomic uint64_t gTimelineSeed = 1;

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
/// Under `gLock`: apps recording now, and the process that holds the ring's lease.
static UInt32 gIOClients;
static pid_t gWriter;

#pragma mark - Callers

/// Whom this driver takes sound from, by its own signature (`readOwnSignature`; written once, in `Initialize`).
static enum {
    /// Its own signature can't be read: nobody.
    kCallersNone,
    /// Unsigned or signed ad hoc (a local Debug build): any one process at a time, until it stops or its lease ends.
    kCallersAnyone,
    /// Signed by a team: that team's Darko Host.
    kCallersHost,
} gCallers;
static SecRequirementRef gHostRequirement;

/// The plug-in's own team, from its bundle. (`SecCodeCopySelf` names the process it is loaded in, Apple's DriverHelper.)
static void readOwnSignature(void) {
    CFBundleRef bundle = CFBundleGetBundleWithIdentifier(CFSTR(kPlugInBundleID));
    CFURLRef url = bundle != NULL ? CFBundleCopyBundleURL(bundle) : NULL;
    SecStaticCodeRef code = NULL;
    CFDictionaryRef info = NULL;
    OSStatus status = url != NULL ? SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags, &code)
                                  : errSecCSStaticCodeNotFound;
    if (status == errSecSuccess) status = SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info);
    CFStringRef team = info != NULL ? CFDictionaryGetValue(info, kSecCodeInfoTeamIdentifier) : NULL;
    if (status == errSecCSUnsigned || (status == errSecSuccess && team == NULL)) {
        gCallers = kCallersAnyone;
        os_log(gLog, "unsigned build: one feeding process at a time");
    } else if (status == errSecSuccess) {
        CFStringRef text = CFStringCreateWithFormat(
            NULL, NULL, CFSTR("anchor apple generic and identifier \"%s\" and certificate leaf[subject.OU] = \"%@\""),
            kHostSigningID, team);
        status = SecRequirementCreateWithString(text, kSecCSDefaultFlags, &gHostRequirement);
        gCallers = status == errSecSuccess ? kCallersHost : kCallersNone;
        CFRelease(text);
    }
    if (gCallers == kCallersNone) os_log_error(gLog, "own signature unreadable (%d): no feed is taken", (int)status);
    if (info != NULL) CFRelease(info);
    if (code != NULL) CFRelease(code);
    if (url != NULL) CFRelease(url);
}

/// `pid` runs Darko Host's code, signed by this driver's team: its signature checked, not just the names in it.
/// Uses `kSecGuestAttributeDynamicCode` so `SecCodeCheckValidity` verifies the live process signature under
/// `DriverHelper`'s HAL sandbox without reading the Host's on-disk bundle.
static bool isDarkoHost(pid_t pid) {
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberIntType, &pid);
    const void *keys[] = {kSecGuestAttributePid, kSecGuestAttributeDynamicCode};
    const void *values[] = {number, kCFBooleanTrue};
    CFDictionaryRef attributes = CFDictionaryCreate(NULL, keys, values, 2, &kCFTypeDictionaryKeyCallBacks,
                                                    &kCFTypeDictionaryValueCallBacks);
    SecCodeRef code = NULL;
    OSStatus status = SecCodeCopyGuestWithAttributes(NULL, attributes, kSecCSDefaultFlags, &code);
    if (status == errSecSuccess) status = SecCodeCheckValidity(code, kSecCSDefaultFlags, gHostRequirement);
    if (code != NULL) CFRelease(code);
    CFRelease(attributes);
    CFRelease(number);
    static pid_t lastRefused; // under `gLock`
    if (status != errSecSuccess && pid != lastRefused) {
        lastRefused = pid;
        os_log_error(gLog, "process %d is not Darko Host (%d): refused", pid, (int)status);
    }
    return status == errSecSuccess;
}

/// `pid` may write now (under `gLock`). `feeds`: sound, which only the lease's own holder may add to while it lasts. The
/// holder isn't checked again: no other process can have its pid while it runs.
static bool mayWrite(pid_t pid, bool feeds, uint64_t now) {
    if (pid <= 0) return false;
    bool leased = darko_mic_ring_lease_active(&gRing, now);
    if (leased && gWriter == pid) return true;
    switch (gCallers) {
        case kCallersNone: return false;
        case kCallersAnyone: return !leased;
        case kCallersHost: return !(leased && feeds) && isDarkoHost(pid);
    }
    return false;
}

#pragma mark - The feed

static OSStatus takeFeed(CFTypeRef data, pid_t pid) {
    DarkoMicFeedHeader header;
    uint32_t count = 0;
    if (data == NULL || CFGetTypeID(data) != CFDataGetTypeID()
        || !darko_mic_feed_parse(CFDataGetBytePtr(data), (size_t)CFDataGetLength(data), &header, &count)) {
        return kAudioHardwareIllegalOperationError;
    }
    Float32 frames[DARKO_MIC_FEED_MAX_FRAMES];
    memcpy(frames, CFDataGetBytePtr(data) + sizeof(header), count * sizeof(Float32));

    pthread_mutex_lock(&gLock);
    uint64_t now = mach_absolute_time();
    bool allowed = mayWrite(pid, true, now);
    if (allowed) {
        gWriter = pid;
        darko_mic_ring_write(&gRing, header.sessionID, frames, count, now,
                             now + (uint64_t)(header.leaseMS * gTicksPerMS));
    }
    pthread_mutex_unlock(&gLock);
    return allowed ? noErr : kAudioHardwareIllegalOperationError;
}

static OSStatus takeStop(pid_t pid) {
    pthread_mutex_lock(&gLock);
    bool allowed = mayWrite(pid, false, mach_absolute_time());
    if (allowed) {
        gWriter = 0;
        darko_mic_ring_stop(&gRing);
    }
    pthread_mutex_unlock(&gLock);
    return allowed ? noErr : kAudioHardwareIllegalOperationError;
}

static UInt32 ioClients(void) {
    pthread_mutex_lock(&gLock);
    UInt32 clients = gIOClients;
    pthread_mutex_unlock(&gLock);
    return clients;
}

static CFDictionaryRef copyStatus(void) {
    UInt32 clients = ioClients();
    bool leased = darko_mic_ring_lease_active(&gRing, mach_absolute_time());
    SInt64 counts[] = {clients, leased ? darko_mic_ring_buffered(&gRing) : 0,
                       (SInt64)atomic_load_explicit(&gRing.underruns, memory_order_relaxed),
                       (SInt64)atomic_load_explicit(&gRing.overruns, memory_order_relaxed)};
    CFStringRef names[] = {CFSTR("ioClients"), CFSTR("bufferedFrames"), CFSTR("underruns"), CFSTR("overruns")};
    CFMutableDictionaryRef status = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                                              &kCFTypeDictionaryValueCallBacks);
    for (size_t i = 0; i < sizeof(counts) / sizeof(*counts); i++) {
        CFNumberRef number = CFNumberCreate(NULL, kCFNumberSInt64Type, &counts[i]);
        CFDictionarySetValue(status, names[i], number);
        CFRelease(number);
    }
    CFDictionarySetValue(status, CFSTR("leaseActive"), leased ? kCFBooleanTrue : kCFBooleanFalse);
    CFDictionarySetValue(status, CFSTR("active"), leased && clients > 0 ? kCFBooleanTrue : kCFBooleanFalse);
    return status;
}

#pragma mark - Properties

/// One property's value: `out` nil asks only for its size.
typedef struct {
    UInt32 capacity;
    UInt32 size;
    void *out;
} Answer;

static OSStatus answer(Answer *a, const void *value, UInt32 size) {
    a->size = size;
    if (a->out == NULL) return noErr;
    if (a->capacity < size) return kAudioHardwareBadPropertySizeError;
    memcpy(a->out, value, size);
    return noErr;
}

/// As many whole elements as fit.
static OSStatus answerList(Answer *a, const void *elements, UInt32 elementSize, UInt32 count) {
    if (a->out != NULL && a->capacity / elementSize < count) count = a->capacity / elementSize;
    a->size = count * elementSize;
    if (a->out != NULL && count > 0) memcpy(a->out, elements, a->size);
    return noErr;
}

static OSStatus answerUInt32(Answer *a, UInt32 value) { return answer(a, &value, sizeof(value)); }
static OSStatus answerFloat64(Answer *a, Float64 value) { return answer(a, &value, sizeof(value)); }
/// The caller releases it (constants take that).
static OSStatus answerCF(Answer *a, CFTypeRef value) { return answer(a, &value, sizeof(value)); }

static OSStatus readPlugIn(const AudioObjectPropertyAddress *address, UInt32 qualifierSize, const void *qualifier,
                           Answer *a) {
    const AudioObjectID device = kDeviceObject;
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: return answerUInt32(a, kAudioObjectClassID);
        case kAudioObjectPropertyClass: return answerUInt32(a, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner: return answerUInt32(a, kAudioObjectUnknown);
        case kAudioObjectPropertyManufacturer: return answerCF(a, CFSTR("Darko Display"));
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: return answerList(a, &device, sizeof(device), 1);
        case kAudioPlugInPropertyBoxList: return answerList(a, NULL, sizeof(AudioObjectID), 0);
        case kAudioPlugInPropertyTranslateUIDToBox: return answerUInt32(a, kAudioObjectUnknown);
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            CFStringRef uid = qualifierSize == sizeof(uid) && qualifier != NULL ? *(const CFStringRef *)qualifier : NULL;
            bool ours = uid != NULL && CFEqual(uid, CFSTR(DARKO_MIC_DEVICE_UID));
            return answerUInt32(a, ours ? kDeviceObject : kAudioObjectUnknown);
        }
        case kAudioPlugInPropertyResourceBundle: return answerCF(a, CFSTR(""));
        default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus readDevice(const AudioObjectPropertyAddress *address, Answer *a) {
    static const AudioServerPlugInCustomPropertyInfo custom[] = {
        {kDarkoMicPropertyFeed, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
         kAudioServerPlugInCustomPropertyDataTypeNone},
        {kDarkoMicPropertyStop, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
         kAudioServerPlugInCustomPropertyDataTypeNone},
        {kDarkoMicPropertyStatus, kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
         kAudioServerPlugInCustomPropertyDataTypeNone},
    };
    static const AudioValueRange rates = {DARKO_MIC_SAMPLE_RATE, DARKO_MIC_SAMPLE_RATE};
    const AudioObjectID device = kDeviceObject, stream = kStreamObject;
    const bool isInput = address->mScope == kAudioObjectPropertyScopeInput;
    const UInt32 streams = isInput || address->mScope == kAudioObjectPropertyScopeGlobal ? 1 : 0;
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: return answerUInt32(a, kAudioObjectClassID);
        case kAudioObjectPropertyClass: return answerUInt32(a, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner: return answerUInt32(a, kPlugInObject);
        case kAudioObjectPropertyName: return answerCF(a, CFSTR(DARKO_MIC_DEVICE_NAME));
        case kAudioObjectPropertyManufacturer: return answerCF(a, CFSTR("Darko Display"));
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams: return answerList(a, &stream, sizeof(stream), streams);
        case kAudioObjectPropertyControlList: return answerList(a, NULL, sizeof(AudioObjectID), 0);
        case kAudioObjectPropertyCustomPropertyInfoList:
            return answerList(a, custom, sizeof(*custom), sizeof(custom) / sizeof(*custom));
        case kAudioDevicePropertyDeviceUID: return answerCF(a, CFSTR(DARKO_MIC_DEVICE_UID));
        case kAudioDevicePropertyModelUID: return answerCF(a, CFSTR(DARKO_MIC_MODEL_UID));
        case kAudioDevicePropertyTransportType: return answerUInt32(a, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: return answerList(a, &device, sizeof(device), 1);
        case kAudioDevicePropertyClockDomain: return answerUInt32(a, 0);
        case kAudioDevicePropertyDeviceIsAlive: return answerUInt32(a, 1);
        case kAudioDevicePropertyDeviceIsRunning: return answerUInt32(a, ioClients() > 0);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: return answerUInt32(a, isInput);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: return answerUInt32(a, 0);
        case kAudioDevicePropertyLatency: return answerUInt32(a, 0);
        case kAudioDevicePropertySafetyOffset: return answerUInt32(a, kSafetyOffset);
        case kAudioDevicePropertyNominalSampleRate: return answerFloat64(a, DARKO_MIC_SAMPLE_RATE);
        case kAudioDevicePropertyAvailableNominalSampleRates: return answerList(a, &rates, sizeof(rates), 1);
        case kAudioDevicePropertyIsHidden: return answerUInt32(a, 0);
        case kAudioDevicePropertyZeroTimeStampPeriod: return answerUInt32(a, kZeroTimeStampPeriod);
        case kAudioDevicePropertyClockIsStable: return answerUInt32(a, 1);
        case kAudioDevicePropertyClockAlgorithm: return answerUInt32(a, kAudioDeviceClockAlgorithmSimpleIIR);
        case kAudioDevicePropertyPreferredChannelsForStereo: return answer(a, (const UInt32[]){1, 1}, 2 * sizeof(UInt32));
        case kAudioDevicePropertyPreferredChannelLayout: {
            const AudioChannelLayout mono = {
                .mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions,
                .mNumberChannelDescriptions = 1,
                .mChannelDescriptions = {{.mChannelLabel = kAudioChannelLabel_Mono}},
            };
            return answer(a, &mono, sizeof(mono));
        }
        // Written, never read: an empty value for whoever asks.
        case kDarkoMicPropertyFeed:
        case kDarkoMicPropertyStop: return answerCF(a, a->out != NULL ? CFDataCreate(NULL, NULL, 0) : NULL);
        case kDarkoMicPropertyStatus: return answerCF(a, a->out != NULL ? copyStatus() : NULL);
        default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus readStream(const AudioObjectPropertyAddress *address, Answer *a) {
    switch (address->mSelector) {
        case kAudioObjectPropertyBaseClass: return answerUInt32(a, kAudioObjectClassID);
        case kAudioObjectPropertyClass: return answerUInt32(a, kAudioStreamClassID);
        case kAudioObjectPropertyOwner: return answerUInt32(a, kDeviceObject);
        case kAudioObjectPropertyOwnedObjects: return answerList(a, NULL, sizeof(AudioObjectID), 0);
        case kAudioStreamPropertyIsActive: return answerUInt32(a, 1);
        case kAudioStreamPropertyDirection: return answerUInt32(a, 1); // input
        case kAudioStreamPropertyTerminalType: return answerUInt32(a, kAudioStreamTerminalTypeMicrophone);
        case kAudioStreamPropertyStartingChannel: return answerUInt32(a, 1);
        case kAudioStreamPropertyLatency: return answerUInt32(a, 0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: return answer(a, &kFormat, sizeof(kFormat));
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            const AudioStreamRangedDescription only = {kFormat, {DARKO_MIC_SAMPLE_RATE, DARKO_MIC_SAMPLE_RATE}};
            return answerList(a, &only, sizeof(only), 1);
        }
        default: return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus readProperty(AudioObjectID object, const AudioObjectPropertyAddress *address, UInt32 qualifierSize,
                             const void *qualifier, Answer *a) {
    switch (object) {
        case kPlugInObject: return readPlugIn(address, qualifierSize, qualifier, a);
        case kDeviceObject: return readDevice(address, a);
        case kStreamObject: return readStream(address, a);
        default: return kAudioHardwareBadObjectError;
    }
}

static Boolean HasProperty(__unused AudioServerPlugInDriverRef driver, AudioObjectID object, __unused pid_t client,
                           const AudioObjectPropertyAddress *address) {
    Answer sizeOnly = {0};
    return address != NULL && readProperty(object, address, 0, NULL, &sizeOnly) == noErr;
}

/// The rate and the formats are settable to the one there is: some apps set what they read.
static bool isSettable(AudioObjectID object, AudioObjectPropertySelector selector) {
    switch (selector) {
        case kDarkoMicPropertyFeed:
        case kDarkoMicPropertyStop:
        case kAudioDevicePropertyNominalSampleRate: return object == kDeviceObject;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: return object == kStreamObject;
        default: return false;
    }
}

static OSStatus IsPropertySettable(AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                                   const AudioObjectPropertyAddress *address, Boolean *outIsSettable) {
    if (address == NULL || outIsSettable == NULL) return kAudioHardwareIllegalOperationError;
    if (!HasProperty(driver, object, client, address)) return kAudioHardwareUnknownPropertyError;
    *outIsSettable = isSettable(object, address->mSelector);
    return noErr;
}

static OSStatus GetPropertyDataSize(__unused AudioServerPlugInDriverRef driver, AudioObjectID object,
                                    __unused pid_t client, const AudioObjectPropertyAddress *address,
                                    UInt32 qualifierSize, const void *qualifier, UInt32 *outSize) {
    if (address == NULL || outSize == NULL) return kAudioHardwareIllegalOperationError;
    Answer a = {0};
    OSStatus status = readProperty(object, address, qualifierSize, qualifier, &a);
    if (status == noErr) *outSize = a.size;
    return status;
}

static OSStatus GetPropertyData(__unused AudioServerPlugInDriverRef driver, AudioObjectID object,
                                __unused pid_t client, const AudioObjectPropertyAddress *address, UInt32 qualifierSize,
                                const void *qualifier, UInt32 capacity, UInt32 *outSize, void *outData) {
    if (address == NULL || outSize == NULL || outData == NULL) return kAudioHardwareIllegalOperationError;
    Answer a = {.capacity = capacity, .out = outData};
    OSStatus status = readProperty(object, address, qualifierSize, qualifier, &a);
    if (status == noErr) *outSize = a.size;
    return status;
}

static OSStatus SetPropertyData(__unused AudioServerPlugInDriverRef driver, AudioObjectID object, pid_t client,
                                const AudioObjectPropertyAddress *address, __unused UInt32 qualifierSize,
                                __unused const void *qualifier, UInt32 size, const void *data) {
    if (address == NULL || data == NULL) return kAudioHardwareIllegalOperationError;
    if (!isSettable(object, address->mSelector)) {
        return HasProperty(driver, object, client, address) ? kAudioHardwareUnsupportedOperationError
                                                            : kAudioHardwareUnknownPropertyError;
    }
    switch (address->mSelector) {
        case kDarkoMicPropertyFeed:
            return size == sizeof(CFTypeRef) ? takeFeed(*(const CFTypeRef *)data, client)
                                             : kAudioHardwareBadPropertySizeError;
        case kDarkoMicPropertyStop: return takeStop(client);
        case kAudioDevicePropertyNominalSampleRate:
            if (size != sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
            return *(const Float64 *)data == DARKO_MIC_SAMPLE_RATE ? noErr : kAudioHardwareIllegalOperationError;
        default: {
            if (size != sizeof(kFormat)) return kAudioHardwareBadPropertySizeError;
            const AudioStreamBasicDescription *f = data;
            return f->mSampleRate == kFormat.mSampleRate && f->mFormatID == kFormat.mFormatID
                    && f->mFormatFlags == kFormat.mFormatFlags && f->mChannelsPerFrame == kFormat.mChannelsPerFrame
                    && f->mBitsPerChannel == kFormat.mBitsPerChannel
                ? noErr : kAudioDeviceUnsupportedFormatError;
        }
    }
}

#pragma mark - IO

/// Tells the clients whether anything records (`kAudioDevicePropertyDeviceIsRunning`): what lets Darko Host say "Your Mac
/// is listening". Off the caller's thread, which may hold coreaudiod's own locks.
static void runningChanged(void) {
    dispatch_async(gNotifications, ^{
        const AudioObjectPropertyAddress running = {kAudioDevicePropertyDeviceIsRunning,
                                                    kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        gHost->PropertiesChanged(gHost, kDeviceObject, 1, &running);
    });
}

static OSStatus StartIO(__unused AudioServerPlugInDriverRef driver, AudioObjectID device, __unused UInt32 client) {
    if (device != kDeviceObject) return kAudioHardwareBadDeviceError;
    pthread_mutex_lock(&gLock);
    bool first = gIOClients == 0;
    if (first) {
        // A new timeline, and only what is said from here on: never what waited while nobody recorded.
        atomic_store(&gTimelineStart, mach_absolute_time());
        atomic_fetch_add(&gTimelineSeed, 1);
        darko_mic_ring_drain(&gRing);
    }
    gIOClients++;
    pthread_mutex_unlock(&gLock);
    if (first) runningChanged();
    return noErr;
}

static OSStatus StopIO(__unused AudioServerPlugInDriverRef driver, AudioObjectID device, __unused UInt32 client) {
    if (device != kDeviceObject) return kAudioHardwareBadDeviceError;
    pthread_mutex_lock(&gLock);
    bool last = gIOClients == 1;
    if (gIOClients > 0) gIOClients--;
    pthread_mutex_unlock(&gLock);
    if (last) runningChanged();
    return noErr;
}

/// The clock is the Mac's own host clock, at exactly 48 kHz.
static OSStatus GetZeroTimeStamp(__unused AudioServerPlugInDriverRef driver, AudioObjectID device,
                                 __unused UInt32 client, Float64 *outSampleTime, UInt64 *outHostTime,
                                 UInt64 *outSeed) {
    if (device != kDeviceObject) return kAudioHardwareBadDeviceError;
    const uint64_t start = atomic_load(&gTimelineStart), now = mach_absolute_time();
    const Float64 ticksPerPeriod = gTicksPerFrame * kZeroTimeStampPeriod;
    const Float64 periods = now > start ? floor((Float64)(now - start) / ticksPerPeriod) : 0;
    *outSampleTime = periods * kZeroTimeStampPeriod;
    *outHostTime = start + (uint64_t)(periods * ticksPerPeriod);
    *outSeed = atomic_load(&gTimelineSeed);
    return noErr;
}

static OSStatus WillDoIOOperation(__unused AudioServerPlugInDriverRef driver, AudioObjectID device,
                                  __unused UInt32 client, UInt32 operation, Boolean *outWillDo,
                                  Boolean *outWillDoInPlace) {
    if (device != kDeviceObject) return kAudioHardwareBadDeviceError;
    if (outWillDo != NULL) *outWillDo = operation == kAudioServerPlugInIOOperationReadInput;
    if (outWillDoInPlace != NULL) *outWillDoInPlace = true;
    return noErr;
}

static OSStatus BeginOrEndIOOperation(__unused AudioServerPlugInDriverRef driver, AudioObjectID device,
                                      __unused UInt32 client, __unused UInt32 operation, __unused UInt32 frames,
                                      __unused const AudioServerPlugInIOCycleInfo *cycle) {
    return device == kDeviceObject ? noErr : kAudioHardwareBadDeviceError;
}

static OSStatus DoIOOperation(__unused AudioServerPlugInDriverRef driver, AudioObjectID device, AudioObjectID stream,
                              __unused UInt32 client, UInt32 operation, UInt32 frames,
                              const AudioServerPlugInIOCycleInfo *cycle, void *mainBuffer,
                              __unused void *secondaryBuffer) {
    if (device != kDeviceObject || stream != kStreamObject) return kAudioHardwareBadObjectError;
    if (operation == kAudioServerPlugInIOOperationReadInput && mainBuffer != NULL) {
        darko_mic_ring_read(&gRing, (int64_t)cycle->mInputTime.mSampleTime, mainBuffer, frames, mach_absolute_time());
    }
    return noErr;
}

#pragma mark - The plug-in

static HRESULT QueryInterface(void *driver, REFIID uuid, LPVOID *outInterface);
/// One instance, for the life of the process.
static ULONG AddOrRelease(__unused void *driver) { return 1; }

static OSStatus Initialize(__unused AudioServerPlugInDriverRef driver, AudioServerPlugInHostRef host) {
    gHost = host;
    gLog = os_log_create(kPlugInBundleID, "driver");
    gNotifications = dispatch_queue_create(kPlugInBundleID ".notifications", DISPATCH_QUEUE_SERIAL);
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    const Float64 ticksPerSecond = 1e9 * timebase.denom / timebase.numer;
    gTicksPerFrame = ticksPerSecond / DARKO_MIC_SAMPLE_RATE;
    gTicksPerMS = ticksPerSecond / 1000;
    atomic_store(&gTimelineStart, mach_absolute_time());
    darko_mic_ring_init(&gRing);
    readOwnSignature();
    return noErr;
}

static OSStatus CreateDevice(__unused AudioServerPlugInDriverRef driver, __unused CFDictionaryRef description,
                             __unused const AudioServerPlugInClientInfo *client, __unused AudioObjectID *outDevice) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus DestroyDevice(__unused AudioServerPlugInDriverRef driver, __unused AudioObjectID device) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus DeviceClientChanged(__unused AudioServerPlugInDriverRef driver, AudioObjectID device,
                                    __unused const AudioServerPlugInClientInfo *client) {
    return device == kDeviceObject ? noErr : kAudioHardwareBadDeviceError;
}

/// Nothing about the device ever changes.
static OSStatus ConfigurationChange(__unused AudioServerPlugInDriverRef driver, AudioObjectID device,
                                    __unused UInt64 action, __unused void *info) {
    return device == kDeviceObject ? noErr : kAudioHardwareBadDeviceError;
}

static AudioServerPlugInDriverInterface gInterface = {
    .QueryInterface = QueryInterface,
    .AddRef = AddOrRelease,
    .Release = AddOrRelease,
    .Initialize = Initialize,
    .CreateDevice = CreateDevice,
    .DestroyDevice = DestroyDevice,
    .AddDeviceClient = DeviceClientChanged,
    .RemoveDeviceClient = DeviceClientChanged,
    .PerformDeviceConfigurationChange = ConfigurationChange,
    .AbortDeviceConfigurationChange = ConfigurationChange,
    .HasProperty = HasProperty,
    .IsPropertySettable = IsPropertySettable,
    .GetPropertyDataSize = GetPropertyDataSize,
    .GetPropertyData = GetPropertyData,
    .SetPropertyData = SetPropertyData,
    .StartIO = StartIO,
    .StopIO = StopIO,
    .GetZeroTimeStamp = GetZeroTimeStamp,
    .WillDoIOOperation = WillDoIOOperation,
    .BeginIOOperation = BeginOrEndIOOperation,
    .DoIOOperation = DoIOOperation,
    .EndIOOperation = BeginOrEndIOOperation,
};
static AudioServerPlugInDriverInterface *gInterfacePointer = &gInterface;

static HRESULT QueryInterface(__unused void *driver, REFIID uuid, LPVOID *outInterface) {
    CFUUIDRef asked = CFUUIDCreateFromUUIDBytes(NULL, uuid);
    bool ours = CFEqual(asked, IUnknownUUID) || CFEqual(asked, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(asked);
    if (outInterface == NULL) return E_POINTER;
    *outInterface = ours ? &gInterfacePointer : NULL;
    return ours ? S_OK : E_NOINTERFACE;
}

/// The plug-in's factory (Info.plist's `CFPlugInFactories`).
__attribute__((visibility("default")))
void *DarkoMicrophoneCreate(CFAllocatorRef allocator, CFUUIDRef type);

void *DarkoMicrophoneCreate(__unused CFAllocatorRef allocator, CFUUIDRef type) {
    return CFEqual(type, kAudioServerPlugInTypeUUID) ? &gInterfacePointer : NULL;
}
