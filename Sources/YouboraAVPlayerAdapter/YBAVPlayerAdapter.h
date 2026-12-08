//
//  YBAVPlayerAdapter.h
//  YouboraAVPlayerAdapter
//
//  Created by Joan on 13/04/2017.
//  Copyright © 2017 NPAW. All rights reserved.
//

#import <Foundation/Foundation.h>
#import <AVKit/AVKit.h>
#import <YouboraLib/YouboraLib.h>

@interface YBAVPlayerAdapter : YBPlayerAdapter<AVPlayer *>

+ (YBAVPlayerAdapter*) instantiateWithPlayer:(AVPlayer*) player;

- (void) fireStop;

/// If changing current item creates new view, by default it's YES
@property (nonatomic, assign) BOOL supportPlaylists;

/// If the content loads but the metadata have not come through, by default it's YES
@property (nonatomic, assign) BOOL autoJoinTime;

/// Set to true if changing between Items in a AVQueue is creating new unwanted views
@property (nonatomic, assign) BOOL avoidFireStopOnEndQueueItem;

- (void) addFatalErrors:(NSMutableArray*) fatalErrors;

/// Reports the content pause if the player is paused once an HLS interstitial has ended. Called by the adapter itself
/// and by YBAVPlayerInterstitialAdsAdapter after it closes the ad break.
- (void) firePauseIfPausedAfterInterstitial;

@end
