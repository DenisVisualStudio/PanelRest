#import "PRDisplayDetach.h"

// 私有类（CoreGraphics），macOS 11+ 自带；BetterDisplay 等也用它们
@interface CGVirtualDisplayDescriptor : NSObject
@property (retain) dispatch_queue_t queue;
@property (retain) NSString *name;
@property unsigned int maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum;
@property CGSize sizeInMillimeters;
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned)w height:(unsigned)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property unsigned int hiDPI;
@property (retain) NSArray *modes;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@property (readonly) CGDirectDisplayID displayID;
@end
extern CGError CGSConfigureDisplayEnabled(CGDisplayConfigRef, CGDirectDisplayID, bool);

@implementation PRVirtualScreen {
    CGVirtualDisplay *_display;
}
- (instancetype)initWithPointsWide:(unsigned)w high:(unsigned)h pixelsWide:(unsigned)pw high:(unsigned)ph
                      physicalSize:(CGSize)mm queue:(dispatch_queue_t)queue {
    if (!NSClassFromString(@"CGVirtualDisplay") || !(self = [super init])) return nil;
    CGVirtualDisplayDescriptor *d = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
    d.queue = queue;
    d.name = @"PanelRest";
    d.maxPixelsWide = pw; d.maxPixelsHigh = ph;
    d.sizeInMillimeters = mm.width > 0 ? mm : CGSizeMake(600, 340);
    d.vendorID = 0x5052; d.productID = 0x5253; d.serialNum = 1;
    _display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
    if (!_display) return nil;
    CGVirtualDisplaySettings *s = [NSClassFromString(@"CGVirtualDisplaySettings") new];
    s.hiDPI = pw > w ? 1 : 0;
    // 30 Hz 足够 AI 截图，GPU 少干活
    s.modes = @[[[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:w height:h refreshRate:30]];
    if (![_display applySettings:s]) return nil;
    return self;
}
- (CGDirectDisplayID)displayID { return _display.displayID; }
@end

CGError PRConfigureDisplayEnabled(CGDisplayConfigRef config, CGDirectDisplayID display, bool enabled) {
    return CGSConfigureDisplayEnabled(config, display, enabled);
}
