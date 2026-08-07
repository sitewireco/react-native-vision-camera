///
/// NativePreviewViewOutput.swift
/// VisionCamera
/// Copyright © 2025 Marc Rousavy @ Margelo
///

import AVFoundation
import Foundation

public protocol NativePreviewViewOutput: AnyObject, ResolutionNegotiationParticipant {
  var previewLayer: AVCaptureVideoPreviewLayer { get }

  /**
   * Called whenever the `CameraOutputConfiguration` might
   * change, in a `beginConfiguration()`/`commitConfiguration()`
   * batch.
   * The `NativePreviewViewOutput` is expected to apply all configs
   * such as orientation or mirroring settings in here.
   */
  func configure(config: CameraOutputConfiguration)

  // PATCH: Terminal-state lifecycle. `terminate()` moves this preview output into its final state —
  // it removes `previewLayer` from any superlayer and then unbinds its `.session`. Entered ONLY from
  // CameraSession teardown (dispose/deinit), never from `configure()`, so every reconfigure (device
  // switch, output changes, an empty `configure([])` release-and-resume) leaves the output alive and
  // rebindable. `terminate()` is a one-way, atomically-guarded transition: safe to call from any
  // thread/queue any number of times, and the single winning caller always schedules the CALayer
  // cleanup on the main queue (so the layer is mutated on main and only while uninstalled).
  // `isTerminated` is a BEST-EFFORT read for skipping wasted work (e.g. the PreviewView avoiding a
  // reinstall) — it is NOT a gate for whether to call terminate(); always call terminate() and let
  // its guard decide the single winner.
  var isTerminated: Bool { get }
  func terminate()
}
