#import <UIKit/UIKit.h>
#import <CoreBluetooth/CoreBluetooth.h>
#import <QuartzCore/QuartzCore.h>
#import <JavaScriptCore/JavaScriptCore.h>
#import <objc/runtime.h>
#import <math.h>

/*
 * YCYUnlock v1.8.9
 *
 * ✅ v1.8.8 实测成功：冷启动 → 进锁控制页 → 点红钮 → 锁开了！
 *   链路：bridge:dev+ 回填密钥 → direct:li+cb+scene+ ln=YS04 → createBLEConnection
 *   → _start_notofy → WRITE 13 35 E9 E9…（令牌请求）→ NOTIFY（锁回）
 *   → WRITE（密钥交换）→ WRITE E2 83 D8 61…（开锁指令）→ 锁开。
 *   全程不需要控方同意（用之前缓存下来的密钥）。
 *
 * v1.8.9 修「第二次点击开→合」：
 *   YS04 开锁指令是翻转式的——已开锁状态下再发一次会「开→合」。
 *   第二次点红钮走进 appConnected && !sameSession 分支又调了
 *   _init_ble("open")（is_con=true 时直接 _ble_do("open")），于是重复下发。
 *   本版加 gUnlockedOK 护栏：本轮已成功开锁就拒绝重复下发；
 *   外设断开(state=0)时清掉标志，允许下一次再开。
 */

#pragma mark - 常量（YS04 / Walkiz）

static NSString * const kYCYChar9001 = @"00009001-0000-1000-8000-57616C6B697A";
static NSString * const kYCYChar9002 = @"00009002-0000-1000-8000-57616C6B697A";
static NSString * const kYCYCharAE01 = @"AE01";
static NSString * const kYCYCharAE02 = @"AE02";
static NSString * const kYCYSvc9000  = @"00009000-0000-1000-8000-57616C6B697A";
static NSString * const kYCYSvcAE00  = @"AE00";
static NSString * const kYCYRecordsKey = @"YCYUnlock.canonicalWrites.v4";
static NSString * const kYCYRecordsKeyV3 = @"YCYUnlock.canonicalWrites.v3";
static NSString * const kYCYRecordsKeyV2 = @"YCYUnlock.canonicalWrites.v2";
static NSString * const kYCYLockUUIDKey = @"YCYUnlock.lastLockUUID";
static NSString * const kYCYLockNameKey = @"YCYUnlock.lastLockName";
static NSString * const kYCYHelloKey = @"YCYUnlock.helloHex";
static NSString * const kYCYHelloCharKey = @"YCYUnlock.helloChar";
static NSString * const kYCYBtStateKey = @"YCYUnlock.btState";
static NSString * const kYCYFalunOnKey = @"YCYUnlock.falun.on";
static NSString * const kYCYKapOnKey = @"YCYUnlock.kap.on";
static NSString * const kYCYDiceOnKey = @"YCYUnlock.dice.on";
static NSString * const kYCYHisOnKey = @"YCYUnlock.his.on";
static NSString * const kYCYVersion = @"2.5.0";

static const NSInteger kYCYHandshakeWrites = 5;
static const NSTimeInterval kYCYHandshakeSeconds = 8.0;
static const NSTimeInterval kYCYFreezeIdle = 2.0;
static const NSTimeInterval kYCYUnlockCluster = 0.85;

#pragma mark - 全局

static UIWindow *floatWindow;
static UIButton *floatButton;
static UILabel  *toastLabel;

static NSMutableArray<NSString *> *bleLogs;
static NSLock *bleLogLock;

static BOOL monitorEnabled = YES;
static BOOL gFalunOn = NO;          // 时间法轮：指定抽到的选项
static BOOL gKapOn = NO;            // 幸运卡牌：选之前先看结果
static BOOL gDiceOn = NO;           // 趣味骰子：必赢
static BOOL gHisOn = NO;            // 历史记录：被隐藏也可见/可打开
static BOOL gIgnoreHookWrite = NO;
static BOOL gUnlockInFlight = NO;
static BOOL gCanonicalFrozen = NO;
static BOOL gNeedsRediscover = NO;
static BOOL gInJSProbe = NO;
static dispatch_queue_t gLogFileQueue = nil;
static dispatch_queue_t gJSWorkQueue = nil;
static NSUInteger gToastGen = 0;
static BOOL gRevealSyncInFlight = NO;
static BOOL gFlightNotifySeen = NO;
static BOOL gRetokenSentThisFlight = NO;
static BOOL gFallbackOpenTried = NO;

static BOOL YCYIsInJSProbe(void) {
    NSNumber *flag = [NSThread currentThread].threadDictionary[@"YCYInJSProbe"];
    return flag ? flag.boolValue : gInJSProbe;
}

static void YCYSetInJSProbe(BOOL val) {
    [NSThread currentThread].threadDictionary[@"YCYInJSProbe"] = @(val);
    if ([NSThread isMainThread]) gInJSProbe = val;
}
static BOOL gDumpedClasses = NO;
static BOOL gDumpedDCBLE = NO;
static BOOL gCaptureArmed = NO;
static BOOL gHeartbeatSeen = NO;
static BOOL gSawDiscoverChars = NO;
static BOOL gDidDiscoverServices = NO;
static NSUInteger gDiscoveredCharacteristicCount = 0;
static BOOL gDCBLENotifyHooked = NO;
static BOOL gDCBLEDiscoverHooked = NO;
static BOOL gSessionNotifySeen = NO;
static BOOL gSessionHandshakeWrite = NO;
static BOOL gDidPostConnect = NO;
static BOOL gDidJSOpenThisFlight = NO;
static BOOL gJSAdapterOpened = NO;
static BOOL gDidSeedDevice = NO;
static BOOL gDidEnableNotifies = NO;
static BOOL gDidHelloThisSession = NO;
static BOOL gBtRestored = NO;
static BOOL gUnlockedOK = NO;
static NSData *gHelloPayload;
static NSString *gHelloCharUUID;
static NSDate *gHandshakeUntil;
static NSInteger gHandshakeWritesLeft = 0;
static NSUInteger gSessionGen = 0;
static NSUInteger gFrozenSessionGen = 0;
static NSDate *gLastSessionNote;

static NSMutableDictionary<NSString *, CBPeripheral *> *peripheralsByUUID;
static NSLock *peripheralLock;
static CBCentralManager *appCentral;
static NSUUID *lastLockUUID;
static NSString *lastLockName;
static __weak CBPeripheral *lastAppPeripheral;
static __weak id gDCBLE;
static __weak id gLibBT;
static NSDate *lastAppWriteTime;
static NSMutableSet<NSString *> *observedPeripheralIDs;
static NSHashTable<JSContext *> *jsContexts;
static NSMutableArray<NSString *> *gDCBLEOpenSels;
static NSMutableArray<NSString *> *gDCBLEConnectSels;
static NSMutableSet<NSNumber *> *gJSContextTraps;

@interface YCYRecordedWrite : NSObject
@property (nonatomic, copy) NSUUID *peripheralID;
@property (nonatomic, copy) NSString *peripheralName;
@property (nonatomic, copy) NSString *serviceUUID;
@property (nonatomic, copy) NSString *charUUID;
@property (nonatomic, copy) NSData *value;
@property (nonatomic, assign) CBCharacteristicWriteType type;
@property (nonatomic, strong) NSDate *time;
@property (nonatomic, assign) BOOL unlockLike;
@property (nonatomic, assign) BOOL handshakeLike;
@property (nonatomic, assign) BOOL heartbeatLike;
@property (nonatomic, assign) NSUInteger seenCount;
@end

@implementation YCYRecordedWrite
@end

static NSMutableArray<YCYRecordedWrite *> *canonicalWrites;
static NSMutableArray<YCYRecordedWrite *> *liveSession;
static NSMutableDictionary<NSString *, NSNumber *> *payloadCounts;
static NSLock *recordLock;
static dispatch_block_t gFreezeBlock;

#pragma mark - 工具

static void YCYPersistRecords(void);
static void YCYLoadRecords(void);
static void YCYScheduleFloatingButton(void);
static NSArray<YCYRecordedWrite *> *YCYUniqueUnlockPackets(NSArray<YCYRecordedWrite *> *burst);
static void YCYReclassifyInPlace(NSMutableArray<YCYRecordedWrite *> *items);
static void YCYDumpClassDetailed(Class cls);
static void YCYShowToast(NSString *text);
static void YCYRememberPeripheral(CBPeripheral *peripheral);
static void YCYInstallJSTrap(JSContext *ctx);
static void YCYNoteNewSession(NSString *reason);
static void YCYPollUnlockAfterReconnect(int attempts, BOOL tryJS);
static void YCYEnableNotifies(CBPeripheral *peripheral);
static BOOL YCYHasRequiredBLELayout(CBPeripheral *peripheral);
static BOOL YCYIsFrozenPayload(NSData *data);
static BOOL YCYEnsureColdStartStack(void);

static void YCYInitState(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        bleLogs = [NSMutableArray array];
        bleLogLock = [[NSLock alloc] init];
        canonicalWrites = [NSMutableArray array];
        liveSession = [NSMutableArray array];
        payloadCounts = [NSMutableDictionary dictionary];
        recordLock = [[NSLock alloc] init];
        peripheralsByUUID = [NSMutableDictionary dictionary];
        peripheralLock = [[NSLock alloc] init];
        observedPeripheralIDs = [NSMutableSet set];
        jsContexts = [NSHashTable weakObjectsHashTable];
        gDCBLEOpenSels = [NSMutableArray array];
        gDCBLEConnectSels = [NSMutableArray array];
        gJSContextTraps = [NSMutableSet set];
        gLogFileQueue = dispatch_queue_create("com.ycy.unlock.logfile",
                                              dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        gJSWorkQueue = dispatch_queue_create("com.ycy.unlock.jswork",
                                             dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
        YCYLoadRecords();
        gFalunOn = [[NSUserDefaults standardUserDefaults] boolForKey:kYCYFalunOnKey];
        gKapOn = [[NSUserDefaults standardUserDefaults] boolForKey:kYCYKapOnKey];
        gDiceOn = [[NSUserDefaults standardUserDefaults] boolForKey:kYCYDiceOnKey];
        gHisOn = [[NSUserDefaults standardUserDefaults] boolForKey:kYCYHisOnKey];
        NSLog(@"[YCYUnlock] State initialized v%@ frozen=%d records=%lu",
              kYCYVersion, gCanonicalFrozen, (unsigned long)canonicalWrites.count);
    });
}

static NSString *YCYLogFilePath(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *docs = dirs.firstObject ?: NSTemporaryDirectory();
        path = [docs stringByAppendingPathComponent:@"YCYUnlock.log"];
    });
    return path;
}

static void YCYLog(NSString *format, ...) {
    YCYInitState();
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    NSString *line = [NSString stringWithFormat:@"[YCYUnlock] %@", message];
    NSLog(@"%@", line);

    [bleLogLock lock];
    [bleLogs addObject:line];
    if (bleLogs.count > 800) {
        [bleLogs removeObjectsInRange:NSMakeRange(0, bleLogs.count - 800)];
    }
    [bleLogLock unlock];

    // 异步持久化到文件（避免主线程/BLE 回调同步写盘卡顿），并限制最大体积为 512KB。
    if (gLogFileQueue) {
        NSString *logLine = [line stringByAppendingString:@"\n"];
        dispatch_async(gLogFileQueue, ^{
            @autoreleasepool {
                NSString *path = YCYLogFilePath();
                NSFileManager *fm = [NSFileManager defaultManager];
                NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
                unsigned long long fileSize = [attrs fileSize];
                if (fileSize > 512 * 1024) {
                    NSData *existing = [NSData dataWithContentsOfFile:path];
                    if (existing.length > 256 * 1024) {
                        NSData *tail = [existing subdataWithRange:NSMakeRange(existing.length - 256 * 1024, 256 * 1024)];
                        [tail writeToFile:path atomically:YES];
                    }
                }
                NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
                if (fh) {
                    [fh seekToEndOfFile];
                    [fh writeData:[logLine dataUsingEncoding:NSUTF8StringEncoding]];
                    [fh closeFile];
                } else {
                    [logLine writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil];
                }
            }
        });
    }
}

static NSString *YCYHexString(NSData *data) {
    if (!data || data.length == 0) return @"<empty>";
    const unsigned char *bytes = data.bytes;
    NSMutableString *result = [NSMutableString string];
    for (NSUInteger i = 0; i < data.length; i++) {
        [result appendFormat:@"%02X", bytes[i]];
        if (i + 1 < data.length) [result appendString:@" "];
    }
    return result;
}

static NSString *YCYShortHex(NSData *data) {
    NSString *hex = YCYHexString(data);
    if (hex.length <= 24) return hex;
    return [[hex substringToIndex:23] stringByAppendingString:@"…"];
}

static NSString *YCYUUIDString(NSUUID *uuid) {
    return uuid.UUIDString ?: @"<nil>";
}

static NSString *YCYPeripheralName(CBPeripheral *peripheral) {
    if (!peripheral) return @"<nil>";
    return peripheral.name.length ? peripheral.name : @"<Unnamed>";
}

static NSString *YCYNormUUID(id uuidObj) {
    NSString *s = nil;
    if ([uuidObj isKindOfClass:[CBUUID class]]) {
        s = [(CBUUID *)uuidObj UUIDString];
    } else if ([uuidObj isKindOfClass:[NSString class]]) {
        s = (NSString *)uuidObj;
    } else if ([uuidObj isKindOfClass:[NSUUID class]]) {
        s = [(NSUUID *)uuidObj UUIDString];
    }
    return s.uppercaseString ?: @"";
}

static BOOL YCYUUIDMatch(NSString *a, NSString *b) {
    NSString *x = YCYNormUUID(a);
    NSString *y = YCYNormUUID(b);
    if (x.length == 0 || y.length == 0) return NO;
    if ([x isEqualToString:y]) return YES;
    NSString *shortX = x;
    NSString *shortY = y;
    if (x.length == 36 && [x hasPrefix:@"0000"] && [x hasSuffix:@"-0000-1000-8000-00805F9B34FB"]) {
        shortX = [x substringWithRange:NSMakeRange(4, 4)];
    }
    if (y.length == 36 && [y hasPrefix:@"0000"] && [y hasSuffix:@"-0000-1000-8000-00805F9B34FB"]) {
        shortY = [y substringWithRange:NSMakeRange(4, 4)];
    }
    if (x.length == 4) shortX = x;
    if (y.length == 4) shortY = y;
    return [shortX isEqualToString:shortY];
}

static BOOL YCYIsTargetCharacteristic(NSString *uuid) {
    NSString *u = YCYNormUUID(uuid);
    if (u.length == 0) return NO;
    if (YCYUUIDMatch(u, kYCYChar9001)) return YES;
    if (YCYUUIDMatch(u, kYCYCharAE01)) return YES;
    if ([u containsString:@"9001"]) return YES;
    if ([u containsString:@"AE01"]) return YES;
    return NO;
}

static BOOL YCYLooksLikeStrongUnlock(NSData *data) {
    if (!data || data.length < 3) return NO;
    const unsigned char *b = data.bytes;
    if (data.length >= 3 && b[0] == 0x05 && b[1] == 0x01 && b[2] == 0x06) return YES;
    if (data.length >= 4 && b[0] == 0x06 && b[1] == 0x01 && b[2] == 0x01 && b[3] == 0x01) return YES;
    if (data.length >= 4 && b[0] == 0xAF && b[1] == 0x0F && (b[2] == 0xC0 || b[2] == 0xD0)) return YES;
    if (data.length >= 3 && b[0] == 0xAA && b[1] == 0x55) return YES;
    return NO;
}

static BOOL YCYLooksLikeUnlockPayload(NSData *data) {
    if (!data || data.length < 2) return NO;
    if (YCYLooksLikeStrongUnlock(data)) return YES;
    const unsigned char *b = data.bytes;
    if (b[0] == 0x01 && b[1] == 0x00) return YES;
    if (b[0] == 0x20 && b[1] == 0x01) return YES;
    return NO;
}

static BOOL YCYLooksLikeLockName(NSString *name) {
    if (name.length == 0) return NO;
    NSString *n = name.uppercaseString;
    if ([n containsString:@"YS04"]) return YES;
    if ([n containsString:@"YS0"]) return YES;
    if ([n containsString:@"YISKJ"]) return YES;
    if ([n containsString:@"WALKIZ"]) return YES;
    return NO;
}

static NSString *YCYProperties(CBCharacteristic *characteristic) {
    CBCharacteristicProperties p = characteristic.properties;
    NSMutableArray *items = [NSMutableArray array];
    if (p & CBCharacteristicPropertyBroadcast) [items addObject:@"Broadcast"];
    if (p & CBCharacteristicPropertyRead) [items addObject:@"Read"];
    if (p & CBCharacteristicPropertyWriteWithoutResponse) [items addObject:@"WriteWithoutResponse"];
    if (p & CBCharacteristicPropertyWrite) [items addObject:@"Write"];
    if (p & CBCharacteristicPropertyNotify) [items addObject:@"Notify"];
    if (p & CBCharacteristicPropertyIndicate) [items addObject:@"Indicate"];
    return items.count ? [items componentsJoinedByString:@" | "] : @"None";
}

static BOOL YCYNameLooksDangerous(NSString *name) {
    NSString *n = name.lowercaseString;
    if ([n containsString:@"close"] || [n containsString:@"disconnect"] ||
        [n containsString:@"cancel"] || [n containsString:@"stop"] ||
        [n containsString:@"hide"] || [n containsString:@"dealloc"] ||
        [n containsString:@"shutdown"] || [n containsString:@"reset"] ||
        [n containsString:@"remove"] || [n containsString:@"delete"] ||
        [n containsString:@"poweroff"] || [n containsString:@"lockdevice"]) {
        return YES;
    }
    if ([n containsString:@"lock"] && ![n containsString:@"unlock"] && ![n containsString:@"open"]) {
        return YES;
    }
    return NO;
}

static BOOL YCYNameLooksLikeOpen(NSString *name) {
    if (YCYNameLooksDangerous(name)) return NO;
    NSString *n = name.lowercaseString;
    if ([n containsString:@"adapter"] || [n containsString:@"bluetooth"]) return NO;
    if ([n containsString:@"unlock"] || [n containsString:@"un_lock"] ||
        [n containsString:@"bleopen"] || [n containsString:@"ble_open"] ||
        [n containsString:@"doopen"]) {
        return YES;
    }
    if ([n containsString:@"open"] && ![n containsString:@"openn"]) return YES;
    return NO;
}

static BOOL YCYNameLooksLikeConnect(NSString *name) {
    NSString *n = name.lowercaseString;
    if ([n containsString:@"disconnect"] || [n containsString:@"cancel"] ||
        [n containsString:@"fail"] || [n containsString:@"scan"] ||
        [n hasPrefix:@"centralmanager"]) {
        return NO;
    }
    if ([n containsString:@"connectperipheral"]) return YES;
    if ([n isEqualToString:@"connect"] || [n isEqualToString:@"connect:"]) return YES;
    return NO;
}

static void YCYDumpInterestingClasses(void) {
    if (gDumpedClasses) return;
    gDumpedClasses = YES;
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * (NSUInteger)n);
    n = objc_getClassList(classes, n);
    for (int i = 0; i < n; i++) {
        NSString *name = NSStringFromClass(classes[i]);
        if ([name localizedCaseInsensitiveContainsString:@"BLE"] ||
            [name localizedCaseInsensitiveContainsString:@"Bluetooth"] ||
            [name localizedCaseInsensitiveContainsString:@"DCBLE"] ||
            [name localizedCaseInsensitiveContainsString:@"Lock"] ||
            [name localizedCaseInsensitiveContainsString:@"JSEngine"] ||
            [name localizedCaseInsensitiveContainsString:@"JSContext"] ||
            [name localizedCaseInsensitiveContainsString:@"Weex"] ||
            [name localizedCaseInsensitiveContainsString:@"WXJS"] ||
            [name localizedCaseInsensitiveContainsString:@"DCUni"] ||
            [name localizedCaseInsensitiveContainsString:@"UniJS"]) {
            if ([name hasPrefix:@"NS"] || [name hasPrefix:@"UI"] || [name hasPrefix:@"CB"] ||
                [name hasPrefix:@"WK"] || [name hasPrefix:@"JS"]) continue;
            YCYLog(@"class %@", name);
        }
    }
    free(classes);
    Class dc = NSClassFromString(@"DCBLEManager");
    if (dc) {
        YCYLog(@"启动时发现 DCBLEManager");
        YCYDumpClassDetailed(dc);
    }
}

static void YCYCollectOpenSelectors(Class cls) {
    if (!cls) return;
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    for (unsigned int i = 0; i < n; i++) {
        NSString *name = NSStringFromSelector(method_getName(ms[i]));
        if (YCYNameLooksLikeOpen(name) && ![gDCBLEOpenSels containsObject:name]) {
            [gDCBLEOpenSels addObject:name];
            YCYLog(@"候选开锁方法 %@", name);
        }
        if (YCYNameLooksLikeConnect(name) && ![gDCBLEConnectSels containsObject:name]) {
            [gDCBLEConnectSels addObject:name];
            YCYLog(@"候选连接方法 %@", name);
        }
    }
    if (ms) free(ms);
}

static void YCYDumpClassDetailed(Class cls) {
    if (!cls) return;
    YCYLog(@"==== dump %@ super=%@ ====",
           NSStringFromClass(cls),
           NSStringFromClass(class_getSuperclass(cls)));
    unsigned int n = 0;
    Method *ms = class_copyMethodList(cls, &n);
    for (unsigned int i = 0; i < n; i++) {
        NSString *name = NSStringFromSelector(method_getName(ms[i]));
        if ([name hasPrefix:@"peripheral:"] ||
            [name hasPrefix:@"centralManager"] ||
            [name hasPrefix:@"."] ||
            [name isEqualToString:@"dealloc"]) {
            continue;
        }
        char *ret = method_copyReturnType(ms[i]);
        YCYLog(@"  - %@  args=%d ret=%s",
               name,
               method_getNumberOfArguments(ms[i]) - 2,
               ret ? ret : "?");
        if (ret) free(ret);
        if (YCYNameLooksLikeOpen(name) && ![gDCBLEOpenSels containsObject:name]) {
            [gDCBLEOpenSels addObject:name];
        }
        if (YCYNameLooksLikeConnect(name) && ![gDCBLEConnectSels containsObject:name]) {
            [gDCBLEConnectSels addObject:name];
        }
    }
    if (ms) free(ms);
    ms = class_copyMethodList(object_getClass((id)cls), &n);
    for (unsigned int i = 0; i < n; i++) {
        NSString *name = NSStringFromSelector(method_getName(ms[i]));
        if ([name hasPrefix:@"."] || [name isEqual:@"load"] || [name isEqual:@"initialize"] ||
            [name isEqual:@"alloc"] || [name hasPrefix:@"allocWith"]) continue;
        YCYLog(@"  + %@  args=%d", name, method_getNumberOfArguments(ms[i]) - 2);
    }
    if (ms) free(ms);
    Ivar *ivars = class_copyIvarList(cls, &n);
    for (unsigned int i = 0; i < n; i++) {
        const char *nm = ivar_getName(ivars[i]);
        YCYLog(@"  ivar %s", nm ? nm : "?");
    }
    if (ivars) free(ivars);
    YCYCollectOpenSelectors(cls);
}

static void (*YCYOrigNotify)(id, SEL, CBPeripheral *, CBCharacteristic *, NSError *) = NULL;

static void YCYHookedNotify(id self, SEL _cmd, CBPeripheral *p, CBCharacteristic *c, NSError *e) {
    if (monitorEnabled) {
        YCYLog(@"%@ NOTIFY char=%@ HEX=%@",
               YCYPeripheralName(p),
               c.UUID.UUIDString,
               YCYHexString(c.value));
    }
    if (c.value.length > 0) {
        gSessionNotifySeen = YES;
        gFlightNotifySeen = YES;
    }
    if (YCYOrigNotify) {
        YCYOrigNotify(self, _cmd, p, c, e);
    }
}

static void YCYHookDCBLENotify(Class cls) {
    if (gDCBLENotifyHooked || !cls) return;
    SEL sel = @selector(peripheral:didUpdateValueForCharacteristic:error:);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        YCYLog(@"%@ 没有 didUpdateValue，无法 hook NOTIFY", NSStringFromClass(cls));
        return;
    }
    gDCBLENotifyHooked = YES;
    YCYOrigNotify = (void (*)(id, SEL, CBPeripheral *, CBCharacteristic *, NSError *))method_getImplementation(m);
    const char *types = method_getTypeEncoding(m);
    if (!class_addMethod(cls, sel, (IMP)YCYHookedNotify, types)) {
        method_setImplementation(m, (IMP)YCYHookedNotify);
    }
    YCYLog(@"已 hook %@ NOTIFY", NSStringFromClass(cls));
}

static void (*YCYOrigDiscoverServices)(id, SEL, CBPeripheral *, NSError *) = NULL;
static void (*YCYOrigDiscoverChars)(id, SEL, CBPeripheral *, CBService *, NSError *) = NULL;

static void YCYHookedDiscoverServices(id self, SEL _cmd, CBPeripheral *p, NSError *e) {
    if (e) {
        YCYLog(@"发现服务失败 %@", e);
    } else {
        gDidDiscoverServices = (p.services.count > 0);
        YCYLog(@"发现服务完成 name=%@ count=%lu",
               YCYPeripheralName(p), (unsigned long)p.services.count);
    }
    if (YCYOrigDiscoverServices) {
        YCYOrigDiscoverServices(self, _cmd, p, e);
    }
}

static void YCYHookedDiscoverChars(id self, SEL _cmd, CBPeripheral *p, CBService *service, NSError *e) {
    if (e) {
        YCYLog(@"发现特征失败 service=%@ error=%@", service.UUID.UUIDString, e);
    } else {
        gDiscoveredCharacteristicCount += service.characteristics.count;
        gSawDiscoverChars = YES;
        YCYLog(@"发现特征完成 service=%@ count=%lu layout=%d",
               service.UUID.UUIDString,
               (unsigned long)service.characteristics.count,
               YCYHasRequiredBLELayout(p));
        if (YCYHasRequiredBLELayout(p)) {
            YCYEnableNotifies(p);
        }
    }
    if (YCYOrigDiscoverChars) {
        YCYOrigDiscoverChars(self, _cmd, p, service, e);
    }
}

static void YCYHookDCBLEDiscover(Class cls) {
    if (gDCBLEDiscoverHooked || !cls) return;
    BOOL hookedAny = NO;

    SEL svcSel = @selector(peripheral:didDiscoverServices:);
    Method svcM = class_getInstanceMethod(cls, svcSel);
    if (svcM) {
        YCYOrigDiscoverServices = (void (*)(id, SEL, CBPeripheral *, NSError *))method_getImplementation(svcM);
        const char *types = method_getTypeEncoding(svcM);
        if (!class_addMethod(cls, svcSel, (IMP)YCYHookedDiscoverServices, types)) {
            method_setImplementation(svcM, (IMP)YCYHookedDiscoverServices);
        }
        hookedAny = YES;
        YCYLog(@"已 hook %@ didDiscoverServices", NSStringFromClass(cls));
    }

    SEL charSel = @selector(peripheral:didDiscoverCharacteristicsForService:error:);
    Method charM = class_getInstanceMethod(cls, charSel);
    if (charM) {
        YCYOrigDiscoverChars = (void (*)(id, SEL, CBPeripheral *, CBService *, NSError *))method_getImplementation(charM);
        const char *types = method_getTypeEncoding(charM);
        if (!class_addMethod(cls, charSel, (IMP)YCYHookedDiscoverChars, types)) {
            method_setImplementation(charM, (IMP)YCYHookedDiscoverChars);
        }
        hookedAny = YES;
        YCYLog(@"已 hook %@ didDiscoverCharacteristics", NSStringFromClass(cls));
    }

    if (hookedAny) gDCBLEDiscoverHooked = YES;
}

static void YCYRememberDCBLE(id obj) {
    if (!obj) return;
    NSString *cls = NSStringFromClass([obj class]);
    if ([cls hasPrefix:@"YCY"]) return;
    if (![cls localizedCaseInsensitiveContainsString:@"BLE"] &&
        ![cls localizedCaseInsensitiveContainsString:@"Lock"]) {
        return;
    }
    gDCBLE = obj;
    YCYHookDCBLENotify([obj class]);
    YCYHookDCBLEDiscover([obj class]);
    if (!gDumpedDCBLE) {
        gDumpedDCBLE = YES;
        YCYLog(@"捕获 BLE 管理器 class=%@", cls);
        YCYDumpClassDetailed([obj class]);
        YCYDumpClassDetailed(object_getClass(obj));
    }
}

static BOOL YCYInvoke(id obj, NSString *selName, id arg) {
    if (!obj || selName.length == 0) return NO;
    SEL sel = NSSelectorFromString(selName);
    if (![obj respondsToSelector:sel]) return NO;
    NSMethodSignature *sig = [obj methodSignatureForSelector:sel];
    if (!sig) return NO;
    NSUInteger nargs = sig.numberOfArguments;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.selector = sel;
    inv.target = obj;
    if (nargs >= 3) {
        const char *t = [sig getArgumentTypeAtIndex:2];
        if (!t) return NO;
        if (t[0] == '@') {
            id a = arg;
            [inv setArgument:&a atIndex:2];
        } else if (t[0] == 'B' || t[0] == 'c' || t[0] == 'C') {
            unsigned char v = 1;
            [inv setArgument:&v atIndex:2];
        } else if (t[0] == 'i' || t[0] == 'I') {
            int v = 1;
            [inv setArgument:&v atIndex:2];
        } else if (t[0] == 'q' || t[0] == 'Q' || t[0] == 'l' || t[0] == 'L') {
            long long v = 1;
            [inv setArgument:&v atIndex:2];
        } else {
            YCYLog(@"跳过 %@ 参数类型 %s", selName, t);
            return NO;
        }
    }
    if (nargs >= 4) {
        const char *t = [sig getArgumentTypeAtIndex:3];
        if (t && t[0] == '@') {
            id a = arg;
            [inv setArgument:&a atIndex:3];
        } else {
            YCYLog(@"跳过 %@ 第2参类型 %s", selName, t ? t : "?");
            return NO;
        }
    }
    YCYLog(@"invoke [%@ %@]", NSStringFromClass([obj class]), selName);
    @try {
        [inv invoke];
        return YES;
    } @catch (NSException *ex) {
        YCYLog(@"invoke 异常 %@: %@", selName, ex.reason);
        return NO;
    }
}

static id YCYFindDCBLE(void) {
    id mgr = gDCBLE;
    if (!mgr) {
        CBPeripheral *p = lastAppPeripheral;
        if (p.delegate) mgr = p.delegate;
    }
    if (!mgr) {
        Class cls = NSClassFromString(@"DCBLEManager");
        if (cls) {
            YCYDumpClassDetailed(cls);
            for (NSString *s in @[@"shared", @"sharedInstance", @"sharedManager", @"defaultManager", @"singleton", @"manager"]) {
                if ([cls respondsToSelector:NSSelectorFromString(s)]) {
                    YCYLog(@"试 class 方法 +%@", s);
                    #pragma clang diagnostic push
                    #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
                    mgr = [cls performSelector:NSSelectorFromString(s)];
                    #pragma clang diagnostic pop
                    if (mgr) break;
                }
            }
        }
    }
    if (mgr) YCYRememberDCBLE(mgr);
    return mgr;
}

static BOOL YCYTryNativeOpen(void) {
    id mgr = YCYFindDCBLE();
    if (!mgr) {
        YCYLog(@"没有 DCBLEManager 实例");
        return NO;
    }

    NSMutableArray *sels = [NSMutableArray array];
    [sels addObjectsFromArray:gDCBLEOpenSels];
    NSArray *zeroArg = @[
        @"open", @"unlock", @"openLock", @"bleOpen", @"doOpen",
        @"sendOpen", @"unLock", @"bleUnlock", @"openBox",
        @"openDevice", @"unlockDevice", @"openAction", @"clickOpen"
    ];
    for (NSString *s in zeroArg) {
        if (![sels containsObject:s]) [sels addObject:s];
    }
    for (NSString *s in sels) {
        if (![s hasSuffix:@":"] && YCYInvoke(mgr, s, nil)) return YES;
    }

    NSArray *oneArg = @[
        @"open:", @"unlock:", @"openLock:", @"bleOpen:", @"doOpen:",
        @"sendOpen:", @"bleUnlock:", @"_init_ble:", @"initBle:",
        @"ble_do:", @"bleDo:", @"sendCommand:", @"sendCmd:",
        @"writeCommand:", @"openWithType:", @"openType:",
        @"setAction:", @"doAction:", @"execute:", @"unlockWithMac:",
        @"openLockWithPeripheral:"
    ];
    for (NSString *s in gDCBLEOpenSels) {
        if ([s hasSuffix:@":"] && ![oneArg containsObject:s]) {
            oneArg = [oneArg arrayByAddingObject:s];
        }
    }
    NSArray *args = @[
        @"open",
        @{@"type": @"open", @"action": @"open", @"cmd": @"open"},
        @{@"command": @"open"},
        lastLockUUID.UUIDString ?: @"",
        lastAppPeripheral ?: [NSNull null]
    ];
    for (NSString *s in oneArg) {
        for (id a in args) {
            id arg = (a == [NSNull null]) ? nil : a;
            if (YCYInvoke(mgr, s, arg)) return YES;
        }
    }
    YCYLog(@"DCBLEManager 没有匹配到开锁方法，请把上面 dump 列表发回来");
    return NO;
}

static void YCYDumpDCBLENow(NSString *reason) {
    YCYLog(@"强制 dump DCBLE reason=%@", reason);
    id mgr = YCYFindDCBLE();
    Class cls = mgr ? [mgr class] : NSClassFromString(@"DCBLEManager");
    if (cls) {
        YCYDumpClassDetailed(cls);
        if (mgr) YCYHookDCBLENotify([mgr class]);
    } else {
        YCYLog(@"进程里没有 DCBLEManager 类");
    }
    if (mgr && [mgr respondsToSelector:@selector(dcDelegate)]) {
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id del = [mgr performSelector:@selector(dcDelegate)];
        #pragma clang diagnostic pop
        YCYLog(@"dcDelegate class=%@", del ? NSStringFromClass([del class]) : @"nil");
        if (del) YCYDumpClassDetailed([del class]);
    }
    if (mgr) {
        Ivar iv = class_getInstanceVariable([mgr class], "_centralManager");
        if (iv) {
            id cm = object_getIvar(mgr, iv);
            YCYLog(@"ivar _centralManager=%@ state=%ld",
                   cm ? NSStringFromClass([cm class]) : @"nil",
                   [cm isKindOfClass:[CBCentralManager class]] ? (long)[(CBCentralManager *)cm state] : -1);
            if ([cm isKindOfClass:[CBCentralManager class]] && !appCentral) {
                appCentral = (CBCentralManager *)cm;
            }
        }
    }
    YCYLog(@"候选开锁 %lu: %@", (unsigned long)gDCBLEOpenSels.count,
           gDCBLEOpenSels.count ? [gDCBLEOpenSels componentsJoinedByString:@", "] : @"(空)");
    YCYLog(@"候选连接 %lu: %@", (unsigned long)gDCBLEConnectSels.count,
           gDCBLEConnectSels.count ? [gDCBLEConnectSels componentsJoinedByString:@", "] : @"(空)");
}

static CBCentralManager *YCYAnyCentral(void) {
    if (appCentral) return appCentral;
    id mgr = YCYFindDCBLE();
    if (!mgr) return nil;
    Ivar iv = class_getInstanceVariable([mgr class], "_centralManager");
    if (!iv) return nil;
    id cm = object_getIvar(mgr, iv);
    if ([cm isKindOfClass:[CBCentralManager class]]) {
        appCentral = (CBCentralManager *)cm;
        return appCentral;
    }
    return nil;
}

static CBPeripheral *YCYRetrieveLockPeripheral(void) {
    CBPeripheral *p = lastAppPeripheral;
    if (p && p.state == CBPeripheralStateConnected) return p;

    CBCentralManager *c = YCYAnyCentral();
    if (!c) {
        YCYLog(@"retrieve 失败：没有 CBCentralManager");
        return p;
    }
    NSMutableArray *ids = [NSMutableArray array];
    if (lastLockUUID) [ids addObject:lastLockUUID];
    if (ids.count) {
        NSArray *known = [c retrievePeripheralsWithIdentifiers:ids];
        YCYLog(@"retrievePeripherals count=%lu uuid=%@",
               (unsigned long)known.count, lastLockUUID.UUIDString);
        if (known.firstObject) {
            p = known.firstObject;
            YCYRememberPeripheral(p);
            lastAppPeripheral = p;
            return p;
        }
    }
    NSArray *svcs = @[
        [CBUUID UUIDWithString:kYCYSvc9000],
        [CBUUID UUIDWithString:kYCYSvcAE00]
    ];
    NSArray *already = [c retrieveConnectedPeripheralsWithServices:svcs];
    YCYLog(@"retrieveConnected count=%lu", (unsigned long)already.count);
    for (CBPeripheral *x in already) {
        if (YCYLooksLikeLockName(x.name) || (lastLockUUID && [x.identifier isEqual:lastLockUUID])) {
            YCYRememberPeripheral(x);
            lastAppPeripheral = x;
            return x;
        }
    }
    return already.firstObject;
}

static BOOL YCYInvokeDCBLEConnect6(CBPeripheral *p) {
    id mgr = YCYFindDCBLE();
    if (!mgr || !p) return NO;
    SEL sel = NSSelectorFromString(@"connectPeripheral:connectOptions:stopScanAfterConnected:servicesOptions:characteristicsOptions:completeBlock:");
    if (![mgr respondsToSelector:sel]) {
        YCYLog(@"DCBLE 没有 6 参 connectPeripheral");
        return NO;
    }
    NSMethodSignature *sig = [mgr methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments < 8) {
        YCYLog(@"6 参 connect signature 不对 nargs=%lu", (unsigned long)sig.numberOfArguments);
        return NO;
    }
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.selector = sel;
    inv.target = mgr;

    CBPeripheral *peri = p;
    [inv setArgument:&peri atIndex:2];

    NSDictionary *opts = @{};
    [inv setArgument:&opts atIndex:3];

    const char *tStop = [sig getArgumentTypeAtIndex:4];
    if (tStop && (tStop[0] == 'B' || tStop[0] == 'c' || tStop[0] == 'C')) {
        unsigned char stop = 1;
        [inv setArgument:&stop atIndex:4];
    } else {
        BOOL stop = YES;
        [inv setArgument:&stop atIndex:4];
    }

    NSArray *svcs = @[
        [CBUUID UUIDWithString:kYCYSvc9000],
        [CBUUID UUIDWithString:kYCYSvcAE00]
    ];
    [inv setArgument:&svcs atIndex:5];

    NSArray *chars = @[
        [CBUUID UUIDWithString:kYCYChar9001],
        [CBUUID UUIDWithString:kYCYChar9002],
        [CBUUID UUIDWithString:kYCYCharAE01],
        [CBUUID UUIDWithString:kYCYCharAE02]
    ];
    [inv setArgument:&chars atIndex:6];

    void (^cb)(CBPeripheral *, NSError *) = ^(CBPeripheral *peri2, NSError *err) {
        YCYLog(@"DCBLE 6参 complete peri=%@ err=%@",
               YCYPeripheralName(peri2), err);
        if (peri2) {
            lastAppPeripheral = peri2;
            YCYRememberPeripheral(peri2);
        }
    };
    [inv setArgument:&cb atIndex:7];
    [inv retainArguments];

    YCYLog(@"invoke 6参 connectPeripheral name=%@ uuid=%@",
           YCYPeripheralName(p), p.identifier.UUIDString);
    @try {
        [inv invoke];
        return YES;
    } @catch (NSException *ex) {
        YCYLog(@"6参 connect 异常: %@", ex.reason);
        return NO;
    }
}

static __attribute__((unused)) BOOL YCYTryNativeConnect(void) {
    CBPeripheral *p = YCYRetrieveLockPeripheral();
    BOOL started = NO;
    if (p) {
        lastAppPeripheral = p;
        YCYRememberPeripheral(p);
        if (p.state == CBPeripheralStateConnected) {
            YCYLog(@"外设已经是 Connected %@", YCYPeripheralName(p));
            return YES;
        }
        if (YCYInvokeDCBLEConnect6(p)) started = YES;
        CBCentralManager *c = YCYAnyCentral();
        if (c && c.state == CBManagerStatePoweredOn) {
            YCYLog(@"appCentral connectPeripheral %@", YCYPeripheralName(p));
            [c connectPeripheral:p options:nil];
            started = YES;
        }
        return started;
    }
    YCYLog(@"没有已记住的 YS04，改为扫描（不会把 scan 当成已连接）");
    return NO;
}

static __attribute__((unused)) BOOL YCYConnectViaAppCentral(void) {
    if (!appCentral) {
        YCYLog(@"无 appCentral，无法让 App 自己重连");
        return NO;
    }
    if (appCentral.state != CBManagerStatePoweredOn) {
        YCYLog(@"appCentral state=%ld", (long)appCentral.state);
        return NO;
    }
    NSMutableArray *ids = [NSMutableArray array];
    if (lastLockUUID) [ids addObject:lastLockUUID];
    NSArray *known = ids.count ? [appCentral retrievePeripheralsWithIdentifiers:ids] : @[];
    YCYLog(@"appCentral retrieve count=%lu", (unsigned long)known.count);
    CBPeripheral *p = known.firstObject;
    if (!p) {
        NSArray *svcs = @[
            [CBUUID UUIDWithString:kYCYSvc9000],
            [CBUUID UUIDWithString:kYCYSvcAE00]
        ];
        NSArray *already = [appCentral retrieveConnectedPeripheralsWithServices:svcs];
        for (CBPeripheral *x in already) {
            if (YCYLooksLikeLockName(x.name)) { p = x; break; }
        }
        if (!p) p = already.firstObject;
    }
    if (p) {
        YCYRememberPeripheral(p);
        lastAppPeripheral = p;
        if (p.state == CBPeripheralStateConnected) {
            YCYLog(@"appCentral 外设已连接 %@ state=%ld", YCYPeripheralName(p), (long)p.state);
            return YES;
        }
        YCYLog(@"appCentral 正在连接 %@ state=%ld（不抢 DCBLEManager）",
               YCYPeripheralName(p), (long)p.state);
        YCYShowToast([NSString stringWithFormat:@"正在让 App 连接 %@", YCYPeripheralName(p)]);
        [appCentral connectPeripheral:p options:nil];
        return YES;
    }
    YCYLog(@"appCentral 扫描 YS04");
    YCYShowToast(@"正在让 App 搜索 YS04…");
    [appCentral scanForPeripheralsWithServices:nil
                                       options:@{CBCentralManagerScanOptionAllowDuplicatesKey: @NO}];
    return YES;
}

static void YCYNoteNewSession(NSString *reason) {
    if (gLastSessionNote && [gLastSessionNote timeIntervalSinceNow] > -4.0) {
        gHandshakeWritesLeft = kYCYHandshakeWrites;
        gHandshakeUntil = [NSDate dateWithTimeIntervalSinceNow:kYCYHandshakeSeconds];
        YCYLog(@"会话合并 reason=%@ gen=%lu（刷新握手窗口，不加倍计数）",
               reason, (unsigned long)gSessionGen);
        return;
    }
    gLastSessionNote = [NSDate date];
    gSessionGen += 1;
    gNeedsRediscover = YES;
    gHandshakeWritesLeft = kYCYHandshakeWrites;
    gHandshakeUntil = [NSDate dateWithTimeIntervalSinceNow:kYCYHandshakeSeconds];
    gHeartbeatSeen = NO;
    gSawDiscoverChars = NO;
    gDidDiscoverServices = NO;
    gDiscoveredCharacteristicCount = 0;
    gSessionNotifySeen = NO;
    gSessionHandshakeWrite = NO;
    gDidPostConnect = NO;
    gDidSeedDevice = NO;
    gDidEnableNotifies = NO;
    gDidHelloThisSession = NO;
    [recordLock lock];
    [liveSession removeAllObjects];
    [payloadCounts removeAllObjects];
    [recordLock unlock];
    YCYLog(@"新会话 gen=%lu reason=%@ 握手窗口 %.0fs / 前 %ld 包跳过",
           (unsigned long)gSessionGen, reason, kYCYHandshakeSeconds, (long)kYCYHandshakeWrites);
}

#pragma mark - 外设池

static void *kYCYStateObs = &kYCYStateObs;

@interface YCYUnlockHelper : NSObject
+ (instancetype)shared;
- (void)onTap;
- (void)onLongPress:(UILongPressGestureRecognizer *)g;
- (void)onPan:(UIPanGestureRecognizer *)g;
@end

static void YCYRememberPeripheral(CBPeripheral *peripheral) {
    if (!peripheral) return;
    NSString *key = peripheral.identifier.UUIDString ?: @"";
    [peripheralLock lock];
    peripheralsByUUID[key] = peripheral;
    [peripheralLock unlock];
    if (YCYLooksLikeLockName(peripheral.name) || lastLockUUID == nil) {
        lastLockUUID = peripheral.identifier;
        lastLockName = YCYPeripheralName(peripheral);
    }
    BOOL shouldObserve = NO;
    if (key.length) {
        [peripheralLock lock];
        if (![observedPeripheralIDs containsObject:key]) {
            [observedPeripheralIDs addObject:key];
            shouldObserve = YES;
        }
        [peripheralLock unlock];
    }
    if (shouldObserve) {
        @try {
            [peripheral addObserver:[YCYUnlockHelper shared]
                         forKeyPath:@"state"
                            options:NSKeyValueObservingOptionNew
                            context:kYCYStateObs];
        } @catch (NSException *ex) {
            YCYLog(@"KVO 失败: %@", ex.reason);
        }
    }
}

static NSArray<CBPeripheral *> *YCYConnectedPeripherals(void) {
    [peripheralLock lock];
    NSArray *all = [peripheralsByUUID allValues];
    [peripheralLock unlock];
    NSMutableArray *connected = [NSMutableArray array];
    for (CBPeripheral *p in all) {
        if (p.state == CBPeripheralStateConnected) {
            [connected addObject:p];
        } else if (p.state == CBPeripheralStateDisconnected) {
            gNeedsRediscover = YES;
        }
    }
    return connected;
}

static CBCharacteristic *YCYFindCharacteristic(CBPeripheral *peripheral, NSString *serviceUUID, NSString *charUUID) {
    (void)serviceUUID;
    if (!peripheral.services) return nil;
    for (CBService *service in peripheral.services) {
        for (CBCharacteristic *c in service.characteristics) {
            if (YCYUUIDMatch(c.UUID.UUIDString, charUUID)) {
                return c;
            }
        }
    }
    return nil;
}

static NSArray<CBCharacteristic *> *YCYWriteCharacteristics(CBPeripheral *peripheral) {
    NSMutableArray *result = [NSMutableArray array];
    if (!peripheral.services) return result;
    for (CBService *service in peripheral.services) {
        if (!service.characteristics) continue;
        for (CBCharacteristic *c in service.characteristics) {
            CBCharacteristicProperties p = c.properties;
            BOOL canWrite = (p & CBCharacteristicPropertyWriteWithoutResponse) ||
                            (p & CBCharacteristicPropertyWrite);
            if (canWrite) [result addObject:c];
        }
    }
    return result;
}

static void YCYEnableNotifies(CBPeripheral *peripheral) {
    if (gDidEnableNotifies) return;
    if (!peripheral.services) return;
    gDidEnableNotifies = YES;
    for (CBService *service in peripheral.services) {
        for (CBCharacteristic *c in service.characteristics) {
            CBCharacteristicProperties p = c.properties;
            if ((p & CBCharacteristicPropertyNotify) || (p & CBCharacteristicPropertyIndicate)) {
                YCYLog(@"开启通知 char=%@", c.UUID.UUIDString);
                [peripheral setNotifyValue:YES forCharacteristic:c];
            }
        }
    }
}

static BOOL YCYHasRequiredBLELayout(CBPeripheral *peripheral) {
    if (!peripheral || peripheral.state != CBPeripheralStateConnected) return NO;
    BOOL has9001 = NO, has9002 = NO;
    for (CBService *service in peripheral.services) {
        for (CBCharacteristic *c in service.characteristics) {
            has9001 |= YCYUUIDMatch(c.UUID.UUIDString, kYCYChar9001);
            has9002 |= YCYUUIDMatch(c.UUID.UUIDString, kYCYChar9002);
        }
    }
    return has9001 && has9002;
}

static BOOL YCYIsFrozenPayload(NSData *data) {
    if (!data) return NO;
    [recordLock lock];
    BOOL matched = NO;
    for (YCYRecordedWrite *item in canonicalWrites) {
        if (item.value && [item.value isEqualToData:data]) {
            matched = YES;
            break;
        }
    }
    [recordLock unlock];
    return matched;
}

#pragma mark - Toast / 弹窗

static UIWindow *YCYAppKeyWindow(void) {
    UIApplication *application = [UIApplication sharedApplication];
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in application.connectedScenes) {
            if (scene.activationState != UISceneActivationStateForegroundActive) continue;
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *window in windowScene.windows) {
                if (window == floatWindow) continue;
                if (window.isKeyWindow && !window.hidden && window.rootViewController) return window;
            }
            for (UIWindow *window in windowScene.windows) {
                if (window == floatWindow) continue;
                if (!window.hidden && window.rootViewController) return window;
            }
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (UIWindow *window in application.windows) {
        if (window != floatWindow && !window.hidden && window.rootViewController) return window;
    }
#pragma clang diagnostic pop
    return nil;
}

static UIWindow *YCYHostWindow(void) {
    if (floatWindow && !floatWindow.hidden) return floatWindow;
    return YCYAppKeyWindow();
}

static UIViewController *YCYTopVC(void) {
    // 弹窗优先挂载到宿主 App 的窗口，避免高 windowLevel 的 floatWindow 残余 UITransitionView 拦截全屏触摸
    UIWindow *window = YCYAppKeyWindow() ?: YCYHostWindow();
    UIViewController *vc = window.rootViewController;
    while (vc) {
        if (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
            vc = vc.presentedViewController;
        } else if ([vc isKindOfClass:[UINavigationController class]]) {
            UIViewController *top = ((UINavigationController *)vc).topViewController;
            if (!top || top == vc) break;
            vc = top;
        } else if ([vc isKindOfClass:[UITabBarController class]]) {
            UIViewController *sel = ((UITabBarController *)vc).selectedViewController;
            if (!sel || sel == vc) break;
            vc = sel;
        } else {
            break;
        }
    }
    return vc;
}

static void YCYSafePresentVC(UIViewController *vcToPresent, int retryCount) {
    if (!vcToPresent) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *presenter = YCYTopVC();
        if (!presenter || !presenter.view.window) {
            if (retryCount < 3) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    YCYSafePresentVC(vcToPresent, retryCount + 1);
                });
            }
            return;
        }
        // 若当前顶层控制器仍在转场（例如 ActionSheet 正在关闭）或本身就是旧的 Alert，等待或先关闭再弹出
        if (presenter.isBeingDismissed || presenter.isBeingPresented ||
            (presenter.presentedViewController && presenter.presentedViewController.isBeingDismissed)) {
            if (retryCount < 6) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    YCYSafePresentVC(vcToPresent, retryCount + 1);
                });
            }
            return;
        }
        if ([presenter isKindOfClass:[UIAlertController class]]) {
            UIViewController *parent = presenter.presentingViewController;
            [presenter dismissViewControllerAnimated:NO completion:^{
                if (parent && parent.view.window) {
                    [parent presentViewController:vcToPresent animated:YES completion:nil];
                } else {
                    YCYSafePresentVC(vcToPresent, retryCount + 1);
                }
            }];
            return;
        }
        [presenter presentViewController:vcToPresent animated:YES completion:nil];
    });
}

static void YCYShowToast(NSString *text) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *window = YCYHostWindow();
        if (!window) {
            YCYLog(@"Toast skipped, no window: %@", text);
            return;
        }
        if (!toastLabel) {
            toastLabel = [[UILabel alloc] init];
            toastLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.82];
            toastLabel.textColor = [UIColor whiteColor];
            toastLabel.font = [UIFont systemFontOfSize:13];
            toastLabel.textAlignment = NSTextAlignmentCenter;
            toastLabel.numberOfLines = 0;
            toastLabel.layer.cornerRadius = 10;
            toastLabel.layer.masksToBounds = YES;
            toastLabel.userInteractionEnabled = NO;
        }
        gToastGen++;
        NSUInteger myGen = gToastGen;
        toastLabel.text = [NSString stringWithFormat:@"  %@  ", text];
        [toastLabel sizeToFit];
        CGFloat w = MIN(window.bounds.size.width - 40, MAX(180, toastLabel.bounds.size.width + 24));
        CGFloat h = MAX(36, toastLabel.bounds.size.height + 16);
        toastLabel.frame = CGRectMake((window.bounds.size.width - w) / 2.0,
                                      window.bounds.size.height - 140, w, h);
        toastLabel.alpha = 0;
        [window addSubview:toastLabel];
        [UIView animateWithDuration:0.2 animations:^{ toastLabel.alpha = 1; }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.4 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (gToastGen != myGen) return;
            [UIView animateWithDuration:0.25 animations:^{
                toastLabel.alpha = 0;
            } completion:^(BOOL finished) {
                (void)finished;
                if (gToastGen == myGen) {
                    [toastLabel removeFromSuperview];
                }
            }];
        });
    });
}

static void YCYSetButtonBusy(BOOL busy) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!floatButton) return;
        floatButton.enabled = !busy;
        floatButton.alpha = busy ? 0.55 : 1.0;
        [floatButton setTitle:busy ? @"开锁中" : @"开锁" forState:UIControlStateNormal];
    });
}

#pragma mark - 分类：唯一密文 vs 心跳

static void YCYReclassifyInPlace(NSMutableArray<YCYRecordedWrite *> *items) {
    for (YCYRecordedWrite *w in items) {
        if (w.seenCount >= 2) {
            w.heartbeatLike = YES;
            w.unlockLike = NO;
        } else if (!w.handshakeLike) {
            w.heartbeatLike = NO;
        }
        if (YCYLooksLikeUnlockPayload(w.value) || YCYLooksLikeStrongUnlock(w.value)) {
            w.unlockLike = YES;
            w.heartbeatLike = NO;
        }
    }
}

static NSArray<YCYRecordedWrite *> *YCYUniqueUnlockPackets(NSArray<YCYRecordedWrite *> *burst) {
    if (burst.count == 0) return @[];

    NSMutableArray *strong = [NSMutableArray array];
    for (YCYRecordedWrite *item in burst) {
        if (YCYLooksLikeStrongUnlock(item.value)) [strong addObject:item];
    }
    if (strong.count) return strong;

    NSMutableArray *unique = [NSMutableArray array];
    for (YCYRecordedWrite *item in burst) {
        if (item.handshakeLike) continue;
        if (item.heartbeatLike || item.seenCount >= 2) continue;
        [unique addObject:item];
    }
    if (unique.count == 0) return @[];

    YCYRecordedWrite *last = unique.lastObject;
    NSMutableArray *tail = [NSMutableArray array];
    for (YCYRecordedWrite *w in unique) {
        NSTimeInterval dt = last.time && w.time ? [last.time timeIntervalSinceDate:w.time] : 0;
        if (dt <= kYCYUnlockCluster) [tail addObject:w];
    }
    return tail.count ? tail : unique;
}

#pragma mark - 持久化

static NSDictionary *YCYWriteToDict(YCYRecordedWrite *item) {
    return @{
        @"pid": item.peripheralID.UUIDString ?: @"",
        @"name": item.peripheralName ?: @"",
        @"svc": item.serviceUUID ?: @"",
        @"char": item.charUUID ?: @"",
        @"value": [item.value base64EncodedStringWithOptions:0] ?: @"",
        @"type": @(item.type),
        @"time": @([item.time timeIntervalSince1970]),
        @"unlockLike": @(item.unlockLike),
        @"handshakeLike": @(item.handshakeLike),
        @"heartbeatLike": @(item.heartbeatLike),
        @"seenCount": @(item.seenCount),
    };
}

static YCYRecordedWrite *YCYWriteFromDict(NSDictionary *d) {
    if (![d isKindOfClass:[NSDictionary class]]) return nil;
    YCYRecordedWrite *item = [YCYRecordedWrite new];
    NSString *pid = d[@"pid"];
    if ([pid isKindOfClass:[NSString class]] && pid.length) {
        item.peripheralID = [[NSUUID alloc] initWithUUIDString:pid];
    }
    item.peripheralName = [d[@"name"] isKindOfClass:[NSString class]] ? d[@"name"] : @"";
    item.serviceUUID = [d[@"svc"] isKindOfClass:[NSString class]] ? d[@"svc"] : @"";
    item.charUUID = [d[@"char"] isKindOfClass:[NSString class]] ? d[@"char"] : @"";
    NSString *b64 = d[@"value"];
    if ([b64 isKindOfClass:[NSString class]]) {
        item.value = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
    }
    item.type = [d[@"type"] integerValue];
    item.time = [NSDate dateWithTimeIntervalSince1970:[d[@"time"] doubleValue]];
    item.unlockLike = [d[@"unlockLike"] boolValue];
    item.handshakeLike = [d[@"handshakeLike"] boolValue];
    item.heartbeatLike = [d[@"heartbeatLike"] boolValue];
    item.seenCount = [d[@"seenCount"] unsignedIntegerValue];
    if (!item.value) return nil;
    return item;
}

static void YCYPersistRecords(void) {
    [recordLock lock];
    NSMutableArray *arr = [NSMutableArray array];
    for (YCYRecordedWrite *item in canonicalWrites) {
        [arr addObject:YCYWriteToDict(item)];
    }
    BOOL frozen = gCanonicalFrozen;
    NSString *uuid = lastLockUUID.UUIDString;
    NSString *name = lastLockName;
    [recordLock unlock];

    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setObject:arr forKey:kYCYRecordsKey];
    [ud setBool:frozen forKey:@"YCYUnlock.frozen"];
    if (uuid) [ud setObject:uuid forKey:kYCYLockUUIDKey];
    if (name) [ud setObject:name forKey:kYCYLockNameKey];
    if (gHelloPayload.length) {
        [ud setObject:[gHelloPayload base64EncodedStringWithOptions:0] forKey:kYCYHelloKey];
        if (gHelloCharUUID.length) [ud setObject:gHelloCharUUID forKey:kYCYHelloCharKey];
    }
    [ud synchronize];
}

static void YCYLoadRecords(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSArray *arr = [ud arrayForKey:kYCYRecordsKey];
    if (arr.count == 0) arr = [ud arrayForKey:kYCYRecordsKeyV3];
    if (arr.count == 0) arr = [ud arrayForKey:kYCYRecordsKeyV2];
    [canonicalWrites removeAllObjects];
    for (NSDictionary *d in arr) {
        YCYRecordedWrite *item = YCYWriteFromDict(d);
        if (item) [canonicalWrites addObject:item];
    }
    YCYReclassifyInPlace(canonicalWrites);
    BOOL hasFreq = NO;
    for (YCYRecordedWrite *w in canonicalWrites) {
        if (w.seenCount >= 1 || w.heartbeatLike) { hasFreq = YES; break; }
    }
    if (!hasFreq && canonicalWrites.count > 1) {
        NSLog(@"[YCYUnlock] 旧记录没有频率信息，已丢弃 %lu 条，请重新官方开锁一次",
              (unsigned long)canonicalWrites.count);
        [canonicalWrites removeAllObjects];
        gCanonicalFrozen = NO;
    } else {
        NSArray *unique = YCYUniqueUnlockPackets(canonicalWrites);
        if (unique.count > 0 && unique.count < canonicalWrites.count) {
            NSLog(@"[YCYUnlock] 加载后剔除心跳 %lu → 唯一 %lu",
                  (unsigned long)canonicalWrites.count, (unsigned long)unique.count);
            [canonicalWrites removeAllObjects];
            [canonicalWrites addObjectsFromArray:unique];
        }
        gCanonicalFrozen = [ud boolForKey:@"YCYUnlock.frozen"] && canonicalWrites.count > 0;
        if (canonicalWrites.count > 0 && unique.count > 0) {
            gCanonicalFrozen = YES;
        }
    }
    NSString *uuid = [ud stringForKey:kYCYLockUUIDKey];
    if (uuid.length) lastLockUUID = [[NSUUID alloc] initWithUUIDString:uuid];
    lastLockName = [ud stringForKey:kYCYLockNameKey];
    NSString *helloB64 = [ud stringForKey:kYCYHelloKey];
    if (helloB64.length) {
        NSData *loaded = [[NSData alloc] initWithBase64EncodedString:helloB64 options:0];
        if (YCYIsFrozenPayload(loaded)) {
            NSLog(@"[YCYUnlock] 丢弃已保存的冻结 hello HEX=%@",
                  loaded ? @"frozen" : @"nil");
            [ud removeObjectForKey:kYCYHelloKey];
            [ud removeObjectForKey:kYCYHelloCharKey];
            gHelloPayload = nil;
            gHelloCharUUID = nil;
        } else {
            gHelloPayload = loaded;
            gHelloCharUUID = [ud stringForKey:kYCYHelloCharKey];
            NSLog(@"[YCYUnlock] 已加载握手首包 %lu 字节", (unsigned long)gHelloPayload.length);
        }
    }
}

#pragma mark - 记录 / 重放

static NSArray<YCYRecordedWrite *> *YCYCanonicalCopy(void) {
    [recordLock lock];
    NSArray *all = [canonicalWrites copy];
    [recordLock unlock];
    return all;
}

static BOOL YCYCanFreezeNow(void) {
    if (gCaptureArmed) return YES;
    if (gHeartbeatSeen) return YES;
    return NO;
}

static void YCYFreezeCanonicalFromSession(void) {
    [recordLock lock];
    if (!YCYCanFreezeNow()) {
        YCYLog(@"冻结推迟：还没心跳，也没点「开始捕获」 live=%lu",
               (unsigned long)liveSession.count);
        [recordLock unlock];
        return;
    }
    YCYReclassifyInPlace(liveSession);
    NSArray *unique = YCYUniqueUnlockPackets(liveSession);
    BOOL didFreeze = NO;
    if (unique.count > 0) {
        [canonicalWrites removeAllObjects];
        [canonicalWrites addObjectsFromArray:unique];
        for (YCYRecordedWrite *w in canonicalWrites) {
            w.unlockLike = YES;
            w.heartbeatLike = NO;
        }
        gCanonicalFrozen = YES;
        gCaptureArmed = NO;
        didFreeze = YES;
        gFrozenSessionGen = gSessionGen;
        YCYLog(@"★ 冻结唯一开锁包 %lu 条（心跳门控/手动捕获，关锁不再覆盖）",
               (unsigned long)canonicalWrites.count);
        for (YCYRecordedWrite *w in canonicalWrites) {
            YCYLog(@"  冻结 HEX=%@", YCYHexString(w.value));
        }
    } else {
        YCYLog(@"冻结跳过：当前窗口没有唯一密文 live=%lu heartbeat=%d armed=%d",
               (unsigned long)liveSession.count, gHeartbeatSeen, gCaptureArmed);
    }
    [recordLock unlock];
    if (didFreeze) {
        YCYPersistRecords();
        YCYShowToast([NSString stringWithFormat:@"已冻结 %lu 条唯一开锁包",
                      (unsigned long)unique.count]);
    }
}

static void YCYScheduleFreeze(void) {
    if (gCanonicalFrozen) return;
    if (gFreezeBlock) {
        dispatch_block_cancel(gFreezeBlock);
        gFreezeBlock = nil;
    }
    dispatch_block_t block = dispatch_block_create(0, ^{
        gFreezeBlock = nil;
        if (!gCanonicalFrozen) YCYFreezeCanonicalFromSession();
    });
    gFreezeBlock = block;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kYCYFreezeIdle * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), block);
}

static void YCYArmCapture(void) {
    if (gFreezeBlock) {
        dispatch_block_cancel(gFreezeBlock);
        gFreezeBlock = nil;
    }
    [recordLock lock];
    [liveSession removeAllObjects];
    gCanonicalFrozen = NO;
    gCaptureArmed = YES;
    [recordLock unlock];
    YCYLog(@"开始捕获：已清空本段 liveSession，等控方开锁");
    YCYShowToast(@"捕获已开始\n现在让控方开锁一次\n锁动了再看冻结提示");
}

static void YCYRecordWrite(CBPeripheral *peripheral,
                           CBCharacteristic *characteristic,
                           NSData *data,
                           CBCharacteristicWriteType type) {
    if (gIgnoreHookWrite) return;
    if (!peripheral || !characteristic || !data) return;

    lastAppPeripheral = peripheral;
    lastAppWriteTime = [NSDate date];
    gNeedsRediscover = NO;

    NSString *charUUID = characteristic.UUID.UUIDString ?: @"";
    BOOL target = YCYIsTargetCharacteristic(charUUID) || YCYLooksLikeUnlockPayload(data);
    if (!target) return;

    NSString *hex = YCYHexString(data);
    BOOL isFrozenHex = NO;
    if (gCanonicalFrozen) {
        [recordLock lock];
        YCYRecordedWrite *fw = canonicalWrites.firstObject;
        NSData *fv = [fw.value copy];
        [recordLock unlock];
        if (fv && [fv isEqualToData:data]) isFrozenHex = YES;
    }
    if (!isFrozenHex && data.length == 16) {
        gSessionHandshakeWrite = YES;
    }

    // 会话首包（hello）：本会话第一条 16 字节写入，且锁尚未发过任何 NOTIFY。
    // 无论是否「手动捕获」，都必须单独记下；重连后靠它触发锁的挑战。
    BOOL isHelloWrite = NO;
    if (!gDidHelloThisSession && data.length == 16 && !gSessionNotifySeen) {
        gDidHelloThisSession = YES;
        if (YCYIsFrozenPayload(data)) {
            YCYLog(@"拒绝把已冻结开锁包当 hello HEX=%@", hex);
        } else {
            isHelloWrite = YES;
            BOOL changed = (gHelloPayload != nil) && ![gHelloPayload isEqualToData:data];
            gHelloPayload = [data copy];
            gHelloCharUUID = charUUID;
            YCYLog(@"记住握手首包(会话首写) char=%@ HEX=%@%@",
                   charUUID, hex, changed ? @" [与上次不同→hello 不稳定]" : @"");
            YCYPersistRecords();
        }
    }

    [recordLock lock];
    NSInteger seen = [payloadCounts[hex] integerValue] + 1;
    payloadCounts[hex] = @(seen);
    if (seen >= 2) gHeartbeatSeen = YES;
    [recordLock unlock];

    if (gCanonicalFrozen && !gCaptureArmed) {
        YCYLog(@"已冻结，忽略写包 unique=%@ count=%ld HEX=%@",
               seen == 1 ? @"YES" : @"NO", (long)seen, hex);
        lastLockUUID = peripheral.identifier;
        lastLockName = YCYPeripheralName(peripheral);
        return;
    }

    BOOL handshakeSkip = isHelloWrite;
    if (!gCaptureArmed) {
        if (gHandshakeWritesLeft > 0) {
            gHandshakeWritesLeft--;
            handshakeSkip = YES;
        }
        if (gHandshakeUntil && [gHandshakeUntil timeIntervalSinceNow] > 0) {
            handshakeSkip = YES;
        }
    }
    if (handshakeSkip) {
        YCYLog(@"握手/建会话，跳过记录 left=%ld hb=%d hello=%d HEX=%@",
               (long)gHandshakeWritesLeft, gHeartbeatSeen, isHelloWrite, hex);
        lastLockUUID = peripheral.identifier;
        lastLockName = YCYPeripheralName(peripheral);
        return;
    }

    YCYRecordedWrite *item = [YCYRecordedWrite new];
    item.peripheralID = peripheral.identifier;
    item.peripheralName = YCYPeripheralName(peripheral);
    item.serviceUUID = characteristic.service.UUID.UUIDString ?: @"";
    item.charUUID = charUUID;
    item.value = [data copy];
    item.type = type;
    item.time = [NSDate date];
    item.handshakeLike = NO;
    item.seenCount = (NSUInteger)seen;
    item.heartbeatLike = (seen >= 2);
    item.unlockLike = (!item.heartbeatLike);

    lastLockUUID = peripheral.identifier;
    lastLockName = item.peripheralName;

    [recordLock lock];
    YCYRecordedWrite *last = liveSession.lastObject;
    if (last && [item.time timeIntervalSinceDate:last.time] > 12.0) {
        [liveSession removeAllObjects];
    }
    BOOL dup = NO;
    if (liveSession.count > 0) {
        YCYRecordedWrite *prev = liveSession.lastObject;
        if ([prev.charUUID isEqualToString:item.charUUID] &&
            [prev.value isEqualToData:item.value]) {
            dup = YES;
            prev.seenCount = (NSUInteger)seen;
            prev.heartbeatLike = YES;
            prev.unlockLike = NO;
        }
    }
    if (!dup) {
        [liveSession addObject:item];
        if (liveSession.count > 20) {
            [liveSession removeObjectsInRange:NSMakeRange(0, liveSession.count - 20)];
        }
    }
    NSUInteger liveCount = liveSession.count;
    [recordLock unlock];

    YCYLog(@"★ 记录 %@ count=%ld live=%lu hb=%d armed=%d char=%@ HEX=%@",
           item.heartbeatLike ? @"心跳/重复" : @"唯一候选",
           (long)seen,
           (unsigned long)liveCount,
           gHeartbeatSeen,
           gCaptureArmed,
           charUUID,
           hex);

    if (!item.heartbeatLike) {
        YCYScheduleFreeze();
    }
}

static CBCharacteristicWriteType YCYResolvedType(CBCharacteristic *characteristic,
                                                 CBCharacteristicWriteType preferred) {
    BOOL canWith = (characteristic.properties & CBCharacteristicPropertyWrite) != 0;
    BOOL canWithout = (characteristic.properties & CBCharacteristicPropertyWriteWithoutResponse) != 0;
    if (preferred == CBCharacteristicWriteWithResponse) {
        if (canWith) return CBCharacteristicWriteWithResponse;
        if (canWithout) return CBCharacteristicWriteWithoutResponse;
    } else {
        if (canWithout) return CBCharacteristicWriteWithoutResponse;
        if (canWith) return CBCharacteristicWriteWithResponse;
    }
    return canWith ? CBCharacteristicWriteWithResponse : CBCharacteristicWriteWithoutResponse;
}

static BOOL YCYWriteData(CBPeripheral *peripheral,
                         CBCharacteristic *characteristic,
                         NSData *data,
                         CBCharacteristicWriteType preferred) {
    if (!peripheral || !characteristic || !data) return NO;
    if (peripheral.state != CBPeripheralStateConnected) {
        YCYLog(@"写入跳过：未连接 name=%@", YCYPeripheralName(peripheral));
        return NO;
    }

    CBCharacteristicWriteType type = YCYResolvedType(characteristic, preferred);

    @try {
        [peripheral writeValue:data forCharacteristic:characteristic type:type];
        YCYLog(@"已写入 name=%@ char=%@ type=%@ len=%lu HEX=%@",
               YCYPeripheralName(peripheral),
               characteristic.UUID.UUIDString,
               type == CBCharacteristicWriteWithResponse ? @"WithResponse" : @"WithoutResponse",
               (unsigned long)data.length,
               YCYHexString(data));
        return YES;
    } @catch (NSException *ex) {
        YCYLog(@"写入异常: %@", ex.reason);
        return NO;
    }
}

static CBPeripheral *YCYPickPeripheral(NSArray<CBPeripheral *> *connected, NSUUID *preferID) {
    CBPeripheral *appP = lastAppPeripheral;
    if (appP && appP.state == CBPeripheralStateConnected) return appP;
    if (preferID) {
        for (CBPeripheral *p in connected) {
            if ([p.identifier isEqual:preferID]) return p;
        }
    }
    for (CBPeripheral *p in connected) {
        if (YCYLooksLikeLockName(p.name)) return p;
    }
    return connected.firstObject;
}

static CBPeripheral *YCYReadyLock(void) {
    CBPeripheral *p = lastAppPeripheral;
    if (p && p.state == CBPeripheralStateConnected) return p;
    NSArray *connected = YCYConnectedPeripherals();
    p = YCYPickPeripheral(connected, lastLockUUID);
    if (p && p.state == CBPeripheralStateConnected) {
        lastAppPeripheral = p;
        return p;
    }
    if (lastLockUUID && appCentral) {
        NSArray *known = [appCentral retrievePeripheralsWithIdentifiers:@[lastLockUUID]];
        p = known.firstObject;
        if (p) {
            YCYRememberPeripheral(p);
            if (p.state == CBPeripheralStateConnected) {
                lastAppPeripheral = p;
                return p;
            }
        }
    }
    return nil;
}

static CBCharacteristic *YCYPickWriteChar(CBPeripheral *target, YCYRecordedWrite *item) {
    CBCharacteristic *ch = YCYFindCharacteristic(target, item.serviceUUID, item.charUUID);
    if (ch) return ch;
    for (CBCharacteristic *c in YCYWriteCharacteristics(target)) {
        if (YCYIsTargetCharacteristic(c.UUID.UUIDString)) return c;
    }
    return YCYWriteCharacteristics(target).firstObject;
}

static void YCYFinishUnlockFlight(void) {
    gIgnoreHookWrite = NO;
    gUnlockInFlight = NO;
    YCYSetButtonBusy(NO);
}

static NSInteger YCYReplayBurstOnPeripheral(NSArray<YCYRecordedWrite *> *burst, CBPeripheral *forced) {
    NSArray<YCYRecordedWrite *> *packets = YCYUniqueUnlockPackets(burst);
    if (packets.count == 0) {
        YCYLog(@"重放取消：没有唯一开锁包（避免把心跳当开锁） recorded=%lu",
               (unsigned long)burst.count);
        YCYFinishUnlockFlight();
        return 0;
    }

    YCYLog(@"开始重放唯一包 packets=%lu / recorded=%lu needsRediscover=%d session=%lu/%lu",
           (unsigned long)packets.count, (unsigned long)burst.count, gNeedsRediscover,
           (unsigned long)gFrozenSessionGen, (unsigned long)gSessionGen);
    for (YCYRecordedWrite *p in packets) {
        YCYLog(@"  将发送 HEX=%@", YCYHexString(p.value));
    }

    gIgnoreHookWrite = YES;
    YCYEnableNotifies(forced);

    NSArray *connected = YCYConnectedPeripherals();
    NSMutableArray *pool = [connected mutableCopy] ?: [NSMutableArray array];
    if (forced && forced.state == CBPeripheralStateConnected) {
        BOOL exists = NO;
        for (CBPeripheral *p in pool) {
            if (p == forced || [p.identifier isEqual:forced.identifier]) { exists = YES; break; }
        }
        if (!exists) [pool addObject:forced];
    }

    __block NSInteger sent = 0;
    void (^sendOne)(YCYRecordedWrite *) = ^(YCYRecordedWrite *item) {
        CBPeripheral *target = YCYPickPeripheral(pool, item.peripheralID ?: lastLockUUID);
        if (!target) target = forced;
        if (!target || target.state != CBPeripheralStateConnected) {
            YCYLog(@"重放失败：没有可用设备");
            return;
        }
        CBCharacteristic *ch = YCYPickWriteChar(target, item);
        if (!ch) {
            YCYLog(@"重放失败：找不到可写特征 %@", item.charUUID);
            return;
        }
        if (YCYWriteData(target, ch, item.value, item.type)) sent++;
    };

    NSTimeInterval gap = 0.18;
    for (NSUInteger i = 0; i < packets.count; i++) {
        YCYRecordedWrite *item = packets[i];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * gap * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            sendOne(item);
        });
    }

    NSTimeInterval extraAt = packets.count * gap;
    if (packets.count == 1) {
        YCYRecordedWrite *only = packets.firstObject;
        extraAt += 0.28;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(extraAt * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            sendOne(only);
        });
    }

    NSTimeInterval total = extraAt + 0.6;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(total * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        YCYLog(@"重放结束 sent≈%ld", (long)sent);
        YCYFinishUnlockFlight();
    });
    return (NSInteger)packets.count;
}

#pragma mark - JSContext（UniApp service 层）

static NSString * const kYCYJSTrapScript =
    @"(function(g){"
    "if(g.__ycy_trap)return 'already';"
    "g.__ycy_trap=1;"
    "function trap(name){"
    "try{"
    "var store='__ycy_'+name;"
    "var wm=(typeof WeakMap==='function')?new WeakMap():null;"
    "Object.defineProperty(Object.prototype,name,{"
    "configurable:true,enumerable:false,"
    "get:function(){return wm?wm.get(this):undefined;},"
    "set:function(v){"
    "try{g[store]=v;}catch(e){}"
    "try{"
    "if(this&&Object.isExtensible(this)){"
    "Object.defineProperty(this,name,{value:v,writable:true,configurable:true,enumerable:true});"
    "}else if(wm&&this&&typeof this==='object'){wm.set(this,v);}"
    "}catch(e){}"
    "}"
    "});"
    "}catch(e){return String(e);}"
    "}"
    "trap('_ble_do');trap('_init_ble');trap('_ble_send');trap('_tp_uni_jm');"
    "return 'trapped';"
    "})(this)";

static NSString * const kYCYJSOpenScript =
    @"(function(g){try{"
    "function ypid(vm){try{if(!vm)return null;"
    "if(vm.r&&vm.r.id!=null)return vm.r.id;"
    "if(vm.play_id!=null)return vm.play_id;"
    "if(vm.playId!=null)return vm.playId;"
    "if(vm.pid!=null)return vm.pid;"
    "if(vm.$data){if(vm.$data.r&&vm.$data.r.id!=null)return vm.$data.r.id;"
    "if(vm.$data.play_id!=null)return vm.$data.play_id;"
    "if(vm.$data.playId!=null)return vm.$data.playId;}"
    "}catch(e){}return null;}"
    "var p=null;"
    "try{if(typeof getCurrentPages==='function'){var pg=getCurrentPages()||[];"
    "for(var i=pg.length-1;i>=0;i--){var vm=pg[i]&&(pg[i].$vm||pg[i]);p=ypid(vm);if(p!=null)break;}}}catch(e){}"
    "var fn=g.__ycy__ble_do||g._ble_do||g.__ycy_ble_do;"
    "if(typeof fn==='function'){if(p!=null){fn('open',{play_id:p});}else{fn('open');}return 'opened:trap_ble_do'+(p!=null?':pid='+p:'');}"
    "if(typeof _ble_do==='function'){if(p!=null){_ble_do('open',{play_id:p});}else{_ble_do('open');}return 'opened:_ble_do'+(p!=null?':pid='+p:'');}"
    "return 'miss'+(p!=null?':pid='+p:'');"
    "}catch(e){return 'err:'+String(e);}})(this)";

// 令牌请求：_ble_do("token") 会让 App 写 token 请求（YS04 写 0100），
// 锁回加密通知后 App 的 notify 处理器解密并写入 vuex_bt.token。
static NSString * const kYCYJSTokenScript =
    @"(function(g){try{"
    "var dbg='';"
    "try{var pg=(typeof getCurrentPages==='function')?getCurrentPages():[];"
    "var vm=pg.length&&pg[pg.length-1]&&(pg[pg.length-1].$vm||pg[pg.length-1]);"
    "if(vm&&vm.vuex_bt){dbg='is_con='+vm.vuex_bt.is_con+' did='+vm.vuex_bt.did+' mac='+vm.vuex_bt.mac+' ln='+(vm.vuex_lock_info&&vm.vuex_lock_info.localName)+' tok='+vm.vuex_bt.token;}"
    "else{dbg='no-vuex_bt';}"
    "}catch(e){dbg='dbg-err:'+e;}"
    "var fn=g.__ycy__ble_do||g._ble_do;"
    "if(typeof fn==='function'){fn('token');return 'token:trap '+dbg;}"
    "if(typeof _ble_do==='function'){_ble_do('token');return 'token:global '+dbg;}"
    "return 'token:miss '+dbg;"
    "}catch(e){return 'err:'+String(e);}})(this)";

// 诊断：完整 dump App 的 vuex_bt（含 device 密钥）与 r.status。
static NSString * const kYCYJSDumpScript =
    @"(function(g){try{"
    "var out='';"
    "try{"
    "var pg=(typeof getCurrentPages==='function')?getCurrentPages():[];"
    "var vm=pg.length&&pg[pg.length-1]&&(pg[pg.length-1].$vm||pg[pg.length-1]);"
    "if(vm){"
    "out+='status='+(vm.r&&vm.r.status)+' play_id='+(vm.r&&vm.r.id)+' ';"
    "try{out+='bt='+JSON.stringify(vm.vuex_bt);}catch(e){out+='bt=err';}"
    "}else{out='no-vm';}"
    "}catch(e){out='err:'+e;}"
    "return 'dump:'+String(out).slice(0,1500);"
    "}catch(e){return 'err:'+String(e);}})(this)";

// 桥接：把上次抓到的 vuex_bt（含服务端下发的 device 密钥）回填进 App，
// 再把当前 vuex_bt 吐回来给插件持久化。
static NSString *YCYJSBridgeScript(NSString *savedJson) {
    return [NSString stringWithFormat:
        @"(function(g){try{"
        "var saved=%@;"
        "var pg=(typeof getCurrentPages==='function')?getCurrentPages():[];"
        "var vm=null;"
        "for(var i=pg.length-1;i>=0;i--){var v=pg[i]&&(pg[i].$vm||pg[i]);if(v&&v.vuex_bt){vm=v;break;}}"
        "if(!vm)return 'bridge:no-vm';"
        "var msg='';"
        "var hasLiveDev=(vm.vuex_bt&&vm.vuex_bt.device&&Object.keys(vm.vuex_bt.device).length>0);"
        "if(hasLiveDev){msg+='live-dev';}"
        "else if(saved&&saved.device&&Object.keys(saved.device).length){"
        "var vy=(vm.$u&&vm.$u.vuex)?vm.$u.vuex:null;"
        "if(vy){try{vy.call(vm.$u,'vuex_bt.device',saved.device);msg+='dev+';}catch(e){msg+='dev-';}"
        "try{if(saved.did&&!vm.vuex_bt.did)vy.call(vm.$u,'vuex_bt.did',saved.did);}catch(e){}"
        "try{if(saved.mac&&!vm.vuex_bt.mac)vy.call(vm.$u,'vuex_bt.mac',saved.mac);}catch(e){}"
        "try{if(saved.sid&&!vm.vuex_bt.sid)vy.call(vm.$u,'vuex_bt.sid',saved.sid);}catch(e){}"
        "try{if(saved.wid&&!vm.vuex_bt.wid)vy.call(vm.$u,'vuex_bt.wid',saved.wid);}catch(e){}"
        "try{if(saved.nid&&!vm.vuex_bt.nid)vy.call(vm.$u,'vuex_bt.nid',saved.nid);}catch(e){}}"
        "else{msg+='no-$u.vuex';}"
        "}else{msg+='no-saved';}"
        "return 'bridge:'+msg+'|'+JSON.stringify(vm.vuex_bt);"
        "}catch(e){return 'err:'+String(e);}})(this)",
        (savedJson.length ? savedJson : @"null")];
}

// v1.8.7 跳过服务端：注册 notify 回调 + 置 do_scene + 用 App 自己的栈连接设备。
static NSString * const kYCYJSDirectConnectScript =
    @"(function(g){try{"
    "var pg=(typeof getCurrentPages==='function')?getCurrentPages():[];"
    "var vm=null;"
    "for(var i=pg.length-1;i>=0;i--){var v=pg[i]&&(pg[i].$vm||pg[i]);if(v&&v.vuex_bt&&v.vuex_bt.did){vm=v;break;}}"
    "if(!vm)return 'direct:no-vm';"
    "if(!vm.vuex_bt.did)return 'direct:no-did';"
    "var msg='';"
    // 关键补丁：_ble_do 用 this.vuex_lock_info.localName 判断机型，
    // 冷启动后 lock_info 没恢复 → _is_ys0x(undefined)=false → 走 else 写
    // "06010101"（非 YS04 格式），锁就不回通知。这里必须补上 localName=YS04。
    "try{"
    "if(!vm.vuex_lock_info&&vm.$u&&vm.$u.vuex){"
    "try{vm.$u.vuex('lock_info',{localName:'YS04',name:'YS04',deviceId:vm.vuex_bt.did});}catch(e){}"
    "}"
    "var li=vm.vuex_lock_info;"
    "if(li){li.localName='YS04';if(!li.name)li.name='YS04';if(!li.deviceId)li.deviceId=vm.vuex_bt.did;msg+='li+';}"
    "else{msg+='li-';}"
    "}catch(e){msg+='li-err';}"
    "try{if(typeof uni!=='undefined'&&uni.onBLECharacteristicValueChange){"
    "uni.onBLECharacteristicValueChange(function(n){try{vm._do_notify(n);}catch(e){}});msg+='cb+';}}"
    "catch(e){msg+='cb-';}"
    "try{vm.do_scene='open';msg+='scene+';}catch(e){msg+='scene-';}"
    "try{uni.createBLEConnection({deviceId:vm.vuex_bt.did,"
    "success:function(){msg+='conn+';},"
    "fail:function(n){msg+='conn-('+(n&&n.errMsg)+')';}});}"
    "catch(e){msg+='conn-throw';}"
    "return 'direct:'+msg+' ln='+(vm.vuex_lock_info&&vm.vuex_lock_info.localName)+' did='+vm.vuex_bt.did;"
    "}catch(e){return 'err:'+String(e);}})(this)";

// 连上后调 App 自己的 _start_notofy()：开通知 → is_con=true → 1s 后 _ble_do("token")
static NSString * const kYCYJSDirectNotifyScript =
    @"(function(g){try{"
    "var pg=(typeof getCurrentPages==='function')?getCurrentPages():[];"
    "for(var i=pg.length-1;i>=0;i--){"
    "var v=pg[i]&&(pg[i].$vm||pg[i]);"
    "if(v&&typeof v._start_notofy==='function'){v._start_notofy();return 'startnotify:ok';}"
    "}"
    "return 'startnotify:miss';"
    "}catch(e){return 'err:'+String(e);}})(this)";

// v1.9.0 重复开锁：已连接时只发令牌请求（不调 _init_ble，避免多发一次 _ble_do("open")）。
// 设 do_scene="open" 后，锁回通知时 App 的 _do_notify 会命中 do_scene 发唯一一次开锁。
static NSString * const kYCYJSRetokenScript =
    @"(function(g){try{"
    "var pg=(typeof getCurrentPages==='function')?getCurrentPages():[];"
    "var vm=null;"
    "for(var i=pg.length-1;i>=0;i--){var v=pg[i]&&(pg[i].$vm||pg[i]);if(v&&v.vuex_bt){vm=v;break;}}"
    "if(!vm)return 'retoken:no-vm';"
    "var msg='';"
    "try{if(!vm.vuex_lock_info&&vm.$u&&vm.$u.vuex){vm.$u.vuex('lock_info',{localName:'YS04',name:'YS04',deviceId:vm.vuex_bt.did});}}catch(e){}"
    "try{var li=vm.vuex_lock_info;if(li){li.localName='YS04';if(!li.deviceId)li.deviceId=vm.vuex_bt.did;msg+='li+';}}catch(e){}"
    "try{vm.do_scene='open';msg+='scene+';}catch(e){msg+='scene-';}"
    "try{vm.vuex_bt.is_con=true;}catch(e){}"
    "try{if(typeof uni!=='undefined'&&uni.onBLECharacteristicValueChange){"
    "uni.onBLECharacteristicValueChange(function(n){try{vm._do_notify(n);}catch(e){}});msg+='cb+';}}catch(e){}"
    "try{vm._ble_do('token');msg+='token+';}catch(e){msg+='token-';}"
    "return 'retoken:'+msg;"
    "}catch(e){return 'err:'+String(e);}})(this)";

static void YCYLogScriptNeedle(NSString *script, NSString *needle) {
    if (script.length == 0 || needle.length == 0) return;
    NSRange r = [script rangeOfString:needle];
    if (r.location == NSNotFound) return;
    NSUInteger from = r.location > 90 ? r.location - 90 : 0;
    NSUInteger len = MIN((NSUInteger)200, script.length - from);
    NSString *snip = [script substringWithRange:NSMakeRange(from, len)];
    snip = [[snip componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]
            componentsJoinedByString:@" "];
    if (snip.length > 180) snip = [snip substringToIndex:180];
    YCYLog(@"JS 源码命中 %@ …%@…", needle, snip);
}

#pragma mark - 时间法轮（指定抽到的选项）

/*
 * 「时间法轮」= /page/fal/fal?id=xxx（page/fal/fal.vue，webpack 模块 8b35 / 模板 45ae）。
 * 三级：vips.fl.type 1/2/3，每级 3~5 个扇区。
 *
 * 原始 _play()：
 *     var t = this.fls.length;
 *     var a = e(0, t - 1);                       // 随机扇区
 *     this.fl = this.fls[a];                     // 卡片显示 + 上报的结果
 *     var o = 360 / t * a + e(4, this.deg - 4);
 *     this.angle = 3600 - o + 90;                // 指针停位
 *     // 5 秒后
 *     this.$http.post("play/fl", { id, fl: this.fl });
 *
 * 也就是说：转到哪一格、时间加还是减，全是客户端自己挑完再上报的，
 * 服务端按上报的 fl.code 结算。所以只要把 a 换成指定下标，
 * 停位（3600 - o + 90 同一公式）与上报（fl.code）就一起变成指定的那一格。
 *
 * 本模块：
 *   1) 在每个 service JSContext 注入 tools/falun.js（幂等），它每 700ms 扫一次
 *      getCurrentPages()，找到带 fls 的法轮页实例后接管 _play；
 *   2) 接管后的 _play：先 uni.showActionSheet 列出「随机（原版）+ 各扇区标题」，
 *      选完再按原生公式转到该格，5 秒后照常 post play/fl；
 *   3) 悬浮窗菜单两项：「时间法轮：指定结果（开/关）」持久化到 NSUserDefaults，
 *      「现在选这一把」不点 App 按钮也能直接弹选择条。
 *
 * 不动服务端、不改包体；重建页面 / 重进 App 都会自动重新接管。
 */

// @@FALUN_JS_BEGIN@@
static NSString * const kYCYJSFalunInstall =
    @"/*\n"
    @" * YCYUnlock — 时间法轮「指定抽到的选项」\n"
    @" *\n"
    @" * 目标页面：/page/fal/fal?id=xxx （page/fal/fal.vue，webpack 模块 8b35）\n"
    @" * 原始逻辑（_play）：\n"
    @" *     var t = this.fls.length;\n"
    @" *     var a = e(0, t - 1);            // 随机扇区\n"
    @" *     this.fl = this.fls[a];          // 显示 + 上报的结果\n"
    @" *     var o = 360 / t * a + e(4, this.deg - 4);\n"
    @" *     this.angle = 3600 - o + 90;     // 指针停位\n"
    @" *     ... 5s 后 $http.post(\"play/fl\", {id, fl}) // 把「转到哪」交给服务端结算\n"
    @" * 结论：转到哪一格完全由客户端决定，服务端按上报的 fl.code 结算。\n"
    @" *\n"
    @" * 本脚本把 _play 接管为「先弹选项 → 再按选中的扇区转」，\n"
    @" * 停位公式与原生完全一致（3600 - o + 90），所以指针位置、结果卡片和服务端结算三者对齐。\n"
    @" *\n"
    @" * 依赖：uni.showActionSheet / getCurrentPages（uni-app service 层全局）。\n"
    @" * 幂等 / 可重复注入：重复执行只会重建 F.* 句柄，vm 上的接管不会被重复包裹。\n"
    @" * 返回值：fal:ready（已定义 + 定时器已挂）/ fal:defs-only（宿主还没有 setInterval，等下次注入）\n"
    @" */\n"
    @"(function (g) {\n"
    @"  try {\n"
    @"    var F = (g.__ycy_fal = g.__ycy_fal || {});\n"
    @"    if (typeof F.on !== 'boolean') F.on = !!F.on;\n"
    @"    if (typeof F.patched !== 'number') F.patched = 0;\n"
    @"\n"
    @"    function rnd(n, i) { return parseInt(Math.random() * (i - n + 1) + n); }\n"
    @"\n"
    @"    // 找到法轮页的组件实例：有 fls 数组 + $http.post 的那一页。\n"
    @"    function findVM() {\n"
    @"      try {\n"
    @"        var pg = (typeof getCurrentPages === 'function') ? getCurrentPages() : [];\n"
    @"        for (var i = pg.length - 1; i >= 0; i--) {\n"
    @"          var vm = pg[i] && (pg[i].$vm || pg[i]);\n"
    @"          if (vm && vm.fls && vm.fls.length && vm.$http &&\n"
    @"              typeof vm.$http.post === 'function') return vm;\n"
    @"        }\n"
    @"      } catch (e) {}\n"
    @"      return null;\n"
    @"    }\n"
    @"\n"
    @"    // 与原生 _play 同公式；idx 为空/越界时退回随机。\n"
    @"    function spin(vm, idx) {\n"
    @"      try { vm.angle = 0; } catch (e) {}\n"
    @"      setTimeout(function () {\n"
    @"        var t = 1, a = 0;\n"
    @"        try {\n"
    @"          t = (vm.fls && vm.fls.length) || 1;\n"
    @"          a = (typeof idx === 'number' && idx >= 0 && idx < t) ? idx : rnd(0, t - 1);\n"
    @"          vm.fl = vm.fls[a];\n"
    @"          var deg = (vm.deg && vm.deg > 8) ? vm.deg : (360 / t);\n"
    @"          var jitter = rnd(4, Math.max(5, Math.round(deg - 4)));\n"
    @"          var o = 360 / t * a + jitter;\n"
    @"          vm.angle = 3600 - o + 90;\n"
    @"          vm.isRotate = true;\n"
    @"        } catch (e) { return; }\n"
    @"        setTimeout(function () {\n"
    @"          try { vm.isRotate = false; vm.show = true; } catch (e) {}\n"
    @"          try {\n"
    @"            var p = vm.$http.post('play/fl', { id: (vm.r && vm.r.id), fl: vm.fl });\n"
    @"            if (p && typeof p.then === 'function') {\n"
    @"              p.then(function () { try { vm._init_data(); } catch (e) {} });\n"
    @"            }\n"
    @"          } catch (e) {}\n"
    @"        }, 5000);\n"
    @"      }, 100);\n"
    @"    }\n"
    @"\n"
    @"    function pickNow(vm) {\n"
    @"      vm = vm || findVM();\n"
    @"      if (!vm) return 'fal:no-page';\n"
    @"      wrap(vm);\n"
    @"      if (vm.__ycy_fal_busy) return 'fal:busy';\n"
    @"      var list = ['随机（原版）'];\n"
    @"      var i;\n"
    @"      for (i = 0; i < vm.fls.length; i++) list.push(String(vm.fls[i].title));\n"
    @"      try {\n"
    @"        vm.__ycy_fal_busy = 1;\n"
    @"        uni.showActionSheet({\n"
    @"          itemList: list,\n"
    @"          success: function (res) {\n"
    @"            vm.__ycy_fal_busy = 0;\n"
    @"            var idx = (res && typeof res.tapIndex === 'number') ? res.tapIndex - 1 : -1;\n"
    @"            F.lastPick = idx;\n"
    @"            spin(vm, idx);\n"
    @"          },\n"
    @"          fail: function () { vm.__ycy_fal_busy = 0; F.lastPick = null; }\n"
    @"        });\n"
    @"      } catch (e) { vm.__ycy_fal_busy = 0; return 'fal:sheet-err:' + e; }\n"
    @"      return 'fal:pick';\n"
    @"    }\n"
    @"\n"
    @"    function wrap(vm) {\n"
    @"      if (!vm || vm.__ycy_fal_wrap) return vm;\n"
    @"      var orig = vm._play;\n"
    @"      vm.__ycy_fal_wrap = 1;\n"
    @"      vm._play = function () {\n"
    @"        if (F.on) {\n"
    @"          try { if (this && this.isRotate) return; } catch (e) {}\n"
    @"          pickNow(this);\n"
    @"          return;\n"
    @"        }\n"
    @"        if (typeof orig === 'function') return orig.apply(this, arguments);\n"
    @"      };\n"
    @"      F.patched = (F.patched || 0) + 1;\n"
    @"      return vm;\n"
    @"    }\n"
    @"\n"
    @"    function tick() {\n"
    @"      if (!F.on) return;\n"
    @"      var vm = findVM();\n"
    @"      if (vm) wrap(vm);\n"
    @"    }\n"
    @"\n"
    @"    F.find = findVM;\n"
    @"    F.wrap = wrap;\n"
    @"    F.tick = tick;\n"
    @"    F.pickNow = pickNow;\n"
    @"    F.spin = spin;\n"
    @"    F.set = function (on) {\n"
    @"      F.on = !!on;\n"
    @"      if (F.on) tick();\n"
    @"      return 'fal:on=' + (F.on ? 1 : 0);\n"
    @"    };\n"
    @"\n"
    @"    if (!F.watch) {\n"
    @"      try { setInterval(F.tick, 700); F.watch = 1; } catch (e) {}\n"
    @"    }\n"
    @"    try { F.tick(); } catch (e) {}\n"
    @"    return F.watch ? 'fal:ready' : 'fal:defs-only';\n"
    @"  } catch (e) {\n"
    @"    return 'fal:err:' + e;\n"
    @"  }\n"
    @"})(this)\n";
// @@FALUN_JS_END@@

static NSString * const kYCYJSFalunSetOnTpl =
    @"(function(g){try{var F=g.__ycy_fal;"
    "if(!F)return 'fal:noinst';"
    "F.on=__ON__;if(F.on&&F.tick)F.tick();"
    "return 'fal:on='+(F.on?1:0);"
    "}catch(e){return 'fal:err:'+e;}})(this)";

static NSString * const kYCYJSFalunPickNow =
    @"(function(g){try{var F=g.__ycy_fal;"
    "if(!F)return 'fal:noinst';"
    "return F.pickNow();"
    "}catch(e){return 'fal:err:'+e;}})(this)";

static NSString *YCYJSFalunSetOnScript(BOOL on) {
    return [kYCYJSFalunSetOnTpl stringByReplacingOccurrencesOfString:@"__ON__"
                                                          withString:(on ? @"true" : @"false")];
}

// 每个 JSContext 只认一次「补丁就绪」；'fal:defs-only' 表示宿主还没 setInterval
// （uni 的 service 上下文是分步建起来的），下次 evaluateScript 时会再试。
static char kYCYFalunReadyKey;

// 幂等：已就绪的 context 直接返回；注入失败不影响开锁链路。
static void YCYFalunInstall(JSContext *ctx) {
    if (!ctx) return;
    if ([objc_getAssociatedObject(ctx, &kYCYFalunReadyKey) boolValue]) return;
    BOOL old = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    @try {
        JSValue *v = [ctx evaluateScript:kYCYJSFalunInstall];
        NSString *s = v.isString ? v.toString : @"?";
        YCYLog(@"falun install=%@", s);
        if ([s hasPrefix:@"fal:ready"]) {
            objc_setAssociatedObject(ctx, &kYCYFalunReadyKey, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [ctx evaluateScript:YCYJSFalunSetOnScript(gFalunOn)];
        }
    } @catch (NSException *ex) {
        YCYLog(@"falun install 异常: %@", ex.reason);
    }
    YCYSetInJSProbe(old);
}

static void YCYFalunSetOn(BOOL on) {
    gFalunOn = on;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:on forKey:kYCYFalunOnKey];
    [ud synchronize];

    NSArray *ctxs;
    @synchronized (jsContexts) {
        ctxs = [[jsContexts allObjects] copy];
    }
    BOOL old = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    for (JSContext *ctx in ctxs) {
        @try {
            [ctx evaluateScript:kYCYJSFalunInstall];       // 幂等，老 context 也补上
            JSValue *v = [ctx evaluateScript:YCYJSFalunSetOnScript(on)];
            YCYLog(@"falun set=%@", v.isString ? v.toString : @"?");
        } @catch (NSException *ex) {
            YCYLog(@"falun set 异常: %@", ex.reason);
        }
    }
    YCYSetInJSProbe(old);

    YCYShowToast(on ? @"时间法轮：已开启\n点「开始」会先让你选结果"
                    : @"时间法轮：已关闭（恢复原版随机）");
}

static BOOL YCYFalunPickNow(void) {
    NSArray *ctxs;
    @synchronized (jsContexts) {
        ctxs = [[jsContexts allObjects] copy];
    }
    if (ctxs.count == 0) {
        YCYShowToast(@"没有 JSContext\n请先打开「时间法轮」页");
        return NO;
    }
    BOOL shown = NO;
    BOOL old = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    for (JSContext *ctx in ctxs) {
        @try {
            if (!gFalunOn) {                               // 直接选 = 顺手把开关打开
                gFalunOn = YES;
                [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kYCYFalunOnKey];
                [ctx evaluateScript:kYCYJSFalunInstall];
                [ctx evaluateScript:YCYJSFalunSetOnScript(YES)];
            }
            JSValue *v = [ctx evaluateScript:kYCYJSFalunPickNow];
            NSString *s = v.isString ? v.toString : @"nil";
            YCYLog(@"falun pick=%@", s);
            if ([s isEqualToString:@"fal:pick"]) shown = YES;
            else if ([s hasPrefix:@"fal:sheet-err"]) {
                YCYShowToast([NSString stringWithFormat:@"选择条弹不出：%@", s]);
            }
        } @catch (NSException *ex) {
            YCYLog(@"falun pick 异常: %@", ex.reason);
        }
    }
    YCYSetInJSProbe(old);
    if (!shown) YCYShowToast(@"没找到时间法轮页\n请先进入「时间法轮」再点这里");
    return shown;
}

#pragma mark - 幸运卡牌（选之前先看到每张牌的结果）

/*
 * 「幸运卡牌」= /page/kap/kap?id=xxx（page/kap/kap.vue，webpack 模块 6fb1 / 模板 a7b4）。
 *
 * 原始逻辑：
 *     _play()  洗牌 this.r.vips.kp.kps.sort(() => Math.random() - .5)，1 秒后 is_ok = true
 *     _do(n)   this.kp = this.r.vips.kp.kps[n];              // 第 n 张牌的数据
 *              ... 1 秒后 $http.post("play/kp", {...this.kp, id})
 *
 * 关键：每张牌的结果在发牌时就已经在客户端（r.vips.kp.kps[i] 里的 type/times/value/title），
 * 页面只是把牌背朝上盖着，选中才翻开。所以「提前看结果」不用预测、不用改服务端，
 * 把已有字段读出来展示即可。
 *
 * 本模块（tools/kap.js）：
 *   1) 接管 _do：点任意一张牌先弹选择条「第 i 张：结果」，选哪张翻哪张；
 *   2) 接管 _play：点「开始」1 秒后（is_ok 变 true）自动弹同一张清单，不用盲点；
 *   3) 关闭开关即恢复原版。
 */

// @@KAP_JS_BEGIN@@
static NSString * const kYCYJSKapInstall =
    @"/*\n"
    @" * YCYUnlock — 幸运卡牌「选之前先看到每张牌的结果」\n"
    @" *\n"
    @" * 目标页面：/page/kap/kap?id=xxx （page/kap/kap.vue，webpack 模块 6fb1，模板 a7b4）\n"
    @" * 原始逻辑：\n"
    @" *     _play()  洗牌：this.r.vips.kp.kps.sort(() => Math.random() - .5)\n"
    @" *              1 秒后 is_ok = true（进入可选状态）\n"
    @" *     _do(n)   this.kp = this.r.vips.kp.kps[n];          // 第 n 张牌的数据\n"
    @" *              ... 1 秒后\n"
    @" *              this.$http.post(\"play/kp\", {...this.kp, id: this.r.id})\n"
    @" *\n"
    @" * 关键：每张牌的「结果」在发牌时就已经在客户端了（r.vips.kp.kps[i] 里带\n"
    @" * type / times / value / title），页面只是把牌背朝上盖着，选中才翻开。\n"
    @" * 所以「提前看到结果」不需要预测、不需要改服务端——把 kps 里已有的字段读出来展示就行。\n"
    @" *\n"
    @" * 本脚本：\n"
    @" *   1) 接管 _do：点任意一张牌 → 弹选择条，列出「第 i 张：结果」全部选项，\n"
    @" *      选哪张就翻哪张（等价于点那张牌）；\n"
    @" *   2) 接管 _play：点「开始」1 秒后（is_ok 变 true）自动弹出同一张清单，\n"
    @" *      不用先盲点一次；\n"
    @" *   3) 关掉开关就完全恢复原版。\n"
    @" *\n"
    @" * 返回：kap:ready / kap:defs-only（宿主还没有 setTimeout，等下次注入）\n"
    @" */\n"
    @"(function (g) {\n"
    @"  try {\n"
    @"    var K = (g.__ycy_kap = g.__ycy_kap || {});\n"
    @"    if (typeof K.on !== 'boolean') K.on = !!K.on;\n"
    @"    if (typeof K.patched !== 'number') K.patched = 0;\n"
    @"\n"
    @"    function t(vm, key, fallback) {\n"
    @"      try {\n"
    @"        var s = vm.$t ? vm.$t(key) : null;\n"
    @"        return (s && s !== key) ? s : fallback;\n"
    @"      } catch (e) { return fallback; }\n"
    @"    }\n"
    @"\n"
    @"    function fmtSec(vm, sec) {\n"
    @"      try {\n"
    @"        if (typeof vm._times_format === 'function') return vm._times_format(sec);\n"
    @"      } catch (e) {}\n"
    @"      return String(sec);\n"
    @"    }\n"
    @"\n"
    @"    function fmtEnd(vm, ts) {\n"
    @"      var n = Number(ts) || 0;\n"
    @"      if (!n) return '';\n"
    @"      try {\n"
    @"        var d = new Date(n * 1000);\n"
    @"        var p = function (x) { return ('0' + x).slice(-2); };\n"
    @"        return d.getFullYear() + '-' + p(d.getMonth() + 1) + '-' + p(d.getDate()) +\n"
    @"               ' ' + p(d.getHours()) + ':' + p(d.getMinutes());\n"
    @"      } catch (e) { return String(ts); }\n"
    @"    }\n"
    @"\n"
    @"    // 一张牌 → 一行人话（字段与模板 a7b4 的渲染分支一一对应）\n"
    @"    function cardText(vm, kp) {\n"
    @"      if (!kp || !kp.type) return '（空牌）';\n"
    @"      var ty = String(kp.type);\n"
    @"      var times = Number(kp.times) || 0;\n"
    @"      if (ty === 'add_time') {\n"
    @"        return (times > 0 ? t(vm, 'shi-jian-zeng-jia', '时间增加')\n"
    @"                          : t(vm, 'shi-jian-jian-shao', '时间减少')) +\n"
    @"               ' ' + fmtSec(vm, Math.abs(times));\n"
    @"      }\n"
    @"      if (ty === 'rate') {\n"
    @"        return t(vm, 'shi-jian', '时间') + ' ' + (times > 0 ? '+' : '-') + Math.abs(times);\n"
    @"      }\n"
    @"      if (ty === 'gt') {\n"
    @"        var end = fmtEnd(vm, kp.time_end);\n"
    @"        return t(vm, 'gong-tou', '攻投') + ' 每票' + (times > 0 ? '+' : '') + times +\n"
    @"               (end ? ' 截止 ' + end : '');\n"
    @"      }\n"
    @"      if (ty === 'tasks') {\n"
    @"        return t(vm, 'zi-ding-yi-ren-wu', '自定义任务') + (kp.title ? '：' + kp.title : '');\n"
    @"      }\n"
    @"      if (ty === 'fen1') return t(vm, 'jiang-li-ji-fen', '奖励积分') + ' +' + (kp.value != null ? kp.value : 0);\n"
    @"      if (ty === 'fen0') return t(vm, 'kou-chu-ji-fen', '扣除积分') + ' -' + (kp.value != null ? kp.value : 0);\n"
    @"      return ty;\n"
    @"    }\n"
    @"\n"
    @"    function cards(vm) {\n"
    @"      try {\n"
    @"        var kps = vm && vm.r && vm.r.vips && vm.r.vips.kp && vm.r.vips.kp.kps;\n"
    @"        return (kps && kps.length) ? kps : null;\n"
    @"      } catch (e) { return null; }\n"
    @"    }\n"
    @"\n"
    @"    function findVM() {\n"
    @"      try {\n"
    @"        var pg = (typeof getCurrentPages === 'function') ? getCurrentPages() : [];\n"
    @"        for (var i = pg.length - 1; i >= 0; i--) {\n"
    @"          var vm = pg[i] && (pg[i].$vm || pg[i]);\n"
    @"          if (vm && cards(vm) && typeof vm._do === 'function' && vm.$http) return vm;\n"
    @"        }\n"
    @"      } catch (e) {}\n"
    @"      return null;\n"
    @"    }\n"
    @"\n"
    @"    // 弹出「第 1 张：xxx / 第 2 张：yyy …」；选中就把那张翻开。\n"
    @"    function showList(vm) {\n"
    @"      vm = vm || findVM();\n"
    @"      if (!vm) return 'kap:no-page';\n"
    @"      wrap(vm);\n"
    @"      var kps = cards(vm);\n"
    @"      if (!kps) return 'kap:no-cards';\n"
    @"      if (vm.__ycy_kap_busy) return 'kap:busy';\n"
    @"      var list = [];\n"
    @"      for (var i = 0; i < kps.length; i++) {\n"
    @"        list.push('第' + (i + 1) + '张：' + cardText(vm, kps[i]));\n"
    @"      }\n"
    @"      K.lastList = list.join(' / ');\n"
    @"      try {\n"
    @"        vm.__ycy_kap_busy = 1;\n"
    @"        uni.showActionSheet({\n"
    @"          itemList: list,\n"
    @"          success: function (res) {\n"
    @"            vm.__ycy_kap_busy = 0;\n"
    @"            var idx = (res && typeof res.tapIndex === 'number') ? res.tapIndex : -1;\n"
    @"            if (idx < 0) return;\n"
    @"            K.lastPick = idx;\n"
    @"            if (!vm.is_ok) return;                  // 还没进可选状态，只给看\n"
    @"            var d = vm.__ycy_kap_origDo;\n"
    @"            if (typeof d === 'function') d.call(vm, idx);\n"
    @"          },\n"
    @"          fail: function () { vm.__ycy_kap_busy = 0; }\n"
    @"        });\n"
    @"      } catch (e) { vm.__ycy_kap_busy = 0; return 'kap:sheet-err:' + e; }\n"
    @"      return 'kap:list';\n"
    @"    }\n"
    @"\n"
    @"    function waitReady(vm, tries) {\n"
    @"      tries = tries || 0;\n"
    @"      setTimeout(function () {\n"
    @"        try {\n"
    @"          if (!K.on) return;\n"
    @"          if (vm.is_ok) { showList(vm); return; }\n"
    @"          if (tries < 4) waitReady(vm, tries + 1);\n"
    @"        } catch (e) {}\n"
    @"      }, tries === 0 ? 1100 : 400);\n"
    @"    }\n"
    @"\n"
    @"    function wrap(vm) {\n"
    @"      if (!vm || vm.__ycy_kap_wrap) return vm;\n"
    @"      var origDo = vm._do;\n"
    @"      var origPlay = vm._play;\n"
    @"      vm.__ycy_kap_wrap = 1;\n"
    @"      vm.__ycy_kap_origDo = origDo;\n"
    @"\n"
    @"      vm._do = function (idx) {\n"
    @"        if (!K.on) return origDo.apply(this, arguments);\n"
    @"        try {\n"
    @"          if (this.show_res || !this.is_ok) return origDo.apply(this, arguments);\n"
    @"        } catch (e) { return origDo.apply(this, arguments); }\n"
    @"        showList(this);\n"
    @"      };\n"
    @"\n"
    @"      vm._play = function () {\n"
    @"        var r = origPlay.apply(this, arguments);\n"
    @"        if (K.on) waitReady(this);\n"
    @"        return r;\n"
    @"      };\n"
    @"\n"
    @"      K.patched = (K.patched || 0) + 1;\n"
    @"      return vm;\n"
    @"    }\n"
    @"\n"
    @"    function tick() {\n"
    @"      if (!K.on) return;\n"
    @"      var vm = findVM();\n"
    @"      if (vm) wrap(vm);\n"
    @"    }\n"
    @"\n"
    @"    K.find = findVM;\n"
    @"    K.wrap = wrap;\n"
    @"    K.tick = tick;\n"
    @"    K.show = showList;\n"
    @"    K.text = cardText;\n"
    @"    K.set = function (on) {\n"
    @"      K.on = !!on;\n"
    @"      if (K.on) tick();\n"
    @"      return 'kap:on=' + (K.on ? 1 : 0);\n"
    @"    };\n"
    @"\n"
    @"    if (!K.watch) {\n"
    @"      try { setInterval(K.tick, 700); K.watch = 1; } catch (e) {}\n"
    @"    }\n"
    @"    try { K.tick(); } catch (e) {}\n"
    @"    return K.watch ? 'kap:ready' : 'kap:defs-only';\n"
    @"  } catch (e) {\n"
    @"    return 'kap:err:' + e;\n"
    @"  }\n"
    @"})(this)\n";
// @@KAP_JS_END@@

static NSString * const kYCYJSKapSetOnTpl =
    @"(function(g){try{var K=g.__ycy_kap;"
    "if(!K)return 'kap:noinst';"
    "K.on=__ON__;if(K.on&&K.tick)K.tick();"
    "return 'kap:on='+(K.on?1:0);"
    "}catch(e){return 'kap:err:'+e;}})(this)";

static NSString * const kYCYJSKapShow =
    @"(function(g){try{var K=g.__ycy_kap;"
    "if(!K)return 'kap:noinst';"
    "return K.show();"
    "}catch(e){return 'kap:err:'+e;}})(this)";

static NSString *YCYJSKapSetOnScript(BOOL on) {
    return [kYCYJSKapSetOnTpl stringByReplacingOccurrencesOfString:@"__ON__"
                                                        withString:(on ? @"true" : @"false")];
}

static char kYCYKapReadyKey;

static void YCYKapInstall(JSContext *ctx) {
    if (!ctx) return;
    if ([objc_getAssociatedObject(ctx, &kYCYKapReadyKey) boolValue]) return;
    BOOL old = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    @try {
        JSValue *v = [ctx evaluateScript:kYCYJSKapInstall];
        NSString *s = v.isString ? v.toString : @"?";
        YCYLog(@"kap install=%@", s);
        if ([s hasPrefix:@"kap:ready"]) {
            objc_setAssociatedObject(ctx, &kYCYKapReadyKey, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [ctx evaluateScript:YCYJSKapSetOnScript(gKapOn)];
        }
    } @catch (NSException *ex) {
        YCYLog(@"kap install 异常: %@", ex.reason);
    }
    YCYSetInJSProbe(old);
}

static void YCYKapSetOn(BOOL on) {
    gKapOn = on;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:on forKey:kYCYKapOnKey];
    [ud synchronize];

    NSArray *ctxs;
    @synchronized (jsContexts) {
        ctxs = [[jsContexts allObjects] copy];
    }
    BOOL old = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    for (JSContext *ctx in ctxs) {
        @try {
            [ctx evaluateScript:kYCYJSKapInstall];
            JSValue *v = [ctx evaluateScript:YCYJSKapSetOnScript(on)];
            YCYLog(@"kap set=%@", v.isString ? v.toString : @"?");
        } @catch (NSException *ex) {
            YCYLog(@"kap set 异常: %@", ex.reason);
        }
    }
    YCYSetInJSProbe(old);

    YCYShowToast(on ? @"幸运卡牌：已开启\n开始后自动列出每张牌的结果"
                    : @"幸运卡牌：已关闭（恢复原版盲选）");
}

static BOOL YCYKapShowNow(void) {
    NSArray *ctxs;
    @synchronized (jsContexts) {
        ctxs = [[jsContexts allObjects] copy];
    }
    if (ctxs.count == 0) {
        YCYShowToast(@"没有 JSContext\n请先打开「幸运卡牌」页");
        return NO;
    }
    BOOL shown = NO;
    BOOL old = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    for (JSContext *ctx in ctxs) {
        @try {
            if (!gKapOn) {
                gKapOn = YES;
                [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kYCYKapOnKey];
                [ctx evaluateScript:kYCYJSKapInstall];
                [ctx evaluateScript:YCYJSKapSetOnScript(YES)];
            }
            JSValue *v = [ctx evaluateScript:kYCYJSKapShow];
            NSString *s = v.isString ? v.toString : @"nil";
            YCYLog(@"kap show=%@", s);
            if ([s isEqualToString:@"kap:list"]) shown = YES;
        } @catch (NSException *ex) {
            YCYLog(@"kap show 异常: %@", ex.reason);
        }
    }
    YCYSetInJSProbe(old);
    if (!shown) YCYShowToast(@"没读到牌\n请先在卡牌页点「开始」");
    return shown;
}

#pragma mark - 趣味骰子（必赢）

/*
 * 「趣味骰子」= /page/touz/touz?id=xxx（page/touz/touz.vue，webpack 模块 63b3 / 模板 1aa2）。
 *
 * 原始逻辑（_play 节选）：
 *     this.codes = this.getRandomNums(2, 6);      // [我的点数, 小役的点数]，两值互不相同
 *     var e = this.codes[1] - this.codes[0];      // 小役 - 我
 *     if (e > 0) e *= 2;                          // 再摇一次还输 → 翻倍
 *     this.times = this.tz_times * e;
 *     this.$http.post("play/touz", { id, record_id, times });
 *
 * App 自己的规则文案：「每相差 1 点增减 times 秒；如果您的点数大于对面玩家，
 * 则可以减(少)时间，反之则增(加)时间」。客户端只上报 times，服务端不会重摇骰子。
 *
 * 所以本模块只接管 getRandomNums：让「我」永远比「小役」大 1 点（times 为负 = 减时间 = 赢）；
 * 小役摇到 6 点时我最多也只能是 6，这一把就是双方 6 点的平局（times = 0）。
 * 动画、再摇一次、上报、翻倍判定全部沿用 App 原逻辑，不另写一套。
 */

// @@DICE_JS_BEGIN@@
static NSString * const kYCYJSDiceInstall =
    @"/*\n"
    @" * YCYUnlock — 趣味骰子「必赢（除双方都 6 点）」\n"
    @" *\n"
    @" * 目标页面：/page/touz/touz?id=xxx （page/touz/touz.vue，webpack 模块 63b3 / 模板 1aa2）\n"
    @" *\n"
    @" * 原始逻辑（_play，节选）：\n"
    @" *     this.codes = this.getRandomNums(2, 6);          // [我的点数, 小役的点数]，两个值互不相同\n"
    @" *     ...\n"
    @" *     var e = this.codes[1] - this.codes[0];          // 小役 - 我\n"
    @" *     if (e > 0) e *= 2;                              // 再摇一次还输 → 翻倍\n"
    @" *     this.times = this.tz_times * e;\n"
    @" *     this.$http.post(\"play/touz\", { id, record_id, times });\n"
    @" *\n"
    @" * 规则（App 自己的文案）：每相差 1 点增减 times 秒；\n"
    @" *   「如果您的点数大于对面玩家，则可以减 (少)时间，反之则增 (加)时间」——\n"
    @" *   而且客户端只上报 times，服务端不会重新摇骰子。\n"
    @" *\n"
    @" * 所以：把 codes 改成「我 > 小役」就必赢（times 为负 = 减时间）。\n"
    @" *   对手 1..5 → 我 = 对手 + margin（默认 +1，稳赢且差距最小）\n"
    @" *   对手 6    → 我只能也是 6（最大点数），times = 0，也就是你说的「双方都 6 点」的平局\n"
    @" *\n"
    @" * 返回：dice:ready / dice:defs-only（宿主还没 setTimeout，等下次注入）\n"
    @" */\n"
    @"(function (g) {\n"
    @"  try {\n"
    @"    var D = (g.__ycy_dice = g.__ycy_dice || {});\n"
    @"    if (typeof D.on !== 'boolean') D.on = !!D.on;\n"
    @"    if (typeof D.margin !== 'number') D.margin = 1;\n"
    @"    if (typeof D.patched !== 'number') D.patched = 0;\n"
    @"\n"
    @"    function clampMargin(m, faces) {\n"
    @"      m = Math.floor(Number(m) || 1);\n"
    @"      if (m < 1) m = 1;\n"
    @"      if (m > faces - 1) m = faces - 1;\n"
    @"      return m;\n"
    @"    }\n"
    @"\n"
    @"    // 返回 [我的点数, 小役的点数]；能赢就赢，赢不了（对面 6）就打平。\n"
    @"    function roll(count, faces) {\n"
    @"      faces = Number(faces) || 6;\n"
    @"      var opp = 1 + Math.floor(Math.random() * faces);        // 对面 1..faces\n"
    @"      var mine = opp + clampMargin(D.margin, faces);\n"
    @"      if (mine > faces) mine = faces;                          // 对面 6 → 6，打平\n"
    @"      D.last = { mine: mine, opp: opp, win: mine > opp, tie: mine === opp };\n"
    @"      return [mine, opp];\n"
    @"    }\n"
    @"\n"
    @"    function findVM() {\n"
    @"      try {\n"
    @"        var pg = (typeof getCurrentPages === 'function') ? getCurrentPages() : [];\n"
    @"        for (var i = pg.length - 1; i >= 0; i--) {\n"
    @"          var vm = pg[i] && (pg[i].$vm || pg[i]);\n"
    @"          if (!vm) continue;\n"
    @"          if (vm.codes && typeof vm._play === 'function' &&\n"
    @"              typeof vm.getRandomNums === 'function' &&\n"
    @"              vm.r && vm.r.vips && vm.r.vips.tz) return vm;\n"
    @"        }\n"
    @"      } catch (e) {}\n"
    @"      return null;\n"
    @"    }\n"
    @"\n"
    @"    function wrap(vm) {\n"
    @"      if (!vm || vm.__ycy_dice_wrap) return vm;\n"
    @"      var orig = vm.getRandomNums;\n"
    @"      vm.__ycy_dice_wrap = 1;\n"
    @"      vm.__ycy_dice_orig = orig;\n"
    @"      vm.getRandomNums = function (count, faces) {\n"
    @"        if (!D.on) return orig.apply(this, arguments);\n"
    @"        try {\n"
    @"          if (Number(count) !== 2) return orig.apply(this, arguments);\n"
    @"          return roll(count, faces);\n"
    @"        } catch (e) {\n"
    @"          return orig.apply(this, arguments);\n"
    @"        }\n"
    @"      };\n"
    @"      D.patched = (D.patched || 0) + 1;\n"
    @"      return vm;\n"
    @"    }\n"
    @"\n"
    @"    function tick() {\n"
    @"      if (!D.on) return;\n"
    @"      var vm = findVM();\n"
    @"      if (vm) wrap(vm);\n"
    @"    }\n"
    @"\n"
    @"    D.find = findVM;\n"
    @"    D.wrap = wrap;\n"
    @"    D.tick = tick;\n"
    @"    D.roll = roll;\n"
    @"    D.set = function (on) {\n"
    @"      D.on = !!on;\n"
    @"      if (D.on) tick();\n"
    @"      return 'dice:on=' + (D.on ? 1 : 0) + ' margin=' + D.margin;\n"
    @"    };\n"
    @"    D.setMargin = function (m) {\n"
    @"      D.margin = clampMargin(m, 6);\n"
    @"      return 'dice:margin=' + D.margin;\n"
    @"    };\n"
    @"\n"
    @"    if (!D.watch) {\n"
    @"      try { setInterval(D.tick, 700); D.watch = 1; } catch (e) {}\n"
    @"    }\n"
    @"    try { D.tick(); } catch (e) {}\n"
    @"    return D.watch ? 'dice:ready' : 'dice:defs-only';\n"
    @"  } catch (e) {\n"
    @"    return 'dice:err:' + e;\n"
    @"  }\n"
    @"})(this)\n";
// @@DICE_JS_END@@

static NSString * const kYCYJSDiceSetOnTpl =
    @"(function(g){try{var D=g.__ycy_dice;"
    "if(!D)return 'dice:noinst';"
    "D.on=__ON__;if(D.on&&D.tick)D.tick();"
    "return 'dice:on='+(D.on?1:0);"
    "}catch(e){return 'dice:err:'+e;}})(this)";

static NSString *YCYJSDiceSetOnScript(BOOL on) {
    return [kYCYJSDiceSetOnTpl stringByReplacingOccurrencesOfString:@"__ON__"
                                                         withString:(on ? @"true" : @"false")];
}

static char kYCYDiceReadyKey;

static void YCYDiceInstall(JSContext *ctx) {
    if (!ctx) return;
    if ([objc_getAssociatedObject(ctx, &kYCYDiceReadyKey) boolValue]) return;
    BOOL old = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    @try {
        JSValue *v = [ctx evaluateScript:kYCYJSDiceInstall];
        NSString *s = v.isString ? v.toString : @"?";
        YCYLog(@"dice install=%@", s);
        if ([s hasPrefix:@"dice:ready"]) {
            objc_setAssociatedObject(ctx, &kYCYDiceReadyKey, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [ctx evaluateScript:YCYJSDiceSetOnScript(gDiceOn)];
        }
    } @catch (NSException *ex) {
        YCYLog(@"dice install 异常: %@", ex.reason);
    }
    YCYSetInJSProbe(old);
}

static void YCYDiceSetOn(BOOL on) {
    gDiceOn = on;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:on forKey:kYCYDiceOnKey];
    [ud synchronize];

    NSArray *ctxs;
    @synchronized (jsContexts) {
        ctxs = [[jsContexts allObjects] copy];
    }
    BOOL old = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    for (JSContext *ctx in ctxs) {
        @try {
            [ctx evaluateScript:kYCYJSDiceInstall];
            JSValue *v = [ctx evaluateScript:YCYJSDiceSetOnScript(on)];
            YCYLog(@"dice set=%@", v.isString ? v.toString : @"?");
        } @catch (NSException *ex) {
            YCYLog(@"dice set 异常: %@", ex.reason);
        }
    }
    YCYSetInJSProbe(old);

    YCYShowToast(on ? @"趣味骰子：已开启\n每把都是你赢（小役 6 点时打平）"
                    : @"趣味骰子：已关闭（恢复原版随机）");
}

#pragma mark - 历史记录（被隐藏也可见 / 可打开）

/*
 * 控方在游戏设置里打开「隐藏历史记录」后，play 记录上只是多了 hide_his = 1，
 * App 靠两道渲染闸门把入口藏起来（服务端并不会因此不给数据）：
 *
 *   page/play 模板 112a：
 *       !(r.hide_his && r.uid == vuex_user.id) && r.device_id ? <历史记录按钮> : 不渲染
 *   头部模板 6620：
 *       !r.hide_his ? <历史记录按钮> : 不渲染
 *
 *   两个按钮都跳 /page/play_record/play_record?id=<r.id>&did=<r.device_id>，
 *   历史页自己（模块 3b08）只有 play_record/list + play/show，不校验 hide_his。
 *
 * 所以本模块（tools/his.js）：
 *   1) 每 700ms 把页面数据里记录对象的 hide_his 抹成 0 —— 按钮重新出现（幂等，只写非 0）；
 *   2) 另外给一个「直接打开」入口：不依赖那个按钮，按当前记录拼 URL 用 uni.navigateTo 跳历史页。
 */

// @@HIS_JS_BEGIN@@
static NSString * const kYCYJSHisInstall =
    @"/*\n"
    @" * YCYUnlock — 被隐藏的「历史记录」仍然可见 / 可打开\n"
    @" *\n"
    @" * 控方在游戏设置里打开「隐藏历史记录」（play 记录的 hide_his = 1）之后，\n"
    @" * App 只是在渲染时把这个入口藏起来，服务端并不会因此不给数据：\n"
    @" *\n"
    @" *   page/play/play（模板 112a）：\n"
    @" *       !(r.hide_his && r.uid == vuex_user.id) && r.device_id\n"
    @" *         ? <div @click=\"_to_url('/page/play_record/play_record?id='+r.id+'&did='+r.device_id)\">历史记录</div>\n"
    @" *         : 不渲染\n"
    @" *\n"
    @" *   page/play/… 头部（模板 6620）：\n"
    @" *       !r.hide_his ? <div @click=\"_to_url('/page/play_record/play_record?id='+r.id+'&did='+r.device_id)\">历史记录</div>\n"
    @" *                    : 不渲染\n"
    @" *\n"
    @" * 历史页本身（模块 3b08）只是 `play_record/list` + `play/show`，不校验 hide_his。\n"
    @" *\n"
    @" * 所以本补丁做两件事：\n"
    @" *   1) 每 700ms 扫一次页面数据，把记录对象上的 hide_his 抹成 0 —— 按钮就重新出现了；\n"
    @" *   2) 就算按钮被别的地方藏住，也能从悬浮窗菜单直接跳转历史页（不走按钮）。\n"
    @" *\n"
    @" * 返回：his:ready / his:defs-only（宿主还没 setInterval，等下次注入）\n"
    @" */\n"
    @"(function (g) {\n"
    @"  try {\n"
    @"    var H = (g.__ycy_his = g.__ycy_his || {});\n"
    @"    if (typeof H.on !== 'boolean') H.on = !!H.on;\n"
    @"    if (typeof H.fixed !== 'number') H.fixed = 0;\n"
    @"\n"
    @"    function pages() {\n"
    @"      try {\n"
    @"        return (typeof getCurrentPages === 'function') ? getCurrentPages() : [];\n"
    @"      } catch (e) { return []; }\n"
    @"    }\n"
    @"\n"
    @"    function vmOf(p) { return p && (p.$vm || p); }\n"
    @"\n"
    @"    // 只动已经存在的字段（服务端没下发 hide_his 的记录不碰）\n"
    @"    function unhide(o) {\n"
    @"      if (!o || typeof o !== 'object') return 0;\n"
    @"      try {\n"
    @"        if (o.hide_his) { o.hide_his = 0; return 1; }\n"
    @"      } catch (e) {}\n"
    @"      return 0;\n"
    @"    }\n"
    @"\n"
    @"    function sweepVM(vm) {\n"
    @"      if (!vm) return 0;\n"
    @"      var cands = [];\n"
    @"      var single = ['r', 'item', 'info', 'play', 'record', 'row', 'data'];\n"
    @"      var i;\n"
    @"      for (i = 0; i < single.length; i++) {\n"
    @"        try { if (vm[single[i]] && typeof vm[single[i]] === 'object') cands.push(vm[single[i]]); } catch (e) {}\n"
    @"      }\n"
    @"      var lists = ['datas', 'list', 'rows', 'records'];\n"
    @"      for (i = 0; i < lists.length; i++) {\n"
    @"        try {\n"
    @"          var d = vm[lists[i]];\n"
    @"          if (d && d.data && d.data.length) cands = cands.concat(d.data);\n"
    @"          if (d && d.length) cands = cands.concat(d);\n"
    @"        } catch (e) {}\n"
    @"      }\n"
    @"      var n = 0;\n"
    @"      for (i = 0; i < cands.length && i < 300; i++) {\n"
    @"        n += unhide(cands[i]);\n"
    @"        try { if (cands[i] && cands[i].play) n += unhide(cands[i].play); } catch (e) {}\n"
    @"      }\n"
    @"      return n;\n"
    @"    }\n"
    @"\n"
    @"    function sweepAll() {\n"
    @"      var pg = pages(), n = 0;\n"
    @"      for (var i = 0; i < pg.length; i++) n += sweepVM(vmOf(pg[i]));\n"
    @"      if (n) H.fixed += n;\n"
    @"      return n;\n"
    @"    }\n"
    @"\n"
    @"    // 直接跳到历史页：不依赖被藏起来的那个按钮。\n"
    @"    // id / did 取自当前页的记录对象，退化时用 vuex_bt.did / vuex_lock_info。\n"
    @"    function openNow() {\n"
    @"      var pg = pages();\n"
    @"      for (var i = pg.length - 1; i >= 0; i--) {\n"
    @"        var vm = vmOf(pg[i]);\n"
    @"        if (!vm) continue;\n"
    @"        var rec = null;\n"
    @"        try {\n"
    @"          rec = vm.r || vm.info || vm.play || vm.record ||\n"
    @"                (vm.datas && vm.datas.data && vm.datas.data[0]) || null;\n"
    @"        } catch (e) {}\n"
    @"        if (!rec) continue;\n"
    @"        var id = (rec.id != null) ? rec.id : rec.play_id;\n"
    @"        if (id == null) continue;\n"
    @"        var did = rec.device_id || rec.did ||\n"
    @"                  (vm.vuex_bt && vm.vuex_bt.did) ||\n"
    @"                  (vm.vuex_lock_info && vm.vuex_lock_info.device_id) ||\n"
    @"                  (vm.vuex_lock_info && vm.vuex_lock_info.did);\n"
    @"        if (!did) return 'his:no-did';\n"
    @"        try {\n"
    @"          uni.navigateTo({ url: '/page/play_record/play_record?id=' + id + '&did=' + did });\n"
    @"        } catch (e) { return 'his:nav-err:' + e; }\n"
    @"        H.last = { id: id, did: did };\n"
    @"        return 'his:open';\n"
    @"      }\n"
    @"      return 'his:no-page';\n"
    @"    }\n"
    @"\n"
    @"    function tick() {\n"
    @"      if (!H.on) return;\n"
    @"      try { sweepAll(); } catch (e) {}\n"
    @"    }\n"
    @"\n"
    @"    H.sweep = function () { return H.on ? sweepAll() : 0; };\n"
    @"    H.open = openNow;\n"
    @"    H.tick = tick;\n"
    @"    H.set = function (on) {\n"
    @"      H.on = !!on;\n"
    @"      if (H.on) { try { sweepAll(); } catch (e) {} }\n"
    @"      return 'his:on=' + (H.on ? 1 : 0);\n"
    @"    };\n"
    @"\n"
    @"    if (!H.watch) {\n"
    @"      try { setInterval(H.tick, 700); H.watch = 1; } catch (e) {}\n"
    @"    }\n"
    @"    try { H.tick(); } catch (e) {}\n"
    @"    return H.watch ? 'his:ready' : 'his:defs-only';\n"
    @"  } catch (e) {\n"
    @"    return 'his:err:' + e;\n"
    @"  }\n"
    @"})(this)\n";
// @@HIS_JS_END@@

static NSString * const kYCYJSHisSetOnTpl =
    @"(function(g){try{var H=g.__ycy_his;"
    "if(!H)return 'his:noinst';"
    "H.on=__ON__;if(H.on&&H.tick)H.tick();"
    "return 'his:on='+(H.on?1:0);"
    "}catch(e){return 'his:err:'+e;}})(this)";

static NSString * const kYCYJSHisOpen =
    @"(function(g){try{var H=g.__ycy_his;"
    "if(!H)return 'his:noinst';"
    "return H.open();"
    "}catch(e){return 'his:err:'+e;}})(this)";

static NSString *YCYJSHisSetOnScript(BOOL on) {
    return [kYCYJSHisSetOnTpl stringByReplacingOccurrencesOfString:@"__ON__"
                                                        withString:(on ? @"true" : @"false")];
}

static char kYCYHisReadyKey;

static void YCYHisInstall(JSContext *ctx) {
    if (!ctx) return;
    if ([objc_getAssociatedObject(ctx, &kYCYHisReadyKey) boolValue]) return;
    BOOL old = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    @try {
        JSValue *v = [ctx evaluateScript:kYCYJSHisInstall];
        NSString *s = v.isString ? v.toString : @"?";
        YCYLog(@"his install=%@", s);
        if ([s hasPrefix:@"his:ready"]) {
            objc_setAssociatedObject(ctx, &kYCYHisReadyKey, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [ctx evaluateScript:YCYJSHisSetOnScript(gHisOn)];
        }
    } @catch (NSException *ex) {
        YCYLog(@"his install 异常: %@", ex.reason);
    }
    YCYSetInJSProbe(old);
}

static void YCYHisSetOn(BOOL on) {
    gHisOn = on;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:on forKey:kYCYHisOnKey];
    [ud synchronize];

    NSArray *ctxs;
    @synchronized (jsContexts) {
        ctxs = [[jsContexts allObjects] copy];
    }
    BOOL old = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    for (JSContext *ctx in ctxs) {
        @try {
            [ctx evaluateScript:kYCYJSHisInstall];
            JSValue *v = [ctx evaluateScript:YCYJSHisSetOnScript(on)];
            YCYLog(@"his set=%@", v.isString ? v.toString : @"?");
        } @catch (NSException *ex) {
            YCYLog(@"his set 异常: %@", ex.reason);
        }
    }
    YCYSetInJSProbe(old);

    YCYShowToast(on ? @"历史记录：已取消隐藏\n入口会重新出现在游戏页"
                    : @"历史记录：恢复原样（按控方设置隐藏）");
}

static BOOL YCYHisOpenNow(void) {
    NSArray *ctxs;
    @synchronized (jsContexts) {
        ctxs = [[jsContexts allObjects] copy];
    }
    if (ctxs.count == 0) {
        YCYShowToast(@"没有 JSContext\n请先打开游戏页");
        return NO;
    }
    BOOL opened = NO;
    BOOL old = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    for (JSContext *ctx in ctxs) {
        @try {
            if (!gHisOn) {                                  // 顺手把开关打开
                gHisOn = YES;
                [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kYCYHisOnKey];
                [ctx evaluateScript:kYCYJSHisInstall];
                [ctx evaluateScript:YCYJSHisSetOnScript(YES)];
            }
            JSValue *v = [ctx evaluateScript:kYCYJSHisOpen];
            NSString *s = v.isString ? v.toString : @"nil";
            YCYLog(@"his open=%@", s);
            if ([s isEqualToString:@"his:open"]) opened = YES;
        } @catch (NSException *ex) {
            YCYLog(@"his open 异常: %@", ex.reason);
        }
    }
    YCYSetInJSProbe(old);
    if (!opened) YCYShowToast(@"没拿到记录 id / device_id\n请先打开一次游戏页");
    return opened;
}

static void YCYInstallJSTrap(JSContext *ctx) {
    if (!ctx) return;
    YCYInitState();
    NSNumber *key = @((uintptr_t)(__bridge void *)ctx);
    BOOL firstTime = NO;
    @synchronized (gJSContextTraps) {
        if ([gJSContextTraps containsObject:key]) {
            firstTime = NO;
        } else {
            [gJSContextTraps addObject:key];
            firstTime = YES;
        }
    }
    if (!firstTime) {
        // 这个 context 已经装过 trap。uni 的 service 上下文是分步建起来的
        // （先有 JSContext，后有 setInterval/getCurrentPages），所以每次 eval 都再试一次
        // 法轮补丁；就绪之后 YCYFalunInstall 会直接返回，不产生额外开销。
        YCYFalunInstall(ctx);
        YCYKapInstall(ctx);
        YCYDiceInstall(ctx);
        YCYHisInstall(ctx);
        return;
    }
    @synchronized (jsContexts) {
        [jsContexts addObject:ctx];
    }
    BOOL old = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    @try {
        JSValue *v = [ctx evaluateScript:kYCYJSTrapScript];
        YCYLog(@"JS trap %@", v.isString ? v.toString : @"?");
    } @catch (NSException *ex) {
        YCYLog(@"JS trap 异常: %@", ex.reason);
    }
    YCYFalunInstall(ctx);          // 时间法轮补丁（自带 try/catch，注入失败不影响开锁链路）
    YCYKapInstall(ctx);            // 幸运卡牌补丁
    YCYDiceInstall(ctx);           // 趣味骰子补丁
    YCYHisInstall(ctx);            // 历史记录反隐藏（hide_his）
    YCYSetInJSProbe(old);
}

static void YCYRememberJSContext(JSContext *ctx) {
    if (!ctx || YCYIsInJSProbe()) return;
    YCYInstallJSTrap(ctx);
    static BOOL probed = NO;
    if (probed) return;
    probed = YES;
    BOOL old = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    @try {
        JSValue *v = [ctx evaluateScript:
            @"(function(){var a=[];function w(o,p,d){if(!o||d>3)return;try{var ks=Object.keys(o);for(var i=0;i<ks.length&&i<60;i++){var k=ks[i];if(/ble|open|lock|unlock|jm|ys0|dcble/i.test(k))a.push(p+k);var v=o[k];if(v&&typeof v==='object')w(v,p+k+'.',d+1);}}catch(e){}}"
            "try{if(typeof _ble_do==='function')a.push('_ble_do');"
            "if(typeof _init_ble==='function')a.push('_init_ble');"
            "if(typeof __ycy__ble_do==='function')a.push('trap._ble_do');"
            "if(typeof plus!=='undefined'){a.push('plus');w(plus,'plus.',2);}"
            "if(typeof uni!=='undefined'){a.push('uni');w(uni,'uni.',2);}"
            "if(typeof weex!=='undefined')a.push('weex');"
            "if(typeof getApp==='function'){a.push('getApp');try{w(getApp(),'app.',2);}catch(e){}}"
            "}catch(e){}return a.slice(0,40).join(',')||'none';})()"];
        YCYLog(@"JSContext probe globals=%@", v.isString ? v.toString : @"?");
    } @catch (NSException *ex) {
        YCYLog(@"JS probe 异常: %@", ex.reason);
    }
    YCYSetInJSProbe(old);
}

static BOOL YCYTryJSOpen(void) {
    NSArray *ctxs;
    @synchronized (jsContexts) {
        ctxs = [[jsContexts allObjects] copy];
    }
    if (ctxs.count == 0) {
        YCYLog(@"无 JSContext，跳过 App 内部开锁");
        return NO;
    }
    BOOL oldProbe = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    BOOL opened = NO;
    for (JSContext *ctx in ctxs) {
        @try {
            JSValue *v = [ctx evaluateScript:kYCYJSOpenScript];
            NSString *s = v.isString ? v.toString : @"nil";
            YCYLog(@"JS open result=%@", s);
            if ([s hasPrefix:@"opened:"]) opened = YES;
        } @catch (NSException *ex) {
            YCYLog(@"JS open 异常: %@", ex.reason);
        }
    }
    YCYSetInJSProbe(oldProbe);
    return opened;
}

static __attribute__((unused)) BOOL YCYTryJSToken(void) {
    NSArray *ctxs;
    @synchronized (jsContexts) {
        ctxs = [[jsContexts allObjects] copy];
    }
    if (ctxs.count == 0) {
        YCYLog(@"无 JSContext，跳过 token 请求");
        return NO;
    }
    BOOL oldProbe = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    BOOL ok = NO;
    for (JSContext *ctx in ctxs) {
        @try {
            JSValue *v = [ctx evaluateScript:kYCYJSTokenScript];
            NSString *s = v.isString ? v.toString : @"nil";
            YCYLog(@"JS token result=%@", s);
            if ([s hasPrefix:@"token:trap"] || [s hasPrefix:@"token:global"]) ok = YES;
        } @catch (NSException *ex) {
            YCYLog(@"JS token 异常: %@", ex.reason);
        }
    }
    YCYSetInJSProbe(oldProbe);
    return ok;
}

static BOOL YCYEvalJSAll(NSString *script, NSString *tag, NSString *successPrefix) {
    NSArray *ctxs;
    @synchronized (jsContexts) {
        ctxs = [[jsContexts allObjects] copy];
    }
    if (ctxs.count == 0) {
        YCYLog(@"无 JSContext，跳过 %@", tag);
        return NO;
    }
    BOOL oldProbe = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    BOOL ok = NO;
    for (JSContext *ctx in ctxs) {
        @try {
            JSValue *v = [ctx evaluateScript:script];
            NSString *s = v.isString ? v.toString : @"nil";
            YCYLog(@"%@ result=%@", tag, s);
            if (successPrefix.length && [s hasPrefix:successPrefix]) ok = YES;
            if ([s hasPrefix:@"uni."] || [s hasPrefix:@"plus."]) ok = YES;
        } @catch (NSException *ex) {
            YCYLog(@"%@ 异常: %@", tag, ex.reason);
        }
    }
    YCYSetInJSProbe(oldProbe);
    return ok;
}

static BOOL YCYTryJSRetoken(void) {
    return YCYEvalJSAll(kYCYJSRetokenScript, @"JS retoken", @"retoken:");
}

static BOOL YCYTryJSDirectConnect(void) {
    return YCYEvalJSAll(kYCYJSDirectConnectScript, @"JS direct-connect", @"direct:");
}

static BOOL YCYTryJSDirectNotify(void) {
    return YCYEvalJSAll(kYCYJSDirectNotifyScript, @"JS startnotify", @"startnotify:");
}

static __attribute__((unused)) BOOL YCYTryJSDump(void) {
    return YCYEvalJSAll(kYCYJSDumpScript, @"JS dump", @"dump:");
}

// 回填上次抓到的 vuex_bt，并把当前 vuex_bt 存下来（device 密钥是关键）。
static BOOL YCYTryJSBridge(void) {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *saved = [ud stringForKey:kYCYBtStateKey] ?: @"";
    YCYLog(@"bridge 已存状态长度=%lu", (unsigned long)saved.length);
    NSString *script = YCYJSBridgeScript(saved);
    NSArray *ctxs;
    @synchronized (jsContexts) {
        ctxs = [[jsContexts allObjects] copy];
    }
    if (ctxs.count == 0) {
        YCYLog(@"无 JSContext，跳过 bridge");
        return NO;
    }
    BOOL oldProbe = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    BOOL ok = NO;
    for (JSContext *ctx in ctxs) {
        @try {
            JSValue *v = [ctx evaluateScript:script];
            NSString *s = v.isString ? v.toString : @"nil";
            YCYLog(@"JS bridge result=%@", s);
            NSRange bar = [s rangeOfString:@"|"];
            if ([s hasPrefix:@"bridge:"] && bar.location != NSNotFound) {
                if ([s rangeOfString:@"dev+"].location != NSNotFound || [s rangeOfString:@"live-dev"].location != NSNotFound) gBtRestored = YES;
                NSString *json = [s substringFromIndex:bar.location + 1];
                if (json.length > 10) {
                    [ud setObject:json forKey:kYCYBtStateKey];
                    [ud synchronize];
                    ok = YES;
                }
            }
        } @catch (NSException *ex) {
            YCYLog(@"JS bridge 异常: %@", ex.reason);
        }
    }
    YCYSetInJSProbe(oldProbe);
    return ok;
}

#pragma mark - 隐藏时间（hide_time / counts / ls_counts）

/*
 * 役次元的「被隐藏的时间」= play 记录上的 hide_time 开关：
 *   主人（控方）在 游戏配置 → 隐藏剩余时间 打开后，服务端把记录标成 hide_time=1，
 *   m 端看到的是「已隐藏时间且不可查看~」，卡片不再渲染 u-count-down。
 *   记录里真正决定倒计时的是 counts（剩余秒数，u-count-down :time="1000*item.counts"），
 *   总时长 all_times、已用 has_times、进度 rate、救赎之锁剩余 ls_counts 同族。
 *   付费入口是 play/see_time（is_see 权限 + see_rate 倍惩罚，显示 5 分钟）。
 *
 * 本模块做三件事：
 *   1) 在 App 自己的 service JSContext 里把当前页 / 列表里所有 play 记录的
 *      hide_time→0、vips.js.is→0（只改内存，不动服务端），
 *      于是 App 自己就会把 u-count-down 和「剩余时间」渲染出来；
 *      is_see 故意不动：保持 0 就不会出现「查看时间」这类付费按钮。
 *   2) 如果服务端确实把 counts 抹成 0/不下发，就用 play/show 的
 *      all_times/has_times/rate 反推，再退化到 play/keys_cut（is_read:1）
 *      这台接口泄漏的 r.counts；三条路都拿不到时显示 --:--。
 *   3) 免惩罚：包住页面 $http.post，命中 play/see_time 直接返回 {code:0} 不联网，
 *      即使误点「查看时间 → 确认」也不会把 see_rate×剩余 的惩罚发出去；
 *      其它端点（play/show、play/keys_cut(is_read)、play/add_time…）原样透传。
 *
 * 结果通过 g.__ycy_t.out 缓存，原生端每秒读一次、每 5 秒完整同步一次，
 * 悬浮窗下面的小标签就是实际剩余时间（不依赖 App 页面是否重绘）。
 */

// @@REVEAL_JS_BEGIN@@
static NSString * const kYCYJSRevealSync =
    @"(function (g) {\n"
    @"  try {\n"
    @"    var T = (g.__ycy_t = g.__ycy_t || {});\n"
    @"    function now() { return Math.floor(Date.now() / 1000); }\n"
    @"    function isRec(o) {\n"
    @"      return o && typeof o === 'object' && o.id != null &&\n"
    @"        (o.hide_time != null || o.counts != null || o.ls_counts != null ||\n"
    @"         o.all_times != null || o.has_times != null);\n"
    @"    }\n"
    @"    function sv(vm, o, k, v) {\n"
    @"      try { if (vm && vm.$set) vm.$set(o, k, v); else o[k] = v; }\n"
    @"      catch (e) { try { o[k] = v; } catch (e2) {} }\n"
    @"    }\n"
    @"    // 免惩罚：把 play/see_time 在网络层直接吃掉（加 see_rate×剩余 的惩罚请求永不发出）。\n"
    @"    // 只拦这一个端点，其余请求原样透传，play/show、play/keys_cut(is_read) 都不受影响。\n"
    @"    function guardHttp(vm) {\n"
    @"      try {\n"
    @"        var h = vm && vm.$http;\n"
    @"        if (!h || h.__ycy_guard || typeof h.post !== 'function') return;\n"
    @"        var op = h.post;\n"
    @"        h.__ycy_guard = 1;\n"
    @"        h.post = function (u, d) {\n"
    @"          try {\n"
    @"            if (typeof u === 'string' && u.indexOf('play/see_time') >= 0) {\n"
    @"              T.blocked = (T.blocked || 0) + 1;\n"
    @"              return Promise.resolve({ code: 0, msg: 'ycy:no-penalty' });\n"
    @"            }\n"
    @"          } catch (e) {}\n"
    @"          return op.apply(this, arguments);\n"
    @"        };\n"
    @"      } catch (e) {}\n"
    @"    }\n"
    @"    var AP = ['counts', 'all_times', 'has_times', 'add_times', 'cut_times',\n"
    @"              'rate', 'ls_counts', 'max_times', 'is_js', 'is_ls_open'];\n"
    @"\n"
    @"    var pg = (typeof getCurrentPages === 'function') ? getCurrentPages() : [];\n"
    @"    var recs = [], best = null, host = null;\n"
    @"    for (var i = 0; i < pg.length; i++) {\n"
    @"      var vm = pg[i] && (pg[i].$vm || pg[i]);\n"
    @"      if (!vm) continue;\n"
    @"      if (!host && vm.$http && vm.$http.post) host = vm;\n"
    @"      guardHttp(vm);\n"
    @"      var cand = [];\n"
    @"      try { if (vm.r) cand.push(vm.r); } catch (e) {}\n"
    @"      try { if (vm.item) cand.push(vm.item); } catch (e) {}\n"
    @"      try { if (vm.info) cand.push(vm.info); } catch (e) {}\n"
    @"      try { if (vm.datas && vm.datas.data && vm.datas.data.length) cand = cand.concat(vm.datas.data); } catch (e) {}\n"
    @"      try { if (vm.list && vm.list.length) cand = cand.concat(vm.list); } catch (e) {}\n"
    @"      for (var j = 0; j < cand.length && j < 120; j++) {\n"
    @"        var o = cand[j];\n"
    @"        if (!isRec(o)) continue;\n"
    @"        // 1) 关掉「隐藏」：hide_time=0 后卡片整块「已隐藏时间/查看时间」不再渲染\n"
    @"        try { if (o.hide_time) sv(vm, o, 'hide_time', 0); } catch (e) {}\n"
    @"        // 2) 关掉「时间枷锁」分支，让 show_type 走 1（倒计时卡）；\n"
    @"        //    不再把 is_see 置 1 —— 避免把「可查看」态打开、「查看时间」按钮冒出来\n"
    @"        try { if (o.vips && o.vips.js && o.vips.js.is) sv(vm, o.vips.js, 'is', 0); } catch (e) {}\n"
    @"        recs.push(o);\n"
    @"        if (!best || (o.counts || 0) > (best.counts || 0)) best = o;\n"
    @"      }\n"
    @"    }\n"
    @"    if (!host) {\n"
    @"      for (var k = pg.length - 1; k >= 0; k--) {\n"
    @"        var v2 = pg[k] && (pg[k].$vm || pg[k]);\n"
    @"        if (v2 && v2.$http && v2.$http.post) { host = v2; break; }\n"
    @"      }\n"
    @"    }\n"
    @"\n"
    @"    var out = { ok: 0, n: recs.length, id: 0, counts: 0, ls: 0, all: 0, used: 0,\n"
    @"                rate: 0, add: 0, cut: 0, blocked: (T.blocked || 0), src: '-' };\n"
    @"    if (best) {\n"
    @"      out.ok = 1;\n"
    @"      out.id = best.id;\n"
    @"      out.counts = best.counts || 0;\n"
    @"      out.ls = best.ls_counts || 0;\n"
    @"      out.all = best.all_times || 0;\n"
    @"      out.used = best.has_times || 0;\n"
    @"      out.rate = best.rate || 0;\n"
    @"      out.add = best.add_times || 0;\n"
    @"      out.cut = best.cut_times || 0;\n"
    @"      out.src = 'ui';\n"
    @"    }\n"
    @"\n"
    @"    var id = out.id || T.lastId || 0;\n"
    @"    if (!out.counts && id && host && ((T.lastId !== id) || !T.busy || now() - T.busy > 4)) {\n"
    @"      T.busy = now();\n"
    @"      try {\n"
    @"        host.$http.post('play/show', { id: id, append: AP }).then(function (r) {\n"
    @"          try {\n"
    @"            var d = r && r.data;\n"
    @"            if (r && r.code && d) {\n"
    @"              var c = d.counts || 0;\n"
    @"              if (!c && d.all_times != null && d.has_times != null) {\n"
    @"                c = Math.max(0, (d.all_times || 0) - (d.has_times || 0));\n"
    @"              }\n"
    @"              T.srv = { id: id, counts: c, ls: d.ls_counts || 0, all: d.all_times || 0,\n"
    @"                        used: d.has_times || 0, rate: d.rate || 0, src: 'show', t: now() };\n"
    @"              T.lastId = id;\n"
    @"              try { if (best) sv(host, best, 'counts', c); } catch (e) {}\n"
    @"            } else {\n"
    @"              host.$http.post('play/keys_cut', { id: id, is_read: 1 }).then(function (r2) {\n"
    @"                try {\n"
    @"                  var x = r2 && r2.data && r2.data.r;\n"
    @"                  if (r2 && r2.code && x) {\n"
    @"                    T.srv = { id: id, counts: x.counts || 0, ls: x.ls_counts || 0,\n"
    @"                              all: x.all_times || 0, used: x.has_times || 0,\n"
    @"                              rate: x.rate || 0, src: 'keys_cut', t: now() };\n"
    @"                    T.lastId = id;\n"
    @"                    try { if (best) sv(host, best, 'counts', x.counts || 0); } catch (e) {}\n"
    @"                  }\n"
    @"                } catch (e) {}\n"
    @"              });\n"
    @"            }\n"
    @"          } catch (e) {}\n"
    @"        });\n"
    @"      } catch (e) {}\n"
    @"    }\n"
    @"\n"
    @"    var s = T.srv;\n"
    @"    if (s && !out.counts && s.counts > 0 && (now() - (s.t || 0)) < 60) {\n"
    @"      out.ok = 1;\n"
    @"      out.id = out.id || s.id;\n"
    @"      out.counts = s.counts;\n"
    @"      out.ls = out.ls || s.ls;\n"
    @"      out.all = out.all || s.all;\n"
    @"      out.used = out.used || s.used;\n"
    @"      out.rate = out.rate || s.rate;\n"
    @"      out.src = (out.src === '-' ? '' : out.src + '+') + s.src;\n"
    @"    }\n"
    @"    if (!out.counts && out.all > 0) {\n"
    @"      var rest = out.all - (out.used || 0) + (out.add || 0) - (out.cut || 0);\n"
    @"      if (rest < 0) rest = 0;\n"
    @"      out.counts = rest;\n"
    @"      out.src += '+calc';\n"
    @"    }\n"
    @"    out.blocked = (T.blocked || 0);\n"
    @"    out.t = now();\n"
    @"    T.out = out;\n"
    @"    return JSON.stringify(out);\n"
    @"  } catch (e) {\n"
    @"    return '{\"ok\":0,\"err\":\"' + String(e).slice(0, 80) + '\"}';\n"
    @"  }\n"
    @"})(this)\n"
    @"";

static NSString * const kYCYJSRevealRead =
    @"(function (g) {\n"
    @"  try {\n"
    @"    var T = g.__ycy_t;\n"
    @"    if (!T || !T.out) return '{\"ok\":0}';\n"
    @"    return JSON.stringify(T.out);\n"
    @"  } catch (e) {\n"
    @"    return '{\"ok\":0}';\n"
    @"  }\n"
    @"})(this)\n"
    @"";
// @@REVEAL_JS_END@@

static BOOL gRevealOn = NO;
static UILabel *revealLabel = nil;
static CFAbsoluteTime gRevealDeadline = 0;
static NSInteger gRevealLs = 0;
static NSInteger gRevealAll = 0;
static NSInteger gRevealUsed = 0;
static NSInteger gRevealRate = 0;
static NSInteger gRevealPlayId = 0;
static NSInteger gRevealBlocked = 0;   // 被拦掉的 play/see_time 次数（免惩罚）
static NSUInteger gRevealTick = 0;
static BOOL gRevealTicking = NO;
static NSString *gRevealSrc = @"-";

static void YCYRevealLayoutLabel(void) {
    if (!revealLabel || !floatButton) return;
    CGRect b = floatButton.frame;
    CGFloat w = 160, h = 30;
    CGFloat x = b.origin.x + (b.size.width - w) / 2.0;
    CGFloat maxX = floatButton.superview.bounds.size.width - w - 8;
    if (x > maxX) x = maxX;
    if (x < 8) x = 8;
    revealLabel.frame = CGRectMake(x, CGRectGetMaxY(b) + 6, w, h);
}

static NSString *YCYFormatClock(NSInteger sec) {
    if (sec < 0) sec = 0;
    NSInteger h = sec / 3600;
    NSInteger m = (sec % 3600) / 60;
    NSInteger s = sec % 60;
    if (h > 0) return [NSString stringWithFormat:@"%02ld:%02ld:%02ld", (long)h, (long)m, (long)s];
    return [NSString stringWithFormat:@"%02ld:%02ld", (long)m, (long)s];
}

// 在所有已知 JSContext 上跑一段脚本，取回 JSON 字典（多为 empty 时返回 nil）。
static NSDictionary *YCYEvalJSJSON(NSString *script, NSString *tag) {
    NSArray *ctxs;
    @synchronized (jsContexts) {
        ctxs = [[jsContexts allObjects] copy];
    }
    if (ctxs.count == 0) {
        YCYLog(@"无 JSContext，跳过 %@", tag);
        return nil;
    }
    NSDictionary *best = nil;
    BOOL old = YCYIsInJSProbe();
    YCYSetInJSProbe(YES);
    for (JSContext *ctx in ctxs) {
        @try {
            JSValue *v = [ctx evaluateScript:script];
            NSString *s = v.isString ? v.toString : nil;
            if (s.length == 0) continue;
            NSData *d = [s dataUsingEncoding:NSUTF8StringEncoding];
            id obj = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
            if (![obj isKindOfClass:[NSDictionary class]]) {
                YCYLog(@"%@ 非 JSON: %.160@", tag, s);
                continue;
            }
            NSDictionary *dict = (NSDictionary *)obj;
            id cv = dict[@"counts"];
            NSInteger c = [cv isKindOfClass:[NSNumber class]] ? [cv integerValue] : 0;
            if (!best || c > [best[@"counts"] integerValue]) best = dict;
        } @catch (NSException *ex) {
            YCYLog(@"%@ 异常: %@", tag, ex.reason);
        }
    }
    YCYSetInJSProbe(old);
    return best;
}

static void YCYEvalJSJSONAsync(NSString *script, NSString *tag, void (^completion)(NSDictionary *dict)) {
    dispatch_queue_t q = gJSWorkQueue ?: dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_async(q, ^{
        NSDictionary *dict = YCYEvalJSJSON(script, tag);
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(dict);
            });
        }
    });
}

static NSInteger YCYJSONInt(NSDictionary *dict, NSString *key) {
    id v = dict[key];
    if ([v isKindOfClass:[NSNumber class]] || [v isKindOfClass:[NSString class]]) {
        return [v integerValue];
    }
    return 0;
}

static void YCYRevealApply(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]]) return;
    NSInteger counts = YCYJSONInt(dict, @"counts");
    gRevealLs   = YCYJSONInt(dict, @"ls");
    gRevealAll  = YCYJSONInt(dict, @"all");
    gRevealUsed = YCYJSONInt(dict, @"used");
    gRevealRate = YCYJSONInt(dict, @"rate");
    gRevealPlayId = YCYJSONInt(dict, @"id");
    gRevealBlocked = YCYJSONInt(dict, @"blocked");
    gRevealSrc = [dict[@"src"] isKindOfClass:[NSString class]] ? dict[@"src"] : @"-";
    if (counts > 0) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        NSInteger left = (NSInteger)llround(gRevealDeadline - now);
        // 偏差超过 2 秒才重设，避免每秒抖动
        if (gRevealDeadline <= 0 || labs((long)(left - counts)) > 2) {
            gRevealDeadline = now + counts;
        }
    }
}

static void YCYRevealUpdateLabel(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!revealLabel) return;
        if (!gRevealOn) { revealLabel.hidden = YES; return; }
        revealLabel.hidden = NO;
        YCYRevealLayoutLabel();
        NSInteger left = 0;
        if (gRevealDeadline > 0) {
            left = (NSInteger)llround(gRevealDeadline - CFAbsoluteTimeGetCurrent());
            if (left < 0) left = 0;
        }
        if (left > 0) {
            revealLabel.text = [NSString stringWithFormat:@"剩余 %@", YCYFormatClock(left)];
            revealLabel.textColor = [UIColor whiteColor];
        } else if (gRevealLs > 0) {
            revealLabel.text = [NSString stringWithFormat:@"锁 %@", YCYFormatClock(gRevealLs)];
            revealLabel.textColor = [UIColor systemYellowColor];
        } else {
            revealLabel.text = @"剩余 --:--";
            revealLabel.textColor = [UIColor lightGrayColor];
        }
    });
}

static void YCYRevealTickSchedule(void);

static void YCYRevealTick(void) {
    if (!gRevealOn) { gRevealTicking = NO; return; }
    gRevealTick++;
    // 先用本地 deadline 刷新每秒倒计时，绝不在主线程同步等待 JSContext 锁
    YCYRevealUpdateLabel();
    if (!gRevealSyncInFlight) {
        gRevealSyncInFlight = YES;
        BOOL fullSync = (gRevealTick % 5 == 1);
        NSString *script = fullSync ? kYCYJSRevealSync : kYCYJSRevealRead;
        NSString *tag = fullSync ? @"JS time-sync" : @"JS time-read";
        YCYEvalJSJSONAsync(script, tag, ^(NSDictionary *dict) {
            gRevealSyncInFlight = NO;
            if (!gRevealOn) return;
            if (dict) YCYRevealApply(dict);
            YCYRevealUpdateLabel();
        });
    }
    YCYRevealTickSchedule();
}

static void YCYRevealTickSchedule(void) {
    if (!gRevealOn) { gRevealTicking = NO; return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ YCYRevealTick(); });
}

static void YCYRevealSetOn(BOOL on) {
    gRevealOn = on;
    if (!on) {
        gRevealDeadline = 0;
        YCYRevealUpdateLabel();
        YCYShowToast(@"已关闭隐藏时间显示");
        return;
    }
    gRevealTick = 0;
    YCYRevealUpdateLabel();
    if (!gRevealTicking) {
        gRevealTicking = YES;
        YCYRevealTickSchedule();
    }
    if (!gRevealSyncInFlight) {
        gRevealSyncInFlight = YES;
        YCYEvalJSJSONAsync(kYCYJSRevealSync, @"JS time-sync", ^(NSDictionary *dict) {
            gRevealSyncInFlight = NO;
            if (!gRevealOn) return;
            if (dict) YCYRevealApply(dict);
            YCYRevealUpdateLabel();
            if (gRevealDeadline > 0) {
                YCYShowToast([NSString stringWithFormat:@"已显示隐藏时间：%@", YCYFormatClock((NSInteger)llround(gRevealDeadline - CFAbsoluteTimeGetCurrent()))]);
            } else {
                YCYShowToast(@"没读到 counts\n请先进游戏页再开");
            }
        });
    }
}

static void YCYRevealSyncOnce(void) {
    YCYShowToast(@"正在同步隐藏时间…");
    YCYEvalJSJSONAsync(kYCYJSRevealSync, @"JS time-sync", ^(NSDictionary *dict) {
        if (!dict) {
            YCYShowToast(@"没有 JSContext：请先打开 App 的游戏页");
            return;
        }
        YCYRevealApply(dict);
        YCYRevealUpdateLabel();
        NSInteger left = 0;
        if (gRevealDeadline > 0) left = (NSInteger)llround(gRevealDeadline - CFAbsoluteTimeGetCurrent());
        YCYLog(@"time-sync id=%ld counts=%ld ls=%ld all=%ld used=%ld rate=%ld src=%@ n=%@ blocked=%ld",
               (long)gRevealPlayId, (long)left, (long)gRevealLs, (long)gRevealAll,
               (long)gRevealUsed, (long)gRevealRate, gRevealSrc, dict[@"n"],
               (long)gRevealBlocked);
        UIAlertController *a =
            [UIAlertController alertControllerWithTitle:@"隐藏时间（诊断）"
                                                message:[NSString stringWithFormat:
                    @"记录 id：%ld\n剩余：%@\n救赎之锁：%@\n总时长：%@\n已用：%@\n进度：%ld%%\n取值来源：%@\n扫描记录数：%@\n拦截 see_time：%ld 次（免惩罚）",
                    (long)gRevealPlayId,
                    YCYFormatClock(left),
                    YCYFormatClock(gRevealLs),
                    YCYFormatClock(gRevealAll),
                    YCYFormatClock(gRevealUsed),
                    (long)gRevealRate,
                    gRevealSrc,
                    (dict[@"n"] ?: @"?"),
                    (long)gRevealBlocked]
                                         preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
        YCYSafePresentVC(a, 0);
    });
}

static __attribute__((unused)) BOOL YCYTryJSConnect(void) {
    NSString *uuid = lastLockUUID.UUIDString ?: @"";
    if (uuid.length == 0) {
        YCYLog(@"JS connect 没有 lastLockUUID");
        return NO;
    }
    NSString *script = [NSString stringWithFormat:
        @"(function(){try{"
        "var id='%@';"
        "if(typeof uni!=='undefined'&&typeof uni.createBLEConnection==='function'){"
        "uni.createBLEConnection({deviceId:id,timeout:15000});"
        "return 'uni.createBLEConnection';}"
        "if(typeof plus!=='undefined'&&plus.bluetooth&&typeof plus.bluetooth.createBLEConnection==='function'){"
        "plus.bluetooth.createBLEConnection({deviceId:id});"
        "return 'plus.bluetooth.createBLEConnection';}"
        "var u=(typeof uni!=='undefined')?Object.keys(uni).filter(function(k){return /ble|lock|open/i.test(k);}).slice(0,20).join(','):'no-uni';"
        "var p=(typeof plus!=='undefined'&&plus.bluetooth)?Object.keys(plus.bluetooth).slice(0,20).join(','):'no-plus.bt';"
        "return 'miss uniKeys='+u+' plusBt='+p;"
        "}catch(e){return 'err:'+String(e);}})()", uuid];
    return YCYEvalJSAll(script, @"JS connect", @"uni.create");
}

static __attribute__((unused)) id YCYFindLibBT(void) {
    id mgr = YCYFindDCBLE();
    if (mgr && [mgr respondsToSelector:@selector(dcDelegate)]) {
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id del = [mgr performSelector:@selector(dcDelegate)];
        #pragma clang diagnostic pop
        if (del) return del;
    }
    return nil;
}

static __attribute__((unused)) id YCYMakePGCommand(NSDictionary *opts) {
    Class C = NSClassFromString(@"PGMethod");
    if (!C) return @[opts ?: @{}];
    id cmd = [[C alloc] init];
    @try { [cmd setValue:@[opts ?: @{}] forKey:@"arguments"]; } @catch (__unused NSException *e) {}
    @try { [cmd setValue:@"YCYUnlock" forKey:@"callBackID"]; } @catch (__unused NSException *e) {}
    @try { [cmd setValue:@"Bluetooth" forKey:@"featureName"]; } @catch (__unused NSException *e) {}
    return cmd;
}

static void YCYLogLibBTDeviceKeys(id plugin) {
    Class cls = [plugin class];
    unsigned int n = 0;
    objc_property_t *props = class_copyPropertyList(cls, &n);
    NSMutableArray *hits = [NSMutableArray array];
    for (unsigned int i = 0; i < n; i++) {
        const char *nm = property_getName(props[i]);
        if (!nm) continue;
        NSString *name = [NSString stringWithUTF8String:nm];
        NSString *lower = name.lowercaseString;
        if ([lower containsString:@"device"] ||
            [lower containsString:@"array"] ||
            [lower containsString:@"ble"]) {
            [hits addObject:name];
        }
    }
    if (props) free(props);
    YCYLog(@"libBlueTooth 相关 property: %@",
           hits.count ? [hits componentsJoinedByString:@", "] : @"(无)");
}

static BOOL YCYSeedPluginMap(id plugin, NSString *key, NSString *deviceId, CBPeripheral *peripheral) {
    @try {
        id existing = [plugin valueForKey:key];
        if (existing && ![existing isKindOfClass:[NSMutableDictionary class]]) {
            YCYLog(@"%@ 类型不可写 class=%@", key, NSStringFromClass([existing class]));
            return NO;
        }
        NSMutableDictionary *devices = existing ?: [NSMutableDictionary dictionary];
        devices[deviceId] = peripheral;
        [plugin setValue:devices forKey:key];
        id check = [plugin valueForKey:key];
        id stored = [check isKindOfClass:[NSDictionary class]] ? ((NSDictionary *)check)[deviceId] : nil;
        if (stored != peripheral) {
            YCYLog(@"注入 %@ 后回读不一致 stored=%@", key, stored);
            return NO;
        }
        YCYLog(@"已注入 %@ key=%@ count=%lu",
               key, deviceId, (unsigned long)[(NSDictionary *)check count]);
        return YES;
    } @catch (NSException *ex) {
        YCYLog(@"注入 %@ 失败: %@", key, ex.reason);
        return NO;
    }
}

static BOOL YCYSeedDeviceMaps(CBPeripheral *peripheral) {
    id plugin = gLibBT;
    if (!plugin) plugin = YCYFindLibBT();
    if (plugin) gLibBT = plugin;
    if (!plugin || !peripheral) {
        YCYLog(@"deviceDict 未就绪：没有 libBlueTooth 或外设");
        gDidSeedDevice = NO;
        return NO;
    }
    NSString *deviceId = peripheral.identifier.UUIDString ?: @"";
    if (deviceId.length == 0) {
        YCYLog(@"deviceDict 未就绪：deviceId 为空");
        gDidSeedDevice = NO;
        return NO;
    }
    BOOL connectOk = YCYSeedPluginMap(plugin, @"connectDeviceArray", deviceId, peripheral);
    /* 运行时确认：libBlueTooth 没有 deviceArray，createBLEConnection 查 deviceDict。 */
    BOOL deviceOk = YCYSeedPluginMap(plugin, @"deviceDict", deviceId, peripheral);
    if (!deviceOk) YCYLogLibBTDeviceKeys(plugin);
    gDidSeedDevice = deviceOk;
    YCYLog(@"seed 结果 connect=%d da=%d seeded=%d", connectOk, deviceOk, gDidSeedDevice);
    return gDidSeedDevice;
}

static BOOL YCYOpenBluetoothAdapter(void) {
    if (gJSAdapterOpened) return YES;
    BOOL ok = YCYEvalJSAll(
        @"(function(){try{"
        "if(typeof uni!=='undefined'&&typeof uni.openBluetoothAdapter==='function'){"
        "uni.openBluetoothAdapter({});return 'uni.openBluetoothAdapter';}"
        "if(typeof plus!=='undefined'&&plus.bluetooth&&typeof plus.bluetooth.openBluetoothAdapter==='function'){"
        "plus.bluetooth.openBluetoothAdapter({});return 'plus.openBluetoothAdapter';}"
        "return 'adapter:miss';"
        "}catch(e){return 'err:'+String(e);}})()",
        @"JS adapter", @"uni.open");
    if (ok) gJSAdapterOpened = YES;
    return ok;
}

static BOOL YCYEnsureColdStartStack(void) {
    YCYOpenBluetoothAdapter();
    CBPeripheral *p = lastAppPeripheral;
    if (!p) p = YCYRetrieveLockPeripheral();
    return YCYSeedDeviceMaps(p);
}

static __attribute__((unused)) BOOL YCYInvokeLibBT(NSString *selName, NSDictionary *opts) {
    id plugin = YCYFindLibBT();
    if (!plugin) {
        YCYLog(@"没有 libBlueTooth，跳过 %@", selName);
        return NO;
    }
    SEL sel = NSSelectorFromString(selName);
    if (![plugin respondsToSelector:sel]) {
        YCYLog(@"libBlueTooth 无 %@", selName);
        return NO;
    }
    id arg = YCYMakePGCommand(opts);
    YCYLog(@"invoke [libBlueTooth %@] %@", selName, opts[@"deviceId"] ?: @"");
    @try {
        NSMethodSignature *sig = [plugin methodSignatureForSelector:sel];
        if (!sig || sig.numberOfArguments < 3) return NO;
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        inv.target = plugin;
        inv.selector = sel;
        [inv setArgument:&arg atIndex:2];
        [inv retainArguments];
        [inv invoke];
        return YES;
    } @catch (NSException *ex) {
        YCYLog(@"libBlueTooth %@ 异常: %@", selName, ex.reason);
        return NO;
    }
}

static BOOL YCYTryJSHandshake(void) {
    NSString *uuid = lastLockUUID.UUIDString ?: @"";
    NSString *script = [NSString stringWithFormat:
        @"(function(g){try{"
        "var id='%@';"
        "var svc='00009000-0000-1000-8000-57616C6B697A';"
        "var ntf='00009002-0000-1000-8000-57616C6B697A';"
        "if(typeof plus!=='undefined'&&plus.bluetooth&&plus.bluetooth.notifyBLECharacteristicValueChange){"
        "plus.bluetooth.notifyBLECharacteristicValueChange({deviceId:id,serviceId:svc,characteristicId:ntf,state:true});"
        "}"
        "if(typeof uni!=='undefined'&&uni.notifyBLECharacteristicValueChange){"
        "uni.notifyBLECharacteristicValueChange({deviceId:id,serviceId:svc,characteristicId:ntf,state:true});"
        "}"
        "function ypid(vm){try{if(!vm)return null;"
        "if(vm.r&&vm.r.id!=null)return vm.r.id;"
        "if(vm.play_id!=null)return vm.play_id;"
        "if(vm.playId!=null)return vm.playId;"
        "if(vm.pid!=null)return vm.pid;"
        "if(vm.$data){if(vm.$data.r&&vm.$data.r.id!=null)return vm.$data.r.id;"
        "if(vm.$data.play_id!=null)return vm.$data.play_id;"
        "if(vm.$data.playId!=null)return vm.$data.playId;}"
        "}catch(e){}return null;}"
        "function call(fn,host,how,pid){"
        "if(typeof fn!=='function')return '';"
        "try{"
        "if(pid!=null){fn.call(host,'open',{play_id:pid});return how+':pid='+pid;}"
        "fn.call(host,'open');return how+':no-pid';"
        "}catch(e){return how+':threw:'+String(e);}"
        "}"
        "var pages=[];"
        "try{if(typeof getCurrentPages==='function')pages=getCurrentPages()||[];}catch(e){}"
        "var hit='';var p=null;"
        "for(var i=pages.length-1;i>=0;i--){"
        "var vm=pages[i]&&(pages[i].$vm||pages[i]);"
        "if(p==null)p=ypid(vm);"
        "if(!hit){"
        // _init_ble 开头有防重入守卫 is_lock_ble_connecting，上一次失败会卡住不返回，
        // 这里先清掉守卫再调，否则后续重试全被挡掉。
        "try{if(vm&&vm.is_lock_ble_connecting)vm.is_lock_ble_connecting=false;"
        "if(vm&&vm.bt_retry_count_play!=null)vm.bt_retry_count_play=0;}catch(e){}"
        "hit=call(vm&&vm._init_ble,vm,'page',p);"
        "}"
        "}"
        "if(!hit)hit=call(g.__ycy__init_ble,g,'trap',p);"
        "if(!hit)hit=call(g._init_ble,g,'global',p);"
        "if(hit)return 'handshake:'+hit+':pages='+pages.length;"
        "return 'handshake:notify-only:pages='+pages.length+' pid='+(p==null?'':''+p);"
        "}catch(e){return 'err:'+String(e);}})(this)", uuid];
    return YCYEvalJSAll(script, @"JS handshake", @"handshake:");
}

static __attribute__((unused)) BOOL YCYReplayHello(CBPeripheral *p) {
    if (!gHelloPayload.length || !p) {
        YCYLog(@"无握手首包，跳过重放 hello");
        return NO;
    }
    if (YCYIsFrozenPayload(gHelloPayload)) {
        YCYLog(@"hello 与冻结开锁包相同，禁止重放 HEX=%@",
               YCYHexString(gHelloPayload));
        gHelloPayload = nil;
        gHelloCharUUID = nil;
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        [ud removeObjectForKey:kYCYHelloKey];
        [ud removeObjectForKey:kYCYHelloCharKey];
        return NO;
    }
    CBCharacteristic *c = YCYFindCharacteristic(p, kYCYSvc9000,
        gHelloCharUUID.length ? gHelloCharUUID : kYCYChar9001);
    if (!c) {
        NSArray *cs = YCYWriteCharacteristics(p);
        c = cs.firstObject;
    }
    if (!c) {
        YCYLog(@"握手首包无法写：特征还没发现");
        return NO;
    }
    YCYLog(@"重放握手首包 char=%@ HEX=%@", c.UUID.UUIDString, YCYHexString(gHelloPayload));
    gIgnoreHookWrite = YES;
    [p writeValue:gHelloPayload forCharacteristic:c type:CBCharacteristicWriteWithoutResponse];
    gIgnoreHookWrite = NO;
    return YES;
}

static void YCYStartPostConnectHandshake(CBPeripheral *p) {
    if (gDidPostConnect) return;
    if (!YCYHasRequiredBLELayout(p)) {
        YCYLog(@"握手延后：服务/特征尚未完整 layout=%@", p.services);
        return;
    }
    if (!gDidSeedDevice && !YCYSeedDeviceMaps(p)) {
        YCYLog(@"deviceDict 未就绪，跳过 _init_ble 和 hello");
        return;
    }
    gDidPostConnect = YES;
    YCYLog(@"连上后开始握手 notify=%d hello=%lu chars=%lu da=%d seeded=%d",
           gSessionNotifySeen, (unsigned long)gHelloPayload.length,
           (unsigned long)gDiscoveredCharacteristicCount,
           gDidSeedDevice, gDidSeedDevice);
    YCYEnableNotifies(p);
    // v1.8.2：已连接就再调一次 _init_ble("open")（is_con=true 会直接 _ble_do("open") 开锁）。
    YCYTryJSHandshake();
}

#pragma mark - 自建 BLE 连接（仅发现/保活，禁止写旧密文）

@interface YCYBleEngine : NSObject <CBCentralManagerDelegate, CBPeripheralDelegate>
@property (nonatomic, strong) CBCentralManager *central;
@property (nonatomic, strong) CBPeripheral *target;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, assign) BOOL done;
@property (nonatomic, assign) NSInteger pendingDiscover;
@property (nonatomic, assign) NSUInteger generation;
@end

static YCYBleEngine *gEngine;

@implementation YCYBleEngine

+ (instancetype)shared {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gEngine = [YCYBleEngine new]; });
    return gEngine;
}

- (void)failWith:(NSString *)msg {
    YCYLog(@"独立连接流程失败: %@", msg);
    self.busy = NO;
    self.done = YES;
    YCYFinishUnlockFlight();
    [self.central stopScan];
    YCYShowToast(msg);
}

- (BOOL)hasWriteChars:(CBPeripheral *)p {
    return YCYWriteCharacteristics(p).count > 0;
}

- (void)discoverOn:(CBPeripheral *)peripheral {
    self.target = peripheral;
    peripheral.delegate = self;
    YCYLog(@"独立引擎发现服务 %@", YCYPeripheralName(peripheral));
    NSArray *svcs = @[
        [CBUUID UUIDWithString:kYCYSvc9000],
        [CBUUID UUIDWithString:kYCYSvcAE00]
    ];
    [peripheral discoverServices:svcs];
}

- (void)connectPeripheral:(CBPeripheral *)peripheral {
    if (!peripheral) return;
    YCYLog(@"独立引擎连接 %@ %@", YCYPeripheralName(peripheral), peripheral.identifier.UUIDString);
    self.target = peripheral;
    [self.central stopScan];
    [self.central connectPeripheral:peripheral options:nil];
}

- (void)centralManagerDidUpdateState:(CBCentralManager *)central {
    if (central.state != CBManagerStatePoweredOn && self.busy) {
        [self failWith:@"系统蓝牙未打开"];
    }
}

- (void)centralManager:(CBCentralManager *)central didConnectPeripheral:(CBPeripheral *)peripheral {
    (void)central;
    YCYLog(@"独立引擎已连接（不会写旧密文） %@", YCYPeripheralName(peripheral));
    [self discoverOn:peripheral];
}

- (void)centralManager:(CBCentralManager *)central
didFailToConnectPeripheral:(CBPeripheral *)peripheral
                 error:(NSError *)error {
    (void)central;
    (void)peripheral;
    [self failWith:[NSString stringWithFormat:@"连接失败: %@", error.localizedDescription ?: @"未知错误"]];
}

- (void)centralManager:(CBCentralManager *)central
didDisconnectPeripheral:(CBPeripheral *)peripheral
                 error:(NSError *)error {
    (void)central;
    YCYLog(@"engine 断开 %@ err=%@", YCYPeripheralName(peripheral), error);
    gNeedsRediscover = YES;
}

- (void)peripheral:(CBPeripheral *)peripheral didDiscoverServices:(NSError *)error {
    if (error) YCYLog(@"发现服务失败 %@", error);
    gDidDiscoverServices = (error == nil && peripheral.services.count > 0);
    self.pendingDiscover = 0;
    if (peripheral.services.count == 0) {
        [self failWith:@"已连接但没有发现服务"];
        return;
    }
    for (CBService *s in peripheral.services) {
        self.pendingDiscover++;
        [peripheral discoverCharacteristics:nil forService:s];
    }
}

- (void)peripheral:(CBPeripheral *)peripheral
didDiscoverCharacteristicsForService:(CBService *)service
             error:(NSError *)error {
    if (error) YCYLog(@"发现特征失败 service=%@ error=%@", service.UUID.UUIDString, error);
    if (!error) {
        gDiscoveredCharacteristicCount += service.characteristics.count;
        gSawDiscoverChars = YES;
    }
    self.pendingDiscover--;
    if (self.pendingDiscover <= 0 && !self.done) {
        if ([self hasWriteChars:peripheral]) {
            YCYEnableNotifies(peripheral);
            self.done = YES;
            self.busy = NO;
            YCYLog(@"独立引擎只开通知，不写旧密文。请走 App 握手后的原生/JS 开锁");
            YCYShowToast(@"独立连接已建立\n不会重放旧密文\n请再短按一次走原生开锁");
            YCYFinishUnlockFlight();
        } else {
            [self failWith:@"已连接但没有可写特征"];
        }
    }
}

- (void)peripheral:(CBPeripheral *)peripheral
didUpdateValueForCharacteristic:(CBCharacteristic *)characteristic
             error:(NSError *)error {
    (void)error;
    YCYLog(@"通知 name=%@ char=%@ HEX=%@",
           YCYPeripheralName(peripheral),
           characteristic.UUID.UUIDString,
           YCYHexString(characteristic.value));
}

@end

#pragma mark - 开锁入口

static BOOL YCYSameSession(BOOL appConnected) {
    if (!appConnected) return NO;
    if (gNeedsRediscover) return NO;
    if (gFrozenSessionGen == 0) return NO;
    return gFrozenSessionGen == gSessionGen;
}

static void YCYDoReplay(NSArray *burst, CBPeripheral *ready) {
    NSInteger n = YCYReplayBurstOnPeripheral(burst, ready);
    if (n <= 0) {
        YCYShowToast(@"没有唯一开锁包\n请先「开始捕获」再让控方开锁一次");
    } else {
        YCYShowToast([NSString stringWithFormat:@"正在重放 %ld 条唯一指令（同会话）", (long)n]);
    }
}

static void YCYPollUnlockAfterReconnect(int attempts, BOOL tryJS) {
    CBPeripheral *ready = YCYReadyLock();
    BOOL isReady = (ready.state == CBPeripheralStateConnected);
    NSUInteger svcCount = ready.services.count;
    BOOL charsReady = YCYHasRequiredBLELayout(ready);
    BOOL handshakeOk = gRetokenSentThisFlight
        ? gFlightNotifySeen
        : (gSessionNotifySeen && gSessionHandshakeWrite);

    YCYLog(@"重连轮询 #%d ready=%@ state=%ld chars=%d svcs=%lu discovered=%lu sawChars=%d didSvcs=%d notify=%d hsWrite=%d hello=%lu da=%d seeded=%d lastApp=%@",
           attempts,
           YCYPeripheralName(ready),
           ready ? (long)ready.state : -1,
           charsReady,
           (unsigned long)svcCount,
           (unsigned long)gDiscoveredCharacteristicCount,
           gSawDiscoverChars,
           gDidDiscoverServices,
           gSessionNotifySeen,
           gSessionHandshakeWrite,
           (unsigned long)gHelloPayload.length,
           gDidSeedDevice, gDidSeedDevice,
           YCYPeripheralName(lastAppPeripheral));

    // 冷启动：蓝牙可能还没 PoweredOn（state=0），首次连接必然失败。
    // 蓝牙没就绪时不做任何驱动（v1.8.7 走直连，不再调 _init_ble 打服务端）。
    if (!isReady) {
        CBCentralManager *cm = YCYAnyCentral();
        if (cm && cm.state == CBManagerStatePoweredOn && attempts == 1 && gBtRestored) {
            YCYLog(@"蓝牙已就绪，重试直连 attempts=%d state=%ld", attempts, (long)cm.state);
            YCYTryJSDirectConnect();
        }
    }

    if (isReady && charsReady) {
        if (!gDidSeedDevice) YCYSeedDeviceMaps(ready);
        // 连上后调 App 自己的 _start_notofy()：开通知 → is_con=true → 1s 后 _ble_do("token")
        if (gBtRestored && !gDidPostConnect) {
            gDidPostConnect = YES;
            YCYLog(@"已连接，调用 _start_notofy（走 App 自己的通知+token 流程）");
            YCYTryJSDirectNotify();
        }
        if (handshakeOk && !gDidJSOpenThisFlight) {
            gDidJSOpenThisFlight = YES;
            gUnlockedOK = YES;
            YCYLog(@"已观察到 token 交换完成，App 应已自动开锁");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ YCYFinishUnlockFlight(); });
            return;
        }
        // 已连接状态下若 _ble_do("token") 2 秒内未收到锁的 NOTIFY（例如锁已持有有效 token），兜底直调 _ble_do("open")
        if (gRetokenSentThisFlight && !gFlightNotifySeen && !gFallbackOpenTried && attempts >= 2) {
            gFallbackOpenTried = YES;
            YCYLog(@"retoken 未收到新 NOTIFY，兜底直接调用 _ble_do(open)");
            if (YCYTryJSOpen()) {
                gDidJSOpenThisFlight = YES;
                gUnlockedOK = YES;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{ YCYFinishUnlockFlight(); });
                return;
            }
        }
    }

    if (!gUnlockInFlight) return;

    if (attempts < 20) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            YCYPollUnlockAfterReconnect(attempts + 1, tryJS);
        });
        return;
    }

    YCYLog(@"重连超时 notify=%d hsWrite=%d，拒绝用旧密文", gSessionNotifySeen, gSessionHandshakeWrite);
    YCYShowToast(@"已连上但没等到新握手\n请复制日志");
    YCYFinishUnlockFlight();
}

static void YCYTryUnlockWithBurst(NSArray *burst, BOOL tryJS) {
    YCYInitState();
    if (gUnlockInFlight) {
        YCYShowToast(@"正在开锁，请稍候");
        return;
    }

    CBPeripheral *ready = YCYReadyLock();
    BOOL appConnected = ready && ready.state == CBPeripheralStateConnected;
    BOOL sameSession = YCYSameSession(appConnected);

    YCYLog(@"尝试开锁 connected=%d sameSession=%d frozen=%d js=%d native=%@ session=%lu/%lu hb=%d armed=%d lastApp=%@ state=%ld",
           appConnected,
           sameSession,
           gCanonicalFrozen,
           tryJS,
           gDCBLE ? NSStringFromClass([gDCBLE class]) : @"nil",
           (unsigned long)gFrozenSessionGen,
           (unsigned long)gSessionGen,
           gHeartbeatSeen,
           gCaptureArmed,
           YCYPeripheralName(lastAppPeripheral),
           ready ? (long)ready.state : -1);

    gUnlockInFlight = YES;
    gDidJSOpenThisFlight = NO;
    gDidPostConnect = NO;
    gFlightNotifySeen = NO;
    gRetokenSentThisFlight = NO;
    gFallbackOpenTried = NO;
    YCYSetButtonBusy(YES);

    // 桥接：回填上次抓到的密钥（若有），并把当前 vuex_bt 抓下来持久化。
    YCYTryJSBridge();

    // 看门狗：20s 内没结束就强制复位，避免「开锁中」卡死（软挂时有效）。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (gUnlockInFlight) {
            YCYLog(@"看门狗：开锁流程 20s 未结束，强制复位");
            YCYFinishUnlockFlight();
        }
    });

    // v1.9.0：已连接的重复开锁——统一走「do_scene + 令牌请求」单次路径，
    // 让 App 的 _do_notify 在锁回通知时发唯一一次 _ble_do("open")。
    // 不再调 _init_ble：它在 is_con=true 时会自己先发一次 _ble_do("open")，
    // 加上 notify 那次共两次，YS04 就会「开→合」翻转。
    // 这样连点多次都是各自完整开一次，不需要退出 App 重进。
    if (appConnected && tryJS) {
        YCYLog(@"已连接：单次开锁路径（do_scene + _ble_do(token)）");
        // 已连接时不再重复调 openBluetoothAdapter，避免重置底层 BLE 回调，仅补充 deviceDict 映射
        YCYSeedDeviceMaps(ready);
        gDidPostConnect = YES;
        gRetokenSentThisFlight = YCYTryJSRetoken();
        YCYShowToast(@"正在开锁…");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            YCYPollUnlockAfterReconnect(1, tryJS);
        });
        return;
    }

    if (appConnected && sameSession) {
        if (!gCanonicalFrozen) YCYFreezeCanonicalFromSession();
        NSArray *effective = burst;
        if (effective.count == 0) {
            effective = YCYUniqueUnlockPackets(YCYCanonicalCopy());
        } else {
            NSArray *filtered = YCYUniqueUnlockPackets(effective);
            if (filtered.count) effective = filtered;
        }
        if (effective.count == 0) {
            YCYFinishUnlockFlight();
            YCYShowToast(@"同会话没有可重放的包\n长按 → 开始捕获");
            return;
        }
        YCYDoReplay(effective, ready);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            YCYFinishUnlockFlight();
        });
        return;
    }

    if (appConnected && !sameSession) {
        if (gUnlockedOK) {
            // v1.8.9：YS04 的开锁指令是翻转式的——已经开锁后再发一次会「开→合」。
            // 本轮已成功开锁就拒绝重复下发。
            YCYLog(@"本轮已开锁成功，拒绝重复下发（避免开→合翻转）");
            YCYShowToast(@"这一轮已经开过锁了\n要再开请先断开（关掉 App 蓝牙页）再点");
            YCYFinishUnlockFlight();
            return;
        }
        YCYLog(@"已连接但是新会话，先注入 deviceDict 再握手");
        YCYEnsureColdStartStack();
        YCYStartPostConnectHandshake(ready);
        YCYShowToast(@"已连上，正在握手…");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            YCYPollUnlockAfterReconnect(1, tryJS);
        });
        return;
    }

    if (!appConnected) {
        // v1.8.7：先回填上次抓到的密钥（bridge 里若返回 dev+ 说明回填成功），
        // 再跳过服务端直连：注册 notify + do_scene + createBLEConnection。
        YCYLog(@"未连接：回填密钥后直连（跳过服务端）restored=%d", gBtRestored);
        YCYEnsureColdStartStack();
        YCYTryJSBridge();
        if (gBtRestored) {
            YCYTryJSDirectConnect();
            YCYShowToast(@"已回填密钥，正在直连 YS04…");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                YCYPollUnlockAfterReconnect(1, tryJS);
            });
            return;
        }
        YCYShowToast(@"还没有缓存密钥\n请先让控方同意正常开锁一次再点红钮");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            YCYFinishUnlockFlight();
        });
        return;
    }
}

static void YCYTryUnlock(void) {
    YCYTryUnlockWithBurst(nil, YES);
}

#pragma mark - 日志 / 记录 UI

@interface YCYLogViewController : UIViewController
@property (nonatomic, copy) NSString *logText;
@end

@implementation YCYLogViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.title = @"YCY BLE 日志";
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"关闭"
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(onClose)];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"复制"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(onCopy)];
    UITextView *tv = [[UITextView alloc] initWithFrame:self.view.bounds];
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tv.editable = NO;
    tv.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    tv.text = self.logText ?: @"暂无 BLE 日志";
    [self.view addSubview:tv];
    if (tv.text.length > 0) {
        [tv scrollRangeToVisible:NSMakeRange(tv.text.length - 1, 1)];
    }
}
- (void)onClose {
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)onCopy {
    UIPasteboard.generalPasteboard.string = self.logText ?: @"";
    YCYShowToast(@"当前视图日志已复制");
}
@end

static void YCYShowLogs(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [bleLogLock lock];
        NSString *text = bleLogs.count
            ? [bleLogs componentsJoinedByString:@"\n"]
            : @"暂无 BLE 日志";
        [bleLogLock unlock];

        YCYLogViewController *vc = [YCYLogViewController new];
        vc.logText = text;
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        YCYSafePresentVC(nav, 0);
    });
}

static void YCYShowRecords(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSArray *all = YCYCanonicalCopy();
        NSArray *unique = YCYUniqueUnlockPackets(all);
        NSMutableString *text = [NSMutableString string];
        if (all.count == 0) {
            [text appendString:@"暂无已记录的开锁指令\n请：锁已连上并稳定 → 长按「开始捕获」→ 让控方开锁一次\n插件只保存心跳之后的唯一密文"];
        } else {
            [text appendFormat:@"状态：%@\n唯一包：%lu  原始：%lu\n会话：%lu / 当前 %lu\n\n",
             gCanonicalFrozen ? @"已冻结（只重放唯一包）" : (gCaptureArmed ? @"捕获中" : @"采集中"),
             (unsigned long)unique.count,
             (unsigned long)all.count,
             (unsigned long)gFrozenSessionGen,
             (unsigned long)gSessionGen];
            NSInteger i = 1;
            for (YCYRecordedWrite *item in unique.count ? unique : all) {
                if (i > 12) {
                    [text appendString:@"…（更多记录已省略）\n"];
                    break;
                }
                [text appendFormat:@"%ld. %@ %@\n%@\n\n",
                 (long)i++,
                 item.heartbeatLike ? @"[心跳]" : @"[唯一]",
                 item.peripheralName,
                 YCYHexString(item.value)];
            }
        }

        UIAlertController *alert =
            [UIAlertController alertControllerWithTitle:@"已记录的唯一开锁包"
                                                message:text
                                         preferredStyle:UIAlertControllerStyleAlert];

        NSInteger idx = 0;
        for (YCYRecordedWrite *item in unique) {
            if (idx >= 4) break;
            NSString *title = [NSString stringWithFormat:@"重放第 %ld 条 %@",
                               (long)(idx + 1), YCYShortHex(item.value)];
            YCYRecordedWrite *captured = item;
            [alert addAction:[UIAlertAction actionWithTitle:title
                                                      style:UIAlertActionStyleDestructive
                                                    handler:^(UIAlertAction *a) {
                (void)a;
                YCYTryUnlockWithBurst(@[captured], NO);
            }]];
            idx++;
        }
        [alert addAction:[UIAlertAction actionWithTitle:@"关闭"
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];
        YCYSafePresentVC(alert, 0);
    });
}

static void YCYCopyLogs(void) {
    dispatch_queue_t q = gLogFileQueue ?: dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    dispatch_async(q, ^{
        NSString *fileText = [NSString stringWithContentsOfFile:YCYLogFilePath() encoding:NSUTF8StringEncoding error:nil];
        NSString *out = fileText;
        if (!out.length) {
            [bleLogLock lock];
            out = [bleLogs componentsJoinedByString:@"\n"];
            [bleLogLock unlock];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            UIPasteboard.generalPasteboard.string = out ?: @"";
            YCYShowToast(@"日志已复制（含文件）");
        });
    });
}

static void YCYClearLogs(void) {
    [bleLogLock lock];
    [bleLogs removeAllObjects];
    [bleLogLock unlock];
    if (gLogFileQueue) {
        dispatch_async(gLogFileQueue, ^{
            @autoreleasepool {
                NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:YCYLogFilePath()];
                if (fh) {
                    [fh truncateFileAtOffset:0];
                    [fh closeFile];
                }
            }
        });
    }
    YCYLog(@"Logs cleared");
    YCYShowToast(@"日志已清空");
}

static void YCYClearRecords(void) {
    if (gFreezeBlock) {
        dispatch_block_cancel(gFreezeBlock);
        gFreezeBlock = nil;
    }
    [recordLock lock];
    [canonicalWrites removeAllObjects];
    [liveSession removeAllObjects];
    [payloadCounts removeAllObjects];
    gCanonicalFrozen = NO;
    gCaptureArmed = NO;
    gHeartbeatSeen = NO;
    gFrozenSessionGen = 0;
    [recordLock unlock];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud removeObjectForKey:kYCYRecordsKey];
    [ud removeObjectForKey:kYCYRecordsKeyV3];
    [ud removeObjectForKey:kYCYRecordsKeyV2];
    [ud setBool:NO forKey:@"YCYUnlock.frozen"];
    [ud synchronize];
    YCYLog(@"Records cleared — 请开始捕获后再官方开锁");
    YCYShowToast(@"已清空。下一步：长按 → 开始捕获");
}

#pragma mark - 悬浮窗

@interface YCYOverlayWindow : UIWindow
@end

@implementation YCYOverlayWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    // 仅允许悬浮窗内的可交互子控件（如 floatButton）接收触摸，其余区域全部透传给底层 App，绝不阻塞界面
    UIView *rootView = self.rootViewController.view;
    if (!rootView || self.hidden || self.alpha <= 0.01) return nil;
    for (UIView *sub in [rootView.subviews reverseObjectEnumerator]) {
        if (sub.hidden || !sub.userInteractionEnabled || sub.alpha <= 0.01) continue;
        CGPoint p = [sub convertPoint:point fromView:self];
        if ([sub pointInside:p withEvent:event]) {
            UIView *target = [sub hitTest:p withEvent:event];
            if (target) return target;
        }
    }
    return nil;
}
@end

static void YCYShowMenu(UIButton *sender) {
    NSArray *canon = YCYCanonicalCopy();
    NSArray *unique = YCYUniqueUnlockPackets(canon);
    NSString *msg = [NSString stringWithFormat:
        @"短按：开锁（原生优先，同会话才重放）\n长按：本菜单\nv%@  监控：%@\n唯一包：%lu  原始：%lu%@\n心跳：%@  捕获：%@\n已连接：%lu",
        kYCYVersion,
        monitorEnabled ? @"开" : @"关",
        (unsigned long)unique.count,
        (unsigned long)canon.count,
        gCanonicalFrozen ? @"（已冻结）" : @"",
        gHeartbeatSeen ? @"已见" : @"未见",
        gCaptureArmed ? @"进行中" : @"关",
        (unsigned long)YCYConnectedPeripherals().count];

    UIAlertController *menu =
        [UIAlertController alertControllerWithTitle:@"YCY Unlock"
                                            message:msg
                                     preferredStyle:UIAlertControllerStyleActionSheet];

    [menu addAction:[UIAlertAction actionWithTitle:gCaptureArmed ? @"停止捕获" : @"开始捕获（推荐）"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                if (gCaptureArmed) {
                                                    gCaptureArmed = NO;
                                                    YCYShowToast(@"已停止捕获");
                                                } else {
                                                    YCYArmCapture();
                                                }
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"仅调用 DCBLEManager 开锁"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYDumpDCBLENow(@"menu-native-open");
                                                if (YCYTryNativeOpen()) {
                                                    YCYShowToast(@"已调用 DCBLEManager");
                                                } else {
                                                    YCYShowToast(@"没匹配到方法，请复制日志");
                                                }
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"仅重放唯一 BLE 包（同会话）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYTryUnlockWithBurst(nil, NO);
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"仅触发 App 内部开锁"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                if (YCYTryJSOpen()) {
                                                    YCYShowToast(@"已调用 App 内部开锁接口");
                                                } else {
                                                    YCYShowToast(@"没找到 _ble_do，请看日志里的 JS probe / trap");
                                                }
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:(gRevealOn ? @"关闭「显示隐藏时间」" : @"显示隐藏时间（hide_time）")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYRevealSetOn(!gRevealOn);
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"隐藏时间：立即同步 / 诊断"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYRevealSyncOnce();
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:(gFalunOn
                                                    ? @"时间法轮：指定结果（已开启）"
                                                    : @"时间法轮：指定结果（关闭）")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYFalunSetOn(!gFalunOn);
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"时间法轮：现在选这一把"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYFalunPickNow();
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:(gKapOn
                                                    ? @"幸运卡牌：先看结果（已开启）"
                                                    : @"幸运卡牌：先看结果（关闭）")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYKapSetOn(!gKapOn);
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"幸运卡牌：看全部结果"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYKapShowNow();
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:(gDiceOn
                                                    ? @"趣味骰子：必赢（已开启）"
                                                    : @"趣味骰子：必赢（关闭）")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYDiceSetOn(!gDiceOn);
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:(gHisOn
                                                    ? @"历史记录：取消隐藏（已开启）"
                                                    : @"历史记录：取消隐藏（关闭）")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYHisSetOn(!gHisOn);
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"历史记录：直接打开"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYHisOpenNow();
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"查看已记录指令"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYShowRecords();
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"查看 BLE 日志"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYShowLogs();
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"复制 BLE 日志"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYCopyLogs();
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"清空日志"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYClearLogs();
                                            }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"重新捕获（清空已冻结包）"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
                                                (void)a;
                                                YCYClearRecords();
                                            }]];
    [menu addAction:[UIAlertAction
        actionWithTitle:monitorEnabled ? @"关闭监控" : @"开启监控"
                  style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *a) {
                    (void)a;
                    monitorEnabled = !monitorEnabled;
                    YCYLog(@"Monitor %@", monitorEnabled ? @"enabled" : @"disabled");
                    YCYShowToast(monitorEnabled ? @"监控已开启" : @"监控已关闭");
                }]];
    [menu addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];

    if (menu.popoverPresentationController) {
        UIView *hostView = YCYTopVC().view;
        if (hostView && sender && sender.window) {
            menu.popoverPresentationController.sourceView = hostView;
            menu.popoverPresentationController.sourceRect = [sender convertRect:sender.bounds toView:hostView];
        } else {
            menu.popoverPresentationController.sourceView = hostView;
            menu.popoverPresentationController.sourceRect = CGRectMake(hostView.bounds.size.width / 2.0, hostView.bounds.size.height / 2.0, 1, 1);
        }
    }
    YCYSafePresentVC(menu, 0);
}

@implementation YCYUnlockHelper

+ (instancetype)shared {
    static YCYUnlockHelper *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [YCYUnlockHelper new]; });
    return inst;
}

- (void)onTap {
    YCYTryUnlock();
}

- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        YCYShowMenu(floatButton);
    }
}

- (void)onPan:(UIPanGestureRecognizer *)g {
    UIView *v = floatButton;
    CGPoint t = [g translationInView:v.superview];
    v.center = CGPointMake(v.center.x + t.x, v.center.y + t.y);
    [g setTranslation:CGPointZero inView:v.superview];

    CGRect b = v.superview.bounds;
    CGRect f = v.frame;
    if (CGRectGetMinX(f) < 0) f.origin.x = 0;
    if (CGRectGetMinY(f) < 80) f.origin.y = 80;
    if (CGRectGetMaxX(f) > b.size.width) f.origin.x = b.size.width - f.size.width;
    if (CGRectGetMaxY(f) > b.size.height - 40) f.origin.y = b.size.height - f.size.height - 40;
    v.frame = f;
    YCYRevealLayoutLabel();
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey,id> *)change
                       context:(void *)context {
    if (context != kYCYStateObs) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    if (![object isKindOfClass:[CBPeripheral class]]) return;
    CBPeripheral *p = (CBPeripheral *)object;
    NSInteger state = p.state;
    YCYLog(@"外设状态变化 name=%@ state=%ld", YCYPeripheralName(p), (long)state);
    if (state == CBPeripheralStateDisconnected) {
        gNeedsRediscover = YES;
        gUnlockedOK = NO;   // 断开后允许再次开锁
        if (lastAppPeripheral == p) lastAppPeripheral = nil;
    } else if (state == CBPeripheralStateConnecting) {
        gNeedsRediscover = YES;
    } else if (state == CBPeripheralStateConnected) {
        lastAppPeripheral = p;
        YCYRememberPeripheral(p);
        YCYNoteNewSession(@"KVO-connected");
    }
}

@end

static void YCYCreateFloatingButton(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (floatWindow) {
            if (@available(iOS 13.0, *)) {
                if (!floatWindow.windowScene) {
                    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                        if ([scene isKindOfClass:[UIWindowScene class]] &&
                            scene.activationState == UISceneActivationStateForegroundActive) {
                            floatWindow.windowScene = (UIWindowScene *)scene;
                            break;
                        }
                    }
                }
            }
            floatWindow.hidden = NO;
            if (floatButton) floatButton.hidden = NO;
            return;
        }

        UIScreen *screen = [UIScreen mainScreen];
        floatWindow = [[YCYOverlayWindow alloc] initWithFrame:screen.bounds];
        floatWindow.windowLevel = UIWindowLevelAlert + 100;
        floatWindow.backgroundColor = [UIColor clearColor];
        floatWindow.opaque = NO;
        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if ([scene isKindOfClass:[UIWindowScene class]] &&
                    scene.activationState == UISceneActivationStateForegroundActive) {
                    floatWindow.windowScene = (UIWindowScene *)scene;
                    break;
                }
            }
        }

        UIViewController *vc = [UIViewController new];
        vc.view.backgroundColor = [UIColor clearColor];

        floatButton = [UIButton buttonWithType:UIButtonTypeCustom];
        floatButton.frame = CGRectMake(screen.bounds.size.width - 86, 180, 70, 70);
        floatButton.backgroundColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.92];
        [floatButton setTitle:@"开锁" forState:UIControlStateNormal];
        [floatButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        floatButton.titleLabel.font = [UIFont boldSystemFontOfSize:16];
        floatButton.layer.cornerRadius = 35;
        floatButton.layer.masksToBounds = NO;
        floatButton.layer.shadowOpacity = 0.35;
        floatButton.layer.shadowRadius = 6;
        floatButton.layer.shadowOffset = CGSizeMake(0, 3);

        [floatButton addTarget:[YCYUnlockHelper shared]
                        action:@selector(onTap)
              forControlEvents:UIControlEventTouchUpInside];

        UIPanGestureRecognizer *pan =
            [[UIPanGestureRecognizer alloc] initWithTarget:[YCYUnlockHelper shared]
                                                    action:@selector(onPan:)];
        [floatButton addGestureRecognizer:pan];

        UILongPressGestureRecognizer *lp =
            [[UILongPressGestureRecognizer alloc] initWithTarget:[YCYUnlockHelper shared]
                                                          action:@selector(onLongPress:)];
        lp.minimumPressDuration = 0.45;
        [floatButton addGestureRecognizer:lp];

        [vc.view addSubview:floatButton];

        revealLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 160, 30)];
        revealLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.72];
        revealLabel.textColor = [UIColor whiteColor];
        revealLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold];
        revealLabel.textAlignment = NSTextAlignmentCenter;
        revealLabel.layer.cornerRadius = 8;
        revealLabel.layer.masksToBounds = YES;
        revealLabel.text = @"剩余 --:--";
        revealLabel.hidden = !gRevealOn;
        revealLabel.userInteractionEnabled = NO;
        [vc.view addSubview:revealLabel];
        YCYRevealLayoutLabel();

        floatWindow.rootViewController = vc;
        floatWindow.hidden = NO;
        YCYLog(@"Floating unlock button created");
    });
}

static void YCYScheduleFloatingButton(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            YCYCreateFloatingButton();
        });
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        YCYCreateFloatingButton();
    });
}

#pragma mark - CoreBluetooth Monitor + 记录

%hook CBCentralManager

- (instancetype)initWithDelegate:(id<CBCentralManagerDelegate>)delegate
                           queue:(dispatch_queue_t)queue
                         options:(NSDictionary *)options {
    CBCentralManager *obj = %orig;
    if (obj && delegate && ![delegate isKindOfClass:[YCYBleEngine class]]) {
        appCentral = obj;
    }
    return obj;
}

- (void)scanForPeripheralsWithServices:(NSArray<CBUUID *> *)serviceUUIDs
                               options:(NSDictionary<NSString *,id> *)options {
    if (![self.delegate isKindOfClass:[YCYBleEngine class]]) {
        appCentral = self;
    }
    if (monitorEnabled) {
        NSMutableArray *uuids = [NSMutableArray array];
        for (CBUUID *uuid in serviceUUIDs) [uuids addObject:uuid.UUIDString];
        YCYLog(@"scan services=%@ options=%@", uuids, options);
    }
    %orig;
}

- (void)stopScan {
    if (monitorEnabled && ![self.delegate isKindOfClass:[YCYBleEngine class]]) {
        YCYLog(@"stopScan");
    }
    %orig;
}

- (void)connectPeripheral:(CBPeripheral *)peripheral
                  options:(NSDictionary<NSString *,id> *)options {
    YCYRememberPeripheral(peripheral);
    if (![self.delegate isKindOfClass:[YCYBleEngine class]]) {
        appCentral = self;
        YCYNoteNewSession(@"app-connect");
    }
    if (monitorEnabled) {
        YCYLog(@"connect name=%@ UUID=%@",
               YCYPeripheralName(peripheral),
               YCYUUIDString(peripheral.identifier));
    }
    %orig;
}

- (void)cancelPeripheralConnection:(CBPeripheral *)peripheral {
    BOOL isLock = YCYLooksLikeLockName(YCYPeripheralName(peripheral));
    if (!isLock && lastLockUUID && [peripheral.identifier isEqual:lastLockUUID]) isLock = YES;
    if (gUnlockInFlight && isLock) {
        YCYLog(@"拦截 cancelConnect（开锁进行中） name=%@ UUID=%@",
               YCYPeripheralName(peripheral),
               YCYUUIDString(peripheral.identifier));
        return;
    }
    gNeedsRediscover = YES;
    if (lastAppPeripheral == peripheral) lastAppPeripheral = nil;
    if (monitorEnabled) {
        YCYLog(@"cancelConnect name=%@ UUID=%@",
               YCYPeripheralName(peripheral),
               YCYUUIDString(peripheral.identifier));
    }
    %orig;
}

- (NSArray<CBPeripheral *> *)retrieveConnectedPeripheralsWithServices:(NSArray<CBUUID *> *)serviceUUIDs {
    NSArray *result = %orig;
    for (CBPeripheral *p in result) YCYRememberPeripheral(p);
    return result;
}

%end

%hook CBPeripheral

- (void)setDelegate:(id<CBPeripheralDelegate>)delegate {
    YCYRememberPeripheral(self);
    if (delegate) YCYRememberDCBLE(delegate);
    if (monitorEnabled) {
        YCYLog(@"%@ setDelegate class=%@",
               YCYPeripheralName(self),
               delegate ? NSStringFromClass([delegate class]) : @"<nil>");
    }
    %orig;
}

- (void)discoverServices:(NSArray<CBUUID *> *)serviceUUIDs {
    YCYRememberPeripheral(self);
    if (monitorEnabled) {
        NSMutableArray *uuids = [NSMutableArray array];
        for (CBUUID *uuid in serviceUUIDs) [uuids addObject:uuid.UUIDString];
        YCYLog(@"%@ discoverServices=%@", YCYPeripheralName(self), uuids);
    }
    %orig;
}

- (void)discoverCharacteristics:(NSArray<CBUUID *> *)characteristicUUIDs
                     forService:(CBService *)service {
    if (monitorEnabled) {
        NSMutableArray *uuids = [NSMutableArray array];
        for (CBUUID *uuid in characteristicUUIDs) [uuids addObject:uuid.UUIDString];
        YCYLog(@"%@ discoverCharacteristics service=%@ chars=%@",
               YCYPeripheralName(self),
               service.UUID.UUIDString,
               uuids);
    }
    if (YCYUUIDMatch(service.UUID.UUIDString, kYCYSvc9000) ||
        YCYUUIDMatch(service.UUID.UUIDString, kYCYSvcAE00) ||
        [service.UUID.UUIDString.uppercaseString containsString:@"9000"] ||
        [service.UUID.UUIDString.uppercaseString containsString:@"AE00"]) {
        lastAppPeripheral = self;
        YCYRememberPeripheral(self);
        __weak CBPeripheral *weakP = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            CBPeripheral *p = weakP;
            if (p.state == CBPeripheralStateConnected && YCYHasRequiredBLELayout(p)) {
                YCYEnableNotifies(p);
            }
        });
    }
    %orig;
}

- (void)readValueForCharacteristic:(CBCharacteristic *)characteristic {
    if (monitorEnabled) {
        YCYLog(@"%@ READ service=%@ char=%@",
               YCYPeripheralName(self),
               characteristic.service.UUID.UUIDString,
               characteristic.UUID.UUIDString);
    }
    %orig;
}

- (void)setNotifyValue:(BOOL)enabled forCharacteristic:(CBCharacteristic *)characteristic {
    if (monitorEnabled) {
        YCYLog(@"%@ NOTIFY %@ service=%@ char=%@",
               YCYPeripheralName(self),
               enabled ? @"ON" : @"OFF",
               characteristic.service.UUID.UUIDString,
               characteristic.UUID.UUIDString);
    }
    %orig;
}

- (void)writeValue:(NSData *)data
 forCharacteristic:(CBCharacteristic *)characteristic
              type:(CBCharacteristicWriteType)type {
    YCYRememberPeripheral(self);

    if (monitorEnabled) {
        NSString *writeType = (type == CBCharacteristicWriteWithResponse)
            ? @"WithResponse" : @"WithoutResponse";
        YCYLog(@"%@ WRITE service=%@ char=%@ props=[%@] type=%@ len=%lu HEX=%@",
               YCYPeripheralName(self),
               characteristic.service.UUID.UUIDString,
               characteristic.UUID.UUIDString,
               YCYProperties(characteristic),
               writeType,
               (unsigned long)data.length,
               YCYHexString(data));
    }

    YCYRecordWrite(self, characteristic, data, type);
    %orig;
}

%end

#pragma mark - JSContext

%hook JSContext

- (instancetype)init {
    JSContext *obj = %orig;
    YCYInstallJSTrap(obj);
    return obj;
}

- (instancetype)initWithVirtualMachine:(JSVirtualMachine *)vm {
    JSContext *obj = %orig;
    YCYInstallJSTrap(obj);
    return obj;
}

- (JSValue *)evaluateScript:(NSString *)script {
    YCYRememberJSContext(self);
    if (!YCYIsInJSProbe() && script.length > 4000) {
        YCYLog(@"JS eval len=%lu", (unsigned long)script.length);
        YCYLogScriptNeedle(script, @"_ble_do");
        YCYLogScriptNeedle(script, @"_init_ble");
        YCYLogScriptNeedle(script, @"_tp_uni_jm");
    }
    return %orig;
}

- (JSValue *)evaluateScript:(NSString *)script withSourceURL:(NSURL *)sourceURL {
    YCYRememberJSContext(self);
    if (!YCYIsInJSProbe() && script.length > 4000) {
        YCYLog(@"JS eval(url) len=%lu url=%@", (unsigned long)script.length, sourceURL);
        YCYLogScriptNeedle(script, @"_ble_do");
        YCYLogScriptNeedle(script, @"_init_ble");
    }
    return %orig;
}

%end

#pragma mark - App 生命周期

%hook UIApplication

- (BOOL)application:(UIApplication *)application
didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    YCYInitState();
    YCYLog(@"didFinishLaunching");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        YCYDumpInterestingClasses();
        dispatch_async(dispatch_get_main_queue(), ^{
            YCYDumpDCBLENow(@"launch");
        });
    });
    BOOL result = %orig(application, launchOptions);
    YCYScheduleFloatingButton();
    return result;
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
    YCYInitState();
    YCYLog(@"applicationDidBecomeActive");
    %orig;
    YCYScheduleFloatingButton();
}

%end

%hook UIWindow

- (void)makeKeyAndVisible {
    %orig;
    YCYScheduleFloatingButton();
}

%end

%ctor {
    YCYInitState();
    YCYLog(@"==============================");
    YCYLog(@"YCYUnlock loaded v%@", kYCYVersion);
    YCYLog(@"v1.9.0 已连接重复开锁统一走单次路径（do_scene+_ble_do(token)）");
    YCYLog(@"短按 = 原生/JS，同会话才重放");
    YCYLog(@"长按 = 开始捕获 / dump");
    YCYLog(@"==============================");
    YCYScheduleFloatingButton();
}
