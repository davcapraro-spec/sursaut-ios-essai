#import "SursautObjCTry.h"

@implementation SursautObjCTry

+ (BOOL)run:(NS_NOESCAPE void (^)(void))block error:(NSError *_Nullable *_Nullable)error {
  @try {
    block();
    return YES;
  } @catch (NSException *exception) {
    if (error != NULL) {
      NSString *text = [NSString stringWithFormat:@"%@ : %@", exception.name, exception.reason ?: @"(sans message)"];
      *error = [NSError errorWithDomain:@"SursautObjCException" code:1 userInfo:@{NSLocalizedDescriptionKey : text}];
    }
    return NO;
  }
}

@end
