# Adds RunnerUITests (the share sheet driver for
# test-incoming-media-share-ios.sh) to ios/Runner.xcodeproj, with a shared
# scheme of its own so the normal Runner scheme's tests don't include it.
# Safe to run again.
#   tool/add_share_extension.sh ui-tests
require 'xcodeproj'

project = Xcodeproj::Project.open(File.expand_path('../ios/Runner.xcodeproj', __dir__))
name = 'RunnerUITests'
if project.targets.any? { |t| t.name == name }
  puts "#{name} already present"
  exit 0
end
app = project.targets.find { |t| t.name == 'Runner' }
tests = project.new_target(:ui_test_bundle, name, :ios, '15.0', nil, :swift)
unless tests.build_configurations.any? { |c| c.name == 'Profile' }
  release = tests.build_configurations.find { |c| c.name == 'Release' }
  tests.add_build_configuration('Profile', :release).build_settings.merge!(release.build_settings)
end
tests.build_configurations.each do |c|
  c.build_settings.merge!(
    'PRODUCT_BUNDLE_IDENTIFIER' => 'com.richarddraycott.switchboard.RunnerUITests',
    'PRODUCT_NAME' => '$(TARGET_NAME)',
    'TEST_TARGET_NAME' => 'Runner',
    'SWIFT_VERSION' => '5.0',
    'IPHONEOS_DEPLOYMENT_TARGET' => '15.0',
    'TARGETED_DEVICE_FAMILY' => '1,2',
    'GENERATE_INFOPLIST_FILE' => 'YES',
    'CODE_SIGN_STYLE' => 'Automatic',
  )
end
tests.add_dependency(app)
group = project.main_group.find_subpath(name, true)
group.set_source_tree('<group>')
group.set_path(name)
tests.add_file_references([group.new_reference('ShareSheetUITests.swift')])
project.save

scheme = Xcodeproj::XCScheme.new
scheme.configure_with_targets(app, tests)
scheme.test_action.build_configuration = 'Debug'
scheme.save_as(project.path, 'ShareSheetUITests', true)
puts "Added #{name}"
