//
//  YBAVPlayerInterstitialAdsAdapter.m
//  YouboraAVPlayerAdapter
//
//  Copyright © 2026 NPAW. All rights reserved.
//

#import "YBAVPlayerInterstitialAdsAdapter.h"
#import "YBAVPlayerAdapter.h"
#import <TargetConditionals.h>
#import <YouboraLib/YouboraLib-Swift.h>
#import <math.h>

@import AVFoundation;

// Constants
#define PLUGIN_VERSION_DEF "6.7.6"
#define PLUGIN_NAME_DEF "AVPlayer"

#if TARGET_OS_TV==1
    #define PLUGIN_PLATFORM_DEF "tvOS"
#else
    #define PLUGIN_PLATFORM_DEF "iOS"
#endif

#define PLUGIN_NAME @PLUGIN_NAME_DEF "-" PLUGIN_PLATFORM_DEF
#define PLUGIN_VERSION @PLUGIN_VERSION_DEF "-" PLUGIN_NAME_DEF "-" PLUGIN_PLATFORM_DEF

/// Implemented by YBAVPlayerAdapter, not part of its public interface
@interface YBAVPlayerAdapter (Interstitials)

/// Reports the content pause if the player is paused once an HLS interstitial has ended
- (void) firePauseIfPausedAfterInterstitial;

@end

@interface YBAVPlayerInterstitialAdsAdapter()

/// AVPlayerInterstitialEventMonitor of the content player, typed as id because the class needs iOS 15, tvOS 15 or macOS 12
@property (nonatomic, strong) id interstitialEventMonitor;

/// Player that plays the interstitial assets, owned by the monitor
@property (nonatomic, strong) AVPlayer * interstitialPlayer;

@property (nonatomic, strong) id adTimeObserver;

/// Item of the ad being reported
@property (nonatomic, strong) AVPlayerItem * adItem;

/// Last playhead seen for the ad being reported, in seconds
@property (nonatomic, assign) double adPlayhead;

/// Playhead at which the ad being reported started, in seconds
@property (nonatomic, assign) double adStartPlayhead;

@property (nonatomic, assign) BOOL hasAdStartPlayhead;

@property (nonatomic, assign) int lastQuartileSent;

@property (nonatomic, assign) BOOL inBreak;

/// Position of the break being reported, decided when it starts
@property (nonatomic, assign) YBAdPosition breakPosition;

@end

@implementation YBAVPlayerInterstitialAdsAdapter

// Observation context
static void * const interstitialObservationContext = (void *) &interstitialObservationContext;

+ (YBAVPlayerInterstitialAdsAdapter *) instantiateWithPlayer:(AVPlayer *) player {
    return [[YBAVPlayerInterstitialAdsAdapter alloc] initWithPlayer:player];
}

- (void) registerListeners {
    [super registerListeners];
    @try {
        if (@available(macOS 12.0, iOS 15.0, tvOS 15.0, *)) {
            if (![self.player isKindOfClass:[AVPlayer class]]) {
                return;
            }
            AVPlayer * primaryPlayer = (AVPlayer *) self.player;
            AVPlayerInterstitialEventMonitor * interstitialMonitor = [AVPlayerInterstitialEventMonitor interstitialEventMonitorWithPrimaryPlayer:primaryPlayer];
            self.interstitialEventMonitor = interstitialMonitor;
            self.interstitialPlayer = interstitialMonitor.interstitialPlayer;
            
            [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(interstitialCurrentEventDidChange:) name:AVPlayerInterstitialEventMonitorCurrentEventDidChangeNotification object:interstitialMonitor];
            [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(adItemFailedToPlayToEndTime:) name:AVPlayerItemFailedToPlayToEndTimeNotification object:nil];
            
            [self.interstitialPlayer addObserver:self forKeyPath:@"currentItem" options:NSKeyValueObservingOptionNew context:interstitialObservationContext];
            [self.interstitialPlayer addObserver:self forKeyPath:@"timeControlStatus" options:NSKeyValueObservingOptionNew context:interstitialObservationContext];
            
            __weak typeof(self) weakSelf = self;
            self.adTimeObserver = [self.interstitialPlayer addPeriodicTimeObserverForInterval:CMTimeMakeWithSeconds(0.25, NSEC_PER_SEC) queue:dispatch_get_main_queue() usingBlock:^(CMTime time) {
                [weakSelf adTimeDidChange:time];
            }];
            
            // The adapter can be created while an interstitial is already playing
            [self updateBreakState];
        }
    } @catch (NSException *exception) {
        [YBLog logException:exception];
    }
}

- (void) unregisterListeners {
    @try {
        if (self.interstitialEventMonitor != nil) {
            if (@available(macOS 12.0, iOS 15.0, tvOS 15.0, *)) {
                [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerInterstitialEventMonitorCurrentEventDidChangeNotification object:self.interstitialEventMonitor];
            }
            [[NSNotificationCenter defaultCenter] removeObserver:self name:AVPlayerItemFailedToPlayToEndTimeNotification object:nil];
            [self.interstitialPlayer removeObserver:self forKeyPath:@"currentItem" context:interstitialObservationContext];
            [self.interstitialPlayer removeObserver:self forKeyPath:@"timeControlStatus" context:interstitialObservationContext];
            if (self.adTimeObserver != nil) {
                [self.interstitialPlayer removeTimeObserver:self.adTimeObserver];
                self.adTimeObserver = nil;
            }
            self.interstitialEventMonitor = nil;
            self.interstitialPlayer = nil;
            self.adItem = nil;
        }
        // This will send the ad stop if necessary and set the player to nil
        [super unregisterListeners];
    } @catch (NSException *exception) {
        [YBLog logException:exception];
    }
}

#pragma mark - Break and ad detection

- (BOOL) isPlayingInterstitial {
    if (@available(macOS 12.0, iOS 15.0, tvOS 15.0, *)) {
        AVPlayerInterstitialEventMonitor * interstitialMonitor = self.interstitialEventMonitor;
        return interstitialMonitor != nil && interstitialMonitor.currentEvent != nil;
    }
    return NO;
}

- (void) interstitialCurrentEventDidChange:(NSNotification *) notification {
    if (notification.object != self.interstitialEventMonitor) {
        return;
    }
    [self onMainThread:^{
        [self updateBreakState];
    }];
}

- (void) observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSKeyValueChangeKey,id> *)change context:(void *)context {
    if (context != interstitialObservationContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    [self onMainThread:^{
        if ([keyPath isEqualToString:@"currentItem"]) {
            [self updateAdStartingPausedItem:NO];
        } else if ([keyPath isEqualToString:@"timeControlStatus"]) {
            [self updateAdPlaybackState];
        }
    }];
}

- (void) onMainThread:(void (^)(void)) block {
    if ([NSThread isMainThread]) {
        @try {
            block();
        } @catch (NSException *exception) {
            [YBLog logException:exception];
        }
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                block();
            } @catch (NSException *exception) {
                [YBLog logException:exception];
            }
        });
    }
}

/// Opens or closes the ad break according to the current interstitial event
- (void) updateBreakState {
    BOOL playingInterstitial = [self isPlayingInterstitial];
    if (playingInterstitial && !self.inBreak) {
        self.inBreak = YES;
        self.breakPosition = (self.plugin != nil && self.plugin.adapter != nil && self.plugin.adapter.flags.joined) ? YBAdPositionMid : YBAdPositionPre;
        [YBLog debug:@"AVPlayer interstitial started, ad break start"];
        [self fireAdBreakStart];
        [self updateAdStartingPausedItem:YES];
    } else if (!playingInterstitial && self.inBreak) {
        self.inBreak = NO;
        [YBLog debug:@"AVPlayer interstitial ended, ad break stop"];
        [self stopCurrentAd];
        [self fireAdBreakStop];
        // Closing the ad break resumes the content. If the user paused during the interstitial and the player is
        // still paused, the content is paused.
        if ([self.plugin.adapter isKindOfClass:[YBAVPlayerAdapter class]]) {
            [(YBAVPlayerAdapter *) self.plugin.adapter firePauseIfPausedAfterInterstitial];
        }
    }
}

/// Reports the item of the interstitial player as the current ad, closing the previous one.
/// When the last ad of a break ends, the interstitial player can already load the first item of the next break,
/// paused, right before the break is closed. That item is not an ad of this break, so an item that is paused is
/// only reported when startPaused is YES (the break has just started) or once it starts playing.
- (void) updateAdStartingPausedItem:(BOOL) startPaused {
    if (!self.inBreak) {
        // The interstitial player preloads the first item before the break starts
        return;
    }
    AVPlayerItem * item = self.interstitialPlayer.currentItem;
    if (item == self.adItem) {
        return;
    }
    [self stopCurrentAd];
    if (item != nil && (startPaused || self.interstitialPlayer.timeControlStatus != AVPlayerTimeControlStatusPaused)) {
        self.adItem = item;
        self.adPlayhead = 0;
        self.adStartPlayhead = 0;
        self.hasAdStartPlayhead = NO;
        self.lastQuartileSent = 0;
        [self fireStart];
        [self updateAdPlaybackState];
    }
}

- (void) stopCurrentAd {
    if (self.adItem == nil) {
        return;
    }
    if (self.flags.started) {
        [self fireStop:@{@"adPlayhead": [NSString stringWithFormat:@"%f", self.adPlayhead]}];
    }
    self.adItem = nil;
}

- (void) updateAdPlaybackState {
    if (self.inBreak && self.adItem == nil && self.interstitialPlayer.currentItem != nil) {
        // An item that was paused when it became current has started
        [self updateAdStartingPausedItem:NO];
        return;
    }
    if (!self.inBreak || self.adItem == nil || self.interstitialPlayer.currentItem != self.adItem || !self.flags.started) {
        return;
    }
    AVPlayer * adPlayer = self.interstitialPlayer;
    if (adPlayer.timeControlStatus == AVPlayerTimeControlStatusPlaying) {
        if (!self.flags.joined) {
            [self fireJoin];
        } else {
            if (self.flags.buffering) {
                [self fireBufferEnd];
            }
            if (self.flags.paused) {
                [self fireResume];
            }
        }
    } else if (adPlayer.timeControlStatus == AVPlayerTimeControlStatusWaitingToPlayAtSpecifiedRate) {
        if (self.flags.joined && [adPlayer.reasonForWaitingToPlay isEqualToString:AVPlayerWaitingToMinimizeStallsReason]) {
            [self fireBufferBegin];
        }
    } else if (adPlayer.timeControlStatus == AVPlayerTimeControlStatusPaused) {
        if (self.flags.joined) {
            // The interstitial player also goes to paused when the last ad ends, right before the break is closed.
            // Report the pause only if the same ad is still paused a moment later.
            AVPlayerItem * pausedItem = self.adItem;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (strongSelf && strongSelf.inBreak && strongSelf.adItem == pausedItem && strongSelf.flags.started
                    && strongSelf.interstitialPlayer.currentItem == pausedItem
                    && strongSelf.interstitialPlayer.timeControlStatus == AVPlayerTimeControlStatusPaused) {
                    [strongSelf firePause];
                }
            });
        }
    }
}

- (void) adTimeDidChange:(CMTime) time {
    @try {
        if (!self.inBreak || self.adItem == nil || self.interstitialPlayer.currentItem != self.adItem) {
            return;
        }
        double seconds = CMTimeGetSeconds(time);
        if (!isfinite(seconds)) {
            return;
        }
        if (!self.hasAdStartPlayhead) {
            self.hasAdStartPlayhead = YES;
            self.adStartPlayhead = seconds;
        }
        self.adPlayhead = MAX(0, seconds - self.adStartPlayhead);
        
        NSNumber * duration = [self getDuration];
        if (self.flags.joined && duration != nil && duration.doubleValue > 0) {
            int quartile = (int) floor(self.adPlayhead / duration.doubleValue * 4.0);
            while (self.lastQuartileSent < quartile && self.lastQuartileSent < 3) {
                [self fireQuartile:++self.lastQuartileSent];
            }
        }
    } @catch (NSException *exception) {
        [YBLog logException:exception];
    }
}

- (void) adItemFailedToPlayToEndTime:(NSNotification *) notification {
    [self onMainThread:^{
        if (self.adItem != nil && notification.object == self.adItem) {
            NSError * error = notification.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey];
            [self fireErrorWithMessage:error.localizedDescription code:[NSString stringWithFormat:@"%ld", (long) error.code] andMetadata:nil];
        }
    }];
}

#pragma mark - Overridden get methods

- (NSNumber *) getPlayhead {
    return self.adItem != nil ? @(self.adPlayhead) : [super getPlayhead];
}

- (NSNumber *) getDuration {
    AVPlayerItem * item = self.adItem;
    if (item != nil) {
        double duration = CMTimeGetSeconds(item.duration);
        if (isfinite(duration) && duration > 0) {
            return @(duration);
        }
    }
    return [super getDuration];
}

- (NSString *) getResource {
    AVPlayerItem * item = self.adItem;
    if (item != nil && [item.asset isKindOfClass:[AVURLAsset class]]) {
        return ((AVURLAsset *) item.asset).URL.absoluteString;
    }
    return [super getResource];
}

- (YBAdPosition) getPosition {
    // The content adapter is no longer joined when the view is stopped in the middle of a break,
    // so the position is the one the break had when it started
    return self.inBreak ? self.breakPosition : YBAdPositionUnknown;
}

- (NSNumber *) getPlayrate {
    if (self.adItem == nil) {
        return [super getPlayrate];
    }
    return self.flags.paused ? @(0.0) : @(self.interstitialPlayer.rate);
}

- (NSString *) getPlayerName {
    return PLUGIN_NAME;
}

- (NSString *) getPlayerVersion {
    return @PLUGIN_NAME_DEF;
}

- (NSString *) getVersion {
    return PLUGIN_VERSION;
}

@end
