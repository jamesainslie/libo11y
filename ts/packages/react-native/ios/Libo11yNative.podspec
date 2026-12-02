require 'json'

package = JSON.parse(File.read(File.join(__dir__, '..', 'package.json')))

Pod::Spec.new do |s|
  s.name           = 'Libo11yNative'
  s.version        = package['version']
  s.summary        = 'The libo11y native module for React Native on iOS'
  s.description    = 'Reads the process start time and keeps the crash and hang reports MetricKit delivers, for @libo11y/rum-react-native.'
  s.license        = package['license']
  s.author         = 'libo11y'
  s.homepage       = 'https://github.com/libo11y/libo11y/tree/main/ts/packages/react-native'
  s.platforms      = { :ios => '15.1' }
  s.swift_version  = '5.9'
  s.source         = { git: 'https://github.com/libo11y/libo11y.git' }
  s.static_framework = true

  s.dependency 'ExpoModulesCore'
  s.frameworks = 'MetricKit'

  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES'
  }

  s.source_files = '*.swift'
end
