// Copyright 2026 Phinomenon Inc.
// Use of this source code is governed by an Apache license in the LICENSE file.

#import "NativeMediaFakes.h"

@implementation FakeMediaControls {
  void (^_observer)(NSDictionary<NSString *, id> * _Nullable);
  void (^_stoppedObserver)(NSDictionary<NSString *, id> * _Nullable);
  NSMutableArray<NSDictionary<NSString *, id> *> *_recordedActions;
}
- (instancetype)init {
  if ((self = [super init])) {
    _recordedActions = [NSMutableArray array];
    _acceptsActions = YES;
    _pageVolume = @1;
  }
  return self;
}
- (NSArray<NSDictionary<NSString *, id> *> *)actions { return [_recordedActions copy]; }
- (BOOL)isObserving { return _observer != nil; }
- (BOOL)respondsToSelector:(SEL)selector {
  if (_lacksMuteSelector && selector == @selector(setMuted:expectedToken:)) return NO;
  if (_lacksVolumeSelector && selector == @selector(readVolumeWithExpectedToken:)) return NO;
  return [super respondsToSelector:selector];
}
- (void)startObserving:(void (^)(NSDictionary<NSString *, id> * _Nullable))observer {
  NSAssert(NSThread.isMainThread, @"Observation must start on the main thread");
  _startCount++;
  _observer = [observer copy];
  if (_rotateTokenOnStart && _snapshotValue) {
    NSMutableDictionary *value = [_snapshotValue mutableCopy];
    value[@"token"] = [NSString stringWithFormat:@"observation-%lu", (unsigned long)_startCount];
    _snapshotValue = value;
  }
  _observer(_snapshotValue);
}
- (void)stopObserving {
  NSAssert(NSThread.isMainThread, @"Observation must stop on the main thread");
  _stopCount++;
  _stoppedObserver = _observer;
  _observer = nil;
}
- (NSDictionary<NSString *, id> *)snapshot {
  NSAssert(NSThread.isMainThread, @"Snapshots must be read on the main thread");
  _snapshotCount++;
  return _observer ? _snapshotValue : nil;
}
- (BOOL)performAction:(PhiMediaControlAction)action expectedToken:(NSString *)token seconds:(double)seconds {
  NSAssert(NSThread.isMainThread, @"Actions must run on the main thread");
  [_recordedActions addObject:@{@"action": @(action), @"token": token, @"seconds": @(seconds)}];
  return _observer && _acceptsActions && [_snapshotValue[@"token"] isEqual:token];
}
- (BOOL)readVolumeWithExpectedToken:(NSString *)token {
  NSAssert(NSThread.isMainThread, @"Volume reads must run on the main thread");
  if (!_observer || !_acceptsActions || ![_snapshotValue[@"token"] isEqual:token]) return NO;
  _volumeReadCount++;
  NSMutableDictionary *value = [_snapshotValue mutableCopy];
  [value removeObjectForKey:@"volume"];
  value[@"canSetVolume"] = @NO;
  value[@"volumePending"] = @YES;
  [self emit:value];
  if (!_delaysVolumeRead) [self completeVolumeRead];
  return YES;
}
- (void)completeVolumeRead {
  NSMutableDictionary *value = [_snapshotValue mutableCopy];
  if (_pageVolume) value[@"volume"] = _pageVolume;
  else [value removeObjectForKey:@"volume"];
  value[@"canSetVolume"] = @(_pageVolume != nil);
  value[@"volumePending"] = @NO;
  [self emit:value];
}
- (BOOL)setVolume:(double)volume expectedToken:(NSString *)token {
  [_recordedActions addObject:@{@"volume": @(volume), @"token": token}];
  if (!_observer || !_acceptsActions || ![_snapshotValue[@"token"] isEqual:token]) return NO;
  _pageVolume = _appliedVolumeOverride ?: @(volume);
  NSMutableDictionary *value = [_snapshotValue mutableCopy];
  value[@"volume"] = _pageVolume;
  [self emit:value];
  return YES;
}
- (BOOL)setMuted:(BOOL)muted expectedToken:(NSString *)token {
  [_recordedActions addObject:@{@"muted": @(muted), @"token": token}];
  if (!_observer || !_acceptsActions || ![_snapshotValue[@"token"] isEqual:token]) return NO;
  if (_delaysMuteState) return YES;
  NSMutableDictionary *value = [_snapshotValue mutableCopy];
  value[@"muted"] = @(muted);
  value[@"tabMuted"] = @(muted);
  _snapshotValue = value;
  return YES;
}
- (void)emit:(NSDictionary<NSString *, id> *)value {
  _snapshotValue = [value copy];
  if (_observer) _observer(value);
}
- (void)emitStopped:(NSDictionary<NSString *, id> *)value {
  if (_stoppedObserver) _stoppedObserver(value);
}
@end

// Only the wrapper methods exercised by the production adapter/controller exist.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wprotocol"
#pragma clang diagnostic ignored "-Wobjc-protocol-property-synthesis"
@implementation FakeWrapper
- (instancetype)init {
  if ((self = [super init])) _fakeControls = [[FakeMediaControls alloc] init];
  return self;
}
- (id<PhiMediaControls>)mediaControls { return _fakeControls; }
- (void)setAsActiveTab { _activationCount++; }
@end
@implementation LegacyWrapper
- (void)setAsActiveTab { _activationCount++; }
@end
#pragma clang diagnostic pop
