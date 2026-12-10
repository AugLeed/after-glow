#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class AVAudioPlayerNode;
@class AVAudioPCMBuffer;

/// 以 Objective-C @try/@catch 包裹 AVAudioPlayerNode 的 scheduleBuffer。
///
/// Swift 侧的 `scheduleBuffer(_:at:options:completionHandler:)` 并不 throws：
/// 设备切换 / 系统打断后节点未真正 play 时，AVFAudio 内部抛的是 ObjC NSException，
/// Swift 的 do/catch 抓不到，进程会 SIGABRT。所有调度必须经过本桥接函数。
///
/// 当前调用点 options 为 0、completionHandler 为 nil，桥接按原语义透传 nil；
/// 若将来调用点依赖 completionHandler，需在此函数上补参数一并透传，不可丢失。
///
/// @return YES 调度提交成功；NO 表示捕获到 NSException，error 中带回 reason。
BOOL AGSafeScheduleBuffer(AVAudioPlayerNode *node,
                          AVAudioPCMBuffer *buffer,
                          NSUInteger options,
                          NSError * __autoreleasing _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END
