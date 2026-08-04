///
/// AVCaptureDevice+withLock.swift
/// VisionCamera
/// Copyright © 2025 Marc Rousavy @ Margelo
///

import AVFoundation
import Foundation
import NitroModules

extension AVCaptureDevice {
  /**
   * Runs the given `closure` under an `AVCaptureDevice` lock, on
   * the device's `DispatchQueue`.
   * Once the `closure` returns, the `AVCaptureDevice` will be unlocked.
   * To actually resolve the returned `Promise<T>`, the `closure` must call
   * `resolve` (argument #1), or `reject` (argument #2).
   */
  func withLock(
    _ queue: DispatchQueue,
    _ closure:
      @escaping (
        _ resolve: @escaping () -> Void,
        _ reject: @escaping (Error) -> Void
      ) throws -> Void
  ) -> Promise<Void> {
    let promise = Promise<Void>()

    queue.async {
      // 1. Lock the device.
      do {
        try self.lockForConfiguration()
      } catch {
        // PATCH: Acquiring the device configuration lock failed — typically because the device is
        // temporarily unavailable (in use by another app, or mid start/stop). For prop-driven
        // control updates (zoom/torch/exposure), whose Promises are never awaited in JS, this is
        // benign: log and resolve instead of leaking an uncaught Promise rejection. Mirrors
        // HybridZoomGestureController, which also swallows device-lock failures.
        logger.warning("withLock: could not lock AVCaptureDevice for configuration: \(error.localizedDescription)")
        promise.resolve()
        return
      }
      defer {
        // 3. Once the closure suspended, we can unlock the device again
        self.unlockForConfiguration()
      }
      do {
        // 2. Call the closure and pass a `completion` callback. Genuine validation/capability
        //    errors thrown here still reject the Promise.
        try closure(promise.resolve, promise.reject)
      } catch let error {
        promise.reject(withError: error)
      }
    }

    return promise
  }

  /**
   * Runs the given `closure` under an `AVCaptureDevice` lock, on
   * the device's `DispatchQueue`.
   * Once the `closure` returns, the `AVCaptureDevice` will be unlocked.
   * To actually resolve the returned `Promise<T>`, the `closure` must call
   * the `completion` handler (argument #1).
   */
  func withLock(
    _ queue: DispatchQueue, _ closure: @escaping (_ completion: @escaping () -> Void) throws -> Void
  ) -> Promise<Void> {
    return self.withLock(queue) { resolve, _ in
      try closure(resolve)
    }
  }
  /**
   * Runs the given `closure` under an `AVCaptureDevice` lock, on
   * the device's `DispatchQueue`.
   * Once the `closure` returns, the `Promise<T>` will be resolved.
   */
  func withLock(_ queue: DispatchQueue, _ closure: @escaping () throws -> Void) -> Promise<Void> {
    return Promise.parallel(queue) {
      do {
        try self.lockForConfiguration()
      } catch {
        // PATCH: see the 2-arg overload above — benign device-lock failure, log and no-op rather
        // than leak an uncaught Promise rejection from a prop-driven control update.
        logger.warning("withLock: could not lock AVCaptureDevice for configuration: \(error.localizedDescription)")
        return
      }
      defer { self.unlockForConfiguration() }
      // Genuine errors thrown by the closure still propagate and reject the Promise.
      try closure()
    }
  }
}
