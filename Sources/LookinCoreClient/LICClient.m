#import "LICClient.h"

#import "LookinCore.h"
#import "../LookinCore/LookinStaticAsyncUpdateTask.h"
#import "../LookinCore/LookinEventHandler.h"
#import "../LookinCore/LookinTuple.h"
#import "../LookinCore/LookinAttributesGroup.h"
#import "../LookinCore/LookinAttributesSection.h"
#import "../LookinCore/LookinAttribute.h"
#import "../LookinCore/LookinAutoLayoutConstraint.h"
#import <dispatch/dispatch.h>

static NSString * const LICErrorDomain = @"LookInsideCLI";

typedef NS_ENUM(NSInteger, LICErrorCode) {
    LICErrorCodeInvalidResponse = 1,
    LICErrorCodeTargetNotFound = 2,
    LICErrorCodeTimeout = 3,
    LICErrorCodeDisconnected = 4,
    LICErrorCodeServerVersion = 5,
};

@implementation LICDiscoveredTarget
@end

@interface LICPendingRequest : NSObject
@property(nonatomic, strong) dispatch_semaphore_t semaphore;
@property(nonatomic, strong, nullable) LookinConnectionResponseAttachment *attachment;
@property(nonatomic, strong, nullable) NSError *error;
@property(nonatomic, assign) BOOL finished;
@end

@implementation LICPendingRequest
- (instancetype)init {
    if (self = [super init]) {
        _semaphore = dispatch_semaphore_create(0);
    }
    return self;
}
@end

@interface LICChannelSession : NSObject <Lookin_PTChannelDelegate>
@property(nonatomic, strong) Lookin_PTChannel *channel;
@property(nonatomic, strong) NSMutableDictionary<NSString *, LICPendingRequest *> *pendingRequests;
@property(nonatomic, strong) dispatch_queue_t callbackQueue;
@property(nonatomic, assign) uint32_t nextTag;
@end

@implementation LICChannelSession

- (instancetype)init {
    if (self = [super init]) {
        _callbackQueue = dispatch_queue_create("com.lookinside.cli.peertalk", DISPATCH_QUEUE_SERIAL);
        Lookin_PTProtocol *protocol = [Lookin_PTProtocol sharedProtocolForQueue:_callbackQueue];
        _channel = [[Lookin_PTChannel alloc] initWithProtocol:protocol delegate:self];
        _pendingRequests = [NSMutableDictionary dictionary];
        _nextTag = 1;
    }
    return self;
}

- (void)close {
    [self.channel close];
}

- (NSString *)_keyWithType:(uint32_t)type tag:(uint32_t)tag {
    return [NSString stringWithFormat:@"%u:%u", type, tag];
}

- (uint32_t)_allocateTag {
    uint32_t tag = self.nextTag;
    self.nextTag += 1;
    return tag;
}

- (void)_setPendingRequest:(LICPendingRequest *)pending forKey:(NSString *)key {
    @synchronized (self) {
        self.pendingRequests[key] = pending;
    }
}

- (nullable LICPendingRequest *)_pendingRequestForKey:(NSString *)key {
    @synchronized (self) {
        return self.pendingRequests[key];
    }
}

- (void)_removePendingRequestForKey:(NSString *)key {
    @synchronized (self) {
        [self.pendingRequests removeObjectForKey:key];
    }
}

- (NSArray<LICPendingRequest *> *)_allPendingRequests {
    @synchronized (self) {
        return self.pendingRequests.allValues.copy;
    }
}

- (LookinConnectionResponseAttachment *)validatedRequestType:(uint32_t)type data:(NSObject *)data pingTimeout:(NSTimeInterval)pingTimeout requestTimeout:(NSTimeInterval)requestTimeout error:(NSError **)error {
    LookinConnectionResponseAttachment *pingResponse = [self requestType:LookinRequestTypePing data:nil timeout:pingTimeout error:error];
    if (!pingResponse) {
        return nil;
    }

    NSError *versionError = [self.class validateServerVersion:pingResponse.lookinServerVersion];
    if (versionError) {
        if (error) {
            *error = versionError;
        }
        return nil;
    }

    return [self requestType:type data:data timeout:requestTimeout error:error];
}

- (LookinConnectionResponseAttachment *)requestType:(uint32_t)type data:(NSObject *)data timeout:(NSTimeInterval)timeout error:(NSError **)error {
    if (!self.channel.isConnected) {
        if (error) {
            *error = [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeDisconnected userInfo:@{NSLocalizedDescriptionKey:@"The target connection is not active."}];
        }
        return nil;
    }

    uint32_t tag = [self _allocateTag];
    NSString *key = [self _keyWithType:type tag:tag];
    LICPendingRequest *pending = [[LICPendingRequest alloc] init];
    [self _setPendingRequest:pending forKey:key];

    LookinConnectionAttachment *attachment = [LookinConnectionAttachment new];
    attachment.data = data;
    NSError *archiveError = nil;
    NSData *archivedData = [NSKeyedArchiver archivedDataWithRootObject:attachment requiringSecureCoding:YES error:&archiveError];
    if (archiveError) {
        [self _removePendingRequestForKey:key];
        if (error) {
            *error = archiveError;
        }
        return nil;
    }

    dispatch_data_t payload = [archivedData createReferencingDispatchData];
    __weak typeof(self) weakSelf = self;
    [self.channel sendFrameOfType:type tag:tag withPayload:payload callback:^(NSError *callbackError) {
        if (!callbackError) {
            return;
        }
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) {
            return;
        }
        LICPendingRequest *activePending = [self _pendingRequestForKey:key];
        if (!activePending || activePending.finished) {
            return;
        }
        activePending.error = callbackError;
        activePending.finished = YES;
        dispatch_semaphore_signal(activePending.semaphore);
    }];

    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC));
    long waitResult = dispatch_semaphore_wait(pending.semaphore, deadline);
    [self _removePendingRequestForKey:key];

    if (waitResult != 0) {
        if (error) {
            *error = [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeTimeout userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"Request %u timed out after %.2fs.", type, timeout]}];
        }
        return nil;
    }

    if (pending.error) {
        if (error) {
            *error = pending.error;
        }
        return nil;
    }

    if (!pending.attachment) {
        if (error) {
            *error = [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeInvalidResponse userInfo:@{NSLocalizedDescriptionKey:@"Request finished without a response attachment."}];
        }
        return nil;
    }

    if (pending.attachment.appIsInBackground) {
        if (error) {
            *error = [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeInvalidResponse userInfo:@{NSLocalizedDescriptionKey:@"The target app is in the background and cannot answer requests."}];
        }
        return nil;
    }

    if (pending.attachment.error) {
        if (error) {
            *error = pending.attachment.error;
        }
        return nil;
    }

    return pending.attachment;
}

+ (NSError *)validateServerVersion:(NSInteger)serverVersion {
    if (serverVersion == -1 || serverVersion == 100) {
        return [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeServerVersion userInfo:@{NSLocalizedDescriptionKey:@"Server version is too old for this client."}];
    }
    if (serverVersion > LOOKIN_SUPPORTED_SERVER_MAX) {
        return [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeServerVersion userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"Server version %@ is newer than this client supports.", @(serverVersion)]}];
    }
    if (serverVersion < LOOKIN_SUPPORTED_SERVER_MIN) {
        return [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeServerVersion userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"Server version %@ is older than this client supports.", @(serverVersion)]}];
    }
    return nil;
}

- (BOOL)ioFrameChannel:(Lookin_PTChannel *)channel shouldAcceptFrameOfType:(uint32_t)type tag:(uint32_t)tag payloadSize:(uint32_t)payloadSize {
    return [self _pendingRequestForKey:[self _keyWithType:type tag:tag]] != nil;
}

- (void)ioFrameChannel:(Lookin_PTChannel *)channel didReceiveFrameOfType:(uint32_t)type tag:(uint32_t)tag payload:(Lookin_PTData *)payload {
    NSString *key = [self _keyWithType:type tag:tag];
    LICPendingRequest *pending = [self _pendingRequestForKey:key];
    if (!pending || pending.finished) {
        return;
    }

    NSData *data = [NSData dataWithContentsOfDispatchData:payload.dispatchData];
    NSError *unarchiveError = nil;
    NSObject *object = [NSKeyedUnarchiver unarchivedObjectOfClass:[NSObject class] fromData:data error:&unarchiveError];
    if (unarchiveError) {
        pending.error = unarchiveError;
    } else if (![object isKindOfClass:[LookinConnectionResponseAttachment class]]) {
        pending.error = [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeInvalidResponse userInfo:@{NSLocalizedDescriptionKey:@"Received an unexpected response payload."}];
    } else {
        pending.attachment = (LookinConnectionResponseAttachment *)object;
    }

    pending.finished = YES;
    dispatch_semaphore_signal(pending.semaphore);
}

- (void)ioFrameChannel:(Lookin_PTChannel *)channel didEndWithError:(NSError *)error {
    NSError *finalError = error ?: [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeDisconnected userInfo:@{NSLocalizedDescriptionKey:@"The target connection ended unexpectedly."}];
    for (LICPendingRequest *pending in [self _allPendingRequests]) {
        if (pending.finished) {
            continue;
        }
        pending.error = finalError;
        pending.finished = YES;
        dispatch_semaphore_signal(pending.semaphore);
    }
    @synchronized (self) {
        [self.pendingRequests removeAllObjects];
    }
}

@end

@interface LICClient ()
- (LICChannelSession *)connectToLoopbackPort:(NSInteger)port timeout:(NSTimeInterval)timeout retries:(NSInteger)retries retryDelay:(NSTimeInterval)retryDelay error:(NSError **)error;
- (nullable LICDiscoveredTarget *)directTargetForTransport:(NSString *)transport port:(NSInteger)port deviceID:(nullable NSString *)deviceID appInfoIdentifier:(NSInteger)appInfoIdentifier error:(NSError **)error;
- (BOOL)parseTargetID:(NSString *)targetID transport:(NSString * __autoreleasing *)transport port:(NSInteger *)port deviceID:(NSString * __autoreleasing *)deviceID appInfoIdentifier:(NSInteger *)appInfoIdentifier;
- (nullable LICChannelSession *)openSessionForTarget:(LICDiscoveredTarget *)target error:(NSError **)error;
- (nullable LookinHierarchyInfo *)fetchHierarchyWithSession:(LICChannelSession *)session error:(NSError **)error;
- (nullable LookinHierarchyInfo *)fetchHierarchyWithSession:(LICChannelSession *)session withAttributes:(BOOL)withAttributes error:(NSError **)error;
- (nullable NSArray<LookinDisplayItemDetail *> *)fetchHierarchyDetailsWithHierarchyInfo:(LookinHierarchyInfo *)hierarchyInfo preferViewOID:(BOOL)preferViewOID session:(LICChannelSession *)session error:(NSError **)error;
@end

static unsigned long LICBestObjectOIDForItem(LookinDisplayItem *item, BOOL preferViewOID) {
    if (preferViewOID && item.viewObject.oid) {
        return item.viewObject.oid;
    }
    if (item.layerObject.oid) {
        return item.layerObject.oid;
    }
    if (item.viewObject.oid) {
        return item.viewObject.oid;
    }
    return 0;
}

@implementation LICClient

- (NSArray<LICDiscoveredTarget *> *)listTargets:(NSError **)error {
    NSMutableArray<LICDiscoveredTarget *> *targets = [NSMutableArray array];
    [targets addObjectsFromArray:[self simulatorTargets]];
    [targets addObjectsFromArray:[self macTargets]];
    [targets addObjectsFromArray:[self usbTargets]];
    [targets sortUsingComparator:^NSComparisonResult(LICDiscoveredTarget *lhs, LICDiscoveredTarget *rhs) {
        NSComparisonResult transportCompare = [lhs.transport compare:rhs.transport];
        if (transportCompare != NSOrderedSame) {
            return transportCompare;
        }
        NSComparisonResult appCompare = [lhs.appName localizedCaseInsensitiveCompare:rhs.appName];
        if (appCompare != NSOrderedSame) {
            return appCompare;
        }
        return [lhs.targetID compare:rhs.targetID];
    }];
    return targets;
}

- (LICDiscoveredTarget *)inspectTargetWithID:(NSString *)targetID error:(NSError **)error {
    LICDiscoveredTarget *target = [self resolveTargetID:targetID error:error];
    return target;
}

- (NSString *)hierarchyForTargetID:(NSString *)targetID format:(NSString *)format error:(NSError **)error {
    return [self hierarchyForTargetID:targetID format:format options:nil error:error];
}

- (NSString *)hierarchyForTargetID:(NSString *)targetID format:(NSString *)format options:(NSDictionary *)options error:(NSError **)error {
    BOOL requestAttrList = [options[@"withAttributes"] boolValue];
    LookinHierarchyInfo *hierarchyInfo = [self fetchHierarchyForTargetID:targetID withAttributes:requestAttrList error:error];
    if (!hierarchyInfo) {
        return nil;
    }

    if ([format isEqualToString:@"json"]) {
        NSDictionary *payload = [self hierarchyJSONObject:hierarchyInfo options:options];
        NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:error];
        if (!data) {
            return nil;
        }
        return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    }

    return [self renderTree:hierarchyInfo];
}

- (NSURL *)exportTargetID:(NSString *)targetID outputPath:(NSString *)outputPath error:(NSError **)error {
    LICDiscoveredTarget *target = [self resolveTargetID:targetID error:error];
    if (!target) {
        return nil;
    }

    LICChannelSession *session = [self openSessionForTarget:target error:error];
    if (!session) {
        return nil;
    }

    LookinHierarchyInfo *hierarchyInfo = [self fetchHierarchyWithSession:session error:error];
    if (!hierarchyInfo) {
        [session close];
        return nil;
    }

    NSString *expandedPath = [outputPath stringByExpandingTildeInPath];
    NSURL *url = [NSURL fileURLWithPath:expandedPath];
    [[NSFileManager defaultManager] createDirectoryAtURL:url.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];

    NSString *ext = url.pathExtension.lowercaseString;
    if ([ext isEqualToString:@"archive"] || [ext isEqualToString:@"lookin"] || [ext isEqualToString:@"lookinside"]) {
        BOOL preferViewOID = (hierarchyInfo.appInfo.deviceType == LookinAppInfoDeviceMac);
        NSArray<LookinDisplayItemDetail *> *details = [self fetchHierarchyDetailsWithHierarchyInfo:hierarchyInfo preferViewOID:preferViewOID session:session error:error];
        [session close];
        if (!details) {
            return nil;
        }

        NSMutableDictionary<NSNumber *, NSData *> *soloScreenshots = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSNumber *, NSData *> *groupScreenshots = [NSMutableDictionary dictionary];
        for (LookinDisplayItemDetail *detail in details) {
            if (detail.failureCode != 0 || detail.displayItemOid == 0) {
                continue;
            }
#if TARGET_OS_IPHONE
            NSData *soloData = UIImagePNGRepresentation(detail.soloScreenshot);
#elif TARGET_OS_OSX
            NSData *soloData = [detail.soloScreenshot TIFFRepresentation];
#endif
            if (soloData) {
                soloScreenshots[@(detail.displayItemOid)] = soloData;
            }
#if TARGET_OS_IPHONE
            NSData *groupData = UIImagePNGRepresentation(detail.groupScreenshot);
#elif TARGET_OS_OSX
            NSData *groupData = [detail.groupScreenshot TIFFRepresentation];
#endif
            if (groupData) {
                groupScreenshots[@(detail.displayItemOid)] = groupData;
            }
        }

        LookinHierarchyFile *archive = [LookinHierarchyFile new];
        archive.serverVersion = hierarchyInfo.serverVersion;
        archive.hierarchyInfo = hierarchyInfo;
        archive.soloScreenshots = soloScreenshots.copy;
        archive.groupScreenshots = groupScreenshots.copy;
        NSData *data = [NSKeyedArchiver archivedDataWithRootObject:archive requiringSecureCoding:YES error:error];
        if (!data) {
            return nil;
        }
        if (![data writeToURL:url options:NSDataWritingAtomic error:error]) {
            return nil;
        }
        return url;
    }

    [session close];

    NSDictionary *payload = [self hierarchyJSONObject:hierarchyInfo options:nil];
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:error];
    if (!data) {
        return nil;
    }
    if (![data writeToURL:url options:NSDataWritingAtomic error:error]) {
        return nil;
    }
    return url;
}

- (NSArray<LICDiscoveredTarget *> *)simulatorTargets {
    NSMutableArray<LICDiscoveredTarget *> *targets = [NSMutableArray array];
    for (NSInteger port = LookinSimulatorIPv4PortNumberStart; port <= LookinSimulatorIPv4PortNumberEnd; port++) {
        NSError *error = nil;
        LICChannelSession *session = [self connectToLoopbackPort:port timeout:0.6 retries:2 retryDelay:0.1 error:&error];
        if (!session) {
            continue;
        }
        LICDiscoveredTarget *target = [self targetFromSession:session transport:@"simulator" port:port deviceID:nil error:nil];
        [session close];
        if (target) {
            [targets addObject:target];
        }
    }
    return targets;
}

- (NSArray<LICDiscoveredTarget *> *)macTargets {
    NSMutableArray<LICDiscoveredTarget *> *targets = [NSMutableArray array];
    for (NSInteger port = LookinMacIPv4PortNumberStart; port <= LookinMacIPv4PortNumberEnd; port++) {
        NSError *error = nil;
        LICChannelSession *session = [self connectToLoopbackPort:port timeout:0.6 retries:2 retryDelay:0.1 error:&error];
        if (!session) {
            continue;
        }
        LICDiscoveredTarget *target = [self targetFromSession:session transport:@"mac" port:port deviceID:nil error:nil];
        [session close];
        if (target) {
            [targets addObject:target];
        }
    }
    return targets;
}

- (NSArray<LICDiscoveredTarget *> *)usbTargets {
    NSMutableArray<LICDiscoveredTarget *> *targets = [NSMutableArray array];
    NSArray<NSNumber *> *deviceIDs = [self attachedUSBDeviceIDs];
    if (deviceIDs.count == 0) {
        return targets;
    }

    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        for (NSNumber *deviceID in deviceIDs) {
            for (NSInteger port = LookinUSBDeviceIPv4PortNumberStart; port <= LookinUSBDeviceIPv4PortNumberEnd; port++) {
                NSError *error = nil;
                LICChannelSession *session = [self connectToUSBDeviceID:deviceID port:port error:&error];
                if (!session) {
                    continue;
                }
                LICDiscoveredTarget *target = [self targetFromSession:session transport:@"usb" port:port deviceID:deviceID.stringValue error:nil];
                [session close];
                if (target) {
                    @synchronized (targets) {
                        [targets addObject:target];
                    }
                }
            }
        }
        dispatch_semaphore_signal(done);
    });

    while (dispatch_semaphore_wait(done, DISPATCH_TIME_NOW) != 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                 beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
    return targets;
}

- (NSArray<NSNumber *> *)attachedUSBDeviceIDs {
    NSMutableOrderedSet<NSNumber *> *deviceIDs = [NSMutableOrderedSet orderedSet];
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    id token = [center addObserverForName:Lookin_PTUSBDeviceDidAttachNotification object:[Lookin_PTUSBHub sharedHub] queue:nil usingBlock:^(NSNotification *note) {
        NSNumber *deviceID = note.userInfo[@"DeviceID"];
        if (deviceID) {
            [deviceIDs addObject:deviceID];
        }
    }];

    [Lookin_PTUSBHub sharedHub];
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:2.0]];
    [center removeObserver:token];
    return deviceIDs.array;
}

- (LICChannelSession *)connectToLoopbackPort:(NSInteger)port timeout:(NSTimeInterval)timeout error:(NSError **)error {
    return [self connectToLoopbackPort:port timeout:timeout retries:0 retryDelay:0 error:error];
}

- (LICChannelSession *)connectToLoopbackPort:(NSInteger)port timeout:(NSTimeInterval)timeout retries:(NSInteger)retries retryDelay:(NSTimeInterval)retryDelay error:(NSError **)error {
    NSError *latestError = nil;
    for (NSInteger attempt = 0; attempt <= retries; attempt++) {
        LICChannelSession *session = [self _connectToLoopbackPortOnce:port timeout:timeout error:&latestError];
        if (session) {
            return session;
        }
        if (attempt < retries) {
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:retryDelay]];
        }
    }
    if (error) {
        *error = latestError;
    }
    return nil;
}

- (LICChannelSession *)_connectToLoopbackPortOnce:(NSInteger)port timeout:(NSTimeInterval)timeout error:(NSError **)error {
    LICChannelSession *session = [[LICChannelSession alloc] init];
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    __block NSError *callbackError = nil;
    [session.channel connectToPort:(in_port_t)port IPv4Address:INADDR_LOOPBACK callback:^(NSError *connectError, Lookin_PTAddress *address) {
        callbackError = connectError;
        dispatch_semaphore_signal(semaphore);
    }];
    long waitResult = dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
    if (waitResult != 0) {
        [session close];
        if (error) {
            *error = [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeTimeout userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"Timed out connecting to loopback port %@", @(port)]}];
        }
        return nil;
    }
    if (callbackError) {
        [session close];
        if (error) {
            *error = callbackError;
        }
        return nil;
    }
    return session;
}

- (LICChannelSession *)connectToSimulatorPort:(NSInteger)port error:(NSError **)error {
    return [self connectToLoopbackPort:port timeout:0.6 error:error];
}

- (LICChannelSession *)connectToUSBDeviceID:(NSNumber *)deviceID port:(NSInteger)port error:(NSError **)error {
    LICChannelSession *session = [[LICChannelSession alloc] init];
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    __block NSError *callbackError = nil;
    [session.channel connectToPort:(int)port overUSBHub:[Lookin_PTUSBHub sharedHub] deviceID:deviceID callback:^(NSError *connectError) {
        callbackError = connectError;
        dispatch_semaphore_signal(semaphore);
    }];
    long waitResult = dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)));
    if (waitResult != 0) {
        [session close];
        if (error) {
            *error = [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeTimeout userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"Timed out connecting to USB port %@ on device %@.", @(port), deviceID]}];
        }
        return nil;
    }
    if (callbackError) {
        [session close];
        if (error) {
            *error = callbackError;
        }
        return nil;
    }
    return session;
}

- (LICDiscoveredTarget *)targetFromSession:(LICChannelSession *)session transport:(NSString *)transport port:(NSInteger)port deviceID:(NSString *)deviceID error:(NSError **)error {
    NSDictionary *params = @{@"needImages": @NO, @"local": @[]};
    LookinConnectionResponseAttachment *response = [session validatedRequestType:LookinRequestTypeApp data:params pingTimeout:0.5 requestTimeout:2 error:error];
    if (!response) {
        return nil;
    }
    if (![response.data isKindOfClass:[LookinAppInfo class]]) {
        if (error) {
            *error = [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeInvalidResponse userInfo:@{NSLocalizedDescriptionKey:@"App payload was not a LookinAppInfo object."}];
        }
        return nil;
    }
    LookinAppInfo *appInfo = (LookinAppInfo *)response.data;
    LICDiscoveredTarget *target = [LICDiscoveredTarget new];
    target.transport = transport;
    target.port = port;
    target.deviceID = deviceID;
    target.appName = appInfo.appName ?: @"Unknown App";
    target.bundleIdentifier = appInfo.appBundleIdentifier ?: @"";
    target.deviceDescription = appInfo.deviceDescription ?: @"";
    target.osDescription = appInfo.osDescription ?: @"";
    target.serverVersion = appInfo.serverVersion;
    target.serverReadableVersion = appInfo.serverReadableVersion ?: @"";
    target.appInfoIdentifier = appInfo.appInfoIdentifier;
    NSMutableArray<NSString *> *pieces = [NSMutableArray arrayWithObject:transport];
    if (deviceID.length && ![transport isEqualToString:@"mac"]) {
        [pieces addObject:deviceID];
    }
    [pieces addObject:[NSString stringWithFormat:@"%@", @(port)]];
    [pieces addObject:[NSString stringWithFormat:@"%@", @(appInfo.appInfoIdentifier)]];
    target.targetID = [pieces componentsJoinedByString:@":"];
    return target;
}

- (LICDiscoveredTarget *)resolveTargetID:(NSString *)targetID error:(NSError **)error {
    NSArray<LICDiscoveredTarget *> *targets = [self listTargets:nil];
    for (LICDiscoveredTarget *target in targets) {
        if ([target.targetID isEqualToString:targetID]) {
            return target;
        }
    }

    NSString *transport = nil;
    NSString *deviceID = nil;
    NSInteger port = 0;
    NSInteger appInfoIdentifier = 0;
    if ([self parseTargetID:targetID transport:&transport port:&port deviceID:&deviceID appInfoIdentifier:&appInfoIdentifier]) {
        for (LICDiscoveredTarget *target in targets) {
            if (![target.transport isEqualToString:transport]) {
                continue;
            }
            if (target.appInfoIdentifier != appInfoIdentifier) {
                continue;
            }
            if (target.port != port) {
                continue;
            }
            if (deviceID.length > 0 && ![target.deviceID isEqualToString:deviceID]) {
                continue;
            }
            return target;
        }

        LICDiscoveredTarget *directTarget = [self directTargetForTransport:transport port:port deviceID:deviceID appInfoIdentifier:appInfoIdentifier error:nil];
        if (directTarget) {
            return directTarget;
        }
    }

    NSMutableDictionary *userInfo = [NSMutableDictionary dictionary];
    if (targets.count == 0) {
        userInfo[NSLocalizedDescriptionKey] = [NSString stringWithFormat:@"Target '%@' was not found. No inspectable apps are currently available.", targetID];
    } else {
        NSArray<NSString *> *available = [targets valueForKey:@"targetID"];
        userInfo[NSLocalizedDescriptionKey] = [NSString stringWithFormat:@"Target '%@' was not found. Available targets: %@", targetID, [available componentsJoinedByString:@", "]];
    }
    if (error) {
        *error = [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeTargetNotFound userInfo:userInfo];
    }
    return nil;
}

- (LookinHierarchyInfo *)fetchHierarchyForTargetID:(NSString *)targetID error:(NSError **)error {
    return [self fetchHierarchyForTargetID:targetID withAttributes:NO error:error];
}

- (LookinHierarchyInfo *)fetchHierarchyForTargetID:(NSString *)targetID withAttributes:(BOOL)withAttributes error:(NSError **)error {
    LICDiscoveredTarget *target = [self resolveTargetID:targetID error:error];
    if (!target) {
        return nil;
    }

    LICChannelSession *session = [self openSessionForTarget:target error:error];
    if (!session) {
        return nil;
    }

    LookinHierarchyInfo *hierarchyInfo = [self fetchHierarchyWithSession:session withAttributes:withAttributes error:error];
    [session close];
    return hierarchyInfo;
}

- (LICChannelSession *)openSessionForTarget:(LICDiscoveredTarget *)target error:(NSError **)error {
    __block LICChannelSession *session = nil;
    __block NSError *connectError = nil;
    if ([target.transport isEqualToString:@"usb"]) {
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            session = [self connectToUSBDeviceID:@(target.deviceID.integerValue) port:target.port error:&connectError];
            dispatch_semaphore_signal(done);
        });
        while (dispatch_semaphore_wait(done, DISPATCH_TIME_NOW) != 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
    } else {
        session = [self connectToLoopbackPort:target.port timeout:0.8 retries:3 retryDelay:0.1 error:&connectError];
    }
    if (!session && error) {
        *error = connectError;
    }
    return session;
}

- (LookinHierarchyInfo *)fetchHierarchyWithSession:(LICChannelSession *)session error:(NSError **)error {
    return [self fetchHierarchyWithSession:session withAttributes:NO error:error];
}

- (LookinHierarchyInfo *)fetchHierarchyWithSession:(LICChannelSession *)session withAttributes:(BOOL)withAttributes error:(NSError **)error {
    NSMutableDictionary *params = [NSMutableDictionary dictionaryWithDictionary:@{@"clientVersion": LOOKIN_SERVER_READABLE_VERSION}];
    if (withAttributes) {
        params[@"attrList"] = @YES;
    }
    NSTimeInterval requestTimeout = withAttributes ? 10 : 5;
    LookinConnectionResponseAttachment *response = [session validatedRequestType:LookinRequestTypeHierarchy data:params pingTimeout:2 requestTimeout:requestTimeout error:error];
    if (!response) {
        return nil;
    }
    if (![response.data isKindOfClass:[LookinHierarchyInfo class]]) {
        if (error) {
            *error = [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeInvalidResponse userInfo:@{NSLocalizedDescriptionKey:@"Hierarchy payload was not a LookinHierarchyInfo object."}];
        }
        return nil;
    }
    return (LookinHierarchyInfo *)response.data;
}

- (NSArray<LookinDisplayItemDetail *> *)fetchHierarchyDetailsWithHierarchyInfo:(LookinHierarchyInfo *)hierarchyInfo preferViewOID:(BOOL)preferViewOID session:(LICChannelSession *)session error:(NSError **)error {
    NSArray<LookinDisplayItem *> *flatItems = [LookinDisplayItem flatItemsFromHierarchicalItems:hierarchyInfo.displayItems ?: @[]];
    NSMutableArray<LookinStaticAsyncUpdateTask *> *tasks = [NSMutableArray array];
    for (LookinDisplayItem *item in flatItems) {
        unsigned long oid = LICBestObjectOIDForItem(item, preferViewOID);
        if (oid == 0) {
            continue;
        }

        LookinStaticAsyncUpdateTask *groupTask = [LookinStaticAsyncUpdateTask new];
        groupTask.oid = oid;
        groupTask.taskType = LookinStaticAsyncUpdateTaskTypeGroupScreenshot;
        groupTask.attrRequest = LookinDetailUpdateTaskAttrRequest_NotNeed;
        groupTask.clientReadableVersion = LOOKIN_SERVER_READABLE_VERSION;
        [tasks addObject:groupTask];

        if (item.isExpandable) {
            LookinStaticAsyncUpdateTask *soloTask = [LookinStaticAsyncUpdateTask new];
            soloTask.oid = oid;
            soloTask.taskType = LookinStaticAsyncUpdateTaskTypeSoloScreenshot;
            soloTask.attrRequest = LookinDetailUpdateTaskAttrRequest_NotNeed;
            soloTask.clientReadableVersion = LOOKIN_SERVER_READABLE_VERSION;
            [tasks addObject:soloTask];
        }
    }

    LookinStaticAsyncUpdateTasksPackage *package = [LookinStaticAsyncUpdateTasksPackage new];
    package.tasks = tasks.copy;

    LookinConnectionResponseAttachment *response = [session validatedRequestType:LookinRequestTypeHierarchyDetails data:@[package] pingTimeout:2 requestTimeout:30 error:error];
    if (!response) {
        return nil;
    }
    if (![response.data isKindOfClass:[NSArray class]]) {
        if (error) {
            *error = [NSError errorWithDomain:LICErrorDomain code:LICErrorCodeInvalidResponse userInfo:@{NSLocalizedDescriptionKey:@"Hierarchy details payload was not an array."}];
        }
        return nil;
    }
    return (NSArray<LookinDisplayItemDetail *> *)response.data;
}

- (nullable LICDiscoveredTarget *)directTargetForTransport:(NSString *)transport port:(NSInteger)port deviceID:(nullable NSString *)deviceID appInfoIdentifier:(NSInteger)appInfoIdentifier error:(NSError **)error {
    LICChannelSession *session = nil;
    if ([transport isEqualToString:@"usb"]) {
        session = [self connectToUSBDeviceID:@(deviceID.integerValue) port:port error:error];
    } else {
        session = [self connectToLoopbackPort:port timeout:0.8 retries:3 retryDelay:0.1 error:error];
    }
    if (!session) {
        return nil;
    }

    LICDiscoveredTarget *target = [self targetFromSession:session transport:transport port:port deviceID:deviceID error:error];
    [session close];
    if (!target) {
        return nil;
    }
    if (target.appInfoIdentifier != appInfoIdentifier) {
        return nil;
    }
    return target;
}

- (BOOL)parseTargetID:(NSString *)targetID transport:(NSString * __autoreleasing *)transport port:(NSInteger *)port deviceID:(NSString * __autoreleasing *)deviceID appInfoIdentifier:(NSInteger *)appInfoIdentifier {
    NSArray<NSString *> *pieces = [targetID componentsSeparatedByString:@":"];
    if (pieces.count < 3) {
        return NO;
    }

    NSString *resolvedTransport = pieces.firstObject ?: @"";
    NSString *resolvedDeviceID = nil;
    NSInteger resolvedPort = 0;
    NSInteger resolvedAppInfoIdentifier = 0;

    if ([resolvedTransport isEqualToString:@"usb"]) {
        if (pieces.count != 4) {
            return NO;
        }
        resolvedDeviceID = pieces[1];
        resolvedPort = pieces[2].integerValue;
        resolvedAppInfoIdentifier = pieces[3].integerValue;
    } else {
        if (pieces.count != 3) {
            return NO;
        }
        resolvedPort = pieces[1].integerValue;
        resolvedAppInfoIdentifier = pieces[2].integerValue;
    }

    if (resolvedPort <= 0 || resolvedAppInfoIdentifier <= 0) {
        return NO;
    }

    if (transport) {
        *transport = resolvedTransport;
    }
    if (port) {
        *port = resolvedPort;
    }
    if (deviceID) {
        *deviceID = resolvedDeviceID;
    }
    if (appInfoIdentifier) {
        *appInfoIdentifier = resolvedAppInfoIdentifier;
    }
    return YES;
}

- (NSDictionary *)hierarchyJSONObject:(LookinHierarchyInfo *)hierarchyInfo options:(NSDictionary *)options {
    NSMutableArray *items = [NSMutableArray array];
    for (LookinDisplayItem *item in hierarchyInfo.displayItems ?: @[]) {
        NSDictionary *itemJSON = [self itemJSONObject:item depth:0 options:options];
        if (itemJSON) {
            [items addObject:itemJSON];
        }
    }
    return @{
        @"app": [self appJSONObject:hierarchyInfo.appInfo],
        @"serverVersion": @(hierarchyInfo.serverVersion),
        @"displayItems": items,
        @"collapsedClassList": hierarchyInfo.collapsedClassList ?: @[],
        @"colorAlias": hierarchyInfo.colorAlias ?: @{},
    };
}

- (NSDictionary *)appJSONObject:(LookinAppInfo *)appInfo {
    if (!appInfo) {
        return @{};
    }
    return @{
        @"appName": appInfo.appName ?: @"",
        @"bundleIdentifier": appInfo.appBundleIdentifier ?: @"",
        @"deviceDescription": appInfo.deviceDescription ?: @"",
        @"deviceType": [NSString stringWithFormat:@"%@", @(appInfo.deviceType)],
        @"osDescription": appInfo.osDescription ?: @"",
        @"osMainVersion": @(appInfo.osMainVersion),
        @"screenWidth": @(appInfo.screenWidth),
        @"screenHeight": @(appInfo.screenHeight),
        @"screenScale": @(appInfo.screenScale),
        @"serverVersion": @(appInfo.serverVersion),
        @"serverReadableVersion": appInfo.serverReadableVersion ?: @"",
        @"swiftEnabledInLookinServer": @(appInfo.swiftEnabledInLookinServer),
        @"appInfoIdentifier": @(appInfo.appInfoIdentifier),
    };
}

- (NSDictionary *)itemJSONObject:(LookinDisplayItem *)item {
    return [self itemJSONObject:item depth:0 options:nil];
}

- (NSDictionary *)itemJSONObject:(LookinDisplayItem *)item depth:(NSUInteger)depth options:(NSDictionary *)options {
    LookinObject *displayObject = item.displayingObject;

    // Apply filters
    BOOL filterVisible = [options[@"filterVisible"] boolValue];
    if (filterVisible && (item.isHidden || item.alpha <= 0)) {
        return nil;
    }

    NSString *className = [displayObject rawClassName] ?: @"";
    NSString *filterClass = options[@"filterClass"];
    if (filterClass.length > 0 && [className hasPrefix:filterClass]) {
        return nil;
    }

    NSInteger maxDepth = [options[@"maxDepth"] integerValue];
    BOOL hasMaxDepth = options[@"maxDepth"] != nil;

    NSMutableArray *children = [NSMutableArray array];
    if (!hasMaxDepth || (NSInteger)depth < maxDepth) {
        for (LookinDisplayItem *child in item.subitems ?: @[]) {
            NSDictionary *childJSON = [self itemJSONObject:child depth:depth + 1 options:options];
            if (childJSON) {
                [children addObject:childJSON];
            }
        }
    }

    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    dict[@"className"] = className;
    dict[@"memoryAddress"] = displayObject.memoryAddress ?: @"";
    dict[@"oid"] = @(displayObject.oid);
    dict[@"frame"] = [self rectDictionary:item.frame];
    dict[@"bounds"] = [self rectDictionary:item.bounds];
    dict[@"alpha"] = @(item.alpha);
    dict[@"isHidden"] = @(item.isHidden);
    dict[@"representedAsKeyWindow"] = @(item.representedAsKeyWindow);
    dict[@"customDisplayTitle"] = item.customDisplayTitle ?: @"";
    dict[@"children"] = children;

    // Extended fields (populated by server even without attrList)
    dict[@"classChainList"] = displayObject.classChainList ?: @[];
    if (item.hostViewControllerObject) {
        dict[@"viewControllerClass"] = [item.hostViewControllerObject rawClassName] ?: [NSNull null];
    } else {
        dict[@"viewControllerClass"] = [NSNull null];
    }
    dict[@"backgroundColor"] = [self colorJSONValue:item.backgroundColor];

    // Event handlers
    if (item.eventHandlers.count > 0) {
        NSMutableArray *handlers = [NSMutableArray arrayWithCapacity:item.eventHandlers.count];
        for (LookinEventHandler *handler in item.eventHandlers) {
            [handlers addObject:[self eventHandlerJSONObject:handler]];
        }
        dict[@"eventHandlers"] = handlers;
    } else {
        dict[@"eventHandlers"] = @[];
    }

    // Attribute groups (populated only when attrList:YES on server)
    NSArray<LookinAttributesGroup *> *attrGroups = [item queryAllAttrGroupList];
    if (attrGroups.count > 0) {
        NSMutableArray *groupsJSON = [NSMutableArray arrayWithCapacity:attrGroups.count];
        for (LookinAttributesGroup *group in attrGroups) {
            [groupsJSON addObject:[self attrGroupJSONObject:group]];
        }
        dict[@"attributeGroups"] = groupsJSON;
    }

    return [dict copy];
}

#pragma mark - Color Serialization

- (id)colorJSONValue:(id)color {
    if (!color || [color isKindOfClass:[NSNull class]]) {
        return [NSNull null];
    }
#if TARGET_OS_IPHONE
    if ([color isKindOfClass:[UIColor class]]) {
        CGFloat r = 0, g = 0, b = 0, a = 0;
        [(UIColor *)color getRed:&r green:&g blue:&b alpha:&a];
        return @{@"r": @(r), @"g": @(g), @"b": @(b), @"a": @(a)};
    }
#elif TARGET_OS_OSX
    if ([color isKindOfClass:[NSColor class]]) {
        NSColor *rgbColor = [(NSColor *)color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
        if (rgbColor) {
            return @{@"r": @(rgbColor.redComponent), @"g": @(rgbColor.greenComponent), @"b": @(rgbColor.blueComponent), @"a": @(rgbColor.alphaComponent)};
        }
    }
#endif
    return [NSNull null];
}

#pragma mark - Event Handler Serialization

- (NSDictionary *)eventHandlerJSONObject:(LookinEventHandler *)handler {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    dict[@"handlerType"] = handler.handlerType == LookinEventHandlerTypeTargetAction ? @"targetAction" : @"gesture";
    dict[@"eventName"] = handler.eventName ?: @"";

    if (handler.targetActions.count > 0) {
        NSMutableArray *actions = [NSMutableArray arrayWithCapacity:handler.targetActions.count];
        for (LookinStringTwoTuple *tuple in handler.targetActions) {
            [actions addObject:@{
                @"target": tuple.first ?: @"",
                @"action": tuple.second ?: @"",
            }];
        }
        dict[@"targetActions"] = actions;
    }

    if (handler.handlerType == LookinEventHandlerTypeGesture) {
        dict[@"gestureRecognizerIsEnabled"] = @(handler.gestureRecognizerIsEnabled);
        if (handler.inheritedRecognizerName.length > 0) {
            dict[@"inheritedRecognizerName"] = handler.inheritedRecognizerName;
        }
    }

    return [dict copy];
}

#pragma mark - Attribute Group Serialization

- (NSDictionary *)attrGroupJSONObject:(LookinAttributesGroup *)group {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    dict[@"identifier"] = group.identifier ?: @"";
    if ([group isUserCustom] && group.userCustomTitle.length > 0) {
        dict[@"title"] = group.userCustomTitle;
    }

    NSMutableArray *sections = [NSMutableArray array];
    for (LookinAttributesSection *section in group.attrSections ?: @[]) {
        [sections addObject:[self attrSectionJSONObject:section]];
    }
    dict[@"sections"] = sections;
    return [dict copy];
}

- (NSDictionary *)attrSectionJSONObject:(LookinAttributesSection *)section {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    dict[@"identifier"] = section.identifier ?: @"";

    NSMutableArray *attrs = [NSMutableArray array];
    for (LookinAttribute *attr in section.attributes ?: @[]) {
        [attrs addObject:[self attributeJSONObject:attr]];
    }
    dict[@"attributes"] = attrs;
    return [dict copy];
}

- (NSDictionary *)attributeJSONObject:(LookinAttribute *)attr {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    dict[@"identifier"] = attr.identifier ?: @"";
    if ([attr isUserCustom] && attr.displayTitle.length > 0) {
        dict[@"title"] = attr.displayTitle;
    }
    dict[@"type"] = [self attrTypeName:attr.attrType];
    dict[@"value"] = [self attrValueJSON:attr.value forType:attr.attrType];

    if (attr.extraValue && attr.attrType == LookinAttrTypeEnumString) {
        dict[@"enumCases"] = attr.extraValue;
    }

    return [dict copy];
}

- (NSString *)attrTypeName:(LookinAttrType)type {
    switch (type) {
        case LookinAttrTypeNSString: return @"string";
        case LookinAttrTypeBOOL: return @"bool";
        case LookinAttrTypeFloat: return @"float";
        case LookinAttrTypeDouble: return @"double";
        case LookinAttrTypeInt: return @"int";
        case LookinAttrTypeShort: return @"short";
        case LookinAttrTypeLong: return @"long";
        case LookinAttrTypeLongLong: return @"longLong";
        case LookinAttrTypeUnsignedInt: return @"uint";
        case LookinAttrTypeUnsignedShort: return @"ushort";
        case LookinAttrTypeUnsignedLong: return @"ulong";
        case LookinAttrTypeUnsignedLongLong: return @"ulongLong";
        case LookinAttrTypeChar: return @"char";
        case LookinAttrTypeUnsignedChar: return @"uchar";
        case LookinAttrTypeCGPoint: return @"point";
        case LookinAttrTypeCGSize: return @"size";
        case LookinAttrTypeCGRect: return @"rect";
        case LookinAttrTypeCGVector: return @"vector";
        case LookinAttrTypeCGAffineTransform: return @"affineTransform";
        case LookinAttrTypeUIEdgeInsets: return @"edgeInsets";
        case LookinAttrTypeUIOffset: return @"offset";
        case LookinAttrTypeUIColor: return @"color";
        case LookinAttrTypeEnumInt: return @"enumInt";
        case LookinAttrTypeEnumLong: return @"enumLong";
        case LookinAttrTypeEnumString: return @"enumString";
        case LookinAttrTypeSel: return @"selector";
        case LookinAttrTypeClass: return @"class";
        case LookinAttrTypeCustomObj: return @"customObject";
        case LookinAttrTypeShadow: return @"shadow";
        case LookinAttrTypeJson: return @"json";
        case LookinAttrTypeVoid: return @"void";
        case LookinAttrTypeNone: return @"none";
    }
    return @"unknown";
}

- (id)attrValueJSON:(id)value forType:(LookinAttrType)type {
    if (!value) {
        return [NSNull null];
    }

    switch (type) {
        case LookinAttrTypeNSString:
        case LookinAttrTypeEnumString:
        case LookinAttrTypeSel:
        case LookinAttrTypeClass:
        case LookinAttrTypeJson:
            return [value isKindOfClass:[NSString class]] ? value : [NSNull null];

        case LookinAttrTypeBOOL:
        case LookinAttrTypeChar:
        case LookinAttrTypeUnsignedChar:
        case LookinAttrTypeInt:
        case LookinAttrTypeShort:
        case LookinAttrTypeLong:
        case LookinAttrTypeLongLong:
        case LookinAttrTypeUnsignedInt:
        case LookinAttrTypeUnsignedShort:
        case LookinAttrTypeUnsignedLong:
        case LookinAttrTypeUnsignedLongLong:
        case LookinAttrTypeFloat:
        case LookinAttrTypeDouble:
        case LookinAttrTypeEnumInt:
        case LookinAttrTypeEnumLong:
            return [value isKindOfClass:[NSNumber class]] ? value : [NSNull null];

        case LookinAttrTypeUIColor:
            // Color is stored as RGBA array: @[@(r), @(g), @(b), @(a)]
            if ([value isKindOfClass:[NSArray class]]) {
                NSArray *rgba = (NSArray *)value;
                if (rgba.count >= 4) {
                    return @{@"r": rgba[0], @"g": rgba[1], @"b": rgba[2], @"a": rgba[3]};
                }
            }
            return [NSNull null];

        case LookinAttrTypeCGRect:
            if ([value isKindOfClass:[NSValue class]]) {
                CGRect rect = [(NSValue *)value rectValue];
                return [self rectDictionary:rect];
            }
            return [NSNull null];

        case LookinAttrTypeCGPoint:
            if ([value isKindOfClass:[NSValue class]]) {
                CGPoint point = [(NSValue *)value pointValue];
                return @{@"x": @(point.x), @"y": @(point.y)};
            }
            return [NSNull null];

        case LookinAttrTypeCGSize:
            if ([value isKindOfClass:[NSValue class]]) {
                CGSize size = [(NSValue *)value sizeValue];
                return @{@"width": @(size.width), @"height": @(size.height)};
            }
            return [NSNull null];

        case LookinAttrTypeUIEdgeInsets:
            if ([value isKindOfClass:[NSValue class]]) {
#if TARGET_OS_IPHONE
                UIEdgeInsets insets = [(NSValue *)value UIEdgeInsetsValue];
                return @{@"top": @(insets.top), @"left": @(insets.left), @"bottom": @(insets.bottom), @"right": @(insets.right)};
#elif TARGET_OS_OSX
                NSEdgeInsets insets = [(NSValue *)value edgeInsetsValue];
                return @{@"top": @(insets.top), @"left": @(insets.left), @"bottom": @(insets.bottom), @"right": @(insets.right)};
#endif
            }
            return [NSNull null];

        case LookinAttrTypeUIOffset:
            if ([value isKindOfClass:[NSValue class]]) {
#if TARGET_OS_IPHONE
                UIOffset offset = [(NSValue *)value UIOffsetValue];
                return @{@"horizontal": @(offset.horizontal), @"vertical": @(offset.vertical)};
#endif
            }
            return [NSNull null];

        case LookinAttrTypeCGVector:
            if ([value isKindOfClass:[NSValue class]]) {
                CGVector vec;
                [(NSValue *)value getValue:&vec];
                return @{@"dx": @(vec.dx), @"dy": @(vec.dy)};
            }
            return [NSNull null];

        case LookinAttrTypeCGAffineTransform:
            if ([value isKindOfClass:[NSValue class]]) {
                CGAffineTransform t;
                [(NSValue *)value getValue:&t];
                return @{@"a": @(t.a), @"b": @(t.b), @"c": @(t.c), @"d": @(t.d), @"tx": @(t.tx), @"ty": @(t.ty)};
            }
            return [NSNull null];

        case LookinAttrTypeCustomObj:
            // Handle AutoLayout constraints (array of LookinAutoLayoutConstraint)
            if ([value isKindOfClass:[NSArray class]]) {
                NSArray *array = (NSArray *)value;
                if (array.count > 0 && [array.firstObject isKindOfClass:[LookinAutoLayoutConstraint class]]) {
                    NSMutableArray *constraintsJSON = [NSMutableArray arrayWithCapacity:array.count];
                    for (LookinAutoLayoutConstraint *constraint in array) {
                        [constraintsJSON addObject:[self constraintJSONObject:constraint]];
                    }
                    return constraintsJSON;
                }
                // Generic array of objects — try to extract descriptions
                NSMutableArray *descriptions = [NSMutableArray arrayWithCapacity:array.count];
                for (id obj in array) {
                    [descriptions addObject:[obj isKindOfClass:[NSString class]] ? obj : [obj description] ?: @""];
                }
                return descriptions;
            }
            if ([value isKindOfClass:[NSString class]]) {
                return value;
            }
            return [value description] ?: [NSNull null];

        case LookinAttrTypeShadow:
            // Shadow attributes typically come as a dict-like description
            if ([value isKindOfClass:[NSDictionary class]]) {
                return value;
            }
            if ([value isKindOfClass:[NSString class]]) {
                return value;
            }
            return [value description] ?: [NSNull null];

        case LookinAttrTypeVoid:
        case LookinAttrTypeNone:
            return [NSNull null];
    }
    return [NSNull null];
}

#pragma mark - AutoLayout Constraint Serialization

- (NSDictionary *)constraintJSONObject:(LookinAutoLayoutConstraint *)constraint {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    dict[@"active"] = @(constraint.active);
    dict[@"effective"] = @(constraint.effective);
    dict[@"relation"] = [self layoutRelationName:constraint.relation];
    dict[@"constant"] = @(constraint.constant);
    dict[@"multiplier"] = @(constraint.multiplier);
    dict[@"priority"] = @(constraint.priority);
    if (constraint.identifier.length > 0) {
        dict[@"identifier"] = constraint.identifier;
    }

    dict[@"firstAttribute"] = [self layoutAttributeName:constraint.firstAttribute];
    dict[@"firstItemType"] = [self constraintItemTypeName:constraint.firstItemType];
    if (constraint.firstItem) {
        dict[@"firstItemClass"] = [constraint.firstItem rawClassName] ?: @"";
    }

    dict[@"secondAttribute"] = [self layoutAttributeName:constraint.secondAttribute];
    dict[@"secondItemType"] = [self constraintItemTypeName:constraint.secondItemType];
    if (constraint.secondItem) {
        dict[@"secondItemClass"] = [constraint.secondItem rawClassName] ?: @"";
    }

    return [dict copy];
}

- (NSString *)layoutRelationName:(NSLayoutRelation)relation {
    switch (relation) {
        case NSLayoutRelationLessThanOrEqual: return @"<=";
        case NSLayoutRelationEqual: return @"==";
        case NSLayoutRelationGreaterThanOrEqual: return @">=";
    }
    return @"==";
}

- (NSString *)layoutAttributeName:(NSInteger)attr {
#if TARGET_OS_IPHONE
    switch ((NSLayoutAttribute)attr) {
        case NSLayoutAttributeLeft: return @"left";
        case NSLayoutAttributeRight: return @"right";
        case NSLayoutAttributeTop: return @"top";
        case NSLayoutAttributeBottom: return @"bottom";
        case NSLayoutAttributeLeading: return @"leading";
        case NSLayoutAttributeTrailing: return @"trailing";
        case NSLayoutAttributeWidth: return @"width";
        case NSLayoutAttributeHeight: return @"height";
        case NSLayoutAttributeCenterX: return @"centerX";
        case NSLayoutAttributeCenterY: return @"centerY";
        case NSLayoutAttributeLastBaseline: return @"lastBaseline";
        case NSLayoutAttributeFirstBaseline: return @"firstBaseline";
        case NSLayoutAttributeLeftMargin: return @"leftMargin";
        case NSLayoutAttributeRightMargin: return @"rightMargin";
        case NSLayoutAttributeTopMargin: return @"topMargin";
        case NSLayoutAttributeBottomMargin: return @"bottomMargin";
        case NSLayoutAttributeLeadingMargin: return @"leadingMargin";
        case NSLayoutAttributeTrailingMargin: return @"trailingMargin";
        case NSLayoutAttributeCenterXWithinMargins: return @"centerXWithinMargins";
        case NSLayoutAttributeCenterYWithinMargins: return @"centerYWithinMargins";
        case NSLayoutAttributeNotAnAttribute: return @"notAnAttribute";
    }
#endif
    return [NSString stringWithFormat:@"attr(%@)", @(attr)];
}

- (NSString *)constraintItemTypeName:(LookinConstraintItemType)type {
    switch (type) {
        case LookinConstraintItemTypeUnknown: return @"unknown";
        case LookinConstraintItemTypeNil: return @"nil";
        case LookinConstraintItemTypeView: return @"view";
        case LookinConstraintItemTypeSelf: return @"self";
        case LookinConstraintItemTypeSuper: return @"super";
        case LookinConstraintItemTypeLayoutGuide: return @"layoutGuide";
    }
    return @"unknown";
}

- (NSDictionary *)rectDictionary:(CGRect)rect {
    return @{
        @"x": @(rect.origin.x),
        @"y": @(rect.origin.y),
        @"width": @(rect.size.width),
        @"height": @(rect.size.height),
    };
}

- (NSString *)renderTree:(LookinHierarchyInfo *)hierarchyInfo {
    NSMutableString *output = [NSMutableString string];
    for (LookinDisplayItem *item in hierarchyInfo.displayItems ?: @[]) {
        [self appendTreeForItem:item indent:0 into:output];
    }
    if ([output hasSuffix:@"\n"]) {
        [output deleteCharactersInRange:NSMakeRange(output.length - 1, 1)];
    }
    return output;
}

- (void)appendTreeForItem:(LookinDisplayItem *)item indent:(NSUInteger)indent into:(NSMutableString *)output {
    NSMutableString *line = [NSMutableString string];
    for (NSUInteger i = 0; i < indent; i++) {
        [line appendString:@"  "];
    }
    LookinObject *displayObject = item.displayingObject;
    NSString *className = [displayObject rawClassName] ?: @"Unknown";
    [line appendFormat:@"- %@#%@", className, @(displayObject.oid)];
    if (item.representedAsKeyWindow) {
        [line appendString:@" [keyWindow]"];
    }
    if (item.isHidden) {
        [line appendString:@" hidden"];
    }
    if (item.alpha != 1) {
        [line appendFormat:@" alpha=%.2f", item.alpha];
    }
    [line appendFormat:@" frame={%@, %@, %@, %@}",
     [self formattedNumber:item.frame.origin.x],
     [self formattedNumber:item.frame.origin.y],
     [self formattedNumber:item.frame.size.width],
     [self formattedNumber:item.frame.size.height]];
    if (item.customDisplayTitle.length) {
        [line appendFormat:@" \"%@\"", item.customDisplayTitle];
    }
    [output appendFormat:@"%@\n", line];

    for (LookinDisplayItem *child in item.subitems ?: @[]) {
        [self appendTreeForItem:child indent:indent + 1 into:output];
    }
}

- (NSString *)formattedNumber:(double)value {
    if (round(value) == value) {
        return [NSString stringWithFormat:@"%@", @((NSInteger)value)];
    }
    return [NSString stringWithFormat:@"%.2f", value];
}

@end
