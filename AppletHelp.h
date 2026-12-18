#import <Cocoa/Cocoa.h>

@interface AppletHelp : NSObject
// Keys are executable paths. An empty option array means generic applet controls apply.
-(NSDictionary<NSString *,NSArray<NSDictionary *> *> *)parametersForPaths:(NSArray<NSString *> *)paths
                                                                    window:(NSWindow *)window;
-(NSString *)versionForPath:(NSString *)path;
@end
