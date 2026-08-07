///
/// AVCaptureInput+isMicrophone.swift
/// VisionCamera
/// Copyright © 2025 Marc Rousavy @ Margelo
///

import AVFoundation
import Foundation
import NitroModules

extension AVCaptureInput {
  var isMicrophone: Bool {
    guard let deviceInput = self as? AVCaptureDeviceInput else {
      return false
    }
    // PATCH: Check the device's media type instead of comparing `deviceType` against `.microphone`:
    // that constant (`AVCaptureDeviceTypeMicrophone`) is an iOS 17+ weak-linked symbol, and the Swift
    // optimizer hoists its load out of the `#available(iOS 17.0, *)` branch (out of the
    // `session.inputs` loop in `HybridCameraSession.updateInputs`). On iOS 16 the symbol resolves to
    // NULL and dereferencing it crashes with SIGSEGV (0x0).
    // See https://github.com/mrousavy/react-native-vision-camera/issues/4026
    return deviceInput.device.hasMediaType(.audio)
  }
}
