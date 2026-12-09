//
//  YBAVPlayerAdapter.m
//  YouboraAVPlayerAdapter
//
//  Created by Joan on 13/04/2017.
//  Copyright © 2017 NPAW. All rights reserved.
//

#import "YBAVPlayerAdapter.h"
#import "YBAVPlayerInterstitialAdsAdapter.h"
#import <TargetConditionals.h>
#import <YouboraLib/YouboraLib-Swift.h>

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

#define MONITOR_INTERVAL 800

// For AVPlayer
@import AVFoundation;

@interface YBAVPlayerAdapter()

/// Time observer for join time
@property (nonatomic, strong) id joinTimePeriodicTimeObserver;

/// Time observer for seeks
@property (nonatomic, strong) id seekDetectionPeriodicTimeObserver;

/// Last playhead observed. It is used for seek detection
@property (nonatomic, assign) double lastPlayhead;

/// Calculated bitrate
@property (nonatomic, assign) double bitrate;

/// Throughput
@property (nonatomic, assign) long long throughput;

/// Rendition
@property (nonatomic, strong) NSString * rendition;

/// Resource
@property (nonatomic, strong) NSString * initialResource;

/// Error codes for known fatal errors
@property (nonatomic, strong) NSMutableArray * fatalErrors;

@property (nonatomic, assign) double lastRenditionBitrate;

@property (nonatomic, assign) BOOL shouldPause;

/// Monitor of the HLS Interstitials (SGAI) scheduled on the player. It is an
/// AVPlayerInterstitialEventMonitor, typed as id because the class needs iOS 15, tvOS 15 or macOS 12.
@property (nonatomic, strong) id interstitialEventMonitor;

/// Set when an interstitial ends: from then on a waiting reason of AVPlayerWaitingDuringInterstitialEventReason no
/// longer means one plays. AVPlayer can keep that reason while the content player waits for data after the event.
@property (nonatomic, assign) BOOL interstitialEnded;

@end

@implementation YBAVPlayerAdapter

// Observation context
static void * const observationContext = (void *) &observationContext;
//Just to skip false seeks (such as de first one)
bool firstSeek;

- (instancetype)initWithPlayer:(id)player {
    self = [super initWithPlayer:player];
    
    if (self) {
        self.supportPlaylists = YES;
        self.avoidFireStopOnEndQueueItem = NO;
    }
    
    return self;
}

- (void)registerListeners {
    [super registerListeners];
   
    self.fatalErrors =  [NSMutableArray arrayWithArray:@[@-1100 , @-11853, @-1005, @-11819, @-11800, @-1008]];
    self.autoJoinTime = YES;
    @try {
        [self resetValues];
        [self monitorPlayheadWithBuffers:true seeks:false andInterval:MONITOR_INTERVAL]; // [buffer, seek, interval] in this case we monitor buffers, but not seeks every 800 milliseconds
        
        AVPlayer * avplayer = self.player;
        
        // Observers for AVPlayer
        [avplayer addObserver:self forKeyPath:@"rate" options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionOld context:observationContext];
        [avplayer addObserver:self forKeyPath:@"currentItem" options:NSKeyValueObservingOptionNew|NSKeyValueObservingOptionOld context:observationContext];
        
        // Observers for currentItem
        if (avplayer.currentItem != nil) {
            
            // Check if we need to send start
            //Commented since it could be fired without having set the plugin therefore making posible to change flags without sending /start request
            /*if (avplayer.rate != 0.0) {
                [self fireStart];
            }*/
            
            [self prepareForNewViewWithPlayerItem:avplayer.currentItem];
        }
        
        // Notifications
        NSNotificationCenter * nc = [NSNotificationCenter defaultCenter];
        
        // Notification when the playback ends successfully
        [nc addObserver:self selector:@selector(itemDidFinishPlaying:) name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
        [nc addObserver:self selector:@selector(itemFailedToPlayToEndTime:) name:AVPlayerItemFailedToPlayToEndTimeNotification object:nil];
        
        // HLS Interstitials: know when the player is playing an interstitial instead of the content
        if (@available(macOS 12.0, iOS 15.0, tvOS 15.0, *)) {
            if ([avplayer isKindOfClass:[AVPlayer class]]) {
                self.interstitialEventMonitor = [AVPlayerInterstitialEventMonitor interstitialEventMonitorWithPrimaryPlayer:avplayer];
                [nc addObserver:self selector:@selector(interstitialCurrentEventDidChange:) name:AVPlayerInterstitialEventMonitorCurrentEventDidChangeNotification object:self.interstitialEventMonitor];
            }
        }
        
    } @catch (NSException *exception) {
        [YBLog logException:exception];
    }
}

- (void) unregisterListeners {
    
    @try {
        [self.monitor stop];
        
        AVPlayer * avplayer = self.player;
        
        // Remove observers and notifications
        [avplayer removeObserver:self forKeyPath:@"rate" context:observationContext];
        [avplayer removeObserver:self forKeyPath:@"currentItem" context:observationContext];
        
        if (avplayer.currentItem != nil) {
            [self removeObserversForAVPlayerItem:avplayer.currentItem];
        }
        
        NSNotificationCenter * nc = [NSNotificationCenter defaultCenter];
        
        // Remove all notifications
        //[nc removeObserver:self];
        [nc removeObserver:self name:AVPlayerItemDidPlayToEndTimeNotification object:nil];
        [nc removeObserver:self name:AVPlayerItemFailedToPlayToEndTimeNotification object:nil];
        
        if (@available(macOS 12.0, iOS 15.0, tvOS 15.0, *)) {
            if (self.interstitialEventMonitor != nil) {
                [nc removeObserver:self name:AVPlayerInterstitialEventMonitorCurrentEventDidChangeNotification object:self.interstitialEventMonitor];
                self.interstitialEventMonitor = nil;
            }
        }

        // This will send /stop if necessary, stop timers and set the player to nil
        [super unregisterListeners];
    } @catch (NSException *exception) {
        [YBLog logException:exception];
    }
}

- (void)addFatalErrors:(NSMutableArray *)fatalErrors {
    [self.fatalErrors addObjectsFromArray:fatalErrors];
}

- (void) prepareForNewViewWithPlayerItem:(AVPlayerItem *) playerItem {
    @try {
        [playerItem addObserver:self forKeyPath:@"playbackBufferEmpty" options:NSKeyValueObservingOptionNew context:observationContext];
        [playerItem addObserver:self forKeyPath:@"playbackLikelyToKeepUp" options:NSKeyValueObservingOptionNew context:observationContext];
        [playerItem addObserver:self forKeyPath:@"status" options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionOld  context:observationContext];
        //[playerItem addObserver:self forKeyPath:@"loadedTimeRanges" options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionOld  context:observationContext];
        
        __weak typeof(self) weakSelf = self;
        
        // Set up observer for jointime - this is the first time the playhead is greater than 0
        
        // If the observer is non nil, it's been already set previously. This can happen in the following case:
        // - Player is created with a non-valid playeritem (here the join listener will be set, but it won't have fired yet)
        // - PlayerItem status is failed
        // - A new PlayerItem is created and replaced in the Player (here is where we don't want to add the time observer)
        if (self.joinTimePeriodicTimeObserver == nil) {
            [self setupJoinCheck];
        }
        
        // Observer for seek
        static double intervalSeek = 2.0;
        
        self.seekDetectionPeriodicTimeObserver = [self.player addPeriodicTimeObserverForInterval:CMTimeMakeWithSeconds(intervalSeek, NSEC_PER_SEC) queue:0 usingBlock:^(CMTime time) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (strongSelf) {
                double currentPlayhead = CMTimeGetSeconds(time);
                
                if ([strongSelf isPlayingInterstitial]) {
                    // The content playhead is moved by the player around an interstitial, it is not a seek
                    strongSelf.lastPlayhead = currentPlayhead;
                    return;
                }
                
                if (strongSelf.lastPlayhead != 0) {
                    double distance = ABS(strongSelf.lastPlayhead - currentPlayhead);
                    if (distance > intervalSeek * 2) {
                        // Distance is very big -> seeking
                        [YBLog debug:@"Seek with distance: %f", distance];
                        strongSelf.shouldPause = false;
                        if ([[self getAsset].URL.absoluteString isEqualToString:self.initialResource] || !self.flags.buffering) {
                            [strongSelf fireSeekBegin:true];
                            self.initialResource = [self getAsset].URL.absoluteString;
                        }
                    } else {
                        // Healthy
                        if (!self.flags.buffering) {
                            [strongSelf fireSeekEnd];
                            [strongSelf.monitor skipNextTick];
                        }
                        strongSelf.shouldPause = true;
                    }
                }
                strongSelf.lastPlayhead = currentPlayhead;
            }
        }];
    } @catch (NSException *exception) {
        [YBLog logException:exception];
    }
}

- (void) removeObserversForAVPlayerItem:(AVPlayerItem *) playerItem {
    @try {
        // Check class type to avoid doing anything if it's NSNull
        if (playerItem != nil && [playerItem isKindOfClass:[AVPlayerItem class]]) {
            [playerItem removeObserver:self forKeyPath:@"playbackBufferEmpty" context:observationContext];
            [playerItem removeObserver:self forKeyPath:@"playbackLikelyToKeepUp" context:observationContext];
            [playerItem removeObserver:self forKeyPath:@"status" context:observationContext];
            //[playerItem removeObserver:self forKeyPath:@"loadedTimeRanges" context:observationContext];
        }
        
        if (self.joinTimePeriodicTimeObserver) {
            [self.player removeTimeObserver:self.joinTimePeriodicTimeObserver];
            self.joinTimePeriodicTimeObserver = nil;
        }
        
        if (self.seekDetectionPeriodicTimeObserver) {
            [self.player removeTimeObserver:self.seekDetectionPeriodicTimeObserver];
            self.seekDetectionPeriodicTimeObserver = nil;
        }
        
    } @catch (NSException *exception) {
        [YBLog logException:exception];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSString *,id> *)change context:(void *)context {
    @try {
        if (context == observationContext) {
            AVPlayer * player = self.player;
            
            // AVPlayer properties
            if ([keyPath isEqualToString:@"rate"]) {
                NSNumber * newRate = (NSNumber *) [change objectForKey:NSKeyValueChangeNewKey];
                NSNumber * oldRate = (NSNumber *) [change objectForKey:NSKeyValueChangeOldKey];
                [YBLog debug:@"AVPlayer's rate has changed, old: %@, new: %@", oldRate, newRate];
                
                // We have to check that currentItem is not nil
                // If the player is sent a "play" message, but has no currentItem loaded
                // it will still set the rate to 0
                if ([self isInterstitialReportedAsAdBreak]) {
                    // The ads adapter reports this pause or resume on the ad. If the player is still paused when the
                    // ad break closes, the content pause is reported then.
                    [YBLog debug:@"Rate change during an interstitial reported as an ad break, not reported on the content"];
                } else if (player.currentItem != nil) {
                    if ([newRate isEqualToNumber:@0]) {
                        NSNumber *playhead = [self getPlayhead];
                        NSNumber *duration = [self getDuration];
                        if (playhead && duration && [playhead intValue] == [duration intValue]
                            && self.plugin != nil && self.plugin.options != nil && [self.plugin.options.contentIsLive isEqual:@NO]) {
                            [YBLog notice:@"paused at the video end, sending stop"];
                            [self fireStop];
                            [self resetValues];
                        }
                        if (![oldRate isEqualToNumber:@0] && self.shouldPause) {
                            [self firePause];
                        }
                    } else {
                        if (self.flags.started) {
                            [self fireResume]; // Resume
                        } else {
                            if([[self getPlayhead] intValue] != [[self getDuration] intValue] ||
                                    (self.plugin != nil && self.plugin.options != nil && [self.plugin.options.contentIsLive isEqual:@YES])){
                                if (self.autoJoinTime) [self fireStart]; // Start
                                if (self.joinTimePeriodicTimeObserver == nil) {
                                    [self setupJoinCheck];
                                }
                            }
                        }
                    }
                }
            } else if ([keyPath isEqualToString:@"currentItem"]) {
                // Player Item has changed (asset being played)
                id newItem = [change objectForKey:NSKeyValueChangeNewKey];
                id oldItem = [change objectForKey:NSKeyValueChangeOldKey];
                [YBLog debug:@"AVPlayer's currentItem has changed, old: %@, new: %@", oldItem, newItem];
                
                if (oldItem != nil && oldItem != [NSNull null]) {
                    // There was a previous item being played
                    // Remove its observers
                    [self removeObserversForAVPlayerItem:oldItem];
                    // Close that view
                    if (self.supportPlaylists == YES) {
                        // Close that view
                        [self fireStop];
                        [self resetValues];
                    }
                }
                if (newItem != nil && newItem != [NSNull null]) {
                    // New item
                    if (player.rate != 0) {
                        // If rate is not 0 (it's playing), send start
                        if (self.autoJoinTime) [self fireStart];
                    }
                    // Prepare for new view, this will set set handlers and listeners
                    [self prepareForNewViewWithPlayerItem:newItem];
                }
            } else if ([keyPath isEqualToString:@"playbackBufferEmpty"]) { // AVPlayerItem properties
                bool isEmpty = [((NSValue *)[change objectForKey:NSKeyValueChangeNewKey]) isEqual:@YES];
                if (isEmpty) {
                    [YBLog debug:@"AVPlayer playbackBufferEmpty"];
                    self.shouldPause = false;
                }
            } else if ([keyPath isEqualToString:@"playbackLikelyToKeepUp"]) {
                bool isLikely = [((NSValue *)[change objectForKey:NSKeyValueChangeNewKey]) isEqual:@YES];
                if (isLikely) {
                    [YBLog debug:@"AVPlayer playbackLikelyToKeepUp"];
                    self.shouldPause = true;
                    if (self.flags.joined) {
                        if (firstSeek) {
                            if (!self.flags.buffering) {
                                [self fireSeekEnd];
                                [self.monitor skipNextTick];
                            }
                        }
                        self.shouldPause = true;
                        firstSeek = true;
                    }
                }
            } else if ([keyPath isEqualToString:@"status"]) {
                NSInteger newStatus = ((NSNumber *)[change objectForKey:NSKeyValueChangeNewKey]).integerValue;
                
                if (newStatus == AVPlayerItemStatusFailed) { // If failed
                    // It can be either the status of the player or the status from its currentItem
                    // because both of them are subscribed
                    NSError * error;
                    if (object == player) {
                        [YBLog error:@"Detected error from AVPlayer"];
                        error = player.error;
                    } else if (object == player.currentItem) {
                        [YBLog error:@"Detected error from AVPlayer's currentItem"];
                        error = player.currentItem.error;
                    }
                    
                    if ([self.fatalErrors containsObject:[NSNumber numberWithInteger:error.code]]) {
                        [self fireFatalErrorWithMessage:error.localizedDescription code:[NSString stringWithFormat:@"%ld",(long)error.code] andMetadata:nil];
                    } else {
                        [self sendError:error];
                    }
                }
            }
        }
        
    } @catch (NSException *exception) {
        [YBLog logException:exception];
    }
}

- (void) setupJoinCheck {
    
    __weak typeof(self) weakSelf = self;
    
    CMTime interval = CMTimeMakeWithSeconds(.1, NSEC_PER_SEC); // 100ms
    self.joinTimePeriodicTimeObserver = [self.player addPeriodicTimeObserverForInterval:interval queue:0 usingBlock:^(CMTime time) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) {
            if (ABS(CMTimeGetSeconds(time)) > 0.1) {
                if (!self.flags.started) {
                    // Send start if it hasn't been sent yet
                    // this happens when the startMonitoring is called once the video already started
                    firstSeek = true;
                    if (strongSelf.autoJoinTime) [strongSelf fireStart];
                }
                if (self.plugin != nil && self.plugin.isStarted && !self.flags.joined) {
                    [YBLog debug:@"YBPluginAVPlayer detected join time at: %f", CMTimeGetSeconds(time)];
                }
                if (self.player.rate != 0) {
                    [strongSelf fireJoin];
                    self.autoJoinTime = YES;
                    self.initialResource = [self getAsset].URL.absoluteString;
                    
                    // Preparing to listen asynchronously the latency metric from asset
                    AVURLAsset * asset = (AVURLAsset *) self.player.currentItem.asset;
                    if (@available(macOS 10.15 , iOS 13.0, tvOS 13.0, *)) {
                        if (asset != nil) {
                            [asset loadValuesAsynchronouslyForKeys:@[@"minimumTimeOffsetFromLive"] completionHandler:^{
                               // It has been prepared to listen to `minimumTimeOffsetFromLive`from now on
                                return;
                            }];
                        }
                    }
                    
                }
                
                if (self.flags.joined && self.player.currentItem != nil) {
                    [strongSelf.player removeTimeObserver:strongSelf.joinTimePeriodicTimeObserver];
                    strongSelf.joinTimePeriodicTimeObserver = nil;
                    [YBLog debug:@"Join sent, removed time observer"];
                }
                
            }
        }
    }];

}

- (void) itemDidFinishPlaying:(NSNotification *) notification {
    @try {
        if (notification.object == self.player.currentItem && !self.avoidFireStopOnEndQueueItem) {
            [YBLog notice:@"itemDidFinishPlaying, stopping"];
            [self fireStop];
            [self resetValues];
        }
    } @catch (NSException *exception) {
        [YBLog logException:exception];
    }
}

- (void) itemFailedToPlayToEndTime:(NSNotification *) notification {
    @try {
        AVPlayer * player = self.player;
        if (notification.object == player.currentItem) {
            NSError * error = notification.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey];
            [self fireFatalErrorWithMessage:error.localizedDescription code:[NSString stringWithFormat:@"%ld",(long)error.code] andMetadata:nil];
        }
    } @catch (NSException *exception) {
        [YBLog logException:exception];
    }
}

#pragma mark - HLS Interstitials

/// YES while the player is playing an HLS interstitial (for example an SGAI ad break) instead of the content.
/// During an interstitial the content player waits with its playhead frozen, and the player moves that
/// playhead to the resume point on its own. Neither of them is a buffer or a seek of the content.
- (BOOL) isPlayingInterstitial {
    if (@available(macOS 12.0, iOS 15.0, tvOS 15.0, *)) {
        AVPlayerInterstitialEventMonitor * interstitialMonitor = self.interstitialEventMonitor;
        if (interstitialMonitor == nil) {
            return NO;
        }
        if (interstitialMonitor.currentEvent != nil) {
            return YES;
        }
        // The content player starts waiting for the interstitial a moment before the monitor reports it
        AVPlayer * player = self.player;
        return !self.interstitialEnded && [player.reasonForWaitingToPlay isEqualToString:AVPlayerWaitingDuringInterstitialEventReason];
    }
    return NO;
}

/// YES while the interstitial ads adapter reports the interstitial as an ad break. A pause or resume then acts on
/// the ad, and the content pause is the ad break's.
- (BOOL) isInterstitialReportedAsAdBreak {
    return [self isPlayingInterstitial] && [self.plugin.adsAdapter isKindOfClass:[YBAVPlayerInterstitialAdsAdapter class]];
}

- (void) interstitialCurrentEventDidChange:(NSNotification *) notification {
    @try {
        if (notification.object != self.interstitialEventMonitor) {
            return;
        }
        BOOL playing = NO;
        if (@available(macOS 12.0, iOS 15.0, tvOS 15.0, *)) {
            playing = ((AVPlayerInterstitialEventMonitor *) self.interstitialEventMonitor).currentEvent != nil;
        }
        self.interstitialEnded = !playing;
        if (playing) {
            [YBLog debug:@"AVPlayer interstitial started, buffer and seek detection suspended"];
            // A buffer or seek that was open when the interstitial started ends here, it must not last the whole break
            if (self.flags.seeking) {
                [self fireSeekEnd];
            }
            if (self.flags.buffering) {
                [self fireBufferEnd];
            }
        } else {
            [YBLog debug:@"AVPlayer interstitial ended, buffer and seek detection resumed"];
            // The content resumes at a different playhead: do not compare it with the one from before the interstitial
            self.lastPlayhead = 0;
            [self.monitor skipNextTick];
            [self firePauseIfPausedAfterInterstitial];
        }
    } @catch (NSException *exception) {
        [YBLog logException:exception];
    }
}

- (void) firePauseIfPausedAfterInterstitial {
    AVPlayer * player = self.player;
    if (player.rate == 0 && self.flags.joined && !self.flags.paused && ![self isPlayingInterstitial]) {
        [self firePause];
    }
}

- (void) fireBufferBegin:(NSDictionary<NSString *,NSString *> *)params convertFromSeek:(bool)convertFromSeek {
    if ([self isPlayingInterstitial]) {
        return;
    }
    [super fireBufferBegin:params convertFromSeek:convertFromSeek];
}

- (void) fireSeekBegin:(NSDictionary<NSString *,NSString *> *)params convertFromBuffer:(bool)convertFromBuffer {
    if ([self isPlayingInterstitial]) {
        return;
    }
    [super fireSeekBegin:params convertFromBuffer:convertFromBuffer];
}

- (void) sendError:(NSError *) error {
    @try {
        if (error != nil) {
            NSInteger code = error.code;
            NSString * desc = error.description;
            NSString * message = error.localizedDescription;
            [YBLog notice:@"Reporting error code: %d", code];
            [self fireErrorWithMessage:message code:@(code).stringValue andMetadata:desc];
            [self resetValues];
        }
    } @catch (NSException *exception) {
        [YBLog logException:exception];
    }
}

- (void) resetValues {
    self.lastPlayhead = 0;
    self.bitrate = -1;
    self.throughput = -1;
    self.rendition = [super getRendition];
    self.lastRenditionBitrate = -1;
    self.shouldPause = true;
}

- (void) fireStop {
    [super fireStop];
}

- (void)fireStop:(NSDictionary<NSString *,NSString *> *)params {
    if (self.autoJoinTime) {
        [super fireStop:params];
    }
}

- (AVURLAsset *)getAsset {
    AVPlayer * player = self.player;
    AVURLAsset * asset = (AVURLAsset *) player.currentItem.asset;
    return asset;
}

#pragma mark - Overridden get methods
- (NSNumber *)getPlayhead {
    double playhead = CMTimeGetSeconds(self.player.currentTime);
    return [NSNumber numberWithDouble:playhead];
}

- (NSNumber *)getPlayrate {
    
    if (self.flags.paused) {
        return @(0.0);
    } else if (self.flags.buffering || self.flags.seeking) {
        return @(1.0);
    }
    
    return @(self.player.rate);
}

- (NSString *)getTitle {
    return @"title";
}

- (NSNumber *) getDuration {
    if ([self.plugin.options.contentIsLive isEqualToValue:[NSNumber numberWithBool:true]]) {
        return nil;
    }
    
    AVPlayerItem * item = self.player.currentItem;
    
    // Get default value
    NSNumber * duration = [super getDuration];
    
    if (item != nil) {
        AVURLAsset * asset = (AVURLAsset *) item.asset;
        if (asset != nil) {
            if ([asset statusOfValueForKey:@"duration" error:nil] == AVKeyValueStatusLoaded) {
                duration = @(CMTimeGetSeconds(asset.duration));
            }
        }
    }
    
    return duration;
}



- (NSNumber *)getBitrate {
    
    AVPlayerItemAccessLogEvent * logEvent = self.lastAccessLogEvent;
    if (logEvent) {
        
        double br;
        
        if (logEvent.segmentsDownloadedDuration > 0) {
            br = logEvent.indicatedBitrate;
        } else {
            br = (logEvent.numberOfBytesTransferred * 8) / logEvent.segmentsDownloadedDuration;
        }
        
        return @(fmax(round(br), -1));
    }
    
    return [super getBitrate];
}

- (NSNumber *)getThroughput {
    
    AVPlayerItemAccessLogEvent * logEvent = self.lastAccessLogEvent;
    
    if (logEvent && logEvent.observedBitrate > 0) {
        return @(round(logEvent.observedBitrate));
    }
    
    return [super getThroughput];
}

- (NSString *)getRendition {
    
    // We build rendition only if we have bitrate, but it is different from the indicated bitrate
    // For non-manifest streams these two values are equal and we want to avoid sending rendition
    // in those cases
    AVPlayerItemAccessLogEvent * logEvent = self.lastAccessLogEvent;

    NSString * rendition = [super getRendition];
    
    if (logEvent) {
        NSNumber * bitrate = [self getBitrate];
        if (logEvent.indicatedBitrate > 0 && bitrate != [super getBitrate]) {
            if (self.lastRenditionBitrate != logEvent.indicatedBitrate) {
                self.lastRenditionBitrate = logEvent.indicatedBitrate;
                CGSize size = self.player.currentItem.presentationSize;
                if (size.width > 0 && size.height > 0) {
                    rendition = [YBYouboraUtils buildRenditionStringWithWidth:size.width height:size.height andBitrate:logEvent.indicatedBitrate];
                } else {
                    rendition = [YBYouboraUtils buildRenditionStringWithWidth:0 height:0 andBitrate:logEvent.indicatedBitrate];
                }
            }
        }
    }
    
    return rendition;
}

- (AVPlayerItemAccessLogEvent *)lastAccessLogEvent {
    AVPlayer * avplayer = self.player;
    if (avplayer.currentItem && avplayer.currentItem.accessLog.events.lastObject) {
        return self.player.currentItem.accessLog.events.lastObject;
    }
    return nil;
}

- (NSString *)getResource {
    
    AVPlayerItem * item = self.player.currentItem;
    
    NSString * res = nil;
    
    if (item != nil) {
        AVURLAsset * asset = (AVURLAsset *) item.asset;
        if (asset != nil) {
            res = asset.URL.absoluteString;
        }
    }
    return res != nil? res : [super getResource];
}

- (NSNumber *)getLatency {
    // Get default value
    NSNumber * latency = [super getLatency];
    
    if (@available(macOS 10.15 , iOS 13.0, tvOS 13.0, *)) {
        AVPlayerItem * item = self.player.currentItem;
        
        if (item != nil) {
            AVURLAsset * asset = (AVURLAsset *) item.asset;
            if (asset != nil) {
                if ([asset statusOfValueForKey:@"minimumTimeOffsetFromLive" error:nil] == AVKeyValueStatusLoaded) {
                    latency = @(CMTimeGetSeconds(asset.minimumTimeOffsetFromLive) * 1000);
                }
            }
        }
    }
    
    return latency;
}

- (NSString *)getURLToParse {
    AVPlayerItemAccessLogEvent * logEvent = self.lastAccessLogEvent;
    return logEvent.URI;
}

- (NSString *)getPlayerName {
    return PLUGIN_NAME;
}

- (NSString *)getPlayerVersion {
    return @PLUGIN_NAME_DEF;
}

- (NSString *)getVersion {
    return PLUGIN_VERSION;
}

- (NSNumber *)getTotalBytes {
    AVPlayerItemAccessLogEvent * logEvent = self.lastAccessLogEvent;
    if (!logEvent) { return nil; }
    [YBLog debug:@"Total bytes %lld", logEvent.numberOfBytesTransferred];
    return [NSNumber numberWithUnsignedLongLong:logEvent.numberOfBytesTransferred];
}

//Static method as a workaround for swift
+ (YBAVPlayerAdapter*) instantiateWithPlayer:(AVPlayer*) player{
    return [[YBAVPlayerAdapter alloc] initWithPlayer:player];
}

@end
