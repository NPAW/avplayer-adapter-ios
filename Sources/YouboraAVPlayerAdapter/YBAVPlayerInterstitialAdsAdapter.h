//
//  YBAVPlayerInterstitialAdsAdapter.h
//  YouboraAVPlayerAdapter
//
//  Copyright © 2026 NPAW. All rights reserved.
//

#import <Foundation/Foundation.h>
#import <AVKit/AVKit.h>
#import <YouboraLib/YouboraLib.h>

NS_ASSUME_NONNULL_BEGIN

/// Ads adapter for HLS Interstitials (for example SGAI ad breaks) played by AVPlayer.
///
/// Create it with the same AVPlayer that plays the content and set it as the ads adapter of the plugin:
///
///     plugin.adapter = YBAVPlayerAdapter(player: player)
///     plugin.adsAdapter = YBAVPlayerInterstitialAdsAdapter(player: player)
///
/// Each interstitial event is reported as an ad break and each of its assets as an ad.
/// It needs iOS 15, tvOS 15 or macOS 12; on older systems it reports nothing.
/// It is declared without a player type so that it can be assigned to `plugin.adsAdapter` from Swift directly.
@interface YBAVPlayerInterstitialAdsAdapter : YBPlayerAdapter

+ (YBAVPlayerInterstitialAdsAdapter *) instantiateWithPlayer:(AVPlayer *) player;

@end

NS_ASSUME_NONNULL_END
