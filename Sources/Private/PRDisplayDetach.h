// 直装版专用（私有 API，App Store 版不编译 Private/ 目录）：
// 虚拟显示器 + 把真实显示器从系统里断开，让它进入待机，后台 AI 在虚拟显示器上继续截图、点击。
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// 和真实显示器同尺寸的虚拟显示器；对象释放即从系统里消失（进程退出 / 崩溃也一样）
@interface PRVirtualScreen : NSObject
- (nullable instancetype)initWithPointsWide:(unsigned)w high:(unsigned)h
                                 pixelsWide:(unsigned)pw high:(unsigned)ph
                               physicalSize:(CGSize)mm queue:(dispatch_queue_t)queue;
@property (readonly) CGDirectDisplayID displayID;
@end

/// 在一次显示器配置里启用 / 断开某块显示器
CGError PRConfigureDisplayEnabled(CGDisplayConfigRef config, CGDirectDisplayID display, bool enabled);

NS_ASSUME_NONNULL_END
