///
/// HybridCameraPreviewOutput.swift
/// VisionCamera
/// Copyright © 2025 Marc Rousavy @ Margelo
///

import AVFoundation
import Foundation
import NitroModules
import os.lock

final class HybridCameraPreviewOutput: HybridCameraPreviewOutputSpec, NativePreviewViewOutput {
  let mediaType: MediaType = .video
  let previewLayer: AVCaptureVideoPreviewLayer
  // PATCH: Terminal state as a one-way transition guarded by an UnfairLock (OSAllocatedUnfairLock
  // needs iOS 16 and this pod deploys lower). `terminated` is only ever read/written under the lock.
  // `isTerminated` is a BEST-EFFORT read for skipping wasted work — NOT a gate for calling terminate().
  private let terminationLock = UnfairLock()
  private var terminated = false
  var isTerminated: Bool {
    terminationLock.lock()
    defer { terminationLock.unlock() }
    return terminated
  }
  private let orientationManager = HybridInterfaceOrientationManager()
  var outputOrientation: CameraOrientation {
    return previewLayer.connection?.orientation ?? .up
  }

  // PATCH: A Preview output's orientation is always driven by the `orientationManager`, so setting it
  // from JS is a no-op; the Promise resolves immediately (applied to no connection).
  func setOutputOrientation(orientation: CameraOrientation) -> Promise<Void> {
    return HybridCameraSession.applyOrientation(orientation, to: nil)
  }
  var currentResolution: Size? {
    guard let connection = previewLayer.connection else { return nil }
    return connection.inputStreamResolution
  }

  var streamType: StreamType = .video
  var targetResolution: ResolutionRule {
    let screenSizeDp = UIScreen.main.bounds.size
    let pixelRatio = UIScreen.main.scale
    let screenSizePx = Size(
      width: screenSizeDp.width * pixelRatio,
      height: screenSizeDp.height * pixelRatio)
    return .min(screenSizePx)
  }

  override init() {
    self.previewLayer = AVCaptureVideoPreviewLayer()
    self.previewLayer.videoGravity = .resizeAspectFill
    super.init()
    self.orientationManager.startOrientationUpdates { [weak self] orientation in
      guard let self else { return }
      if let connection = self.previewLayer.connection {
        try? connection.setOrientation(orientation)
      }
    }
  }

  deinit {
    orientationManager.stopOrientationUpdates()
  }

  func configure(config: CameraOutputConfiguration) {
    guard let connection = previewLayer.connection else {
      return
    }
    try? connection.setMirrorMode(config.mirrorMode)
    if let interfaceOrientation = orientationManager.currentOrientation {
      try? connection.setOrientation(interfaceOrientation)
    }
  }

  // PATCH: Enter the terminal state. Safe to call from any thread/queue, any number of times; the
  // atomic `tryToTerminate()` picks the single caller that owns the cleanup. That winner ALWAYS
  // schedules the cleanup on the main queue — the low-overhead guard that keeps the CALayer work off
  // the nitro/session queue even when terminate() is invoked there. Remove the layer from any view
  // FIRST, then unbind `.session`, so `.session` is mutated on main and only while uninstalled.
  //
  // Orientation updates are stopped once, in deinit — deliberately NOT here. After the unbind the
  // orientation callback is inert (`previewLayer.connection` is nil), and `UIDevice`'s
  // begin/endGeneratingDeviceOrientationNotifications is reference-counted: a second `end` from this
  // path would over-balance the one begin and, during a rapid leave/re-enter, cancel the notifications
  // a newer output just started — leaving its preview orientation stale.
  func terminate() {
    guard tryToTerminate() else { return }
    let previewLayer = self.previewLayer
    DispatchQueue.main.async {
      previewLayer.removeFromSuperlayer()
      previewLayer.session = nil
    }
  }

  // Atomically transition live -> terminal exactly once. Returns true only to the caller that flipped
  // it; that caller owns the cleanup. The critical section is just the flag flip.
  private func tryToTerminate() -> Bool {
    terminationLock.lock()
    defer { terminationLock.unlock() }
    if terminated { return false }
    terminated = true
    return true
  }
}

// PATCH: Minimal `os_unfair_lock` wrapper usable below iOS 16 (where OSAllocatedUnfairLock is
// unavailable). Heap-allocated for a stable address — an `os_unfair_lock` value must not be copied.
// Inlined here (rather than its own file) so a patch-added file needn't be picked up by a fresh
// `pod install`. https://forums.swift.org/t/atomic-property-wrapper-for-standard-library/30468/18
private final class UnfairLock {
  private var unfair_lock: os_unfair_lock_t
  init() {
    unfair_lock = .allocate(capacity: 1)
    unfair_lock.initialize(to: os_unfair_lock())
  }
  deinit {
    unfair_lock.deinitialize(count: 1)
    unfair_lock.deallocate()
  }
  func lock() {
    os_unfair_lock_lock(unfair_lock)
  }
  func unlock() {
    os_unfair_lock_unlock(unfair_lock)
  }
}
