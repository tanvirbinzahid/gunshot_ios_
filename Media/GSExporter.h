#import <Foundation/Foundation.h>
#import <Photos/Photos.h>
// These methods run on a worker queue. UI callbacks remain on the main queue.
// A photo whose only original is RAW (ProRAW DNG without a JPEG/HEIC companion).
BOOL GSAssetIsRAWOnly(PHAsset *asset);
NSArray<NSURL *> *GSExportAsset(PHAsset *asset, NSURL *directory, NSError **error);
NSString *GSImportFiles(NSArray<NSURL *> *files, NSString *account, NSString *quality, NSDate *date,
                        NSError **error);
