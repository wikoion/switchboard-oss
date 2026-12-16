# Generates PhotosAppCheck.xcodeproj in the directory given: a do-nothing
# host app and the UI test bundle (PhotosAppCheckUITests.swift) that opens
# the newest photo and video in the Simulator's Photos app. Used by
# check-photos-app.sh; the project is throwaway and never checked in.
#   ruby gen.rb <dir>
require 'fileutils'
require 'xcodeproj'

dir = File.expand_path(ARGV.fetch(0))
src = __dir__
FileUtils.mkdir_p(dir)
%w[HostApp.swift PhotosAppCheckUITests.swift].each { |f| FileUtils.cp(File.join(src, f), dir) }

project = Xcodeproj::Project.new(File.join(dir, 'PhotosAppCheck.xcodeproj'))
common = {
  'SWIFT_VERSION' => '5.0',
  'IPHONEOS_DEPLOYMENT_TARGET' => '15.0',
  'TARGETED_DEVICE_FAMILY' => '1',
  'GENERATE_INFOPLIST_FILE' => 'YES',
  'CODE_SIGN_STYLE' => 'Manual',
  'CODE_SIGN_IDENTITY' => '-',
  'DEVELOPMENT_TEAM' => '',
}

host = project.new_target(:application, 'PhotosAppCheckHost', :ios, '15.0', nil, :swift)
host.build_configurations.each do |c|
  c.build_settings.merge!(common).merge!(
    'PRODUCT_BUNDLE_IDENTIFIER' => 'com.richarddraycott.switchboard.photosappcheck',
    'PRODUCT_NAME' => '$(TARGET_NAME)',
    'INFOPLIST_KEY_UILaunchScreen_Generation' => 'YES',
  )
end
host.add_file_references([project.main_group.new_reference('HostApp.swift')])

tests = project.new_target(:ui_test_bundle, 'PhotosAppCheckUITests', :ios, '15.0', nil, :swift)
tests.build_configurations.each do |c|
  c.build_settings.merge!(common).merge!(
    'PRODUCT_BUNDLE_IDENTIFIER' => 'com.richarddraycott.switchboard.photosappcheck.uitests',
    'PRODUCT_NAME' => '$(TARGET_NAME)',
    'TEST_TARGET_NAME' => 'PhotosAppCheckHost',
  )
end
tests.add_dependency(host)
tests.add_file_references([project.main_group.new_reference('PhotosAppCheckUITests.swift')])
project.save

scheme = Xcodeproj::XCScheme.new
scheme.configure_with_targets(host, tests)
scheme.save_as(project.path, 'PhotosAppCheck', true)
puts "Generated #{project.path}"
