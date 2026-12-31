import AVFoundation
import CoreML
import Flutter
import Foundation
import ImageIO
import UIKit
import Vision

/// Scores a recorded road video frame by frame with the on-device model
/// (Xcode generates a `HazardFrameScorer` class from the model; we load it by
/// URL instead so the app still builds and falls back if it is missing):
/// HazardFrameScorer.mlpackage (MobileCLIP2-S0 + hazard head, see ml/).
///
/// Channel `clear_roads/frames`:
///   score   {path, fps}           -> [{t, probs[6], sharpness, embedding}]
///   extract {path, times, prefix} -> [jpegPath]
///   isModelAvailable              -> Bool
///
/// The picking rules live in Dart (lib/models/video_frames.dart) so they are
/// unit-tested; this side only does the heavy lifting. Everything stays on
/// the phone.
final class RoadVideoAnalyzer: NSObject {
  static let classes = ["clear_road", "snow_ice", "animal", "fallen_tree", "pothole", "debris"]

  private let channel: FlutterMethodChannel
  private let queue = DispatchQueue(label: "clear_roads.frames", qos: .userInitiated)
  private lazy var model: VNCoreMLModel? = {
    guard let url = Bundle.main.url(forResource: "HazardFrameScorer", withExtension: "mlmodelc") else {
      return nil
    }
    let config = MLModelConfiguration()
    config.computeUnits = .all  // Neural Engine when available.
    guard let ml = try? MLModel(contentsOf: url, configuration: config) else { return nil }
    return try? VNCoreMLModel(for: ml)
  }()

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "clear_roads/frames", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "isModelAvailable":
      queue.async { [weak self] in
        let ok = self?.model != nil
        DispatchQueue.main.async { result(ok) }
      }
    case "score":
      guard let path = args["path"] as? String else {
        return result(FlutterError(code: "args", message: "path missing", details: nil))
      }
      let fps = args["fps"] as? Double ?? 2
      queue.async { [weak self] in
        guard let self = self else { return }
        do {
          let frames = try self.score(url: URL(fileURLWithPath: path), fps: fps)
          DispatchQueue.main.async { result(frames) }
        } catch {
          DispatchQueue.main.async {
            result(FlutterError(code: "score", message: error.localizedDescription, details: nil))
          }
        }
      }
    case "extract":
      guard let path = args["path"] as? String, let prefix = args["prefix"] as? String else {
        return result(FlutterError(code: "args", message: "path/prefix missing", details: nil))
      }
      let times = (args["times"] as? [NSNumber] ?? []).map { $0.doubleValue }
      queue.async { [weak self] in
        guard let self = self else { return }
        let paths = self.extract(url: URL(fileURLWithPath: path), times: times, prefix: prefix)
        DispatchQueue.main.async { result(paths) }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: Scoring

  private func generator(for asset: AVAsset, maxSide: CGFloat) -> AVAssetImageGenerator {
    let g = AVAssetImageGenerator(asset: asset)
    g.appliesPreferredTrackTransform = true
    g.maximumSize = CGSize(width: maxSide, height: maxSide)
    let tolerance = CMTime(value: 1, timescale: 10)
    g.requestedTimeToleranceBefore = tolerance
    g.requestedTimeToleranceAfter = tolerance
    return g
  }

  private func score(url: URL, fps: Double) throws -> [[String: Any]] {
    let asset = AVURLAsset(url: url)
    let duration = CMTimeGetSeconds(asset.duration)
    guard duration.isFinite, duration > 0 else { return [] }
    let gen = generator(for: asset, maxSide: 512)
    var out: [[String: Any]] = []
    var t = 0.0
    while t < duration {
      autoreleasepool {
        let time = CMTime(seconds: t, preferredTimescale: 600)
        if let image = try? gen.copyCGImage(at: time, actualTime: nil) {
          var entry: [String: Any] = ["t": t, "sharpness": Self.sharpness(image)]
          if let scored = classify(image) {
            entry["probs"] = scored.probs
            entry["embedding"] = scored.embedding
          } else {
            // No model in this build: rank by sharpness only. Every frame
            // reads as "clear road", so the picks come back low-confidence.
            entry["probs"] = [1.0, 0, 0, 0, 0, 0]
            entry["embedding"] = [Double]()
          }
          out.append(entry)
        }
      }
      t += 1 / fps
    }
    return out
  }

  private func classify(_ image: CGImage) -> (probs: [Double], embedding: [Double])? {
    guard let model = model else { return nil }
    let request = VNCoreMLRequest(model: model)
    request.imageCropAndScaleOption = .centerCrop
    do {
      try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
    } catch {
      return nil
    }
    var probs: [Double]?
    var embedding: [Double] = []
    for case let obs as VNCoreMLFeatureValueObservation in request.results ?? [] {
      guard let array = obs.featureValue.multiArrayValue else { continue }
      let values = (0..<array.count).map { array[$0].doubleValue }
      if obs.featureName == "probs" || values.count == Self.classes.count {
        probs = values
      } else {
        embedding = values
      }
    }
    guard let p = probs else { return nil }
    return (probs: p, embedding: embedding)
  }

  /// Variance of the Laplacian on a 256 px grayscale copy. Higher = sharper.
  static func sharpness(_ image: CGImage) -> Double {
    let scale = 256.0 / Double(max(image.width, image.height))
    let w = max(Int(Double(image.width) * scale), 3)
    let h = max(Int(Double(image.height) * scale), 3)
    var pixels = [UInt8](repeating: 0, count: w * h)
    let drew: Bool = pixels.withUnsafeMutableBytes { buf in
      guard let ctx = CGContext(
        data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
      else { return false }
      ctx.interpolationQuality = .medium
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drew else { return 0 }
    var sum = 0.0, sumSq = 0.0
    let n = Double((w - 2) * (h - 2))
    for y in 1..<(h - 1) {
      for x in 1..<(w - 1) {
        let i = y * w + x
        let lap = Double(pixels[i - 1]) + Double(pixels[i + 1]) + Double(pixels[i - w])
          + Double(pixels[i + w]) - 4 * Double(pixels[i])
        sum += lap
        sumSq += lap * lap
      }
    }
    let mean = sum / n
    return sumSq / n - mean * mean
  }

  // MARK: Export

  private func extract(url: URL, times: [Double], prefix: String) -> [String] {
    let gen = generator(for: AVURLAsset(url: url), maxSide: 1600)
    var paths: [String] = []
    for (i, t) in times.enumerated() {
      autoreleasepool {
        let time = CMTime(seconds: t, preferredTimescale: 600)
        guard let image = try? gen.copyCGImage(at: time, actualTime: nil) else { return }
        let path = "\(prefix)_\(i + 1)_\(Int(t * 10)).jpg"
        let dest = URL(fileURLWithPath: path)
        guard let out = CGImageDestinationCreateWithURL(
          dest as CFURL, "public.jpeg" as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(
          out, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        if CGImageDestinationFinalize(out) { paths.append(path) }
      }
    }
    return paths
  }
}
