#import <Foundation/Foundation.h>
#import <CoreData/CoreData.h>
#include <substrate.h>
#include <notify.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <stdio.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include <string.h>

static NSString *const kIpcDirPath = @"/var/mobile/Media/PhotoData/TransferIPC";
static NSString *const kReqPlistPath = @"/var/mobile/Media/PhotoData/TransferIPC/req.plist";
static NSString *const kRespPlistPath = @"/var/mobile/Media/PhotoData/TransferIPC/resp.plist";
static NSString *const kDeepLinkPlistPath = @"/var/mobile/Media/PhotoData/TransferIPC/deeplink.plist";
static NSString *const kFallbackDeepLinkPlistPath = @"/var/mobile/Library/Transfer/deeplink.plist";
static NSString *const kHelperLogPath = @"/var/mobile/Media/PhotoData/TransferIPC/photos.log";
static const off_t kMaxHelperLogBytes = 2 * 1024 * 1024;

static const char *kNotifyPhotosActive = "com.local.transfer.photos.active";
static const char *kNotifyPhotosReq = "com.local.transfer.photos.req";
static const char *kNotifyPhotosResp = "com.local.transfer.photos.resp";
static const char *kNotifyVideosOpen = "com.local.transfer.videos.open";

static int gPhotosActiveToken = NOTIFY_TOKEN_INVALID;
static int gPhotosReqWatchToken = NOTIFY_TOKEN_INVALID;
static int gVideosOpenWatchToken = NOTIFY_TOKEN_INVALID;
static dispatch_queue_t gPhotosIpcQueue = nil;
static NSString *gLastProcessedReqId = nil;
static NSString *gHelperTag = @"PhotosHelper";

// MobileSlideShow & Videos deep-link state (no UIKit/MediaPlayer static linkage)
static NSString *gPendingTargetAlbumName = nil;
static NSString *gPendingTargetVideoName = nil;
static BOOL (*orig_PhotosApp_openURLSourceAnnotation)(id, SEL, id, id, id, id) = NULL;
static BOOL (*orig_PhotosApp_handleOpenURL)(id, SEL, id, id) = NULL;
static BOOL (*orig_PhotosApp_didFinishLaunchingWithOptions)(id, SEL, id, id) = NULL;
static void (*orig_PhotosApp_applicationOpenURL)(id, SEL, id) = NULL;
static void (*orig_PhotosApp_didBecomeActive)(id, SEL, id) = NULL;

static BOOL (*orig_VideosApp_openURLSourceAnnotation)(id, SEL, id, id, id, id) = NULL;
static BOOL (*orig_VideosApp_handleOpenURL)(id, SEL, id, id) = NULL;
static BOOL (*orig_VideosApp_didFinishLaunchingWithOptions)(id, SEL, id, id) = NULL;
static void (*orig_VideosApp_applicationOpenURL)(id, SEL, id) = NULL;
static void (*orig_VideosApp_didBecomeActive)(id, SEL, id) = NULL;

static void EnsureIpcDir(void) {
    [[NSFileManager defaultManager] createDirectoryAtPath:kIpcDirPath
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
}

static void PhotosHelperLog(NSString *msg) {
    if (!msg) return;
    EnsureIpcDir();
    const char *cpath = [kHelperLogPath UTF8String];
    if (!cpath) return;
    struct stat st;
    if (stat(cpath, &st) == 0 && st.st_size > kMaxHelperLogBytes) {
        NSString *backup = [kHelperLogPath stringByAppendingString:@".1"];
        rename(cpath, [backup UTF8String]);
    }
    FILE *fp = fopen(cpath, "a");
    if (!fp) return;
    time_t now = time(NULL);
    struct tm tmBuf;
    localtime_r(&now, &tmBuf);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tmBuf);
    fprintf(fp, "%s [%s] %s\n", ts, [gHelperTag UTF8String] ?: "PhotosHelper", [msg UTF8String] ?: "");
    fclose(fp);
}

static NSString *ParseQueryParam(NSString *query, NSString *key) {
    if (!query || query.length == 0 || !key || key.length == 0) return @"";
    NSArray *pairs = [query componentsSeparatedByString:@"&"];
    for (NSString *pair in pairs) {
        if (pair.length == 0) continue;
        NSRange eq = [pair rangeOfString:@"="];
        NSString *k = (eq.location == NSNotFound) ? pair : [pair substringToIndex:eq.location];
        NSString *v = (eq.location == NSNotFound) ? @"" : [pair substringFromIndex:eq.location + 1];
        NSString *decodedKey = [[k stringByReplacingOccurrencesOfString:@"+" withString:@" "]
            stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: k;
        if ([decodedKey isEqualToString:key]) {
            return [[v stringByReplacingOccurrencesOfString:@"+" withString:@" "]
                stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: v;
        }
    }
    return @"";
}

static NSString *UuidStringFromObject(id val) {
    if (!val) return @"";
    if ([val isKindOfClass:[NSString class]]) {
        return [(NSString *)val stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    if ([val isKindOfClass:[NSData class]]) {
        NSData *data = (NSData *)val;
        if (data.length == 16) {
            const unsigned char *b = (const unsigned char *)data.bytes;
            return [NSString stringWithFormat:
                @"%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
                b[0], b[1], b[2], b[3],
                b[4], b[5],
                b[6], b[7],
                b[8], b[9],
                b[10], b[11], b[12], b[13], b[14], b[15]];
        }
    }
    if ([val isKindOfClass:[NSUUID class]]) {
        return [(NSUUID *)val UUIDString] ?: @"";
    }
    return @"";
}

static id UuidValueForAttribute(NSAttributeDescription *attr, NSString *uuidStr) {
    if (!attr || !uuidStr || uuidStr.length == 0) return nil;
    if (attr.attributeType == NSBinaryDataAttributeType) {
        NSUUID *u = [[NSUUID alloc] initWithUUIDString:uuidStr];
        if (!u) return nil;
        unsigned char bytes[16];
        [u getUUIDBytes:bytes];
        return [NSData dataWithBytes:bytes length:16];
    }
    return uuidStr;
}

static void EnsurePhotoLibraryServicesLoaded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/PrivateFrameworks/PhotoLibraryServices.framework/PhotoLibraryServices", RTLD_LAZY);
    });
}

static id GetPhotoLibraryInstance(void) {
    EnsurePhotoLibraryServicesLoaded();
    Class plClass = NSClassFromString(@"PLPhotoLibrary");
    if (!plClass) {
        PhotosHelperLog(@"PLPhotoLibrary class unavailable");
        return nil;
    }
    SEL sharedSel = NSSelectorFromString(@"sharedPhotoLibrary");
    if ([plClass respondsToSelector:sharedSel]) {
        id pl = ((id (*)(id, SEL))[plClass methodForSelector:sharedSel])(plClass, sharedSel);
        if (pl) return pl;
    }
    SEL fallbackSel = NSSelectorFromString(@"photoLibrary");
    if ([plClass respondsToSelector:fallbackSel]) {
        id pl = ((id (*)(id, SEL))[plClass methodForSelector:fallbackSel])(plClass, fallbackSel);
        if (pl) return pl;
    }
    return nil;
}

static BOOL RunLibraryTransaction(void (^block)(id pl, NSManagedObjectContext *moc)) {
    if (!block) return NO;

    __block BOOL didRun = NO;
    void (^mainWork)(void) = ^{
        id pl = GetPhotoLibraryInstance();
        if (!pl) return;

        SEL mocSel = NSSelectorFromString(@"managedObjectContext");
        if (![pl respondsToSelector:mocSel]) {
            PhotosHelperLog(@"PLPhotoLibrary missing managedObjectContext");
            return;
        }

        void (^inner)(void) = ^{
            NSManagedObjectContext *moc = ((id (*)(id, SEL))[pl methodForSelector:mocSel])(pl, mocSel);
            if (!moc || ![moc isKindOfClass:[NSManagedObjectContext class]]) {
                block(pl, nil);
                return;
            }
            block(pl, moc);
        };

        SEL txSel = NSSelectorFromString(@"performTransactionAndWait:");
        SEL blockSel = NSSelectorFromString(@"performBlockAndWait:");
        if ([pl respondsToSelector:txSel]) {
            ((void (*)(id, SEL, id))[pl methodForSelector:txSel])(pl, txSel, inner);
            didRun = YES;
            return;
        }
        if ([pl respondsToSelector:blockSel]) {
            ((void (*)(id, SEL, id))[pl methodForSelector:blockSel])(pl, blockSel, inner);
            didRun = YES;
            return;
        }
        inner();
        didRun = YES;
    };

    if ([NSThread isMainThread]) {
        mainWork();
    } else {
        dispatch_sync(dispatch_get_main_queue(), mainWork);
    }
    return didRun;
}

static NSEntityDescription *FindAlbumEntity(NSManagedObjectContext *moc) {
    if (!moc) return nil;
    for (NSString *entName in @[@"Album", @"GenericAlbum"]) {
        NSEntityDescription *ent = [NSEntityDescription entityForName:entName inManagedObjectContext:moc];
        if (ent && ent.attributesByName[@"kind"] && ent.attributesByName[@"title"]) {
            return ent;
        }
    }
    return nil;
}

static BOOL IsSafeInMemoryPredicate(NSPredicate *pred) {
    if (!pred) return NO;
    NSString *fmt = [pred predicateFormat] ?: @"";
    if (fmt.length == 0) return NO;
    NSString *upper = [fmt uppercaseString];
    if ([upper rangeOfString:@"SUBQUERY"].location != NSNotFound) return NO;
    if ([upper rangeOfString:@"FETCH("].location != NSNotFound) return NO;
    if ([upper rangeOfString:@"EXISTS"].location != NSNotFound) return NO;
    if ([upper rangeOfString:@"BLOCKPREDICATE"].location != NSNotFound) return NO;
    return YES;
}

static NSPredicate *ExtractFetchPredicateFromAlbum(id albumObj) {
    if (!albumObj) return nil;
    SEL fetchReqSel = NSSelectorFromString(@"fetchRequest");
    if ([albumObj respondsToSelector:fetchReqSel]) {
        id fr = ((id (*)(id, SEL))[albumObj methodForSelector:fetchReqSel])(albumObj, fetchReqSel);
        if ([fr isKindOfClass:[NSFetchRequest class]]) {
            return ((NSFetchRequest *)fr).predicate;
        }
    }
    return nil;
}

static BOOL IsSpecificCameraRollPredicate(NSPredicate *pred) {
    if (!pred) return NO;
    NSString *fmt = [pred predicateFormat] ?: @"";
    if (fmt.length == 0) return NO;
    if ([fmt rangeOfString:@"savedAssetType" options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    if ([fmt rangeOfString:@"directory" options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    return NO;
}

static NSPredicate *FindFetchingAlbumPredicate(id pl, NSManagedObjectContext *moc, int kind) {
    if (kind == 1000 || kind == 1600 || kind == 1613) {
        SEL spSel = NSSelectorFromString(@"savedPhotosAlbum");
        if (pl && [pl respondsToSelector:spSel]) {
            id sp = ((id (*)(id, SEL))[pl methodForSelector:spSel])(pl, spSel);
            NSPredicate *p = ExtractFetchPredicateFromAlbum(sp);
            if (p && IsSpecificCameraRollPredicate(p)) return p;
        }
        SEL crSel = NSSelectorFromString(@"cameraRollAlbum");
        if (pl && [pl respondsToSelector:crSel]) {
            id cr = ((id (*)(id, SEL))[pl methodForSelector:crSel])(pl, crSel);
            NSPredicate *p = ExtractFetchPredicateFromAlbum(cr);
            if (p && IsSpecificCameraRollPredicate(p)) return p;
        }
        // Never fall back to kind=1600 ("All Photos", complete != 0) on iOS 7.
        if (kind == 1600) {
            return nil;
        }
    }
    if (!moc) return nil;
    for (NSString *entName in @[@"FetchingAlbum", @"Album", @"GenericAlbum"]) {
        NSEntityDescription *ent = [NSEntityDescription entityForName:entName inManagedObjectContext:moc];
        if (!ent || !ent.attributesByName[@"kind"]) continue;
        NSFetchRequest *req = [[NSFetchRequest alloc] init];
        req.entity = ent;
        req.fetchLimit = 1;
        req.predicate = [NSPredicate predicateWithFormat:@"kind == %d", kind];
        NSError *err = nil;
        NSArray *res = [moc executeFetchRequest:req error:&err];
        if (!err && res.count > 0) {
            NSPredicate *p = ExtractFetchPredicateFromAlbum(res[0]);
            if (p && ((kind != 1613 && kind != 1000) || IsSpecificCameraRollPredicate(p))) return p;
        }
    }
    return nil;
}

static void SetAssetSavedTypeValue(NSManagedObject *asset, short val) {
    if (!asset) return;
    SEL setSavedTypeSel = NSSelectorFromString(@"setSavedAssetType:");
    if ([asset respondsToSelector:setSavedTypeSel]) {
        ((void (*)(id, SEL, short))[asset methodForSelector:setSavedTypeSel])(asset, setSavedTypeSel, val);
    } else if (asset.entity.attributesByName[@"savedAssetType"]) {
        [asset setValue:@(val) forKey:@"savedAssetType"];
    }
}

static short ResolveSyncedSavedAssetType(id pl, NSManagedObjectContext *moc, NSManagedObject *asset, NSPredicate **outCamRollPred) {
    NSPredicate *camRollPred = FindFetchingAlbumPredicate(pl, moc, 1613);
    if (camRollPred && !IsSpecificCameraRollPredicate(camRollPred)) {
        camRollPred = nil;
    }
    NSPredicate *photoLibPred = FindFetchingAlbumPredicate(pl, moc, 1605);
    if (outCamRollPred) {
        *outCamRollPred = camRollPred;
    }

    PhotosHelperLog([NSString stringWithFormat:@"Predicates: cameraRoll=[%@] photoLib(1605)=[%@]",
                     camRollPred ? camRollPred.predicateFormat : @"nil",
                     photoLibPred ? photoLibPred.predicateFormat : @"nil"]);

    short candidates[8];
    int candCount = 0;

    // Tier 1: Query PLManagedAsset class methods for authoritative iOS version constant
    Class maClass = NSClassFromString(@"PLManagedAsset");
    if (maClass) {
        NSArray *selNames = @[
            @"savedAssetTypeForSyncedAssets",
            @"savedAssetTypeForPhotoLibrary",
            @"savedAssetTypeForITunesSyncedAssets"
        ];
        for (NSString *sn in selNames) {
            SEL s = NSSelectorFromString(sn);
            if ([maClass respondsToSelector:s]) {
                short v = ((short (*)(id, SEL))[maClass methodForSelector:s])(maClass, s);
                PhotosHelperLog([NSString stringWithFormat:@"PLManagedAsset +%@ => %d", sn, (int)v]);
                if (v != 3 && v != 256 && candCount < 8) {
                    candidates[candCount++] = v;
                }
            }
        }
    }

    // Tier 2: Probe standard non-Camera-Roll candidate values (0 = iTunes synced on iOS 7)
    short defaults[4] = { 0, 1, 2, 7 };
    for (int i = 0; i < 4; i++) {
        BOOL exists = NO;
        for (int j = 0; j < candCount; j++) {
            if (candidates[j] == defaults[i]) {
                exists = YES;
                break;
            }
        }
        if (!exists && candCount < 8) {
            candidates[candCount++] = defaults[i];
        }
    }

    BOOL canEvalCam = IsSafeInMemoryPredicate(camRollPred);
    BOOL canEvalLib = IsSafeInMemoryPredicate(photoLibPred);
    SEL isStreamSel = NSSelectorFromString(@"isPhotoStreamPhoto");
    SEL isCloudSel = NSSelectorFromString(@"isCloudSharedAsset");

    short bestFallback = -1;
    for (int i = 0; i < candCount; i++) {
        short c = candidates[i];
        SetAssetSavedTypeValue(asset, c);

        BOOL isStream = [asset respondsToSelector:isStreamSel]
            ? ((BOOL (*)(id, SEL))[asset methodForSelector:isStreamSel])(asset, isStreamSel)
            : NO;
        BOOL isCloud = [asset respondsToSelector:isCloudSel]
            ? ((BOOL (*)(id, SEL))[asset methodForSelector:isCloudSel])(asset, isCloudSel)
            : NO;
        BOOL inCamRoll = canEvalCam ? [camRollPred evaluateWithObject:asset] : NO;
        BOOL inPhotoLib = canEvalLib ? [photoLibPred evaluateWithObject:asset] : NO;

        PhotosHelperLog([NSString stringWithFormat:@"Probe savedAssetType=%d: inCamRoll=%@ inPhotoLib=%@ isStream=%@ isCloud=%@",
                         (int)c,
                         canEvalCam ? (inCamRoll ? @"YES" : @"NO") : @"?",
                         canEvalLib ? (inPhotoLib ? @"YES" : @"NO") : @"?",
                         isStream ? @"YES" : @"NO",
                         isCloud ? @"YES" : @"NO"]);

        if (!isStream && !isCloud && (!canEvalCam || !inCamRoll)) {
            if (canEvalLib && inPhotoLib) {
                return c;
            }
            if (bestFallback < 0) {
                bestFallback = c;
            }
        }
    }

    if (bestFallback >= 0) {
        return bestFallback;
    }
    return (short)0;
}

static BOOL VerifyAssetExcludedFromCameraRoll(NSManagedObjectContext *moc, NSManagedObject *asset, NSPredicate *camRollPred) {
    if (!moc || !asset || !camRollPred) return NO;
    NSFetchRequest *req = [[NSFetchRequest alloc] init];
    req.entity = asset.entity;
    req.predicate = [NSCompoundPredicate andPredicateWithSubpredicates:@[
        camRollPred,
        [NSPredicate predicateWithFormat:@"SELF == %@", asset]
    ]];
    NSError *err = nil;
    NSUInteger count = [moc countForFetchRequest:req error:&err];
    if (err || count == NSNotFound) {
        if (IsSafeInMemoryPredicate(camRollPred)) {
            return ![camRollPred evaluateWithObject:asset];
        }
        return NO;
    }
    return (count == 0);
}

static void MutateAlbumListMembership(NSManagedObject *listMo, NSManagedObject *album, BOOL removeInstead) {
    if (!listMo || !album) return;
    if (!listMo.entity.relationshipsByName[@"albums"]) return;
    id albumsRel = [listMo valueForKey:@"albums"];
    if ([albumsRel isKindOfClass:[NSOrderedSet class]]) {
        NSMutableOrderedSet *ordered = [listMo mutableOrderedSetValueForKey:@"albums"];
        if (ordered) {
            if (removeInstead) {
                if ([ordered containsObject:album]) {
                    [ordered removeObject:album];
                }
            } else {
                if (![ordered containsObject:album]) {
                    [ordered addObject:album];
                }
            }
        }
    } else if ([albumsRel isKindOfClass:[NSSet class]]) {
        NSMutableSet *set = [listMo mutableSetValueForKey:@"albums"];
        if (set) {
            if (removeInstead) {
                [set removeObject:album];
            } else {
                [set addObject:album];
            }
        }
    }
}

static void AttachAlbumToAllRootLists(id pl, NSManagedObjectContext *moc, NSManagedObject *album, BOOL removeInstead) {
    if (!pl || !moc || !album) return;

    NSMutableSet *visited = [NSMutableSet set];
    Class albumListClass = NSClassFromString(@"PLManagedAlbumList");
    SEL albumListSel = NSSelectorFromString(@"albumListInPhotoLibrary:");
    SEL allAlbumsSel = NSSelectorFromString(@"allAlbumsInPhotoLibrary:");

    if (albumListClass) {
        if ([albumListClass respondsToSelector:albumListSel]) {
            id listObj = ((id (*)(id, SEL, id))[albumListClass methodForSelector:albumListSel])(albumListClass, albumListSel, pl);
            if ([listObj isKindOfClass:[NSManagedObject class]]) {
                NSManagedObject *mo = (NSManagedObject *)listObj;
                if (![visited containsObject:mo.objectID]) {
                    [visited addObject:mo.objectID];
                    MutateAlbumListMembership(mo, album, removeInstead);
                }
            }
        }
        if ([albumListClass respondsToSelector:allAlbumsSel]) {
            id listObj = ((id (*)(id, SEL, id))[albumListClass methodForSelector:allAlbumsSel])(albumListClass, allAlbumsSel, pl);
            if ([listObj isKindOfClass:[NSManagedObject class]]) {
                NSManagedObject *mo = (NSManagedObject *)listObj;
                if (![visited containsObject:mo.objectID]) {
                    [visited addObject:mo.objectID];
                    MutateAlbumListMembership(mo, album, removeInstead);
                }
            }
        }
    }

    for (NSString *listEntName in @[@"AlbumList", @"GenericAlbumList"]) {
        NSEntityDescription *listEnt = [NSEntityDescription entityForName:listEntName inManagedObjectContext:moc];
        if (!listEnt || !listEnt.attributesByName[@"identifier"] || !listEnt.relationshipsByName[@"albums"]) continue;
        NSFetchRequest *req = [[NSFetchRequest alloc] init];
        req.entity = listEnt;
        req.predicate = [NSPredicate predicateWithFormat:@"identifier == %d", 0];
        NSError *err = nil;
        NSArray *lists = [moc executeFetchRequest:req error:&err];
        if (err || !lists) continue;
        for (id obj in lists) {
            if (![obj isKindOfClass:[NSManagedObject class]]) continue;
            NSManagedObject *mo = (NSManagedObject *)obj;
            if (![visited containsObject:mo.objectID]) {
                [visited addObject:mo.objectID];
                MutateAlbumListMembership(mo, album, removeInstead);
            }
        }
    }
}

static NSManagedObject *FindAssetInContext(id pl, NSManagedObjectContext *moc, NSURL *savedAssetUrl, NSString *uuidStr) {
    NSManagedObject *asset = nil;
    SEL photoFromUrlSel = NSSelectorFromString(@"photoFromAssetURL:");
    if (savedAssetUrl && [pl respondsToSelector:photoFromUrlSel]) {
        id found = ((id (*)(id, SEL, id))[pl methodForSelector:photoFromUrlSel])(pl, photoFromUrlSel, savedAssetUrl);
        if ([found isKindOfClass:[NSManagedObject class]]) {
            asset = (NSManagedObject *)found;
        }
    }

    if (!asset && uuidStr.length > 0 && moc) {
        for (NSString *entName in @[@"Asset", @"GenericAsset", @"ManagedAsset"]) {
            NSEntityDescription *ent = [NSEntityDescription entityForName:entName inManagedObjectContext:moc];
            NSAttributeDescription *uuidAttr = ent ? ent.attributesByName[@"uuid"] : nil;
            if (!ent || !uuidAttr) continue;

            id queryVal = UuidValueForAttribute(uuidAttr, uuidStr);
            if (!queryVal) continue;

            NSFetchRequest *req = [[NSFetchRequest alloc] init];
            req.entity = ent;
            req.fetchLimit = 1;
            if (uuidAttr.attributeType == NSStringAttributeType) {
                req.predicate = [NSPredicate predicateWithFormat:@"uuid ==[c] %@", queryVal];
            } else {
                req.predicate = [NSPredicate predicateWithFormat:@"uuid == %@", queryVal];
            }
            NSError *err = nil;
            NSArray *res = [moc executeFetchRequest:req error:&err];
            if (!err && res.count > 0 && [res[0] isKindOfClass:[NSManagedObject class]]) {
                asset = (NSManagedObject *)res[0];
                break;
            }
        }
    }
    return asset;
}

static BOOL IsAssetInAlbum(id albumObj, NSManagedObject *asset) {
    if (!albumObj || !asset) return NO;
    SEL assetsSel = NSSelectorFromString(@"assets");
    id assetsRel = nil;
    if ([albumObj isKindOfClass:[NSManagedObject class]] && ((NSManagedObject *)albumObj).entity.relationshipsByName[@"assets"]) {
        assetsRel = [(NSManagedObject *)albumObj valueForKey:@"assets"];
    } else if ([albumObj respondsToSelector:assetsSel]) {
        assetsRel = ((id (*)(id, SEL))[albumObj methodForSelector:assetsSel])(albumObj, assetsSel);
    }
    if (!assetsRel) return NO;
    if ([assetsRel isKindOfClass:[NSOrderedSet class]]) {
        return [(NSOrderedSet *)assetsRel containsObject:asset];
    }
    if ([assetsRel isKindOfClass:[NSSet class]]) {
        return [(NSSet *)assetsRel containsObject:asset];
    }
    if ([assetsRel isKindOfClass:[NSArray class]]) {
        return [(NSArray *)assetsRel containsObject:asset];
    }
    return NO;
}

static BOOL RemoveAssetFromAlbum(id albumObj, NSManagedObject *asset) {
    if (!albumObj || !asset) return YES;
    SEL removeAssetSel = NSSelectorFromString(@"removeAsset:");
    SEL updateCountSel = NSSelectorFromString(@"updateCachedCount");
    BOOL hadAsset = IsAssetInAlbum(albumObj, asset);
    if ([albumObj respondsToSelector:removeAssetSel]) {
        ((void (*)(id, SEL, id))[albumObj methodForSelector:removeAssetSel])(albumObj, removeAssetSel, asset);
    }
    if (IsAssetInAlbum(albumObj, asset) && [albumObj isKindOfClass:[NSManagedObject class]]) {
        NSManagedObject *albMo = (NSManagedObject *)albumObj;
        if (albMo.entity.relationshipsByName[@"assets"]) {
            id relVal = [albMo valueForKey:@"assets"];
            if ([relVal isKindOfClass:[NSOrderedSet class]]) {
                NSMutableOrderedSet *m = [albMo mutableOrderedSetValueForKey:@"assets"];
                if (m && [m containsObject:asset]) {
                    [m removeObject:asset];
                }
            } else if ([relVal isKindOfClass:[NSSet class]]) {
                NSMutableSet *m = [albMo mutableSetValueForKey:@"assets"];
                if (m) {
                    [m removeObject:asset];
                }
            }
        }
    }
    if ([albumObj isKindOfClass:[NSManagedObject class]] && asset.entity.relationshipsByName[@"albums"]) {
        NSManagedObject *albMo = (NSManagedObject *)albumObj;
        id invRel = [asset valueForKey:@"albums"];
        if ([invRel isKindOfClass:[NSSet class]] && [(NSSet *)invRel containsObject:albMo]) {
            NSMutableSet *m = [asset mutableSetValueForKey:@"albums"];
            [m removeObject:albMo];
        } else if ([invRel isKindOfClass:[NSOrderedSet class]] && [(NSOrderedSet *)invRel containsObject:albMo]) {
            NSMutableOrderedSet *m = [asset mutableOrderedSetValueForKey:@"albums"];
            if (m && [m containsObject:albMo]) [m removeObject:albMo];
        }
    }
    if (hadAsset && [albumObj respondsToSelector:updateCountSel]) {
        ((void (*)(id, SEL))[albumObj methodForSelector:updateCountSel])(albumObj, updateCountSel);
    }
    return !IsAssetInAlbum(albumObj, asset);
}

static NSString *DescribeAssetAlbums(NSManagedObject *asset) {
    if (!asset || !asset.entity.relationshipsByName[@"albums"]) return @"";
    id albRelObj = [asset valueForKey:@"albums"];
    NSMutableArray *albDesc = [NSMutableArray array];
    if ([albRelObj isKindOfClass:[NSSet class]] || [albRelObj isKindOfClass:[NSOrderedSet class]]) {
        for (id albObj in albRelObj) {
            if (![albObj isKindOfClass:[NSManagedObject class]]) continue;
            NSManagedObject *mo = (NSManagedObject *)albObj;
            id ak = mo.entity.attributesByName[@"kind"] ? [mo valueForKey:@"kind"] : @"?";
            id at = mo.entity.attributesByName[@"title"] ? [mo valueForKey:@"title"] : @"?";
            [albDesc addObject:[NSString stringWithFormat:@"%@:%@", ak ?: @"?", at ?: @""]];
        }
    }
    return [albDesc componentsJoinedByString:@", "];
}

static NSDictionary *HandleMoveOp(NSString *reqId, NSDictionary *req) {
    NSString *assetUrlStr = [req[@"assetUrl"] isKindOfClass:[NSString class]] ? req[@"assetUrl"] : @"";
    NSString *albumName = [req[@"albumName"] isKindOfClass:[NSString class]] ? req[@"albumName"] : @"";
    albumName = [albumName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (assetUrlStr.length == 0 || albumName.length == 0) {
        return @{@"id": reqId, @"ok": @NO, @"error": @"Missing assetUrl or albumName"};
    }

    NSURL *savedAssetUrl = [NSURL URLWithString:assetUrlStr];
    NSString *uuidStr = ParseQueryParam(savedAssetUrl.query ?: @"", @"id");

    SEL insertKindSel = NSSelectorFromString(@"insertNewAlbumWithKind:title:intoLibrary:");
    SEL insertSyncedSel = NSSelectorFromString(@"insertNewSyncedAlbumWithTitle:intoLibrary:");
    SEL addAssetSel = NSSelectorFromString(@"addAsset:");
    SEL updateCountSel = NSSelectorFromString(@"updateCachedCount");
    SEL savedPhotosSel = NSSelectorFromString(@"savedPhotosAlbum");
    SEL cameraRollSel = NSSelectorFromString(@"cameraRollAlbum");

    Class genericAlbumClass = NSClassFromString(@"PLGenericAlbum");
    Class albumClass = NSClassFromString(@"PLManagedAlbum");

    __block BOOL moved = NO;
    __block short afterSavedType = -1;
    __block BOOL camRollExcluded = NO;
    __block NSString *lastReason = @"asset not found";

    for (int attempt = 0; attempt < 5; attempt++) {
        __block BOOL attemptOk = NO;
        __block NSString *attemptReason = @"asset not found";

        BOOL ran = RunLibraryTransaction(^(id pl, NSManagedObjectContext *moc) {
            if (!moc) {
                attemptReason = @"managedObjectContext is nil inside assetsd";
                return;
            }

            NSManagedObject *asset = FindAssetInContext(pl, moc, savedAssetUrl, uuidStr);
            if (!asset) {
                attemptReason = [NSString stringWithFormat:@"asset not indexed yet (uuid=%@)", uuidStr ?: @"-"];
                return;
            }

            NSDictionary *assetAttrs = asset.entity.attributesByName;
            id beforeTypeObj = assetAttrs[@"savedAssetType"] ? [asset valueForKey:@"savedAssetType"] : nil;
            id dirObj = assetAttrs[@"directory"] ? [asset valueForKey:@"directory"] : nil;
            id fnObj = assetAttrs[@"filename"] ? [asset valueForKey:@"filename"] : nil;
            PhotosHelperLog([NSString stringWithFormat:@"Found asset before move: savedAssetType=%@ dir=%@ file=%@ (attempt %d)",
                             beforeTypeObj ?: @"?", dirObj ?: @"?", fnObj ?: @"?", attempt + 1]);

            id camRoll = nil;
            if ([pl respondsToSelector:savedPhotosSel]) {
                camRoll = ((id (*)(id, SEL))[pl methodForSelector:savedPhotosSel])(pl, savedPhotosSel);
            }
            if (!camRoll && [pl respondsToSelector:cameraRollSel]) {
                camRoll = ((id (*)(id, SEL))[pl methodForSelector:cameraRollSel])(pl, cameraRollSel);
            }
            NSManagedObject *camRollMo = [camRoll isKindOfClass:[NSManagedObject class]] ? (NSManagedObject *)camRoll : nil;
            if (camRoll) {
                id crKind = (camRollMo && camRollMo.entity.attributesByName[@"kind"]) ? [camRollMo valueForKey:@"kind"] : @"?";
                id crTitle = (camRollMo && camRollMo.entity.attributesByName[@"title"]) ? [camRollMo valueForKey:@"title"] : @"?";
                PhotosHelperLog([NSString stringWithFormat:@"cameraRollAlbum: class=%@ kind=%@ title=%@ containsAsset=%@",
                                 NSStringFromClass([camRoll class]), crKind ?: @"?", crTitle ?: @"?",
                                 IsAssetInAlbum(camRoll, asset) ? @"YES" : @"NO"]);
            }

            PhotosHelperLog([NSString stringWithFormat:@"Asset albums before move: [%@]", DescribeAssetAlbums(asset)]);

            NSEntityDescription *albumEnt = FindAlbumEntity(moc);
            NSManagedObject *syncedAlbum = nil;
            if (albumEnt) {
                NSFetchRequest *albumReq = [[NSFetchRequest alloc] init];
                albumReq.entity = albumEnt;
                albumReq.fetchLimit = 1;
                albumReq.predicate = [NSPredicate predicateWithFormat:@"kind == %d AND title == %@", 1550, albumName];
                NSError *albumFetchErr = nil;
                NSArray *albums = [moc executeFetchRequest:albumReq error:&albumFetchErr];
                if (!albumFetchErr && albums.count > 0 && [albums[0] isKindOfClass:[NSManagedObject class]]) {
                    syncedAlbum = (NSManagedObject *)albums[0];
                }
            }

            if (!syncedAlbum) {
                if (genericAlbumClass && [genericAlbumClass respondsToSelector:insertKindSel]) {
                    id created = ((id (*)(id, SEL, int, id, id))[genericAlbumClass methodForSelector:insertKindSel])(
                        genericAlbumClass, insertKindSel, 1550, albumName, pl);
                    if ([created isKindOfClass:[NSManagedObject class]]) {
                        syncedAlbum = (NSManagedObject *)created;
                    }
                }
                if (!syncedAlbum && albumClass && [albumClass respondsToSelector:insertKindSel]) {
                    id created = ((id (*)(id, SEL, int, id, id))[albumClass methodForSelector:insertKindSel])(
                        albumClass, insertKindSel, 1550, albumName, pl);
                    if ([created isKindOfClass:[NSManagedObject class]]) {
                        syncedAlbum = (NSManagedObject *)created;
                    }
                }
                if (!syncedAlbum && albumClass && [albumClass respondsToSelector:insertSyncedSel]) {
                    id created = ((id (*)(id, SEL, id, id))[albumClass methodForSelector:insertSyncedSel])(
                        albumClass, insertSyncedSel, albumName, pl);
                    if ([created isKindOfClass:[NSManagedObject class]]) {
                        syncedAlbum = (NSManagedObject *)created;
                    }
                }
                if (!syncedAlbum && albumEnt) {
                    NSManagedObject *created = [NSEntityDescription insertNewObjectForEntityForName:albumEnt.name inManagedObjectContext:moc];
                    if (created) {
                        NSDictionary *attrs = albumEnt.attributesByName;
                        if (attrs[@"kind"]) [created setValue:@(1550) forKey:@"kind"];
                        if (attrs[@"title"]) [created setValue:albumName forKey:@"title"];
                        if (attrs[@"uuid"]) {
                            id uVal = UuidValueForAttribute(attrs[@"uuid"], [[NSUUID UUID] UUIDString]);
                            if (uVal) [created setValue:uVal forKey:@"uuid"];
                        }
                        if (attrs[@"pendingItemsCount"]) [created setValue:@(0) forKey:@"pendingItemsCount"];
                        if (attrs[@"pendingItemsType"]) [created setValue:@(0) forKey:@"pendingItemsType"];
                        syncedAlbum = created;
                    }
                }
            }

            if (!syncedAlbum) {
                attemptReason = @"could not find or create synced album (kind=1550)";
                return;
            }

            AttachAlbumToAllRootLists(pl, moc, syncedAlbum, NO);

            if (!assetAttrs[@"savedAssetType"]) {
                attemptReason = @"savedAssetType attribute missing on asset";
                return;
            }

            NSPredicate *camRollPred = nil;
            short chosenType = ResolveSyncedSavedAssetType(pl, moc, asset, &camRollPred);
            SetAssetSavedTypeValue(asset, chosenType);
            PhotosHelperLog([NSString stringWithFormat:@"Selected synced savedAssetType=%d for '%@'", (int)chosenType, albumName]);

            // Collect deduplicated Camera Roll albums (savedPhotosAlbum / cameraRollAlbum / kind=1000 / kind=1613)
            NSMutableArray *camRollAlbums = [NSMutableArray array];
            NSMutableSet *seenCamRollIds = [NSMutableSet set];
            if (camRollMo) {
                [seenCamRollIds addObject:camRollMo.objectID];
                [camRollAlbums addObject:camRollMo];
            } else if (camRoll) {
                RemoveAssetFromAlbum(camRoll, asset);
                if ([camRoll respondsToSelector:updateCountSel]) {
                    ((void (*)(id, SEL))[camRoll methodForSelector:updateCountSel])(camRoll, updateCountSel);
                }
            }
            if (albumEnt) {
                NSFetchRequest *crReq = [[NSFetchRequest alloc] init];
                crReq.entity = albumEnt;
                crReq.predicate = [NSPredicate predicateWithFormat:@"kind == %d OR kind == %d", 1000, 1613];
                NSError *crErr = nil;
                NSArray *crAlbums = [moc executeFetchRequest:crReq error:&crErr];
                if (!crErr && crAlbums) {
                    for (id crObj in crAlbums) {
                        if (![crObj isKindOfClass:[NSManagedObject class]]) continue;
                        NSManagedObject *crMo = (NSManagedObject *)crObj;
                        if ([seenCamRollIds containsObject:crMo.objectID]) continue;
                        [seenCamRollIds addObject:crMo.objectID];
                        [camRollAlbums addObject:crMo];
                    }
                }
            }

            for (NSManagedObject *crMo in camRollAlbums) {
                RemoveAssetFromAlbum(crMo, asset);
            }

            // Remove asset from Camera Roll (1000/1613/1600) or same-named regular album (kind=2)
            if (asset.entity.relationshipsByName[@"albums"]) {
                id existingAlbumsObj = [asset valueForKey:@"albums"];
                NSMutableArray *albumsCopy = [NSMutableArray array];
                if ([existingAlbumsObj isKindOfClass:[NSSet class]]) {
                    [albumsCopy addObjectsFromArray:[(NSSet *)existingAlbumsObj allObjects]];
                } else if ([existingAlbumsObj isKindOfClass:[NSOrderedSet class]]) {
                    [albumsCopy addObjectsFromArray:[(NSOrderedSet *)existingAlbumsObj array]];
                }
                for (id albObj in albumsCopy) {
                    if (![albObj isKindOfClass:[NSManagedObject class]]) continue;
                    NSManagedObject *albMo = (NSManagedObject *)albObj;
                    if (albMo == syncedAlbum || [albMo.objectID isEqual:syncedAlbum.objectID]) continue;
                    NSDictionary *aAttrs = albMo.entity.attributesByName;
                    int albKind = aAttrs[@"kind"] ? [[albMo valueForKey:@"kind"] intValue] : -1;
                    NSString *albTitle = aAttrs[@"title"] ? ([albMo valueForKey:@"title"] ?: @"") : @"";
                    BOOL isCamRollMatch = (albMo == camRollMo) || [seenCamRollIds containsObject:albMo.objectID];
                    if (isCamRollMatch || albKind == 1000 || albKind == 1613 || albKind == 1600 || (albKind == 2 && [albTitle isEqualToString:albumName])) {
                        RemoveAssetFromAlbum(albMo, asset);
                    }
                }
            }

            if ([syncedAlbum respondsToSelector:addAssetSel]) {
                ((void (*)(id, SEL, id))[syncedAlbum methodForSelector:addAssetSel])(syncedAlbum, addAssetSel, asset);
            } else if (syncedAlbum.entity.relationshipsByName[@"assets"]) {
                id relVal = [syncedAlbum valueForKey:@"assets"];
                if ([relVal isKindOfClass:[NSOrderedSet class]]) {
                    NSMutableOrderedSet *assetsSet = [syncedAlbum mutableOrderedSetValueForKey:@"assets"];
                    if (assetsSet && ![assetsSet containsObject:asset]) {
                        [assetsSet addObject:asset];
                    }
                } else if ([relVal isKindOfClass:[NSSet class]]) {
                    NSMutableSet *assetsSet = [syncedAlbum mutableSetValueForKey:@"assets"];
                    [assetsSet addObject:asset];
                }
            } else {
                attemptReason = @"addAsset:/assets relationship missing on synced album";
                return;
            }

            if (syncedAlbum.entity.relationshipsByName[@"keyAsset"]) {
                id curKey = [syncedAlbum valueForKey:@"keyAsset"];
                if (!curKey) {
                    [syncedAlbum setValue:asset forKey:@"keyAsset"];
                }
            }

            if ([syncedAlbum respondsToSelector:updateCountSel]) {
                ((void (*)(id, SEL))[syncedAlbum methodForSelector:updateCountSel])(syncedAlbum, updateCountSel);
            }
            for (NSManagedObject *crMo in camRollAlbums) {
                if ([crMo respondsToSelector:updateCountSel]) {
                    ((void (*)(id, SEL))[crMo methodForSelector:updateCountSel])(crMo, updateCountSel);
                }
            }

            NSError *saveErr = nil;
            BOOL saveOk = YES;
            if ([moc hasChanges]) {
                saveOk = [moc save:&saveErr];
            }
            if (saveOk && !saveErr) {
                id afterObj = [asset valueForKey:@"savedAssetType"];
                afterSavedType = [afterObj respondsToSelector:@selector(shortValue)] ? [afterObj shortValue] : -1;
                PhotosHelperLog([NSString stringWithFormat:@"Asset albums after move: [%@]", DescribeAssetAlbums(asset)]);

                BOOL inCamRollRel = NO;
                if (camRoll && !camRollMo && IsAssetInAlbum(camRoll, asset)) {
                    inCamRollRel = YES;
                }
                if (!inCamRollRel) {
                    for (NSManagedObject *crMo in camRollAlbums) {
                        if (IsAssetInAlbum(crMo, asset)) {
                            inCamRollRel = YES;
                            break;
                        }
                    }
                }
                if (!inCamRollRel && asset.entity.relationshipsByName[@"albums"]) {
                    id afterAlbRel = [asset valueForKey:@"albums"];
                    if ([afterAlbRel isKindOfClass:[NSSet class]] || [afterAlbRel isKindOfClass:[NSOrderedSet class]]) {
                        for (id albObj in afterAlbRel) {
                            if (![albObj isKindOfClass:[NSManagedObject class]]) continue;
                            NSManagedObject *mo = (NSManagedObject *)albObj;
                            int ak = mo.entity.attributesByName[@"kind"] ? [[mo valueForKey:@"kind"] intValue] : -1;
                            if (ak == 1000 || ak == 1613) {
                                inCamRollRel = YES;
                                break;
                            }
                        }
                    }
                }
                BOOL inCamRollPred = (camRollPred && IsSpecificCameraRollPredicate(camRollPred))
                    ? !VerifyAssetExcludedFromCameraRoll(moc, asset, camRollPred)
                    : NO;
                BOOL inSyncedRel = IsAssetInAlbum(syncedAlbum, asset);
                camRollExcluded = (!inCamRollRel && !inCamRollPred);
                PhotosHelperLog([NSString stringWithFormat:@"Post-save check: savedAssetType=%d (expected %d) inCamRollRel=%@ inCamRollPred=%@ inSyncedRel=%@ camRollExcluded=%@",
                                 (int)afterSavedType, (int)chosenType,
                                 inCamRollRel ? @"YES" : @"NO",
                                 inCamRollPred ? @"YES" : @"NO",
                                 inSyncedRel ? @"YES" : @"NO",
                                 camRollExcluded ? @"YES" : @"NO"]);
                if (afterSavedType == chosenType && camRollExcluded && inSyncedRel) {
                    attemptOk = YES;
                } else {
                    attemptReason = [NSString stringWithFormat:@"post-save verification failed: savedAssetType=%d (expected %d) inCamRollRel=%@ inSyncedRel=%@ camRollExcluded=%@",
                                     (int)afterSavedType, (int)chosenType,
                                     inCamRollRel ? @"YES" : @"NO",
                                     inSyncedRel ? @"YES" : @"NO",
                                     camRollExcluded ? @"YES" : @"NO"];
                }
            } else {
                attemptReason = saveErr
                    ? [NSString stringWithFormat:@"CoreData save error (%@:%ld): %@", saveErr.domain, (long)saveErr.code, saveErr.localizedDescription ?: @""]
                    : @"CoreData save returned NO";
            }
        });

        if (!ran) {
            lastReason = @"PLPhotoLibrary unavailable inside assetsd";
            break;
        }
        if (attemptOk) {
            moved = YES;
            break;
        }
        lastReason = attemptReason;
        if (attempt + 1 < 5) {
            usleep(120000);
        }
    }

    if (moved) {
        PhotosHelperLog([NSString stringWithFormat:@"Moved asset %@ -> synced album '%@' (savedAssetType=%d, camRollExcluded=%@)",
                         assetUrlStr, albumName, (int)afterSavedType, camRollExcluded ? @"YES" : @"NO"]);
        return @{
            @"id": reqId,
            @"ok": @YES,
            @"album": albumName,
            @"savedAssetType": @(afterSavedType),
            @"camRollExcluded": @(camRollExcluded)
        };
    }

    PhotosHelperLog([NSString stringWithFormat:@"Failed moving asset %@ -> synced album '%@': %@",
                     assetUrlStr, albumName, lastReason]);
    return @{
        @"id": reqId,
        @"ok": @NO,
        @"error": lastReason
    };
}

static NSDictionary *HandleListOp(NSString *reqId) {
    NSMutableArray *result = [[NSMutableArray alloc] init];
    __block NSString *errMsg = nil;

    BOOL ran = RunLibraryTransaction(^(id pl, NSManagedObjectContext *moc) {
        (void)pl;
        if (!moc) {
            errMsg = @"managedObjectContext is nil inside assetsd";
            return;
        }
        NSEntityDescription *albumEnt = FindAlbumEntity(moc);
        if (!albumEnt) {
            errMsg = @"Album CoreData entity unavailable";
            return;
        }
        NSFetchRequest *req = [[NSFetchRequest alloc] init];
        req.entity = albumEnt;
        req.predicate = [NSPredicate predicateWithFormat:@"kind == %d", 1550];
        NSError *fetchErr = nil;
        NSArray *albums = [moc executeFetchRequest:req error:&fetchErr];
        if (fetchErr || !albums) {
            errMsg = fetchErr ? fetchErr.localizedDescription : @"Fetch returned nil";
            return;
        }
        NSDictionary *attrs = albumEnt.attributesByName;
        NSDictionary *rels = albumEnt.relationshipsByName;
        for (id obj in albums) {
            if (![obj isKindOfClass:[NSManagedObject class]]) continue;
            NSManagedObject *alb = (NSManagedObject *)obj;
            id titleVal = [alb valueForKey:@"title"];
            NSString *title = [titleVal isKindOfClass:[NSString class]] ? (NSString *)titleVal : @"";
            title = [title stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (title.length == 0) continue;

            NSString *albId = attrs[@"uuid"] ? UuidStringFromObject([alb valueForKey:@"uuid"]) : @"";
            if (albId.length == 0) {
                NSURL *uri = [[alb objectID] URIRepresentation];
                albId = uri ? (uri.absoluteString ?: @"") : @"";
            }

            long long count = 0;
            if (rels[@"assets"]) {
                id assetsRel = [alb valueForKey:@"assets"];
                if ([assetsRel respondsToSelector:@selector(count)]) {
                    count = (long long)[assetsRel count];
                }
            } else if (attrs[@"cachedCount"]) {
                id cc = [alb valueForKey:@"cachedCount"];
                if ([cc respondsToSelector:@selector(longLongValue)]) {
                    count = [cc longLongValue];
                }
            }
            [result addObject:@{
                @"id": albId,
                @"name": title,
                @"count": @(count)
            }];
        }
    });

    if (!ran) {
        return @{@"id": reqId, @"ok": @NO, @"error": @"PLPhotoLibrary unavailable inside assetsd"};
    }
    if (errMsg) {
        return @{@"id": reqId, @"ok": @NO, @"error": errMsg};
    }

    [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSString *na = a[@"name"] ?: @"";
        NSString *nb = b[@"name"] ?: @"";
        return [na localizedStandardCompare:nb];
    }];

    return @{@"id": reqId, @"ok": @YES, @"albums": result};
}

static NSDictionary *HandleDeleteOp(NSString *reqId, NSDictionary *req) {
    NSString *cleanId = [req[@"albumId"] isKindOfClass:[NSString class]]
        ? [req[@"albumId"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
        : @"";
    NSString *cleanName = [req[@"albumName"] isKindOfClass:[NSString class]]
        ? [req[@"albumName"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
        : @"";
    if (cleanId.length == 0 && cleanName.length == 0) {
        return @{@"id": reqId, @"ok": @NO, @"error": @"Missing album id or name"};
    }

    SEL deleteImagesSel = NSSelectorFromString(@"deleteImages:");
    SEL mainFileUrlSel = NSSelectorFromString(@"mainFileURL");
    SEL pathForOrigSel = NSSelectorFromString(@"pathForOriginalFile");

    __block BOOL ok = NO;
    __block NSString *errMsg = @"";
    __block NSString *deletedName = cleanName;
    __block long long deletedAssets = 0;
    __block NSMutableSet *filesToUnlink = [[NSMutableSet alloc] init];

    BOOL ran = RunLibraryTransaction(^(id pl, NSManagedObjectContext *moc) {
        if (!moc) {
            errMsg = @"managedObjectContext is nil inside assetsd";
            return;
        }
        NSEntityDescription *albumEnt = FindAlbumEntity(moc);
        if (!albumEnt) {
            errMsg = @"Album CoreData entity unavailable";
            return;
        }

        NSManagedObject *targetAlbum = nil;
        NSAttributeDescription *uuidAttr = albumEnt.attributesByName[@"uuid"];
        if (cleanId.length > 0 && uuidAttr) {
            id queryVal = UuidValueForAttribute(uuidAttr, cleanId);
            if (queryVal) {
                NSFetchRequest *fetchReq = [[NSFetchRequest alloc] init];
                fetchReq.entity = albumEnt;
                fetchReq.fetchLimit = 1;
                if (uuidAttr.attributeType == NSStringAttributeType) {
                    fetchReq.predicate = [NSPredicate predicateWithFormat:@"kind == %d AND uuid ==[c] %@", 1550, queryVal];
                } else {
                    fetchReq.predicate = [NSPredicate predicateWithFormat:@"kind == %d AND uuid == %@", 1550, queryVal];
                }
                NSError *fetchErr = nil;
                NSArray *found = [moc executeFetchRequest:fetchReq error:&fetchErr];
                if (!fetchErr && found.count > 0 && [found[0] isKindOfClass:[NSManagedObject class]]) {
                    targetAlbum = (NSManagedObject *)found[0];
                }
            }
        }
        if (!targetAlbum && cleanName.length > 0) {
            NSFetchRequest *fetchReq = [[NSFetchRequest alloc] init];
            fetchReq.entity = albumEnt;
            fetchReq.fetchLimit = 1;
            fetchReq.predicate = [NSPredicate predicateWithFormat:@"kind == %d AND title == %@", 1550, cleanName];
            NSError *fetchErr = nil;
            NSArray *found = [moc executeFetchRequest:fetchReq error:&fetchErr];
            if (!fetchErr && found.count > 0 && [found[0] isKindOfClass:[NSManagedObject class]]) {
                targetAlbum = (NSManagedObject *)found[0];
            }
        }
        if (!targetAlbum) {
            errMsg = @"Synced photo folder not found";
            return;
        }

        id tVal = [targetAlbum valueForKey:@"title"];
        if ([tVal isKindOfClass:[NSString class]] && ((NSString *)tVal).length > 0) {
            deletedName = (NSString *)tVal;
        }

        NSMutableArray *assetsCopy = [NSMutableArray array];
        if (targetAlbum.entity.relationshipsByName[@"assets"]) {
            id assetsRel = [targetAlbum valueForKey:@"assets"];
            if ([assetsRel isKindOfClass:[NSOrderedSet class]]) {
                [assetsCopy addObjectsFromArray:[(NSOrderedSet *)assetsRel array]];
            } else if ([assetsRel isKindOfClass:[NSSet class]]) {
                [assetsCopy addObjectsFromArray:[(NSSet *)assetsRel allObjects]];
            } else if ([assetsRel isKindOfClass:[NSArray class]]) {
                [assetsCopy addObjectsFromArray:(NSArray *)assetsRel];
            }
        }

        NSMutableArray *syncedAssetsToDelete = [NSMutableArray array];
        for (id obj in assetsCopy) {
            if (![obj isKindOfClass:[NSManagedObject class]]) continue;
            NSManagedObject *asset = (NSManagedObject *)obj;
            NSDictionary *aAttrs = asset.entity.attributesByName;
            // Safety guard: NEVER delete Camera Roll assets (savedAssetType 3 or 256)
            if (!aAttrs[@"savedAssetType"]) continue;
            id savedTypeVal = [asset valueForKey:@"savedAssetType"];
            if (![savedTypeVal respondsToSelector:@selector(intValue)]) continue;
            int st = [savedTypeVal intValue];
            if (st == 3 || st == 256) {
                continue;
            }
            [syncedAssetsToDelete addObject:asset];

            NSString *filePath = nil;
            if ([asset respondsToSelector:mainFileUrlSel]) {
                id urlObj = ((id (*)(id, SEL))[asset methodForSelector:mainFileUrlSel])(asset, mainFileUrlSel);
                if ([urlObj isKindOfClass:[NSURL class]]) {
                    filePath = [(NSURL *)urlObj path];
                }
            }
            if ((!filePath || filePath.length == 0) && [asset respondsToSelector:pathForOrigSel]) {
                id pathObj = ((id (*)(id, SEL))[asset methodForSelector:pathForOrigSel])(asset, pathForOrigSel);
                if ([pathObj isKindOfClass:[NSString class]]) {
                    filePath = (NSString *)pathObj;
                }
            }
            if ((!filePath || filePath.length == 0) && aAttrs[@"directory"] && aAttrs[@"filename"]) {
                id dObj = [asset valueForKey:@"directory"];
                id fObj = [asset valueForKey:@"filename"];
                if ([dObj isKindOfClass:[NSString class]] && [fObj isKindOfClass:[NSString class]] &&
                    ((NSString *)dObj).length > 0 && ((NSString *)fObj).length > 0) {
                    NSString *joined = [(NSString *)dObj stringByAppendingPathComponent:(NSString *)fObj];
                    filePath = [joined hasPrefix:@"/"] ? joined : [@"/var/mobile/Media" stringByAppendingPathComponent:joined];
                }
            }
            if (filePath && ([filePath hasPrefix:@"/var/mobile/Media/DCIM/"] ||
                             [filePath hasPrefix:@"/var/mobile/Media/PhotoData/Sync/"])) {
                [filesToUnlink addObject:filePath];
            }
        }

        deletedAssets = (long long)syncedAssetsToDelete.count;
        if (syncedAssetsToDelete.count > 0) {
            if ([pl respondsToSelector:deleteImagesSel]) {
                ((void (*)(id, SEL, id))[pl methodForSelector:deleteImagesSel])(pl, deleteImagesSel, syncedAssetsToDelete);
            } else {
                for (NSManagedObject *asset in syncedAssetsToDelete) {
                    [moc deleteObject:asset];
                }
            }
        }

        AttachAlbumToAllRootLists(pl, moc, targetAlbum, YES);
        [moc deleteObject:targetAlbum];

        NSError *saveErr = nil;
        if (![moc hasChanges] || ([moc save:&saveErr] && !saveErr)) {
            ok = YES;
        } else {
            errMsg = saveErr
                ? [NSString stringWithFormat:@"CoreData save error (%@:%ld): %@", saveErr.domain, (long)saveErr.code, saveErr.localizedDescription ?: @""]
                : @"CoreData save returned NO";
        }
    });

    if (!ran) {
        return @{@"id": reqId, @"ok": @NO, @"error": @"PLPhotoLibrary unavailable inside assetsd"};
    }

    long long unlinkedFiles = 0;
    if (ok) {
        for (NSString *p in filesToUnlink) {
            const char *cpath = [p UTF8String];
            if (cpath && access(cpath, F_OK) == 0) {
                if (unlink(cpath) == 0) {
                    unlinkedFiles++;
                }
            }
        }
        PhotosHelperLog([NSString stringWithFormat:@"Deleted synced album '%@' (assets=%lld, files=%lld)",
                         deletedName, deletedAssets, unlinkedFiles]);
        return @{
            @"id": reqId,
            @"ok": @YES,
            @"name": deletedName ?: @"",
            @"deletedAssets": @(deletedAssets),
            @"deletedFiles": @(unlinkedFiles)
        };
    }

    PhotosHelperLog([NSString stringWithFormat:@"Failed deleting synced album '%@' (id='%@'): %@",
                     cleanName, cleanId, errMsg]);
    return @{@"id": reqId, @"ok": @NO, @"error": errMsg.length > 0 ? errMsg : @"Failed to delete synced photo folder"};
}

static void HandlePhotosIpcRequest(void) {
    NSDictionary *req = [NSDictionary dictionaryWithContentsOfFile:kReqPlistPath];
    if (!req || ![req isKindOfClass:[NSDictionary class]]) {
        return;
    }

    NSString *reqId = [req[@"id"] isKindOfClass:[NSString class]] ? req[@"id"] : @"";
    if (reqId.length == 0) {
        return;
    }
    if (gLastProcessedReqId && [gLastProcessedReqId isEqualToString:reqId]) {
        return;
    }
    gLastProcessedReqId = [reqId copy];
    unlink([kReqPlistPath UTF8String]);

    NSString *op = [req[@"op"] isKindOfClass:[NSString class]] ? req[@"op"] : @"";
    NSDictionary *resp = nil;
    if ([op isEqualToString:@"move"]) {
        resp = HandleMoveOp(reqId, req);
    } else if ([op isEqualToString:@"list"]) {
        resp = HandleListOp(reqId);
    } else if ([op isEqualToString:@"delete"]) {
        resp = HandleDeleteOp(reqId, req);
    } else {
        resp = @{@"id": reqId, @"ok": @NO, @"error": [NSString stringWithFormat:@"Unknown op: %@", op]};
    }

    EnsureIpcDir();
    [resp writeToFile:kRespPlistPath atomically:YES];
    notify_post(kNotifyPhotosResp);
}

static NSDictionary *ConsumePendingDeepLinkForApp(NSString *expectedApp) {
    if (!expectedApp || expectedApp.length == 0) return nil;
    NSArray *paths = @[kDeepLinkPlistPath, kFallbackDeepLinkPlistPath];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSDictionary *matched = nil;

    for (NSString *path in paths) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if (!dict || ![dict isKindOfClass:[NSDictionary class]]) continue;
        NSString *app = [dict[@"app"] isKindOfClass:[NSString class]] ? dict[@"app"] : @"";
        if (![app isEqualToString:expectedApp]) continue;
        double ts = [dict[@"ts"] respondsToSelector:@selector(doubleValue)] ? [dict[@"ts"] doubleValue] : 0;
        if (ts > 0 && fabs(now - ts) <= 30.0) {
            matched = dict;
            break;
        }
        // Stale entry for this app: remove it
        unlink([path UTF8String]);
    }

    if (matched) {
        for (NSString *path in paths) {
            NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
            if ([dict isKindOfClass:[NSDictionary class]] &&
                [dict[@"app"] isKindOfClass:[NSString class]] &&
                [dict[@"app"] isEqualToString:expectedApp]) {
                unlink([path UTF8String]);
            }
        }
    }
    return matched;
}

static void ClearPendingDeepLinkForApp(NSString *expectedApp) {
    if (!expectedApp || expectedApp.length == 0) return;
    NSArray *paths = @[kDeepLinkPlistPath, kFallbackDeepLinkPlistPath];
    for (NSString *path in paths) {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if ([dict isKindOfClass:[NSDictionary class]] &&
            [dict[@"app"] isKindOfClass:[NSString class]] &&
            [dict[@"app"] isEqualToString:expectedApp]) {
            unlink([path UTF8String]);
        }
    }
}

// --- MobileSlideShow (Photos.app) Deep-Link Navigation (Zero UIKit Static Linkage) ---

static NSManagedObject *FindAlbumByTitleForNavigation(NSString *albumName) {
    if (!albumName || albumName.length == 0) return nil;
    id pl = GetPhotoLibraryInstance();
    if (!pl) return nil;
    SEL mocSel = NSSelectorFromString(@"managedObjectContext");
    if (![pl respondsToSelector:mocSel]) return nil;
    NSManagedObjectContext *moc = ((id (*)(id, SEL))[pl methodForSelector:mocSel])(pl, mocSel);
    if (!moc || ![moc isKindOfClass:[NSManagedObjectContext class]]) return nil;

    NSEntityDescription *albumEnt = FindAlbumEntity(moc);

    // Special sentinel for Camera Roll (loose photo uploads)
    if ([albumName isEqualToString:@"__camera_roll__"]) {
        NSArray *selectors = @[@"savedPhotosAlbum", @"cameraRollAlbum", @"allPhotosAlbum"];
        for (NSString *selName in selectors) {
            SEL sel = NSSelectorFromString(selName);
            if ([pl respondsToSelector:sel]) {
                id obj = ((id (*)(id, SEL))[pl methodForSelector:sel])(pl, sel);
                if (obj) {
                    return (NSManagedObject *)obj;
                }
            }
        }
        if (albumEnt) {
            NSFetchRequest *crReq = [[NSFetchRequest alloc] init];
            crReq.entity = albumEnt;
            crReq.fetchLimit = 1;
            crReq.predicate = [NSPredicate predicateWithFormat:@"kind == %d OR kind == %d", 1000, 1613];
            NSError *crErr = nil;
            NSArray *crRes = [moc executeFetchRequest:crReq error:&crErr];
            if (!crErr && crRes.count > 0 && [crRes[0] isKindOfClass:[NSManagedObject class]]) {
                return (NSManagedObject *)crRes[0];
            }
        }
        return nil;
    }

    if (!albumEnt) return nil;

    // Prefer independent synced album (kind=1550) first
    NSFetchRequest *req1 = [[NSFetchRequest alloc] init];
    req1.entity = albumEnt;
    req1.fetchLimit = 1;
    req1.predicate = [NSPredicate predicateWithFormat:@"kind == %d AND title == %@", 1550, albumName];
    NSError *err1 = nil;
    NSArray *res1 = [moc executeFetchRequest:req1 error:&err1];
    if (!err1 && res1.count > 0 && [res1[0] isKindOfClass:[NSManagedObject class]]) {
        return (NSManagedObject *)res1[0];
    }

    // Fallback to any album matching title
    NSFetchRequest *req2 = [[NSFetchRequest alloc] init];
    req2.entity = albumEnt;
    req2.fetchLimit = 1;
    req2.predicate = [NSPredicate predicateWithFormat:@"title == %@", albumName];
    NSError *err2 = nil;
    NSArray *res2 = [moc executeFetchRequest:req2 error:&err2];
    if (!err2 && res2.count > 0 && [res2[0] isKindOfClass:[NSManagedObject class]]) {
        return (NSManagedObject *)res2[0];
    }
    return nil;
}

static id FindKeyWindowRootViewController(void) {
    Class appClass = objc_getClass("UIApplication");
    if (!appClass) return nil;
    SEL sharedSel = NSSelectorFromString(@"sharedApplication");
    if (![appClass respondsToSelector:sharedSel]) return nil;
    id app = ((id (*)(id, SEL))[appClass methodForSelector:sharedSel])(appClass, sharedSel);
    if (!app) return nil;

    id window = nil;
    SEL keyWinSel = NSSelectorFromString(@"keyWindow");
    if ([app respondsToSelector:keyWinSel]) {
        window = ((id (*)(id, SEL))[app methodForSelector:keyWinSel])(app, keyWinSel);
    }
    if (!window) {
        SEL winsSel = NSSelectorFromString(@"windows");
        if ([app respondsToSelector:winsSel]) {
            NSArray *wins = ((id (*)(id, SEL))[app methodForSelector:winsSel])(app, winsSel);
            if ([wins isKindOfClass:[NSArray class]] && wins.count > 0) {
                window = wins[0];
            }
        }
    }
    if (!window) return nil;

    SEL rootSel = NSSelectorFromString(@"rootViewController");
    if ([window respondsToSelector:rootSel]) {
        return ((id (*)(id, SEL))[window methodForSelector:rootSel])(window, rootSel);
    }
    return nil;
}

static id FindChildControllerMatching(id vc, BOOL (^predicate)(id candidate)) {
    if (!vc || !predicate) return nil;
    if (predicate(vc)) return vc;

    SEL vcsSel = NSSelectorFromString(@"viewControllers");
    if ([vc respondsToSelector:vcsSel]) {
        NSArray *list = ((id (*)(id, SEL))[vc methodForSelector:vcsSel])(vc, vcsSel);
        if ([list isKindOfClass:[NSArray class]]) {
            for (id child in list) {
                id found = FindChildControllerMatching(child, predicate);
                if (found) return found;
            }
        }
    }

    SEL childSel = NSSelectorFromString(@"childViewControllers");
    if ([vc respondsToSelector:childSel]) {
        NSArray *list = ((id (*)(id, SEL))[vc methodForSelector:childSel])(vc, childSel);
        if ([list isKindOfClass:[NSArray class]]) {
            for (id child in list) {
                id found = FindChildControllerMatching(child, predicate);
                if (found) return found;
            }
        }
    }

    return nil;
}

static BOOL NavigateToPendingAlbumAttempt(NSString *albumName) {
    if (!albumName || albumName.length == 0) return NO;

    NSManagedObject *album = FindAlbumByTitleForNavigation(albumName);
    if (!album) {
        PhotosHelperLog([NSString stringWithFormat:@"Deep-link album not found yet: '%@'", albumName]);
        return NO;
    }

    id rootVC = FindKeyWindowRootViewController();
    if (!rootVC) {
        PhotosHelperLog(@"Deep-link rootViewController unavailable yet");
        return NO;
    }

    // Path 1: Direct PUTabbedLibraryViewController API if present
    SEL navAlbumSel = NSSelectorFromString(@"navigateToAlbum:animated:completion:");
    if ([rootVC respondsToSelector:navAlbumSel]) {
        ((void (*)(id, SEL, id, BOOL, id))[rootVC methodForSelector:navAlbumSel])(rootVC, navAlbumSel, album, YES, nil);
        PhotosHelperLog([NSString stringWithFormat:@"Deep-linked via navigateToAlbum:animated:completion: -> '%@'", albumName]);
        return YES;
    }

    // Path 2: Select Albums tab (UITabBarController / UINavigationController) and push album
    SEL vcsSel = NSSelectorFromString(@"viewControllers");
    SEL setSelIdxSel = NSSelectorFromString(@"setSelectedIndex:");
    SEL popRootSel = NSSelectorFromString(@"popToRootViewControllerAnimated:");
    SEL pushAlbumSel = NSSelectorFromString(@"pushAlbum:animated:");
    SEL newGridSel = NSSelectorFromString(@"newGridViewControllerForAlbum:");
    SEL pushVCSel = NSSelectorFromString(@"pushViewController:animated:");
    SEL specSel = NSSelectorFromString(@"spec");
    SEL gridSpecSel = NSSelectorFromString(@"gridViewControllerSpec");
    SEL setAlbumSel = NSSelectorFromString(@"setAlbum:");

    Class albumListClass = objc_getClass("PUAlbumListViewController");
    Class absAlbumListClass = objc_getClass("PUAbstractAlbumListViewController");
    Class navClass = objc_getClass("UINavigationController");

    BOOL (^isAlbumListVC)(id) = ^BOOL(id c) {
        if (!c) return NO;
        if (albumListClass && [c isKindOfClass:albumListClass]) return YES;
        if (absAlbumListClass && [c isKindOfClass:absAlbumListClass]) return YES;
        if ([c respondsToSelector:pushAlbumSel] || [c respondsToSelector:newGridSel]) return YES;
        return NO;
    };

    id tabVC = FindChildControllerMatching(rootVC, ^BOOL(id c) {
        return [c respondsToSelector:setSelIdxSel] && [c respondsToSelector:vcsSel];
    });

    id targetNav = nil;
    id albumListVC = nil;
    if (tabVC) {
        NSArray *tabs = ((id (*)(id, SEL))[tabVC methodForSelector:vcsSel])(tabVC, vcsSel);
        if ([tabs isKindOfClass:[NSArray class]]) {
            for (NSUInteger i = 0; i < tabs.count; i++) {
                id tab = tabs[i];
                id foundList = FindChildControllerMatching(tab, isAlbumListVC);
                if (foundList) {
                    albumListVC = foundList;
                    targetNav = (navClass && [tab isKindOfClass:navClass]) ? tab : nil;
                    ((void (*)(id, SEL, NSUInteger))[tabVC methodForSelector:setSelIdxSel])(tabVC, setSelIdxSel, i);
                    break;
                }
            }
        }
    }

    if (!albumListVC) {
        albumListVC = FindChildControllerMatching(rootVC, isAlbumListVC);
    }
    if (!targetNav && albumListVC) {
        SEL navPropSel = NSSelectorFromString(@"navigationController");
        if ([albumListVC respondsToSelector:navPropSel]) {
            targetNav = ((id (*)(id, SEL))[albumListVC methodForSelector:navPropSel])(albumListVC, navPropSel);
        }
    }

    if (targetNav && [targetNav respondsToSelector:popRootSel]) {
        ((id (*)(id, SEL, BOOL))[targetNav methodForSelector:popRootSel])(targetNav, popRootSel, NO);
    }

    if (albumListVC && [albumListVC respondsToSelector:pushAlbumSel]) {
        ((void (*)(id, SEL, id, BOOL))[albumListVC methodForSelector:pushAlbumSel])(albumListVC, pushAlbumSel, album, YES);
        PhotosHelperLog([NSString stringWithFormat:@"Deep-linked via pushAlbum:animated: -> '%@'", albumName]);
        return YES;
    }

    if (albumListVC && targetNav && [albumListVC respondsToSelector:newGridSel] && [targetNav respondsToSelector:pushVCSel]) {
        id gridVC = ((id (*)(id, SEL, id))[albumListVC methodForSelector:newGridSel])(albumListVC, newGridSel, album);
        if (gridVC) {
            ((void (*)(id, SEL, id, BOOL))[targetNav methodForSelector:pushVCSel])(targetNav, pushVCSel, gridVC, YES);
            PhotosHelperLog([NSString stringWithFormat:@"Deep-linked via newGridViewControllerForAlbum: -> '%@'", albumName]);
            return YES;
        }
    }

    // Path 3: Construct PUPhotosAlbumViewController with gridViewControllerSpec
    Class gridClass = objc_getClass("PUPhotosAlbumViewController");
    if (gridClass && targetNav && [targetNav respondsToSelector:pushVCSel]) {
        id gridSpec = nil;
        if (albumListVC && [albumListVC respondsToSelector:specSel]) {
            id listSpec = ((id (*)(id, SEL))[albumListVC methodForSelector:specSel])(albumListVC, specSel);
            if (listSpec && [listSpec respondsToSelector:gridSpecSel]) {
                gridSpec = ((id (*)(id, SEL))[listSpec methodForSelector:gridSpecSel])(listSpec, gridSpecSel);
            }
        }
        SEL initSpecSel = NSSelectorFromString(@"initWithSpec:");
        id gridVC = nil;
        if (gridSpec && [gridClass instancesRespondToSelector:initSpecSel]) {
            gridVC = ((id (*)(id, SEL, id))[gridClass instanceMethodForSelector:initSpecSel])(
                [gridClass alloc], initSpecSel, gridSpec);
        }
        if (!gridVC) {
            gridVC = [[gridClass alloc] init];
        }
        if (gridVC && [gridVC respondsToSelector:setAlbumSel]) {
            ((void (*)(id, SEL, id))[gridVC methodForSelector:setAlbumSel])(gridVC, setAlbumSel, album);
            ((void (*)(id, SEL, id, BOOL))[targetNav methodForSelector:pushVCSel])(targetNav, pushVCSel, gridVC, YES);
            PhotosHelperLog([NSString stringWithFormat:@"Deep-linked via PUPhotosAlbumViewController -> '%@'", albumName]);
            return YES;
        }
    }

    PhotosHelperLog([NSString stringWithFormat:@"Deep-link navigation failed for '%@' (albumListVC=%@ targetNav=%@)",
                     albumName, albumListVC ? @"yes" : @"no", targetNav ? @"yes" : @"no"]);
    return NO;
}

static void SchedulePendingAlbumNavigation(void) {
    NSString *target = gPendingTargetAlbumName;
    if (!target || target.length == 0) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gPendingTargetAlbumName || ![gPendingTargetAlbumName isEqualToString:target]) return;
        if (NavigateToPendingAlbumAttempt(target)) {
            gPendingTargetAlbumName = nil;
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!gPendingTargetAlbumName || ![gPendingTargetAlbumName isEqualToString:target]) return;
            if (NavigateToPendingAlbumAttempt(target)) {
                gPendingTargetAlbumName = nil;
                return;
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (!gPendingTargetAlbumName || ![gPendingTargetAlbumName isEqualToString:target]) return;
                if (NavigateToPendingAlbumAttempt(target)) {
                    gPendingTargetAlbumName = nil;
                }
            });
        });
    });
}

static void CheckPendingPhotosDeepLinkFromIPC(void) {
    NSDictionary *pending = ConsumePendingDeepLinkForApp(@"photos");
    if (!pending) return;
    NSString *album = [pending[@"album"] isKindOfClass:[NSString class]] ? pending[@"album"] : @"";
    album = [album stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (album.length == 0) {
        album = @"__camera_roll__";
    }
    gPendingTargetAlbumName = [album copy];
    PhotosHelperLog([NSString stringWithFormat:@"Consumed IPC deep-link for Photos album '%@'", gPendingTargetAlbumName]);
    SchedulePendingAlbumNavigation();
}

static BOOL HandlePhotosDeepLinkURL(id urlObj) {
    if (!urlObj || ![urlObj isKindOfClass:[NSURL class]]) return NO;
    NSURL *url = (NSURL *)urlObj;
    NSString *scheme = [url.scheme lowercaseString] ?: @"";
    if (![scheme isEqualToString:@"photos-redirect"]) return NO;

    NSString *albumName = ParseQueryParam(url.query ?: @"", @"transferAlbum");
    albumName = [albumName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (albumName.length == 0) return NO;

    ClearPendingDeepLinkForApp(@"photos");
    gPendingTargetAlbumName = [albumName copy];
    PhotosHelperLog([NSString stringWithFormat:@"Received deep-link for album '%@'", gPendingTargetAlbumName]);
    SchedulePendingAlbumNavigation();
    return YES;
}

static BOOL hook_PhotosApp_openURLSourceAnnotation(id self, SEL _cmd, id app, id url, id sourceApp, id annotation) {
    if (HandlePhotosDeepLinkURL(url)) {
        return YES;
    }
    return orig_PhotosApp_openURLSourceAnnotation
        ? orig_PhotosApp_openURLSourceAnnotation(self, _cmd, app, url, sourceApp, annotation)
        : NO;
}

static BOOL hook_PhotosApp_handleOpenURL(id self, SEL _cmd, id app, id url) {
    if (HandlePhotosDeepLinkURL(url)) {
        return YES;
    }
    return orig_PhotosApp_handleOpenURL
        ? orig_PhotosApp_handleOpenURL(self, _cmd, app, url)
        : NO;
}

static BOOL hook_PhotosApp_didFinishLaunchingWithOptions(id self, SEL _cmd, id app, id launchOptions) {
    BOOL res = orig_PhotosApp_didFinishLaunchingWithOptions
        ? orig_PhotosApp_didFinishLaunchingWithOptions(self, _cmd, app, launchOptions)
        : YES;
    BOOL handledUrl = NO;
    if ([launchOptions isKindOfClass:[NSDictionary class]]) {
        id launchUrl = ((NSDictionary *)launchOptions)[@"UIApplicationLaunchOptionsURLKey"];
        if (launchUrl) {
            handledUrl = HandlePhotosDeepLinkURL(launchUrl);
        }
    }
    if (!handledUrl) {
        CheckPendingPhotosDeepLinkFromIPC();
    }
    return res;
}

static void hook_PhotosApp_applicationOpenURL(id self, SEL _cmd, id url) {
    if (HandlePhotosDeepLinkURL(url)) {
        return;
    }
    if (orig_PhotosApp_applicationOpenURL) {
        orig_PhotosApp_applicationOpenURL(self, _cmd, url);
    }
}

static void hook_PhotosApp_didBecomeActive(id self, SEL _cmd, id app) {
    if (orig_PhotosApp_didBecomeActive) {
        orig_PhotosApp_didBecomeActive(self, _cmd, app);
    }
    CheckPendingPhotosDeepLinkFromIPC();
    if (gPendingTargetAlbumName && gPendingTargetAlbumName.length > 0) {
        SchedulePendingAlbumNavigation();
    }
}

static void InstallPhotosAppDeepLinkHooks(void) {
    NSArray *candidateClasses = @[@"PLPhotosApplication", @"PhotosApplication"];
    NSMutableSet *hooked = [NSMutableSet set];

    SEL openUrlSel = NSSelectorFromString(@"application:openURL:sourceApplication:annotation:");
    SEL handleUrlSel = NSSelectorFromString(@"application:handleOpenURL:");
    SEL finishLaunchSel = NSSelectorFromString(@"application:didFinishLaunchingWithOptions:");
    SEL appOpenUrlSel = NSSelectorFromString(@"applicationOpenURL:");
    SEL activeSel = NSSelectorFromString(@"applicationDidBecomeActive:");

    for (NSString *clsName in candidateClasses) {
        Class cls = objc_getClass([clsName UTF8String]);
        if (!cls || [hooked containsObject:NSStringFromClass(cls)]) continue;
        [hooked addObject:NSStringFromClass(cls)];

        if (class_getInstanceMethod(cls, openUrlSel)) {
            if (!orig_PhotosApp_openURLSourceAnnotation) {
                MSHookMessageEx(cls, openUrlSel, (IMP)hook_PhotosApp_openURLSourceAnnotation, (IMP *)&orig_PhotosApp_openURLSourceAnnotation);
            }
        }
        if (class_getInstanceMethod(cls, handleUrlSel)) {
            if (!orig_PhotosApp_handleOpenURL) {
                MSHookMessageEx(cls, handleUrlSel, (IMP)hook_PhotosApp_handleOpenURL, (IMP *)&orig_PhotosApp_handleOpenURL);
            }
        }
        if (class_getInstanceMethod(cls, finishLaunchSel)) {
            if (!orig_PhotosApp_didFinishLaunchingWithOptions) {
                MSHookMessageEx(cls, finishLaunchSel, (IMP)hook_PhotosApp_didFinishLaunchingWithOptions, (IMP *)&orig_PhotosApp_didFinishLaunchingWithOptions);
            }
        }
        if (class_getInstanceMethod(cls, appOpenUrlSel)) {
            if (!orig_PhotosApp_applicationOpenURL) {
                MSHookMessageEx(cls, appOpenUrlSel, (IMP)hook_PhotosApp_applicationOpenURL, (IMP *)&orig_PhotosApp_applicationOpenURL);
            }
        }
        if (class_getInstanceMethod(cls, activeSel)) {
            if (!orig_PhotosApp_didBecomeActive) {
                MSHookMessageEx(cls, activeSel, (IMP)hook_PhotosApp_didBecomeActive, (IMP *)&orig_PhotosApp_didBecomeActive);
            }
        }
    }

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:@"UIApplicationDidBecomeActiveNotification"
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        (void)note;
        CheckPendingPhotosDeepLinkFromIPC();
        if (gPendingTargetAlbumName && gPendingTargetAlbumName.length > 0) {
            SchedulePendingAlbumNavigation();
        }
    }];
    PhotosHelperLog(@"Installed MobileSlideShow deep-link hooks");
}

// --- Videos.app (com.apple.videos) Deep-Link Playback (Zero UIKit/MediaPlayer Static Linkage) ---

static void EnsureMediaPlayerLoaded(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_LAZY);
    });
}

static NSString *MediaPlayerStringSymbol(const char *symName, NSString *fallback) {
    void *ptr = dlsym(RTLD_DEFAULT, symName);
    if (ptr) {
        NSString * __unsafe_unretained *strPtr = (NSString * __unsafe_unretained *)ptr;
        if (*strPtr && [*strPtr isKindOfClass:[NSString class]]) {
            return *strPtr;
        }
    }
    return fallback;
}

static NSString *NormalizeVideoTitleKey(NSString *raw) {
    if (!raw || raw.length == 0) return @"";
    NSString *trimmed = [[raw lastPathComponent] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *stripped = [trimmed stringByDeletingPathExtension];
    if (stripped.length > 0) {
        return [stripped lowercaseString];
    }
    return [trimmed lowercaseString];
}

static NSURL *FindMediaItemAssetURLForVideoName(NSString *videoName, NSString **outMatchedTitle) {
    if (!videoName || videoName.length == 0) return nil;
    EnsureMediaPlayerLoaded();

    Class queryClass = objc_getClass("MPMediaQuery");
    if (!queryClass) {
        PhotosHelperLog(@"MPMediaQuery class unavailable inside Videos.app");
        return nil;
    }

    NSString *titleProp = MediaPlayerStringSymbol("MPMediaItemPropertyTitle", @"title");
    NSString *assetUrlProp = MediaPlayerStringSymbol("MPMediaItemPropertyAssetURL", @"assetURL");
    NSString *pidProp = MediaPlayerStringSymbol("MPMediaItemPropertyPersistentID", @"persistentID");

    SEL valueForPropSel = NSSelectorFromString(@"valueForProperty:");
    SEL itemsSel = NSSelectorFromString(@"items");

    NSString *targetStripped = NormalizeVideoTitleKey(videoName);
    NSString *targetRaw = [[[videoName lastPathComponent] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];

    NSMutableArray *queries = [NSMutableArray array];
    SEL moviesSel = NSSelectorFromString(@"moviesQuery");
    if ([queryClass respondsToSelector:moviesSel]) {
        id q = ((id (*)(id, SEL))[queryClass methodForSelector:moviesSel])(queryClass, moviesSel);
        if (q) [queries addObject:q];
    }
    SEL tvSel = NSSelectorFromString(@"tvShowsQuery");
    if ([queryClass respondsToSelector:tvSel]) {
        id q = ((id (*)(id, SEL))[queryClass methodForSelector:tvSel])(queryClass, tvSel);
        if (q) [queries addObject:q];
    }
    SEL mvSel = NSSelectorFromString(@"musicVideosQuery");
    if ([queryClass respondsToSelector:mvSel]) {
        id q = ((id (*)(id, SEL))[queryClass methodForSelector:mvSel])(queryClass, mvSel);
        if (q) [queries addObject:q];
    }
    id allQuery = [[queryClass alloc] init];
    if (allQuery) [queries addObject:allQuery];

    NSURL *bestUrl = nil;
    NSString *bestTitle = nil;
    int bestRank = 0; // 3=exact stripped/raw, 2=prefix/contains, 1=fallback latest movie
    unsigned long long bestPid = 0;

    for (NSUInteger qi = 0; qi < queries.count; qi++) {
        id query = queries[qi];
        if (![query respondsToSelector:itemsSel]) continue;
        NSArray *items = ((id (*)(id, SEL))[query methodForSelector:itemsSel])(query, itemsSel);
        if (![items isKindOfClass:[NSArray class]]) continue;

        for (id item in items) {
            if (![item respondsToSelector:valueForPropSel]) continue;
            id urlVal = ((id (*)(id, SEL, id))[item methodForSelector:valueForPropSel])(item, valueForPropSel, assetUrlProp);
            if (![urlVal isKindOfClass:[NSURL class]]) continue;
            id titleVal = ((id (*)(id, SEL, id))[item methodForSelector:valueForPropSel])(item, valueForPropSel, titleProp);
            NSString *title = [titleVal isKindOfClass:[NSString class]] ? (NSString *)titleVal : @"";
            NSString *itemLower = [[title stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] lowercaseString];
            NSString *itemStripped = NormalizeVideoTitleKey(title);

            int rank = 0;
            if ((targetStripped.length > 0 && ([itemLower isEqualToString:targetStripped] || [itemStripped isEqualToString:targetStripped])) ||
                (targetRaw.length > 0 && [itemLower isEqualToString:targetRaw])) {
                rank = 3;
            } else if (targetStripped.length > 0 &&
                       ([itemLower rangeOfString:targetStripped].location != NSNotFound ||
                        [targetStripped rangeOfString:itemLower].location != NSNotFound)) {
                rank = 2;
            }
            if (rank == 0) continue;

            id pidVal = ((id (*)(id, SEL, id))[item methodForSelector:valueForPropSel])(item, valueForPropSel, pidProp);
            unsigned long long pid = [pidVal respondsToSelector:@selector(unsignedLongLongValue)]
                ? [pidVal unsignedLongLongValue]
                : 0;

            if (rank > bestRank || (rank == bestRank && pid >= bestPid)) {
                bestRank = rank;
                bestPid = pid;
                bestUrl = (NSURL *)urlVal;
                bestTitle = title;
            }
        }
        if (bestRank == 3) break;
    }

    if (outMatchedTitle) {
        *outMatchedTitle = bestTitle ?: @"";
    }
    return bestUrl;
}

static id FindTopmostViewController(id rootVC) {
    id current = rootVC;
    SEL presentedSel = NSSelectorFromString(@"presentedViewController");
    SEL beingDismissedSel = NSSelectorFromString(@"isBeingDismissed");
    for (int depth = 0; depth < 12 && current; depth++) {
        if (![current respondsToSelector:presentedSel]) break;
        id next = ((id (*)(id, SEL))[current methodForSelector:presentedSel])(current, presentedSel);
        if (!next) break;
        if ([next respondsToSelector:beingDismissedSel]) {
            BOOL dismissing = ((BOOL (*)(id, SEL))[next methodForSelector:beingDismissedSel])(next, beingDismissedSel);
            if (dismissing) break;
        }
        current = next;
    }
    return current;
}

static void SelectMoviesTabInVideosApp(id rootVC) {
    SEL vcsSel = NSSelectorFromString(@"viewControllers");
    SEL setSelIdxSel = NSSelectorFromString(@"setSelectedIndex:");
    id tabVC = FindChildControllerMatching(rootVC, ^BOOL(id c) {
        return [c respondsToSelector:setSelIdxSel] && [c respondsToSelector:vcsSel];
    });
    if (!tabVC) return;

    NSArray *tabs = ((id (*)(id, SEL))[tabVC methodForSelector:vcsSel])(tabVC, vcsSel);
    if (![tabs isKindOfClass:[NSArray class]] || tabs.count == 0) return;

    NSUInteger chosen = 0;
    SEL titleSel = NSSelectorFromString(@"title");
    SEL tabItemSel = NSSelectorFromString(@"tabBarItem");
    for (NSUInteger i = 0; i < tabs.count; i++) {
        id tab = tabs[i];
        NSString *t = @"";
        if ([tab respondsToSelector:tabItemSel]) {
            id item = ((id (*)(id, SEL))[tab methodForSelector:tabItemSel])(tab, tabItemSel);
            if (item && [item respondsToSelector:titleSel]) {
                id tv = ((id (*)(id, SEL))[item methodForSelector:titleSel])(item, titleSel);
                if ([tv isKindOfClass:[NSString class]]) t = (NSString *)tv;
            }
        }
        if (t.length == 0 && [tab respondsToSelector:titleSel]) {
            id tv = ((id (*)(id, SEL))[tab methodForSelector:titleSel])(tab, titleSel);
            if ([tv isKindOfClass:[NSString class]]) t = (NSString *)tv;
        }
        NSString *clsName = NSStringFromClass([tab class]) ?: @"";
        if ([t rangeOfString:@"电影"].location != NSNotFound ||
            [t rangeOfString:@"影片"].location != NSNotFound ||
            [[t lowercaseString] rangeOfString:@"movie"].location != NSNotFound ||
            [[clsName lowercaseString] rangeOfString:@"movie"].location != NSNotFound) {
            chosen = i;
            break;
        }
    }
    ((void (*)(id, SEL, NSUInteger))[tabVC methodForSelector:setSelIdxSel])(tabVC, setSelIdxSel, chosen);
}

static BOOL PresentVideoPlaybackAttempt(NSString *videoName) {
    if (!videoName || videoName.length == 0) return NO;
    EnsureMediaPlayerLoaded();

    NSString *matchedTitle = nil;
    NSURL *assetURL = FindMediaItemAssetURLForVideoName(videoName, &matchedTitle);
    if (!assetURL) {
        PhotosHelperLog([NSString stringWithFormat:@"Deep-link video not indexed in MediaLibrary yet: '%@'", videoName]);
        return NO;
    }

    id rootVC = FindKeyWindowRootViewController();
    if (!rootVC) {
        PhotosHelperLog(@"Videos.app rootViewController unavailable yet");
        return NO;
    }

    SelectMoviesTabInVideosApp(rootVC);

    Class mpvcClass = objc_getClass("MPMoviePlayerViewController");
    if (!mpvcClass) {
        PhotosHelperLog(@"MPMoviePlayerViewController class unavailable");
        return NO;
    }

    id hostVC = FindTopmostViewController(rootVC);
    if (!hostVC) return NO;

    // If an older MPMoviePlayerViewController is currently presented, dismiss it first
    if ([hostVC isKindOfClass:mpvcClass]) {
        SEL presentingSel = NSSelectorFromString(@"presentingViewController");
        SEL dismissSel = NSSelectorFromString(@"dismissViewControllerAnimated:completion:");
        id parentVC = [hostVC respondsToSelector:presentingSel]
            ? ((id (*)(id, SEL))[hostVC methodForSelector:presentingSel])(hostVC, presentingSel)
            : nil;
        if (parentVC && [parentVC respondsToSelector:dismissSel]) {
            ((void (*)(id, SEL, BOOL, id))[parentVC methodForSelector:dismissSel])(parentVC, dismissSel, NO, nil);
            hostVC = parentVC;
        }
    }

    SEL initUrlSel = NSSelectorFromString(@"initWithContentURL:");
    if (![mpvcClass instancesRespondToSelector:initUrlSel]) {
        return NO;
    }
    id playerVC = ((id (*)(id, SEL, id))[mpvcClass instanceMethodForSelector:initUrlSel])(
        [mpvcClass alloc], initUrlSel, assetURL);
    if (!playerVC) return NO;

    SEL moviePlayerSel = NSSelectorFromString(@"moviePlayer");
    id moviePlayer = [playerVC respondsToSelector:moviePlayerSel]
        ? ((id (*)(id, SEL))[playerVC methodForSelector:moviePlayerSel])(playerVC, moviePlayerSel)
        : nil;
    if (moviePlayer) {
        SEL prepareSel = NSSelectorFromString(@"prepareToPlay");
        if ([moviePlayer respondsToSelector:prepareSel]) {
            ((void (*)(id, SEL))[moviePlayer methodForSelector:prepareSel])(moviePlayer, prepareSel);
        }
    }

    SEL presentMovieSel = NSSelectorFromString(@"presentMoviePlayerViewControllerAnimated:");
    SEL presentVCSel = NSSelectorFromString(@"presentViewController:animated:completion:");
    if ([hostVC respondsToSelector:presentMovieSel]) {
        ((void (*)(id, SEL, id))[hostVC methodForSelector:presentMovieSel])(hostVC, presentMovieSel, playerVC);
    } else if ([hostVC respondsToSelector:presentVCSel]) {
        ((void (*)(id, SEL, id, BOOL, id))[hostVC methodForSelector:presentVCSel])(hostVC, presentVCSel, playerVC, YES, nil);
    } else {
        PhotosHelperLog(@"Videos.app hostVC cannot present playerVC");
        return NO;
    }

    if (moviePlayer) {
        SEL playSel = NSSelectorFromString(@"play");
        if ([moviePlayer respondsToSelector:playSel]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                ((void (*)(id, SEL))[moviePlayer methodForSelector:playSel])(moviePlayer, playSel);
            });
        }
    }

    PhotosHelperLog([NSString stringWithFormat:@"Deep-linked Videos.app player -> title='%@' url=%@",
                     matchedTitle ?: videoName, assetURL.absoluteString ?: @""]);
    return YES;
}

static void SchedulePendingVideoPlayback(void) {
    NSString *target = gPendingTargetVideoName;
    if (!target || target.length == 0) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gPendingTargetVideoName || ![gPendingTargetVideoName isEqualToString:target]) return;
        if (PresentVideoPlaybackAttempt(target)) {
            gPendingTargetVideoName = nil;
            return;
        }
        double delays[3] = { 0.45, 1.25, 2.6 };
        for (int i = 0; i < 3; i++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (!gPendingTargetVideoName || ![gPendingTargetVideoName isEqualToString:target]) return;
                if (PresentVideoPlaybackAttempt(target)) {
                    gPendingTargetVideoName = nil;
                }
            });
        }
    });
}

static void CheckPendingVideosDeepLinkFromIPC(void) {
    NSDictionary *pending = ConsumePendingDeepLinkForApp(@"videos");
    if (!pending) return;
    NSString *video = [pending[@"video"] isKindOfClass:[NSString class]] ? pending[@"video"] : @"";
    video = [video stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (video.length == 0) return;

    gPendingTargetVideoName = [video copy];
    PhotosHelperLog([NSString stringWithFormat:@"Consumed IPC deep-link for Videos file '%@'", gPendingTargetVideoName]);
    SchedulePendingVideoPlayback();
}

static BOOL HandleVideosDeepLinkURL(id urlObj) {
    if (!urlObj || ![urlObj isKindOfClass:[NSURL class]]) return NO;
    NSURL *url = (NSURL *)urlObj;
    NSString *scheme = [url.scheme lowercaseString] ?: @"";
    if (![scheme isEqualToString:@"videos"] && ![scheme isEqualToString:@"com.apple.videos"]) return NO;

    NSString *videoName = ParseQueryParam(url.query ?: @"", @"transferVideo");
    videoName = [videoName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (videoName.length == 0) return NO;

    ClearPendingDeepLinkForApp(@"videos");
    gPendingTargetVideoName = [videoName copy];
    PhotosHelperLog([NSString stringWithFormat:@"Received URL deep-link for Videos file '%@'", gPendingTargetVideoName]);
    SchedulePendingVideoPlayback();
    return YES;
}

static BOOL hook_VideosApp_openURLSourceAnnotation(id self, SEL _cmd, id app, id url, id sourceApp, id annotation) {
    if (HandleVideosDeepLinkURL(url)) {
        return YES;
    }
    return orig_VideosApp_openURLSourceAnnotation
        ? orig_VideosApp_openURLSourceAnnotation(self, _cmd, app, url, sourceApp, annotation)
        : NO;
}

static BOOL hook_VideosApp_handleOpenURL(id self, SEL _cmd, id app, id url) {
    if (HandleVideosDeepLinkURL(url)) {
        return YES;
    }
    return orig_VideosApp_handleOpenURL
        ? orig_VideosApp_handleOpenURL(self, _cmd, app, url)
        : NO;
}

static BOOL hook_VideosApp_didFinishLaunchingWithOptions(id self, SEL _cmd, id app, id launchOptions) {
    BOOL res = orig_VideosApp_didFinishLaunchingWithOptions
        ? orig_VideosApp_didFinishLaunchingWithOptions(self, _cmd, app, launchOptions)
        : YES;
    BOOL handledUrl = NO;
    if ([launchOptions isKindOfClass:[NSDictionary class]]) {
        id launchUrl = ((NSDictionary *)launchOptions)[@"UIApplicationLaunchOptionsURLKey"];
        if (launchUrl) {
            handledUrl = HandleVideosDeepLinkURL(launchUrl);
        }
    }
    if (!handledUrl) {
        CheckPendingVideosDeepLinkFromIPC();
    }
    return res;
}

static void hook_VideosApp_applicationOpenURL(id self, SEL _cmd, id url) {
    if (HandleVideosDeepLinkURL(url)) {
        return;
    }
    if (orig_VideosApp_applicationOpenURL) {
        orig_VideosApp_applicationOpenURL(self, _cmd, url);
    }
}

static void hook_VideosApp_didBecomeActive(id self, SEL _cmd, id app) {
    if (orig_VideosApp_didBecomeActive) {
        orig_VideosApp_didBecomeActive(self, _cmd, app);
    }
    CheckPendingVideosDeepLinkFromIPC();
    if (gPendingTargetVideoName && gPendingTargetVideoName.length > 0) {
        SchedulePendingVideoPlayback();
    }
}

static void InstallVideosAppDeepLinkHooks(void) {
    NSArray *candidateClasses = @[@"VideosApplication", @"VideosAppDelegate", @"VideoApplication", @"VideosRootViewController"];
    NSMutableSet *hooked = [NSMutableSet set];

    SEL openUrlSel = NSSelectorFromString(@"application:openURL:sourceApplication:annotation:");
    SEL handleUrlSel = NSSelectorFromString(@"application:handleOpenURL:");
    SEL finishLaunchSel = NSSelectorFromString(@"application:didFinishLaunchingWithOptions:");
    SEL appOpenUrlSel = NSSelectorFromString(@"applicationOpenURL:");
    SEL activeSel = NSSelectorFromString(@"applicationDidBecomeActive:");

    for (NSString *clsName in candidateClasses) {
        Class cls = objc_getClass([clsName UTF8String]);
        if (!cls || [hooked containsObject:NSStringFromClass(cls)]) continue;
        [hooked addObject:NSStringFromClass(cls)];

        if (class_getInstanceMethod(cls, openUrlSel) && !orig_VideosApp_openURLSourceAnnotation) {
            MSHookMessageEx(cls, openUrlSel, (IMP)hook_VideosApp_openURLSourceAnnotation, (IMP *)&orig_VideosApp_openURLSourceAnnotation);
        }
        if (class_getInstanceMethod(cls, handleUrlSel) && !orig_VideosApp_handleOpenURL) {
            MSHookMessageEx(cls, handleUrlSel, (IMP)hook_VideosApp_handleOpenURL, (IMP *)&orig_VideosApp_handleOpenURL);
        }
        if (class_getInstanceMethod(cls, finishLaunchSel) && !orig_VideosApp_didFinishLaunchingWithOptions) {
            MSHookMessageEx(cls, finishLaunchSel, (IMP)hook_VideosApp_didFinishLaunchingWithOptions, (IMP *)&orig_VideosApp_didFinishLaunchingWithOptions);
        }
        if (class_getInstanceMethod(cls, appOpenUrlSel) && !orig_VideosApp_applicationOpenURL) {
            MSHookMessageEx(cls, appOpenUrlSel, (IMP)hook_VideosApp_applicationOpenURL, (IMP *)&orig_VideosApp_applicationOpenURL);
        }
        if (class_getInstanceMethod(cls, activeSel) && !orig_VideosApp_didBecomeActive) {
            MSHookMessageEx(cls, activeSel, (IMP)hook_VideosApp_didBecomeActive, (IMP *)&orig_VideosApp_didBecomeActive);
        }
    }

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:@"UIApplicationDidFinishLaunchingNotification"
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        id launchUrl = [note.userInfo isKindOfClass:[NSDictionary class]]
            ? note.userInfo[@"UIApplicationLaunchOptionsURLKey"]
            : nil;
        if (!HandleVideosDeepLinkURL(launchUrl)) {
            CheckPendingVideosDeepLinkFromIPC();
        }
    }];
    [nc addObserverForName:@"UIApplicationDidBecomeActiveNotification"
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        (void)note;
        CheckPendingVideosDeepLinkFromIPC();
        if (gPendingTargetVideoName && gPendingTargetVideoName.length > 0) {
            SchedulePendingVideoPlayback();
        }
    }];

    notify_register_dispatch(kNotifyVideosOpen, &gVideosOpenWatchToken, dispatch_get_main_queue(), ^(int token) {
        (void)token;
        CheckPendingVideosDeepLinkFromIPC();
    });

    PhotosHelperLog(@"Installed Videos.app deep-link playback hooks");
}

__attribute__((constructor))
static void TransferPhotosInit(void) {
    NSString *procName = [[NSProcessInfo processInfo] processName] ?: @"";
    NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier] ?: @"";

    if ([procName isEqualToString:@"assetsd"] || [bundleId isEqualToString:@"com.apple.assetsd"]) {
        gHelperTag = @"PhotosHelper";
        EnsureIpcDir();
        if (notify_register_check(kNotifyPhotosActive, &gPhotosActiveToken) == NOTIFY_STATUS_OK) {
            notify_set_state(gPhotosActiveToken, 1);
            notify_post(kNotifyPhotosActive);
        }

        gPhotosIpcQueue = dispatch_queue_create("com.local.transfer.photos.ipc", DISPATCH_QUEUE_SERIAL);
        notify_register_dispatch(kNotifyPhotosReq, &gPhotosReqWatchToken, gPhotosIpcQueue, ^(int token) {
            (void)token;
            @autoreleasepool {
                HandlePhotosIpcRequest();
            }
        });

        PhotosHelperLog(@"Loaded inside assetsd (sandbox IPC ready at /var/mobile/Media/PhotoData/TransferIPC)");
        return;
    }

    if ([procName isEqualToString:@"MobileSlideShow"] || [bundleId isEqualToString:@"com.apple.mobileslideshow"]) {
        gHelperTag = @"PhotosDeepLink";
        InstallPhotosAppDeepLinkHooks();
        return;
    }

    if ([procName isEqualToString:@"Videos"] || [bundleId isEqualToString:@"com.apple.videos"]) {
        gHelperTag = @"VideosDeepLink";
        InstallVideosAppDeepLinkHooks();
        return;
    }
}
