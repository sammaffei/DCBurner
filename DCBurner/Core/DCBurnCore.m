//
//  DCBurnCore.m
//  DCBurner
//

#import "DCBurnCore.h"
#include <stdio.h>
#include <string.h>

NSString * const DCBurnErrorDomain = @"DCBurner";

// ---------------------------------------------------------------------------
// MMC write-parameter values used by DiscRecording track properties.
// (Same numbers as kDRBlockType..., kDRDataForm..., etc. in DRCoreTrack.h;
// spelled out here so we don't depend on which header exports them.)
// ---------------------------------------------------------------------------
enum {
    kBlockSizeAudio      = 2352,
    kBlockSizeData       = 2048,

    kBlockTypeAudio      = 0,   // raw 2352
    kBlockTypeMode1      = 8,   // Mode 1, 2048
    kBlockTypeMode2Form1 = 10,  // Mode 2 Form 1 (XA), 2048, drive builds sub-header/EDC/ECC

    kDataFormAudio       = 0,
    kDataFormMode1       = 0x10,
    kDataFormMode2       = 0x20,

    kTrackModeAudio      = 0,
    kTrackModeData       = 4,

    kSessionFormatCDDA   = 0x00, // CD-DA / CD-ROM
    kSessionFormatCDXA   = 0x20, // CD-ROM XA (needed for the Dreamcast boot session)
};

static const double kCD1xKBps   = 176.4;
static const double kSpeedMax   = 65535.0;

static BOOL DCExtractSector(const uint8_t *src, uint32_t srcSize, DCTrackKind kind, uint8_t *dst);

/// One-line, sorted "key=value" description of a property dictionary.
static NSString *DCDescribe(NSDictionary *d) {
    NSMutableArray *parts = [NSMutableArray array];
    NSArray *keys = [[d allKeys] sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        return [[a description] compare:[b description]];
    }];
    for (id k in keys) {
        id v = d[k];
        NSString *vs = [v isKindOfClass:[NSDictionary class]] ? [NSString stringWithFormat:@"{%@}", DCDescribe(v)]
                     : [v isKindOfClass:[NSArray class]] ? [NSString stringWithFormat:@"[%lu items]", (unsigned long)[v count]]
                     : [[v description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        [parts addObject:[NSString stringWithFormat:@"%@=%@", k, vs]];
    }
    return [parts componentsJoinedByString:@", "];
}

static void DCOnMain(dispatch_block_t b) {
    if ([NSThread isMainThread]) b(); else dispatch_async(dispatch_get_main_queue(), b);
}

// ===========================================================================
#pragma mark - DCTrackSpec / options / info
// ===========================================================================

@implementation DCTrackSpec
- (instancetype)init {
    if ((self = [super init])) { _expectedLBA = -1; }
    return self;
}
@end

@implementation DCBurnOptions
@end

@implementation DCDeviceInfo
@end

// ===========================================================================
#pragma mark - Track producer
// ===========================================================================

/// Feeds sectors from the image file to DiscRecording, converting each source
/// sector (2048/2336/2352/2448 bytes) into the block size being written.
@interface DCTrackProducer : NSObject {
    FILE     *_fp;
    uint8_t  *_scratch;
    size_t    _scratchSize;
    uint32_t  _produced;
}
@property (nonatomic, strong) DCTrackSpec *spec;
@property (nonatomic, copy, nullable) DCLogBlock log;
@property (nonatomic, copy, nullable) NSString *failure;
@end

@implementation DCTrackProducer

- (void)dealloc { [self closeFile]; }

- (void)closeFile {
    if (_fp) { fclose(_fp); _fp = NULL; }
    if (_scratch) { free(_scratch); _scratch = NULL; _scratchSize = 0; }
}

- (void)say:(NSString *)s {
    DCLogBlock l = self.log;
    if (l) DCOnMain(^{ l(s); });
}

- (uint32_t)outBlockSize {
    return self.spec.kind == DCTrackKindAudio ? kBlockSizeAudio : kBlockSizeData;
}

// --- DRTrackDataProduction ------------------------------------------------

- (uint64_t)estimateLengthOfTrack:(DRTrack *)track {
    return self.spec.sectorCount;
}

- (BOOL)prepareTrack:(DRTrack *)track forBurn:(DRBurn *)burn toMedia:(NSDictionary *)mediaInfo {
    [self closeFile];
    _produced = 0;
    self.failure = nil;

    _fp = fopen(self.spec.path.fileSystemRepresentation, "rb");
    if (!_fp) {
        self.failure = [NSString stringWithFormat:@"Could not open %@", self.spec.path.lastPathComponent];
        [self say:self.failure];
        return NO;
    }
    if (fseeko(_fp, (off_t)self.spec.dataOffset, SEEK_SET) != 0) {
        self.failure = @"Could not seek to track data";
        [self say:self.failure];
        return NO;
    }

    NSDictionary *props = [track properties];
    [self say:[NSString stringWithFormat:@"  track properties: %@", DCDescribe(props)]];
    if (mediaInfo) [self say:[NSString stringWithFormat:@"  media at prepare: %@", DCDescribe(mediaInfo)]];

    // If DiscRecording tells us where the track starts, check it against the
    // image. The boot track's filesystem is built for a fixed LBA (usually 11702).
    NSNumber *addr = nil;
    for (id key in props) {
        if ([key isKindOfClass:[NSString class]] &&
            [(NSString *)key rangeOfString:@"Address" options:NSCaseInsensitiveSearch].location != NSNotFound &&
            [props[key] isKindOfClass:[NSNumber class]]) { addr = props[key]; break; }
    }
    int64_t expected = self.spec.expectedLBA;
    if (addr && expected >= 0) {
        int64_t a = addr.longLongValue;
        if (a == expected) [self say:[NSString stringWithFormat:@"  ✓ track starts at LBA %lld as the image expects", a]];
        else [self say:[NSString stringWithFormat:@"  ⚠︎ DiscRecording address %lld, image expects %lld", a, expected]];
    }
    return YES;
}

- (void)cleanupTrackAfterBurn:(DRTrack *)track {
    [self closeFile];
}

- (uint32_t)producePreGapForTrack:(DRTrack *)track
                       intoBuffer:(char *)buffer
                           length:(uint32_t)bufferLength
                        atAddress:(uint64_t)address
                        blockSize:(uint32_t)blockSize
                          ioFlags:(uint32_t *)flags {
    memset(buffer, 0, bufferLength);
    return bufferLength;
}

- (uint32_t)produceDataForTrack:(DRTrack *)track
                     intoBuffer:(char *)buffer
                         length:(uint32_t)bufferLength
                      atAddress:(uint64_t)address
                      blockSize:(uint32_t)blockSize
                        ioFlags:(uint32_t *)flags {
    if (!_fp || self.failure) return 0;

    uint32_t outSize = [self outBlockSize];
    if (blockSize != outSize) {
        self.failure = [NSString stringWithFormat:@"Drive asked for %u-byte blocks, expected %u", blockSize, outSize];
        [self say:self.failure];
        return 0;
    }

    uint32_t remaining = self.spec.sectorCount - _produced;
    uint32_t blocks = bufferLength / outSize;
    if (blocks > remaining) blocks = remaining;
    if (blocks == 0) return 0;

    uint32_t srcSize = self.spec.sourceSectorSize;
    size_t need = (size_t)blocks * srcSize;
    if (_scratchSize < need) {
        free(_scratch);
        _scratch = malloc(need);
        _scratchSize = _scratch ? need : 0;
        if (!_scratch) { self.failure = @"Out of memory"; return 0; }
    }
    if (fread(_scratch, 1, need, _fp) != need) {
        self.failure = @"Image file ended early (truncated or corrupt CDI?)";
        [self say:self.failure];
        return 0;
    }

    uint8_t *out = (uint8_t *)buffer;
    NSDictionary<NSNumber *, NSData *> *patches = self.spec.sectorPatches;
    for (uint32_t i = 0; i < blocks; i++) {
        const uint8_t *src = _scratch + (size_t)i * srcSize;
        uint8_t *dst = out + (size_t)i * outSize;
        if (!DCExtractSector(src, srcSize, self.spec.kind, dst)) {
            self.failure = [NSString stringWithFormat:@"Can't convert %u-byte sectors for this track type", srcSize];
            [self say:self.failure];
            return 0;
        }
        if (patches.count) {
            NSData *p = patches[@(_produced + i)];
            if (p.length == 2048 && outSize == 2048) memcpy(dst, p.bytes, 2048);
        }
    }
    _produced += blocks;
    return blocks * outSize;
}

/// Copies the part of a source sector that gets written.
static BOOL DCExtractSector(const uint8_t *src, uint32_t srcSize, DCTrackKind kind, uint8_t *dst) {
    if (kind == DCTrackKindAudio) {
        if (srcSize == 2352 || srcSize == 2448) { memcpy(dst, src, 2352); return YES; }
        return NO;
    }
    // Data: copy the 2048 bytes of user data. The drive regenerates the
    // header, sub-header and error-correction bytes when it writes.
    switch (srcSize) {
        case 2048:
            memcpy(dst, src, 2048); return YES;
        case 2336:                                  // Mode 2 without sync/header
            memcpy(dst, src + 8, 2048); return YES; // skip 8-byte sub-header
        case 2352:
        case 2448: {                                // raw sector (+ subchannel)
            uint8_t mode = src[15];
            if (mode == 1) { memcpy(dst, src + 16, 2048); return YES; }
            if (mode == 2) { memcpy(dst, src + 24, 2048); return YES; }
            memset(dst, 0, 2048); return YES;       // mode 0 / empty sector
        }
        default:
            return NO;
    }
}

@end

// ===========================================================================
#pragma mark - Burner
// ===========================================================================

@interface DCBurner ()
@property (nonatomic, strong) DRDevice *device;
@property (nonatomic, strong, nullable) DRBurn *burn;
@property (nonatomic, strong) DCBurnOptions *options;
@property (nonatomic, copy) DCProgressBlock progress;
@property (nonatomic, copy) DCLogBlock log;
@property (nonatomic, copy, nullable) DCCompletionBlock completion;
@property (nonatomic, strong, nullable) NSMutableArray<DCTrackProducer *> *producers;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, copy, nullable) NSString *lastState;
@property (nonatomic, assign) double lastPercent;
@property (nonatomic, copy, nullable) NSString *previousState;
@property (nonatomic, copy, nullable) NSDate *startedAt;
@end

@implementation DCBurner

+ (NSArray<DRDevice *> *)availableDevices {
    NSMutableArray *out = [NSMutableArray array];
    for (DRDevice *d in [DRDevice devices]) {
        NSDictionary *caps = [d info][DRDeviceWriteCapabilitiesKey];
        if ([caps[DRDeviceCanWriteCDRKey] boolValue]) [out addObject:d];
    }
    return out;
}

+ (DCDeviceInfo *)infoForDevice:(DRDevice *)device {
    DCDeviceInfo *i = [DCDeviceInfo new];
    NSDictionary *info = [device info];
    i.name = [device displayName] ?: @"Unknown burner";
    NSDictionary *caps = info[DRDeviceWriteCapabilitiesKey];
    i.canWriteCDR = [caps[DRDeviceCanWriteCDRKey] boolValue];
    i.canWriteTAO = [caps[DRDeviceCanWriteCDTAOKey] boolValue];
    i.sessionCount = -1;
    i.mediaDump = @"";

    NSDictionary *status = [device status];
    i.mediaPresent = [status[DRDeviceMediaStateKey] isEqual:DRDeviceMediaStateMediaPresent];
    NSDictionary *media = status[DRDeviceMediaInfoKey];
    if (i.mediaPresent && media) {
        i.mediaIsCD         = [media[DRDeviceMediaClassKey] isEqual:DRDeviceMediaClassCD];
        i.mediaIsRewritable = [media[DRDeviceMediaIsErasableKey] boolValue];
        i.mediaIsBlank      = [media[DRDeviceMediaIsBlankKey] boolValue];
        i.mediaIsAppendable = [media[DRDeviceMediaIsAppendableKey] boolValue];
        i.blocksFree        = [media[DRDeviceMediaBlocksFreeKey] unsignedLongLongValue];
        i.blocksUsed        = [media[DRDeviceMediaBlocksUsedKey] unsignedLongLongValue];
        if (media[DRDeviceMediaSessionCountKey]) i.sessionCount = [media[DRDeviceMediaSessionCountKey] integerValue];
        i.mediaDump = DCDescribe(media);
        NSString *type = media[DRDeviceMediaTypeKey] ?: @"disc";
        if ([type hasPrefix:@"DRDeviceMediaType"]) type = [type substringFromIndex:17];
        double minutes = (double)i.blocksFree / 75.0 / 60.0;
        if (i.mediaIsBlank) {
            i.mediaSummary = [NSString stringWithFormat:@"%@, blank, %.0f min free", type, minutes];
        } else if (i.mediaIsAppendable) {
            i.mediaSummary = [NSString stringWithFormat:@"%@, open — %ld session(s) written, %.0f min free",
                              type, (long)MAX(i.sessionCount, 0), minutes];
        } else {
            i.mediaSummary = [NSString stringWithFormat:@"%@, closed", type];
        }
    } else if ([status[DRDeviceMediaStateKey] isEqual:DRDeviceMediaStateInTransition]) {
        i.mediaSummary = @"Reading disc…";
    } else {
        i.mediaSummary = @"No disc";
    }
    return i;
}

+ (BOOL)ejectDevice:(DRDevice *)device {
    if ([device ejectMedia]) return YES;
    return [device openTray];
}

- (instancetype)initWithDevice:(DRDevice *)device {
    if ((self = [super init])) { _device = device; }
    return self;
}

- (void)dealloc {
    [[DRNotificationCenter currentRunLoopCenter] removeObserver:self name:DRBurnStatusChangedNotification object:nil];
}

- (void)say:(NSString *)s { if (self.log) self.log(s); }

- (NSError *)errorWithText:(NSString *)text code:(NSInteger)code {
    return [NSError errorWithDomain:DCBurnErrorDomain code:code userInfo:@{ NSLocalizedDescriptionKey: text }];
}

- (void)burnSessions:(NSArray<NSArray<DCTrackSpec *> *> *)sessions
             options:(DCBurnOptions *)options
            progress:(DCProgressBlock)progress
                 log:(DCLogBlock)log
          completion:(DCCompletionBlock)completion {
    NSAssert([NSThread isMainThread], @"call on main thread");
    if (self.running) { completion([self errorWithText:@"A burn is already running." code:1]); return; }

    self.options = options;
    self.progress = progress;
    self.log = log;
    self.completion = completion;
    self.cancelled = NO;
    self.running = YES;

    DCDeviceInfo *info = [DCBurner infoForDevice:self.device];
    [self say:[NSString stringWithFormat:@"Burner: %@ — %@", info.name, info.mediaSummary]];
    [self say:[NSString stringWithFormat:@"  media: %@", info.mediaDump]];
    if (!info.mediaPresent) { [self finish:[self errorWithText:@"Insert a blank CD-R." code:2]]; return; }
    if (!info.mediaIsCD)    { [self finish:[self errorWithText:@"The disc in the drive is not a CD." code:3]]; return; }
    if (options.appendToDisc) {
        if (info.mediaIsBlank || !info.mediaIsAppendable) {
            [self finish:[self errorWithText:@"This step needs the open disc from step 1 in the drive." code:4]]; return;
        }
    } else if (!info.mediaIsBlank) {
        [self finish:[self errorWithText:@"The disc isn't blank. Use a new CD-R." code:4]]; return;
    }
    if (!info.canWriteTAO) [self say:@"⚠︎ Drive doesn't report Track-At-Once support; trying anyway."];
    if (info.mediaIsRewritable) [self say:@"⚠︎ This is a CD-RW. Most Dreamcast drives can't read CD-RW reliably."];

    self.producers = [NSMutableArray array];
    NSMutableArray *layoutSessions = [NSMutableArray array];
    for (NSArray<DCTrackSpec *> *s in sessions) {
        NSMutableArray *tracks = [NSMutableArray array];
        [s enumerateObjectsUsingBlock:^(DCTrackSpec *spec, NSUInteger idx, BOOL *stop) {
            [tracks addObject:[self trackForSpec:spec firstInSession:(idx == 0)]];
        }];
        [layoutSessions addObject:tracks];
    }
    id layout = layoutSessions.count == 1 ? layoutSessions.firstObject : layoutSessions;

    [self say:[NSString stringWithFormat:@"Writing %lu session(s), %@%@, speed %@…",
               (unsigned long)layoutSessions.count,
               options.leaveOpen ? @"leaving the disc open" : @"closing the disc",
               options.simulate ? @" (SIMULATION — laser off)" : @"",
               options.speedX > 0 ? [NSString stringWithFormat:@"%.0fx", options.speedX] : @"max"]];

    DRBurn *burn = [DRBurn burnForDevice:self.device];
    NSMutableDictionary *bp = [[burn properties] mutableCopy] ?: [NSMutableDictionary dictionary];
    bp[DRBurnAppendableKey]         = @(options.leaveOpen);
    bp[DRBurnStrategyKey]           = DRBurnStrategyCDTAO;   // Track-At-Once, like DiscJuggler/cdrecord
    bp[DRBurnStrategyIsRequiredKey] = @YES;
    bp[DRBurnRequestedSpeedKey]     = @(options.speedX > 0 ? options.speedX * kCD1xKBps : kSpeedMax);
    bp[DRBurnTestingKey]            = @(options.simulate);
    bp[DRBurnVerifyDiscKey]         = @NO;
    bp[DRBurnUnderrunProtectionKey] = @YES;
    bp[DRBurnCompletionActionKey]   = (!options.leaveOpen && options.ejectWhenDone)
                                        ? DRBurnCompletionActionEject : DRBurnCompletionActionMount;
    [burn setProperties:bp];
    [self say:[NSString stringWithFormat:@"  burn properties: %@", DCDescribe([burn properties])]];

    self.burn = burn;
    self.lastState = nil;
    self.lastPercent = 0;
    self.startedAt = [NSDate date];
    [[DRNotificationCenter currentRunLoopCenter] addObserver:self
                                                    selector:@selector(burnStatusChanged:)
                                                        name:DRBurnStatusChangedNotification
                                                      object:burn];
    [burn writeLayout:layout];
}

- (void)cancel {
    if (!self.running) return;
    self.cancelled = YES;
    if (self.burn) { [self say:@"Cancelling…"]; [self.burn abort]; }
    else [self finish:[self errorWithText:@"Cancelled." code:99]];
}

- (DRTrack *)trackForSpec:(DCTrackSpec *)spec firstInSession:(BOOL)first {
    DCTrackProducer *p = [DCTrackProducer new];
    p.spec = spec;
    p.log = self.log;
    [self.producers addObject:p];

    DRTrack *t = [[DRTrack alloc] initWithProducer:p];
    NSMutableDictionary *props = [[t properties] mutableCopy] ?: [NSMutableDictionary dictionary];
    props[DRTrackLengthKey] = [DRMSF msfWithFrames:spec.sectorCount];
    props[DRVerificationTypeKey] = DRVerificationTypeNone;
    if (first && self.options.firstTrackPregap >= 0) {
        // The drive provides a session's first gap itself in Track-At-Once.
        props[DRPreGapLengthKey] = [DRMSF msfWithFrames:(UInt32)self.options.firstTrackPregap];
    } else if (!first) {
        // Later tracks get exactly the gap the image has (often 0 for back-to-back
        // CD audio). DiscRecording's default of 150 would push every following track,
        // and the boot session, 150 sectors further out per track.
        props[DRPreGapLengthKey] = [DRMSF msfWithFrames:spec.expectedPregap];
    }

    switch (spec.kind) {
        case DCTrackKindAudio:
            props[DRBlockSizeKey]     = @(kBlockSizeAudio);
            props[DRBlockTypeKey]     = @(kBlockTypeAudio);
            props[DRDataFormKey]      = @(kDataFormAudio);
            props[DRTrackModeKey]     = @(kTrackModeAudio);
            props[DRSessionFormatKey] = @(kSessionFormatCDDA);
            break;
        case DCTrackKindMode1:
            props[DRBlockSizeKey]     = @(kBlockSizeData);
            props[DRBlockTypeKey]     = @(kBlockTypeMode1);
            props[DRDataFormKey]      = @(kDataFormMode1);
            props[DRTrackModeKey]     = @(kTrackModeData);
            props[DRSessionFormatKey] = @(kSessionFormatCDDA);
            break;
        case DCTrackKindMode2:
            props[DRBlockSizeKey]     = @(kBlockSizeData);
            props[DRBlockTypeKey]     = @(kBlockTypeMode2Form1);
            props[DRDataFormKey]      = @(kDataFormMode2);
            props[DRTrackModeKey]     = @(kTrackModeData);
            props[DRSessionFormatKey] = @(kSessionFormatCDXA);
            break;
    }
    [t setProperties:props];
    return t;
}

- (void)burnStatusChanged:(NSNotification *)note {
    DRBurn *burn = [note object];
    if (burn != self.burn) return;
    NSDictionary *status = [note userInfo] ?: [burn status];
    NSString *state = status[DRStatusStateKey];

    double pct = [status[DRStatusPercentCompleteKey] doubleValue];
    if (pct < 0) pct = 0;
    if (pct > 0) self.lastPercent = pct;

    if (state && ![state isEqual:self.lastState]) {
        self.previousState = self.lastState;
        self.lastState = state;
        NSString *label = [self labelForState:state];
        if (label) [self say:label];
    }
    if (self.progress) self.progress(pct, [self labelForState:state] ?: @"Working…");

    if ([state isEqual:DRStatusStateDone]) {
        [self stopObserving:burn];
        for (DCTrackProducer *p in self.producers) {
            if (p.failure) { [self finish:[self errorWithText:p.failure code:10]]; return; }
        }
        if (self.progress) self.progress(1.0, @"Done");
        [self finish:nil];
    } else if ([state isEqual:DRStatusStateFailed]) {
        [self stopObserving:burn];
        NSString *msg = nil;
        for (DCTrackProducer *p in self.producers) if (p.failure) msg = p.failure;
        NSDictionary *err = status[DRErrorStatusKey];
        [self say:[NSString stringWithFormat:@"  failed at %.1f%% after %.0f s, while: %@",
                   self.lastPercent * 100.0, -[self.startedAt timeIntervalSinceNow],
                   [self labelForState:self.previousState] ?: (self.previousState ?: @"?")]];
        if (err) [self say:[NSString stringWithFormat:@"  error status: %@", DCDescribe(err)]];
        if (!msg) msg = err[DRErrorStatusErrorStringKey];
        if (!msg && err[DRErrorStatusErrorKey]) msg = [NSString stringWithFormat:@"DiscRecording error %@", err[DRErrorStatusErrorKey]];
        if (self.cancelled) msg = @"Cancelled.";
        [self finish:[self errorWithText:msg ?: @"The burn failed." code:self.cancelled ? 99 : 11]];
    }
}

- (nullable NSString *)labelForState:(NSString *)state {
    if (!state) return nil;
    NSDictionary *labels = @{
        DRStatusStatePreparing:    @"Preparing…",
        DRStatusStateVerifying:    @"Verifying…",
        DRStatusStateSessionOpen:  @"Opening session…",
        DRStatusStateTrackOpen:    @"Opening track…",
        DRStatusStateTrackWrite:   @"Writing…",
        DRStatusStateTrackClose:   @"Closing track…",
        DRStatusStateSessionClose: @"Closing session…",
        DRStatusStateFinishing:    @"Finishing…",
        DRStatusStateDone:         @"Burn complete.",
        DRStatusStateFailed:       @"Burn failed.",
    };
    return labels[state];
}

- (void)stopObserving:(DRBurn *)burn {
    [[DRNotificationCenter currentRunLoopCenter] removeObserver:self name:DRBurnStatusChangedNotification object:burn];
    self.burn = nil;
}

- (void)finish:(nullable NSError *)error {
    self.running = NO;
    self.burn = nil;
    self.producers = nil;
    DCCompletionBlock c = self.completion;
    self.completion = nil;
    if (c) c(error);
}

@end
