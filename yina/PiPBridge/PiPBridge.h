#pragma once

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@protocol PIPViewControllerDelegate;
@class PIPMutablePlaybackState;

@interface PIPViewController : NSViewController

// PIP's -init does not route through NSViewController's designated initializers.
// Swift subclasses must initialize their stored properties on this path too.
- (instancetype)init NS_DESIGNATED_INITIALIZER;

@property (nonatomic, weak, nullable) id<PIPViewControllerDelegate> delegate;
@property (nonatomic, weak, nullable) NSWindow *replacementWindow;
@property (nonatomic) NSRect replacementRect;
@property (nonatomic) bool playing;
@property (nonatomic) NSSize aspectRatio;

- (void)presentViewControllerAsPictureInPicture:(NSViewController *)viewController;
- (void)updatePlaybackStateUsingBlock:(void (NS_NOESCAPE ^)(PIPMutablePlaybackState *))updateBlock;

@end

@interface PIPPlaybackState : NSObject
@end

@interface PIPMutablePlaybackState : PIPPlaybackState
@property (nonatomic) NSTimeInterval contentDuration;
@property (nonatomic) NSInteger contentType;
- (void)setPlaybackRate:(double)playbackRate elapsedTime:(NSTimeInterval)elapsedTime timeControlStatus:(NSInteger)timeControlStatus;
@end

@protocol PIPViewControllerDelegate <NSObject>

@optional
- (void)pipWillClose:(PIPViewController *)pip;
- (void)pipDidClose:(PIPViewController *)pip;
- (void)pipActionPlay:(PIPViewController *)pip;
- (void)pipActionPause:(PIPViewController *)pip;
- (void)pipActionStop:(PIPViewController *)pip;
- (void)pipAction:(PIPViewController *)pip skipInterval:(NSTimeInterval)interval;
@end

NS_ASSUME_NONNULL_END
