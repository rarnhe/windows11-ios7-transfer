#import <Foundation/Foundation.h>
#import <CoreData/CoreData.h>
#include <notify.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>
#include <string.h>

static NSString *const kBaseDirPath = @"/var/mobile/JSCTools";
static NSString *const kDaemonLogPath = @"/var/mobile/JSCTools/daemon.log";
static NSString *const kReqPlistPath = @"/var/mobile/JSCTools/.photos_req.plist";
static NSString *const kRespPlistPath = @"/var/mobile/JSCTools/.photos_resp.plist";

static const char *kNotifyPhotosActive = "com.local.jsc.photos.active";
static const char *kNotifyPhotosReq = "com.local.jsc.photos.req";
static const char *kNotifyPhotosResp = "com.local.jsc.photos.resp";

static int gPhotosActiveToken = NOTIFY_TOKEN_INVALID;
static int gPhotosReqWatchToken = NOTIFY_TOKEN_INVALID;
static dispatch_queue_t gPhotosIpcQueue = nil;
static NSString *gLastProcessedReqId = nil;

static void PhotosHelperLog(NSString *msg) {
    if (!msg) return;
    FILE *fp = fopen([kDaemonLogPath UTF8String], "a");
    if (!fp) return;
    time_t now = time(NULL);
    struct tm tmBuf;
    localtime_r(&now, &tmBuf);
    char ts[32];
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tmBuf);
    fprintf(fp, "%s [PhotosHelper] %s\n", ts, [msg UTF8String] ?: "");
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
    NSAttributeType attrType = attr.attributeType;
    if (attrType == NSBinaryDataAttributeType) {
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
    id pl = GetPhotoLibraryInstance();
    if (!pl) return NO;

    SEL mocSel = NSSelectorFromString(@"managedObjectContext");
    if (![pl respondsToSelector:mocSel]) {
        PhotosHelperLog(@"PLPhotoLibrary missing managedObjectContext");
        return NO;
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
        return YES;
    }
    if ([pl respondsToSelector:blockSel]) {
        ((void (*)(id, SEL, id))[pl methodForSelector:blockSel])(pl, blockSel, inner);
        return YES;
    }
    inner();
    return YES;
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
    SEL setSavedTypeSel = NSSelectorFromString(@"setSavedAssetType:");
    SEL addAssetSel = NSSelectorFromString(@"addAsset:");
    SEL updateCountSel = NSSelectorFromString(@"updateCachedCount");
    SEL cameraRollSel = NSSelectorFromString(@"cameraRollAlbum");

    Class genericAlbumClass = NSClassFromString(@"PLGenericAlbum");
    Class albumClass = NSClassFromString(@"PLManagedAlbum");

    __block BOOL moved = NO;
    __block short afterSavedType = -1;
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

            // Reclassify asset out of Camera Roll (3 -> 2: synced asset)
            if ([asset respondsToSelector:setSavedTypeSel]) {
                ((void (*)(id, SEL, short))[asset methodForSelector:setSavedTypeSel])(asset, setSavedTypeSel, (short)2);
            } else if (assetAttrs[@"savedAssetType"]) {
                [asset setValue:@((short)2) forKey:@"savedAssetType"];
            } else {
                attemptReason = @"savedAssetType attribute/setter missing on asset";
                return;
            }

            // Remove asset from Camera Roll (kind=1600) or same-named regular album (kind=2)
            if (asset.entity.relationshipsByName[@"albums"]) {
                id existingAlbumsObj = [asset valueForKey:@"albums"];
                NSMutableArray *albumsCopy = [NSMutableArray array];
                if ([existingAlbumsObj isKindOfClass:[NSSet class]]) {
                    [albumsCopy addObjectsFromArray:[(NSSet *)existingAlbumsObj allObjects]];
                } else if ([existingAlbumsObj isKindOfClass:[NSOrderedSet class]]) {
                    [albumsCopy addObjectsFromArray:[(NSOrderedSet *)existingAlbumsObj array]];
                }
                SEL removeAssetSel = NSSelectorFromString(@"removeAsset:");
                for (id albObj in albumsCopy) {
                    if (![albObj isKindOfClass:[NSManagedObject class]]) continue;
                    NSManagedObject *albMo = (NSManagedObject *)albObj;
                    if (albMo == syncedAlbum || [albMo.objectID isEqual:syncedAlbum.objectID]) continue;
                    NSDictionary *aAttrs = albMo.entity.attributesByName;
                    int albKind = aAttrs[@"kind"] ? [[albMo valueForKey:@"kind"] intValue] : -1;
                    NSString *albTitle = aAttrs[@"title"] ? ([albMo valueForKey:@"title"] ?: @"") : @"";
                    if (albKind == 1600 || (albKind == 2 && [albTitle isEqualToString:albumName])) {
                        if ([albMo respondsToSelector:removeAssetSel]) {
                            ((void (*)(id, SEL, id))[albMo methodForSelector:removeAssetSel])(albMo, removeAssetSel, asset);
                        } else if (albMo.entity.relationshipsByName[@"assets"]) {
                            id relVal = [albMo valueForKey:@"assets"];
                            if ([relVal isKindOfClass:[NSOrderedSet class]]) {
                                NSMutableOrderedSet *m = [albMo mutableOrderedSetValueForKey:@"assets"];
                                if (m && [m containsObject:asset]) [m removeObject:asset];
                            } else if ([relVal isKindOfClass:[NSSet class]]) {
                                NSMutableSet *m = [albMo mutableSetValueForKey:@"assets"];
                                [m removeObject:asset];
                            }
                        }
                        if ([albMo respondsToSelector:updateCountSel]) {
                            ((void (*)(id, SEL))[albMo methodForSelector:updateCountSel])(albMo, updateCountSel);
                        }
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
            if ([pl respondsToSelector:cameraRollSel]) {
                id camRoll = ((id (*)(id, SEL))[pl methodForSelector:cameraRollSel])(pl, cameraRollSel);
                if (camRoll && [camRoll respondsToSelector:updateCountSel]) {
                    ((void (*)(id, SEL))[camRoll methodForSelector:updateCountSel])(camRoll, updateCountSel);
                }
            }

            NSError *saveErr = nil;
            BOOL saveOk = YES;
            if ([moc hasChanges]) {
                saveOk = [moc save:&saveErr];
            }
            if (saveOk && !saveErr) {
                id afterObj = assetAttrs[@"savedAssetType"] ? [asset valueForKey:@"savedAssetType"] : nil;
                afterSavedType = [afterObj respondsToSelector:@selector(shortValue)] ? [afterObj shortValue] : -1;
                if (afterSavedType == 2) {
                    attemptOk = YES;
                } else {
                    attemptReason = [NSString stringWithFormat:@"post-save savedAssetType=%d (expected 2)", (int)afterSavedType];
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
        PhotosHelperLog([NSString stringWithFormat:@"Moved asset %@ -> synced album '%@' (savedAssetType=%d)",
                         assetUrlStr, albumName, (int)afterSavedType]);
        return @{
            @"id": reqId,
            @"ok": @YES,
            @"album": albumName,
            @"savedAssetType": @(afterSavedType)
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
            // Safety guard: ONLY delete synced assets (savedAssetType == 2), never Camera Roll (3)
            if (!aAttrs[@"savedAssetType"]) continue;
            id savedTypeVal = [asset valueForKey:@"savedAssetType"];
            if (![savedTypeVal respondsToSelector:@selector(intValue)] || [savedTypeVal intValue] != 2) {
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

    [[NSFileManager defaultManager] createDirectoryAtPath:kBaseDirPath
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    [resp writeToFile:kRespPlistPath atomically:YES];
    notify_post(kNotifyPhotosResp);
}

__attribute__((constructor))
static void TransferPhotosInit(void) {
    NSString *procName = [[NSProcessInfo processInfo] processName];
    if (!procName || ![procName isEqualToString:@"assetsd"]) {
        return;
    }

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

    PhotosHelperLog(@"Loaded inside assetsd (IPC ready)");
}
