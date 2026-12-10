#import "AVAudioPlayerNode+SafeSchedule.h"

#import <AVFAudio/AVFAudio.h>

BOOL AGSafeScheduleBuffer(AVAudioPlayerNode *node,
                          AVAudioPCMBuffer *buffer,
                          NSUInteger options,
                          NSError * __autoreleasing _Nullable * _Nullable error) {
    @try {
        [node scheduleBuffer:buffer
                      atTime:nil
                     options:(AVAudioPlayerNodeBufferOptions)options
           completionHandler:nil];
        return YES;
    }
    @catch (NSException *exception) {
        if (error != NULL) {
            NSString *reason = exception.reason ?: @"unknown";
            *error = [NSError errorWithDomain:@"AfterglowAudio"
                                        code:1
                                    userInfo:@{NSLocalizedDescriptionKey: reason}];
        }
        return NO;
    }
}
