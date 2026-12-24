#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface DLDeviceInfo : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSArray<NSString *> *inputConnections;
@property (nonatomic, copy) NSArray<NSString *> *outputConnections;
@end

typedef NS_ENUM(NSInteger, DLPixelFormat) {
    DLPixelFormatUYVY = 0
};

@class DLManager;

@protocol DLCaptureDelegate <NSObject>
// Delivered on a background dispatch queue. Buffer is owned by the caller
// for the duration of the call (don't retain past return).
- (void)capture:(DLManager *)manager
     didReceiveFrameBytes:(const void *)bytes
     byteCount:(NSUInteger)byteCount
     width:(NSInteger)width
     height:(NSInteger)height
     stride:(NSInteger)stride
     pixelFormat:(DLPixelFormat)pf;
@end

// Posted whenever DLBridge writes a diagnostic line. userInfo[@"msg"] is the
// line text. Delivered on the main queue.
extern NSNotificationName const DLDiagnosticNotification;

// Append a diagnostic line from Swift. Writes to NSLog, the log file at
// ~/Library/Logs/SDIScope.log, and posts DLDiagnosticNotification.
#ifdef __cplusplus
extern "C"
#endif
void DLDiagnosticLog(NSString *msg);

@interface DLManager : NSObject
+ (instancetype)shared;
@property (nonatomic, weak) id<DLCaptureDelegate> delegate;

// NO: whether the DeckLink framework was found and interface iterator built.
- (BOOL)available;
- (nullable NSString *)loadError;

- (NSArray<DLDeviceInfo *> *)listDevices;

- (BOOL)startCaptureWithDeviceIndex:(NSInteger)deviceIdx
                    connectionIndex:(NSInteger)connectionIdx
                              error:(NSError **)error;
- (void)stopCapture;

- (BOOL)startOutputWithDeviceIndex:(NSInteger)deviceIdx
                   connectionIndex:(NSInteger)connectionIdx
                             width:(NSInteger)width
                            height:(NSInteger)height
                             error:(NSError **)error;
- (void)stopOutput;

- (void)pushFrameBytes:(const void *)bytes
             byteCount:(NSUInteger)byteCount
                 width:(NSInteger)width
                height:(NSInteger)height;
@end

NS_ASSUME_NONNULL_END
