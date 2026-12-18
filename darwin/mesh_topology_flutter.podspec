#
# CocoaPods spec. With `sharedDarwinSource: true` Flutter looks for this file
# in `darwin/`; Swift Package Manager builds use `darwin/mesh_topology_flutter/Package.swift`.
# Run `pod lib lint mesh_topology_flutter.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'mesh_topology_flutter'
  s.version          = '1.0.0'
  s.summary          = 'Offline mesh networking for Flutter over Bluetooth LE and MultipeerConnectivity.'
  s.description      = <<-DESC
Offline mesh networking for Flutter: encrypted device-to-device messaging over
Bluetooth LE (CoreBluetooth peripheral + central) and, optionally,
MultipeerConnectivity. No internet or cellular infrastructure required.
                       DESC
  s.homepage         = 'https://github.com/jayesh-developer/mesh_topology_flutter'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Hardasani Jayeshkumar' => '130272191+jayesh-developer@users.noreply.github.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'mesh_topology_flutter/Sources/mesh_topology_flutter/**/*.swift'
  s.resource_bundles = {
    'mesh_topology_flutter_privacy' => ['mesh_topology_flutter/Sources/mesh_topology_flutter/Resources/PrivacyInfo.xcprivacy']
  }
  s.dependency 'Flutter'
  s.platform = :ios, '13.0'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'
end
