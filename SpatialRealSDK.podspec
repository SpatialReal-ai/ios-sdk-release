Pod::Spec.new do |spec|
  spec.name         = "SpatialRealSDK"
  spec.version      = "1.0.0-beta.14"
  spec.summary      = "SpatialReal iOS SDK - real-time avatar rendering, driving and voice chat"
  spec.description  = <<-DESC
                      SpatialRealSDK is a high-performance avatar rendering SDK that provides real-time rendering,
                      audio-driven animation and managed voice chat against the SpatialReal platform.
                      Binary distribution (SpatialRealSDK.xcframework: ios-arm64 + ios-arm64-simulator).
                      DESC
  spec.homepage     = "https://github.com/SpatialReal-ai/ios-sdk-release"
  spec.license      = { :type => "MIT" }
  spec.author       = { "SpatialReal" => "dev@spatialreal.ai" }
  spec.platform     = :ios, "16.0"
  spec.ios.deployment_target = "16.0"
  spec.swift_version = "6.0"
  spec.source       = {
    :http => "https://github.com/SpatialReal-ai/ios-sdk-release/releases/download/v1.0.0-beta.14/SpatialRealSDK_202612291613.zip",
    :type => "zip",
    :sha256 => "ae42dc118c4f8e5f1e803cc382ea90c09889a3ab782b4b4f4a05a5e86727b3c0"
  }
  spec.vendored_frameworks = "SpatialRealSDK.xcframework"
  spec.frameworks = [
    'Foundation',
    'UIKit',
    'Metal',
    'MetalKit',
    'CoreML',
    'Accelerate',
    'AVFoundation',
    'AudioToolbox',
    'CoreGraphics',
    'CoreVideo'
  ]
  spec.libraries = [
    'c++',
    'z'
  ]
  # The xcframework ships arm64 device + arm64 simulator slices only (no x86_64 simulator).
  spec.pod_target_xcconfig  = { 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'x86_64' }
  spec.user_target_xcconfig = { 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'x86_64' }
end
