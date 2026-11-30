#import "../Shared/GSLocalization.h"
#import "GSExporter.h"
#import "../Shared/IPCProtocol.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/message.h>

static PHAssetResource *GSPreferredResource(NSArray<PHAssetResource *> *resources,
                                            NSArray<NSNumber *> *types) {
    PHAssetResource *raw = nil;
    for (NSNumber *type in types)
        for (PHAssetResource *resource in resources) {
            if (resource.type != type.integerValue)
                continue;
            UTType *format = [UTType typeWithIdentifier:resource.uniformTypeIdentifier];
            if ([format conformsToType:UTTypeRAWImage]) {
                if (!raw)
                    raw = resource;
            } else
                return resource;
        }
    return raw; // Preserve RAW when no rendered/JPEG companion exists.
}
// Google Photos fingerprints a photo by PhotoKit's current rendered image data.
// For most photos that equals the stored file; for ProRAW and some edited or
// imported photos it does not, so those exact bytes must be what is uploaded.
static NSData *GSRenderedImageData(PHAsset *asset, UTType **format) {
    Class managerClass = NSClassFromString(@"PHImageManager"),
          optionsClass = NSClassFromString(@"PHImageRequestOptions");
    SEL make = NSSelectorFromString(@"defaultManager"),
        request = NSSelectorFromString(@"requestImageDataAndOrientationForAsset:options:"
                                       @"resultHandler:");
    id manager = [managerClass respondsToSelector:make]
                     ? ((id(*)(id, SEL))objc_msgSend)(managerClass, make)
                     : nil;
    if (!asset || !optionsClass || ![manager respondsToSelector:request])
        return nil;
    id options = [optionsClass new];
    [options setValue:@0 forKey:@"version"];      // PHImageRequestOptionsVersionCurrent
    [options setValue:@1 forKey:@"deliveryMode"]; // High quality: full image data.
    [options setValue:@YES forKey:@"networkAccessAllowed"];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSData *data = nil;
    __block NSString *type = nil;
    void (^handler)(NSData *, NSString *, uint32_t, NSDictionary *) =
        ^(NSData *result, NSString *uti, uint32_t orientation, NSDictionary *info) {
            data = result;
            type = uti;
            dispatch_semaphore_signal(done);
        };
    ((int32_t(*)(id, SEL, id, id, id))objc_msgSend)(manager, request, asset, options, handler);
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_SEC)))
        return nil;
    UTType *kind = type ? [UTType typeWithIdentifier:type] : nil;
    if (!data.length || !kind.preferredFilenameExtension || [kind conformsToType:UTTypeRAWImage])
        return nil;
    *format = kind;
    return data;
}
static NSURL *GSWriteRendered(NSData *data, UTType *format, NSURL *directory, NSString *stem) {
    NSURL *url =
        [directory URLByAppendingPathComponent:
                       [stem stringByAppendingPathExtension:format.preferredFilenameExtension]];
    return [data writeToURL:url options:NSDataWritingWithoutOverwriting error:nil] ? url : nil;
}
static PHAssetResource *GSPrimaryResource(PHAsset *asset, NSArray *resources) {
    return GSPreferredResource(
        resources, asset.mediaType == PHAssetMediaTypeVideo
                       ? @[ @(PHAssetResourceTypeFullSizeVideo), @(PHAssetResourceTypeVideo) ]
                       : @[
                             @(PHAssetResourceTypeFullSizePhoto), @(PHAssetResourceTypePhoto),
                             @(PHAssetResourceTypeAlternatePhoto)
                         ]);
}
static BOOL GSIsRAWOnly(PHAsset *asset, NSArray *resources, PHAssetResource *primary) {
    // GSPreferredResource returns RAW only when no rendered companion exists.
    return primary && asset.mediaType == PHAssetMediaTypeImage &&
           !(asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive) &&
           [[UTType typeWithIdentifier:primary.uniformTypeIdentifier]
               conformsToType:UTTypeRAWImage];
}
BOOL GSAssetIsRAWOnly(PHAsset *asset) {
    NSArray *resources = [PHAssetResource assetResourcesForAsset:asset];
    return GSIsRAWOnly(asset, resources, GSPrimaryResource(asset, resources));
}
static NSArray<NSURL *> *GSWriteCurrentResources(PHAsset *asset, NSURL *directory,
                                                 NSError **error) {
    NSArray *resources = [PHAssetResource assetResourcesForAsset:asset];
    NSMutableArray *chosen = [NSMutableArray array];
    PHAssetResource *primary = GSPrimaryResource(asset, resources);
    if (primary)
        [chosen addObject:primary];
    if (primary && asset.mediaType == PHAssetMediaTypeImage &&
        !(asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive) &&
        ![[UTType typeWithIdentifier:primary.uniformTypeIdentifier]
            conformsToType:UTTypeRAWImage]) {
        // Keep the current rendered image and its untouched RAW companion.
        for (PHAssetResource *resource in resources)
            if (resource != primary &&
                (resource.type == PHAssetResourceTypePhoto ||
                 resource.type == PHAssetResourceTypeAlternatePhoto) &&
                [[UTType typeWithIdentifier:resource.uniformTypeIdentifier]
                    conformsToType:UTTypeRAWImage]) {
                [chosen addObject:resource];
                break;
            }
    }
    if (asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive) {
        // Edited components must belong to the same rendition. Never pair an
        // edited still with the unedited movie or silently upload the original.
        PHAssetResource *movie =
            GSPreferredResource(resources, primary.type == PHAssetResourceTypeFullSizePhoto
                                               ? @[ @(PHAssetResourceTypeFullSizePairedVideo) ]
                                               : @[ @(PHAssetResourceTypePairedVideo) ]);
        if (movie)
            [chosen addObject:movie];
    }
    if (!chosen.count ||
        ((asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive) && chosen.count != 2)) {
        if (error)
            *error = [NSError errorWithDomain:@"Gunshot"
                                         code:2
                                     userInfo:@{
                                         NSLocalizedDescriptionKey :
                                             GSL(@"Original media resources are unavailable.")
                                     }];
        return nil;
    }
    NSMutableArray *files = [NSMutableArray array];
    for (PHAssetResource *r in chosen) {
        NSURL *url = [directory URLByAppendingPathComponent:r.originalFilename.lastPathComponent];
        if ([NSFileManager.defaultManager fileExistsAtPath:url.path])
            return nil;
        PHAssetResourceRequestOptions *options = [PHAssetResourceRequestOptions new];
        options.networkAccessAllowed = YES;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block NSError *exportError = nil;
        [PHAssetResourceManager.defaultManager writeDataForAssetResource:r
                                                                  toFile:url
                                                                 options:options
                                                       completionHandler:^(NSError *e) {
                                                           exportError = e;
                                                           dispatch_semaphore_signal(done);
                                                       }];
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        if (exportError) {
            if (error)
                *error = exportError;
            return nil;
        }
        [files addObject:url];
    }
    if (asset.mediaType != PHAssetMediaTypeImage ||
        (asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive))
        return files; // Videos and Live Photos keep their resource bytes.
    UTType *format = nil;
    NSData *rendered = GSRenderedImageData(asset, &format);
    NSString *stem = primary.originalFilename.lastPathComponent.stringByDeletingPathExtension;
    if (!rendered)
        return files; // Without a rendering the stored file is still uploaded, as before.
    if (GSIsRAWOnly(asset, resources, primary)) {
        // Rendered first: it is the item Google Photos recognises as backed up.
        NSURL *url = GSWriteRendered(rendered, format, directory, stem);
        if (url)
            [files insertObject:url atIndex:0];
    } else if (![rendered isEqualToData:[NSData dataWithContentsOfURL:files[0]
                                                              options:NSDataReadingMappedIfSafe
                                                                error:nil]]) {
        // Upload what Google Photos fingerprints, as its own backup would.
        NSURL *url = files[0];
        [NSFileManager.defaultManager removeItemAtURL:url error:nil];
        url = GSWriteRendered(rendered, format, directory, stem);
        if (!url) {
            if (error)
                *error = [NSError errorWithDomain:@"Gunshot" code:3 userInfo:nil];
            return nil;
        }
        files[0] = url;
    }
    return files;
}
NSArray<NSURL *> *GSExportAsset(PHAsset *asset, NSURL *directory, NSError **error) {
    // Native backup may schedule many assets simultaneously. Keep PhotoKit/cloud
    // resource preparation bounded across native, album, picker and share routes;
    // this does not change the queue's network upload concurrency.
    NSCAssert(!NSThread.isMainThread, @"Export originals on a worker");
    static dispatch_queue_t exports;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exports =
            dispatch_queue_create("dev.tqmane.gunshot.original-export", DISPATCH_QUEUE_SERIAL);
    });
    __block NSArray *files = nil;
    __block NSError *failure = nil;
    dispatch_sync(exports, ^{
        @autoreleasepool {
            files = GSWriteCurrentResources(asset, directory, &failure);
        }
    });
    if (error)
        *error = failure;
    return files;
}
NSString *GSImportFiles(NSArray<NSURL *> *files, NSString *account, NSString *quality, NSDate *date,
                        NSError **error) {
    NSMutableArray *resources = [NSMutableArray array];
    for (NSURL *u in files) {
        NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:u.path
                                                                             error:error];
        if (!attrs || ![attrs[NSFileType] isEqual:NSFileTypeRegular])
            return nil;
        [resources addObject:@{@"name" : u.lastPathComponent, @"size" : attrs[NSFileSize]}];
    }
    NSDictionary *begin = GSRequest(
        @{
            @"op" : @"begin",
            @"account" : account ?: @"",
            @"quality" : quality ?: @"original",
            @"timestamp" : @((long long)(date ?: NSDate.date).timeIntervalSince1970),
            @"resources" : resources
        },
        error);
    NSString *identifier = begin[@"id"];
    if (!identifier)
        return nil;
    BOOL success = NO;
    // Retain failures before each chunk's autorelease pool drains. Writing the
    // caller's autoreleasing out parameter inside that pool leaves a dangling
    // NSError during ARC writeback in the native backup worker (#70).
    NSError *failure = nil;
    @try {
        for (NSUInteger i = 0; i < files.count; i++) {
            NSFileHandle *f = [NSFileHandle fileHandleForReadingAtPath:files[i].path];
            if (!f)
                return nil;
            @try {
                unsigned long long offset = 0;
                while (YES) {
                    @autoreleasepool {
                        NSData *chunk = [f readDataUpToLength:32768 error:&failure];
                        if (!chunk)
                            return nil;
                        if (!chunk.length)
                            break;
                        if (!GSRequest(
                                @{
                                    @"op" : @"append",
                                    @"id" : identifier,
                                    @"index" : @(i),
                                    @"offset" : @(offset),
                                    @"data" : [chunk base64EncodedStringWithOptions:0]
                                },
                                &failure))
                            return nil;
                        offset += chunk.length;
                    }
                }
            } @finally {
                [f closeAndReturnError:nil];
            }
        }
        NSDictionary *sealed = GSRequest(@{@"op" : @"seal", @"id" : identifier}, &failure);
        success = sealed != nil;
        return sealed[@"id"];
    } @finally {
        if (error)
            *error = failure;
        if (!success)
            GSRequest(@{@"op" : @"cancel", @"id" : identifier}, nil);
    }
}
