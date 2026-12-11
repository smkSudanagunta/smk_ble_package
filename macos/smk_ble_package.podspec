Pod::Spec.new do |s|
  s.name = 'smk_ble_package'
  s.version = '0.1.0'
  s.summary = 'Flutter BLE central and peripheral plugin backed by Core Bluetooth.'
  s.homepage = 'https://github.com/smkSudanagunta/smk_ble_package'
  s.license = { :file => '../LICENSE' }
  s.author = 'smkSudanagunta'
  s.source = { :path => '.' }
  s.source_files = 'smk_ble_package/Sources/smk_ble_package/*.swift'
  s.dependency 'FlutterMacOS'
  s.platform = :osx, '10.15'
  s.swift_version = '5.0'
end
