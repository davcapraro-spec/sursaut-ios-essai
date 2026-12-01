#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Exécute un bloc en attrapant les exceptions Objective-C (Core ML en lève parfois, et Swift ne sait pas les attraper).
@interface SursautObjCTry : NSObject
+ (BOOL)run:(NS_NOESCAPE void (^)(void))block error:(NSError *_Nullable *_Nullable)error;
@end

NS_ASSUME_NONNULL_END
