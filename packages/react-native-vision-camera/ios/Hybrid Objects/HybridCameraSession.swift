///
/// HybridCameraSession.swift
/// VisionCamera
/// Copyright © 2025 Marc Rousavy @ Margelo
///

import AVFoundation
import Foundation
import NitroModules

final class HybridCameraSession: HybridCameraSessionSpec {
  let session: AVCaptureSession

  // PATCH: Session ownership model.
  //
  // Ownership rule for every unit of work this class runs on `Self.queue` — start(), stop(),
  // configure(), and teardown: the work holds a strong reference to the `AVCaptureSession` for the
  // *entire duration* of that work, so no in-flight work ever runs against a session that some other
  // reference could deallocate underneath it. That is the only guarantee we can make and the only one
  // we rely on. We never assume we hold the only reference to the session, nor the last one, nor that
  // releasing our reference is what deallocs it — none of those are guarantees we can make. Each site
  // takes that reference the same way: bind `let session = self.session` before the async hop and let
  // the work capture it. (We deliberately do NOT wrap this in a shared "run on the session queue"
  // helper: such a helper reads as callable from anywhere, including code already on `Self.queue`,
  // where it would silently `async`-defer instead of running inline — a reentrancy footgun with no
  // recursion guard.) start()/stop() and teardown bind it directly; configure() holds it for its
  // duration through the `self` its body needs.
  //
  // Teardown is the reason the rule matters. Deallocating the session while it still has I/O attached
  // — or a preview layer still bound to it via `setSessionWithNoConnection` — is fatal:
  // `-[AVCaptureSession dealloc]` detaches that I/O and AVFoundation asserts (SIGABRT in
  // `-[AVCaptureOutput detachFromFigCaptureSession:]` on FigCaptureSessionSyncQueue). performTeardown()
  // holds its own session reference and, while holding it, makes the session INERT: it detaches every
  // output/input/connection on `Self.queue` (serialized with any in-flight configure()/start()), then
  // terminates every registered preview output — each atomically claims its terminal transition and
  // hops its own cleanup (remove-from-view, then unbind `.session`) to the main queue, so the CALayer
  // is mutated on main and only while uninstalled (see NativePreviewViewOutput.terminate /
  // HybridCameraPreviewOutput). Once it has run,
  // the session has nothing to detach and nothing bound to it, so its eventual dealloc — by whatever
  // reference, on whatever thread, whenever — does no work. We make no claim about which reference
  // that is or when it happens.
  //
  // Teardown runs eagerly at `dispose()` (React unmount, while the graph is still alive); `deinit` is
  // only the fallback for the never-disposed case. That is why performTeardown() captures `session`
  // and `previewState` rather than `self`: capturing `self` in an escaping closure from `deinit` would
  // resurrect a deallocating object.
  //
  // `previewState` holds the bound preview outputs and the run-once flag. It is touched ONLY on
  // `Self.queue` — registerPreviewOutput() runs there (via configure()), and performTeardown() reads
  // it inside its own `Self.queue.async` block — so it needs no lock. Terminating is dispose-only
  // (never on reconfigure), so every `configure()` leaves outputs alive and rebindable.
  private final class TeardownState {
    var previewOutputs: [any NativePreviewViewOutput] = []
    var didTearDown = false
  }
  private let previewState = TeardownState()

  private static let queue: DispatchQueue = DispatchQueue(
    label: "com.margelo.camera.session",
    qos: .userInteractive,
    attributes: [],
    autoreleaseFrequency: .inherit,
    target: nil)

  // PATCH: Applies `orientation` to `connection` on the shared serial session queue
  // (`com.margelo.camera.session`) — the same queue as configure()/start()/stop()/deinit. Outputs
  // and the preview view call this to apply rotation that arrives on the JS or main thread without
  // mutating the AVCaptureConnection concurrently with session (re)configuration. Deliberately the
  // only session-queue entry point exposed to them: it can only set an orientation, so it can't be
  // misused to run arbitrary work on — or synchronously block — the queue. No-op if `connection` is nil.
  //
  // Returns a `Promise<Void>` that resolves once the write has run on the queue, so a caller that
  // needs the orientation applied before it acts (e.g. a capture) can await it. It is intentionally
  // not applied synchronously — that would risk deadlocking the caller's thread against the session
  // queue. The `outputOrientation` didSets discard the Promise (`@discardableResult`) because the
  // Nitro `outputOrientation` boundary is a synchronous property setter, not an awaitable method, so
  // JS cannot await it today; making JS-set orientation awaitable would mean turning that property
  // into an async Nitro method.
  @discardableResult
  static func applyOrientation(_ orientation: CameraOrientation, to connection: AVCaptureConnection?)
    -> Promise<Void>
  {
    return Promise.parallel(queue) {
      guard let connection else { return }
      try? connection.setOrientation(orientation)
    }
  }

  init(enableMultiCam: Bool) {
    if enableMultiCam {
      self.session = AVCaptureMultiCamSession()
    } else {
      self.session = AVCaptureSession()
    }
    // We manage formats manually via `device.activeFormat`, so opt out of the
    // session's preset-based format selection upfront.
    self.session.sessionPreset = .inputPriority
    super.init()
  }

  // PATCH: Nitro's eager, manual disposal hook, called from JS at `<Camera>` unmount (see
  // useCameraSession.ts). The intended teardown point: it runs while the session still has live owners
  // (the JS hybrid object, the preview layers, the `session` ivar), so nothing is racing to dealloc it
  // as we make it inert. `deinit` is only the fallback.
  func dispose() {
    performTeardown()
  }

  deinit {
    // Fallback for when JS never called dispose(). performTeardown() enqueues an idempotent block on
    // Self.queue (guarded by previewState.didTearDown), so if dispose() already ran this is a no-op.
    // It captures `session` + `previewState`, never `self`, so it is safe to start from here.
    performTeardown()
  }

  // PATCH: Registered from updateOutputs() at `setSessionWithNoConnection` bind time — always on
  // `Self.queue`, the only queue that touches `previewState`, so no lock is needed. Append-only with
  // dedup: the set is a superset of the currently-bound preview outputs, which is the safe direction —
  // terminating an output whose layer is already gone is a harmless no-op, whereas MISSING a
  // still-bound one would leave its layer holding the session.
  private func registerPreviewOutput(_ output: any NativePreviewViewOutput) {
    if !previewState.previewOutputs.contains(where: { $0 === output }) {
      previewState.previewOutputs.append(output)
    }
  }

  // PATCH: Make the session inert on the session queue, holding an explicit strong reference to it —
  // and to `previewState` — for the duration of the work (the ownership rule above), never capturing
  // `self`, so it is safe to invoke from `deinit`. Idempotent via `previewState.didTearDown`, which is
  // only ever touched on `Self.queue`, so dispose() and the deinit fallback cannot double-run it. The
  // preview unbind runs here too, on the session queue, symmetric with the bind
  // (`setSessionWithNoConnection` in updateOutputs) — so clearing `.session` is serialized with
  // configuration and never races it.
  private func performTeardown() {
    let session = self.session
    let previewState = self.previewState
    Self.queue.async {
      guard !previewState.didTearDown else { return }
      previewState.didTearDown = true
      if session.isRunning {
        session.stopRunning()
      }
      session.beginConfiguration()
      for connection in session.connections {
        session.removeConnection(connection)
      }
      for output in session.outputs {
        session.removeOutput(output)
      }
      for input in session.inputs {
        session.removeInput(input)
      }
      session.commitConfiguration()
      // Terminate every registered preview output. terminate() atomically claims the transition and
      // hops its own CALayer cleanup (remove-from-view, then unbind `.session`) to the main queue, so
      // it is safe to call here on the session queue and we do NOT gate on isTerminated. Sequenced
      // after the session-queue I/O teardown, so the unbind never races configure().
      let outputs = previewState.previewOutputs
      previewState.previewOutputs.removeAll()
      for output in outputs {
        output.terminate()
      }
    }
  }

  var isRunning: Bool {
    return session.isRunning
  }

  // pragma MARK: Configuration
  func configure(connections: [CameraSessionConnection], config: CameraSessionConfiguration?)
    -> Promise<[any HybridCameraControllerSpec]>
  {
    return Promise.parallel(Self.queue) {
      // PATCH: Refuse to configure once teardown has run. Both run on Self.queue, so reading
      // `didTearDown` here is safe. Without this, a configure() enqueued after performTeardown() would
      // re-add inputs/outputs and re-bind a preview layer that the (idempotent) teardown will never
      // unbind — leaving the session non-inert and re-arming the dealloc crash.
      guard !self.previewState.didTearDown else {
        throw RuntimeError.error(withMessage: "CameraSession has been disposed and can no longer be configured!")
      }

      guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
        throw RuntimeError.error(withMessage: "Camera Permission not yet granted!")
      }

      // Ensure multi-cam is enabled if we have multiple inputs
      let isMultiCam = connections.count > 1
      if isMultiCam {
        guard self.session is AVCaptureMultiCamSession else {
          throw RuntimeError.error(
            withMessage:
              "Cannot add multiple inputs (\(connections)) to a single-cam CameraSession! "
              + "Create your CameraSession as a multi-cam session (`enableMultiCamSupport = true`) to add multiple camera inputs."
          )
        }
      }

      logger.info("Reconfiguring CameraSession with \(connections.count) connection(s)...")

      // Wrap the configuration in a batch
      self.session.beginConfiguration()
      defer {
        self.session.commitConfiguration()
        logger.info(
          "Successfully applied CameraSession configuration for \(connections.count) connection(s)!"
        )
      }

      // Remove all unwanted inputs and add all new inputs
      try self.updateInputs(connections)
      // Remove all unwanted outputs and add all new outputs
      try self.updateOutputs(connections)
      // Remove all unwanted connections and add all new connections
      try self.updateConnections(connections)

      // Configure all individual inputs/outputs/connections (e.g. orientation/mirrorMode)
      for connection in connections {
        // connection:
        try self.configureConnection(connection, isMultiCam: isMultiCam)

        // outputs:
        for outputConfiguration in connection.outputs {
          switch outputConfiguration.output {
          case let output as any NativeCameraOutput:
            // Configure AVCaptureOutput
            output.configure(config: outputConfiguration)
          case let previewOutput as any NativePreviewViewOutput:
            // Configure AVCaptureVideoPreviewLayer
            previewOutput.configure(config: outputConfiguration)
          default:
            // wrong type!
            break
          }
        }
      }

      // Apply any changes to the session connections
      let hasCustomDynamicRangeConstraint = connections.contains { connection in
        return connection.constraints.contains { constraint in
          // If the user specified a custom DynamicRange, we cannot automatically adjust the ColorSpace
          return constraint.isType(VideoDynamicRangeConstraint.self)
        }
      }
      self.session.automaticallyConfiguresCaptureDeviceForWideColor = !hasCustomDynamicRangeConstraint

      // Background Audio Playback
      if let allowBackgroundAudioPlayback = config?.allowBackgroundAudioPlayback {
        if #available(iOS 18.0, *) {
          self.session.configuresApplicationAudioSessionToMixWithOthers = allowBackgroundAudioPlayback
        }
      }

      // Return CameraControllers per connection to adjust camera settings (focus, etc)
      return try connections.map { connection in
        return try HybridCameraController(device: connection.input, queue: Self.queue)
      }
    }
  }

  // pragma MARK: SessionConfiguration
  private func configureConnection(_ connection: CameraSessionConnection, isMultiCam: Bool) throws {
    // Get a handle to the input
    let outputs = connection.outputs.map { $0.output }
    let resolved = try ConstraintResolver.resolveConstraints(
      for: connection.input,
      constraints: connection.constraints,
      outputs: outputs,
      isMultiCam: isMultiCam)

    if let onSessionConfigSelected = connection.onSessionConfigSelected {
      // Notify JS callback that we resolved the constraints to a specific `config`
      let config = HybridCameraSessionConfig(
        negotiatedFormat: resolved.negotiatedFormat,
        enabledConstraints: resolved.enabledConstraints)
      onSessionConfigSelected(config)
    }

    let device = resolved.device

    // TODO: Should we bracket this under session.beginConfiguration() + commitConfiguration() calls?
    //       The `isVideoHDREnabled` docs recommend this, I think. But that prop doesn't always change.
    //       Let's add this later and profile the difference. I think large config changes could become
    //       faster, but I am not sure if small config changes stay fast or would get slower by this.

    // Lock for a device config change..
    try device.lockForConfiguration()
    defer { device.unlockForConfiguration() }

    // Format
    if device.activeFormat != resolved.negotiatedFormat.format {
      device.activeFormat = resolved.negotiatedFormat.format
    }
    if let depthFormat = resolved.negotiatedFormat.depthFormat {
      // On devices that support depth, `device.activeDepthDataFormat`
      // cannot be set to `nil`, so we only set the depth format when
      // we actually have a `negotiatedFormat.depthFormat`. Otherwise,
      // it's implicitly `nil`.
      if device.activeDepthDataFormat != depthFormat {
        device.activeDepthDataFormat = depthFormat
      }
    }

    // TODO: Do we want to do any sanity checks here? Or assume that the negotiated format is properly validated before being set here?

    // TODO: We could add a `allowFpsThrottling` flag in the future to run at variable frame rate.
    // FPS
    if let fps = resolved.enabledConstraints.selectedFPS {
      device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: Int32(fps))
      device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: Int32(fps))
    }

    // Video Stabilization
    if let videoStabilizationMode = resolved.enabledConstraints.selectedVideoStabilizationMode {
      for connection in self.session.connections where !connection.isConnectedToPreview {
        guard connection.isVideoStabilizationSupported else { continue }
        connection.preferredVideoStabilizationMode = videoStabilizationMode.toAVCaptureVideoStabilizationMode()
      }
    }
    // Preview Stabilization
    if let previewStabilizationMode = resolved.enabledConstraints.selectedPreviewStabilizationMode {
      for connection in self.session.connections where connection.isConnectedToPreview {
        guard connection.isVideoStabilizationSupported else { continue }
        connection.preferredVideoStabilizationMode = previewStabilizationMode.toAVCaptureVideoStabilizationMode()
      }
    }

    // Dynamic Range
    if let dynamicRange = resolved.enabledConstraints.selectedVideoDynamicRange {
      device.activeColorSpace = dynamicRange.colorSpace.toAVCaptureColorSpace()
      // Bit-Depth + ColorRange is implicitly set via `activeFormat`'s pixel format
      if device.activeFormat.isVideoHDRSupported {
        if dynamicRange.isHDR {
          // TODO: If we refactor `TargetDynamicRange` to an enum, `EDR` (which `isVideoHDREnabled` effectively is) could be a separate value.
          // Effectively allow auto-switching to EDR
          device.automaticallyAdjustsVideoHDREnabled = true
        } else {
          // Effectively disable EDR entirely.
          device.automaticallyAdjustsVideoHDREnabled = false
          device.isVideoHDREnabled = false
        }
      }
    }
  }

  // pragma MARK: Start/Stop
  func start() -> Promise<Void> {
    // Own the session explicitly for the duration of this work (the ownership rule above).
    let session = self.session
    return Promise.parallel(Self.queue) {
      guard !session.isRunning else { return }
      session.startRunning()
    }
  }

  func stop() -> Promise<Void> {
    let session = self.session
    return Promise.parallel(Self.queue) {
      guard session.isRunning else { return }
      session.stopRunning()
    }
  }

  // pragma MARK: Helpers
  /**
   * Adds all inputs on the given [targetConnections] if they haven't been added yet,
   * and removes all current inputs that aren't listed in the [connections] array.
   */
  private func updateInputs(_ targetConnections: [CameraSessionConnection]) throws {
    // 1. Loop through all existing inputs in the session - if it's not in our `connections` array, we remove it
    for currentlyAttachedInput in self.session.inputs {
      if currentlyAttachedInput.isMicrophone {
        // It's a microphone/audio input - let's check if we want audio in any connection.
        if !targetConnections.containsOutputThatRequiresAudioInput {
          // 1.1.a. We don't want any audio input - remove it!
          logger.info("Removing audio input \(currentlyAttachedInput)...")
          self.session.removeInput(currentlyAttachedInput)
        }
      } else {
        // It's a normal camera device - let's check if we want it in connections.
        if !targetConnections.contains(input: currentlyAttachedInput) {
          // 1.1.b. We don't want this input - remove it!
          logger.info("Removing input \(currentlyAttachedInput)...")
          self.session.removeInput(currentlyAttachedInput)
        }
      }
    }
    // 2. Loop through all connection inputs - if it's not yet attached to the session, add it
    for connection in targetConnections {
      let containsInput = try self.session.containsInput(connection.input)
      if !containsInput {
        // 2.1. It doesn't exist yet - add it to the session..
        let input = try self.session.addInputWithNoConnections(connection.input)
        // 2.2. Configure the input with initial settings
        if connection.initialZoom != nil || connection.initialExposureBias != nil {
          try applyInitialConfig(
            device: input.device,
            initialZoom: connection.initialZoom,
            initialExposureBias: connection.initialExposureBias)
        }
      }
    }
    // 3. If we need an audio input, add it now
    if targetConnections.containsOutputThatRequiresAudioInput {
      let containsAudioInput = self.session.inputs.contains { $0.isMicrophone }
      if !containsAudioInput {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
          throw RuntimeError.error(withMessage: "Audio Permission not yet granted!")
        }
        try self.session.addAudioInput()
      }
    }
  }
  /**
   * Adds all outputs on the given [targetConnections] if they haven't been added yet,
   * and removes all current outputs that aren't listed in the [targetConnections] array.
   * This includes special handling for `NativePreviewViewOutput`.
   */
  private func updateOutputs(_ targetConnections: [CameraSessionConnection]) throws {
    // 1. Loop through all current CameraSession outputs - if it's not in our array, we remove it
    for currentlyAttachedOutput in self.session.outputs {
      if !targetConnections.contains(output: currentlyAttachedOutput) {
        // 1.1. We don't want this output - remove it!
        logger.info("Removing output \(currentlyAttachedOutput)...")
        self.session.removeOutput(currentlyAttachedOutput)
      }
    }
    // 2. Loop through all connections
    for connection in targetConnections {
      // 3. Loop through all outputs
      for outputConfiguration in connection.outputs {
        let output = outputConfiguration.output
        let containsOutput = try self.session.containsOutput(output)
        if !containsOutput {
          // 3.1. It doesn't exist yet - add it to the session..
          try session.addOutputWithNoConnections(output)
          // PATCH: Register the preview layer at its bind moment (setSessionWithNoConnection runs
          // inside addOutputWithNoConnections). Doing it here — rather than at the end of configure()
          // — keeps the teardown set exhaustive even if a later step of configure() throws.
          if let previewOutput = output as? any NativePreviewViewOutput {
            self.registerPreviewOutput(previewOutput)
          }
        }
      }
    }
  }

  private func updateConnections(_ targetConnections: [CameraSessionConnection]) throws {
    // By this time, `updateInputs(...)` and `updateOutputs(...)` has already been called.
    // This ensures that all unwanted inputs or outputs have been removed - and if an input
    // or output is removed from the session, the connection will also automatically be removed.
    // So we only need to worry about removing preview layer connections.

    // 1. Loop through all current CameraSession connections - if it's not in our array, we remove it
    for currentConnection in self.session.connections {
      if !targetConnections.contains(connection: currentConnection) {
        // 1.1. We don't want this connection - remove it!
        logger.info("Removing connection \(currentConnection)...")
        self.session.removeConnection(currentConnection)
      }
    }

    // 2. Add all new connections that we don't have yet:
    for connection in targetConnections {
      for outputConfiguration in connection.outputs {
        // 2.1. Add the camera -> output connection
        let containsConnection = try self.session.containsConnection(
          input: connection.input,
          output: outputConfiguration.output)
        if !containsConnection {
          try self.session.addConnection(
            input: connection.input,
            output: outputConfiguration.output)
        }

        // 2.2. If this `output` requires audio, add this connection too
        if let output = outputConfiguration.output as? any NativeCameraOutput {
          if output.requiresAudioInput {
            let hasAudioConnection = self.session.containsAudioConnection(to: output.output)
            if !hasAudioConnection {
              try self.session.addAudioConnection(to: output.output)
            }
          }
        }
      }
    }
  }

  private func applyInitialConfig(
    device: AVCaptureDevice, initialZoom: Double?, initialExposureBias: Double?
  )
    throws
  {
    try device.lockForConfiguration()
    defer { device.unlockForConfiguration() }
    if let initialZoom = initialZoom {
      let clamped = max(
        min(initialZoom, device.maxAvailableVideoZoomFactor), device.minAvailableVideoZoomFactor)
      device.videoZoomFactor = clamped
    }
    if let initialExposure = initialExposureBias {
      let clamped = max(
        min(Float(initialExposure), device.maxExposureTargetBias), device.minExposureTargetBias)
      device.setExposureTargetBias(clamped)
    }
  }

  // pragma MARK: On Started/Stopped Listeners
  func addOnStartedListener(onStarted: @escaping () -> Void) throws -> ListenerSubscription {
    return self.session.addListener(for: AVCaptureSession.didStartRunningNotification) { _ in
      onStarted()
    }
  }

  func addOnStoppedListener(onStopped: @escaping () -> Void) throws -> ListenerSubscription {
    return self.session.addListener(for: AVCaptureSession.didStopRunningNotification) { _ in
      onStopped()
    }
  }

  // pragma MARK: On Error Listener
  func addOnErrorListener(onError: @escaping (any Error) -> Void) throws -> ListenerSubscription {
    return self.session.addListener(for: AVCaptureSession.runtimeErrorNotification) {
      notification in
      if let errorAny = notification.userInfo?[AVCaptureSessionErrorKey],
        let error = errorAny as? NSError
      {
        onError(error)
      } else {
        let unknownError = RuntimeError.error(
          withMessage:
            "CameraSession encountered an Error, but the payload didn't contain an `AVCaptureSessionErrorKey`!"
        )
        onError(unknownError)
      }
    }
  }

  // pragma MARK: On Interrupted Listeners
  func addOnInterruptionStartedListener(
    onInterruptionStarted: @escaping (InterruptionReason) -> Void
  ) throws -> ListenerSubscription {
    return self.session.addListener(for: AVCaptureSession.wasInterruptedNotification) {
      notification in
      if let reasonAny = notification.userInfo?[AVCaptureSessionInterruptionReasonKey],
        let reasonRawValue = reasonAny as? NSNumber,
        let avReason = AVCaptureSession.InterruptionReason(rawValue: reasonRawValue.intValue)
      {
        let reason = InterruptionReason(reason: avReason)
        onInterruptionStarted(reason)
      } else {
        onInterruptionStarted(.unknown)
      }
    }
  }

  func addOnInterruptionEndedListener(onInterruptionEnded: @escaping () -> Void) throws
    -> ListenerSubscription
  {
    return self.session.addListener(for: AVCaptureSession.interruptionEndedNotification) { _ in
      onInterruptionEnded()
    }
  }
}
