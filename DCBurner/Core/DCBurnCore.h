//
//  DCBurnCore.h
//  DCBurner
//
//  Thin Objective-C layer over Apple's DiscRecording framework.
//  Written in Objective-C on purpose: DiscRecording's track-producer
//  callbacks are an old-style (informal) protocol and its constants are
//  plain C strings/enums, which are much less fragile to use from Obj-C
//  than from Swift.
//

#import <Foundation/Foundation.h>
#import <DiscRecording/DiscRecording.h>

NS_ASSUME_NONNULL_BEGIN

/// What kind of sectors a track should be written as.
typedef NS_ENUM(NSInteger, DCTrackKind) {
    DCTrackKindAudio = 0,   // CD-DA, 2352-byte blocks
    DCTrackKindMode1 = 1,   // Mode 1, 2048-byte blocks
    DCTrackKindMode2 = 2,   // Mode 2 Form 1 (CD-ROM XA), 2048-byte blocks
};

/// One track to burn, described as a slice of a source image file.
@interface DCTrackSpec : NSObject
@property (nonatomic, copy)   NSString   *path;            // source image file
@property (nonatomic, assign) uint64_t    dataOffset;      // byte offset of first sector (pregap already skipped)
@property (nonatomic, assign) uint32_t    sectorCount;     // sectors to write
@property (nonatomic, assign) uint32_t    sourceSectorSize;// 2048, 2336, 2352 or 2448
@property (nonatomic, assign) DCTrackKind kind;
@property (nonatomic, assign) int64_t     expectedLBA;     // start LBA recorded in the image (-1 = unknown)
@property (nonatomic, assign) uint32_t    expectedPregap;  // pregap recorded in the image
/// Track-relative sector number → 2048 bytes written in place of that sector's user data.
@property (nonatomic, copy, nullable) NSDictionary<NSNumber *, NSData *> *sectorPatches;
@end

@interface DCBurnOptions : NSObject
@property (nonatomic, assign) double    speedX;          // 0 = drive maximum
@property (nonatomic, assign) BOOL      simulate;        // laser off test burn
@property (nonatomic, assign) BOOL      ejectWhenDone;
@property (nonatomic, assign) BOOL      leaveOpen;       // don't close the disc (more sessions follow)
@property (nonatomic, assign) BOOL      appendToDisc;    // disc already has sessions; add to it
@property (nonatomic, assign) NSInteger firstTrackPregap;// extra gap blocks the host writes before each session's first track; -1 = framework default (150), 0 = none
@end

/// Snapshot of a burner and the disc in it.
@interface DCDeviceInfo : NSObject
@property (nonatomic, copy)   NSString *name;
@property (nonatomic, assign) BOOL      canWriteCDR;
@property (nonatomic, assign) BOOL      canWriteTAO;
@property (nonatomic, assign) BOOL      mediaPresent;
@property (nonatomic, assign) BOOL      mediaIsCD;
@property (nonatomic, assign) BOOL      mediaIsRewritable;
@property (nonatomic, assign) BOOL      mediaIsBlank;
@property (nonatomic, assign) BOOL      mediaIsAppendable;
@property (nonatomic, assign) uint64_t  blocksFree;
@property (nonatomic, assign) uint64_t  blocksUsed;
@property (nonatomic, assign) NSInteger sessionCount;    // -1 if unknown
@property (nonatomic, copy)   NSString *mediaSummary;
@property (nonatomic, copy)   NSString *mediaDump;       // every media key DiscRecording reports, for the log
@end

typedef void (^DCProgressBlock)(double fraction, NSString *status);
typedef void (^DCLogBlock)(NSString *line);
typedef void (^DCCompletionBlock)(NSError * _Nullable error);

@interface DCBurner : NSObject

+ (NSArray<DRDevice *> *)availableDevices;
+ (DCDeviceInfo *)infoForDevice:(DRDevice *)device;
/// Ejects the disc (opening the tray if the drive has one). Blocking; call off the main thread.
+ (BOOL)ejectDevice:(DRDevice *)device NS_SWIFT_NAME(ejectDisc(in:));

- (instancetype)initWithDevice:(DRDevice *)device;

/// Burns `sessions` (each an array of tracks, in disc order) in one pass.
/// All callbacks arrive on the main thread. Must be called on the main thread.
- (void)burnSessions:(NSArray<NSArray<DCTrackSpec *> *> *)sessions
             options:(DCBurnOptions *)options
            progress:(DCProgressBlock)progress
                 log:(DCLogBlock)log
          completion:(DCCompletionBlock)completion;

- (void)cancel;

@end

NS_ASSUME_NONNULL_END
