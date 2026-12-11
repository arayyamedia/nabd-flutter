Pod::Spec.new do |s|
  s.name             = 'nabd_flutter'
  s.version          = '1.4.0'
  s.summary          = 'Nabd push notifications (APNs) for Flutter.'
  s.description      = 'Registers the device with Nabd, handles opens and buttons. The Notification Service Extension file (NSE/) is copied into the app.'
  s.homepage         = 'https://trynabd.com'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Arayya Media Group' => 'info@arayya.net' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'Flutter'
  s.weak_frameworks = 'ActivityKit' # Live Activities (iOS 16.1+); the pod still runs on iOS 15
  s.platform = :ios, '15.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'
  s.resource_bundles = { 'nabd_flutter_privacy' => ['Resources/PrivacyInfo.xcprivacy'] }
end
