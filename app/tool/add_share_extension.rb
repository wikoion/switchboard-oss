# Adds the ShareExtension app extension to ios/Runner.xcodeproj, as
# add_notification_extension.rb added NotificationService. Safe to run
# again: it does nothing when the target exists.
#   tool/add_share_extension.sh
require 'xcodeproj'

project = Xcodeproj::Project.open(File.expand_path('../ios/Runner.xcodeproj', __dir__))
name = 'ShareExtension'
if project.targets.any? { |t| t.name == name }
  puts "#{name} already present"
  exit 0
end

app = project.targets.find { |t| t.name == 'Runner' }
generated = project.files.find { |f| f.path.to_s.end_with?('Generated.xcconfig') }

ext = project.new_target(:app_extension, name, :ios, '15.0', nil, :swift)

release = ext.build_configurations.find { |c| c.name == 'Release' }
unless ext.build_configurations.any? { |c| c.name == 'Profile' }
  profile = ext.add_build_configuration('Profile', :release)
  profile.build_settings.merge!(release.build_settings)
end
ext.build_configurations.each do |c|
  c.base_configuration_reference = generated # FLUTTER_BUILD_NAME and NUMBER
  c.build_settings.merge!(
    'PRODUCT_BUNDLE_IDENTIFIER' => 'com.richarddraycott.switchboard.ShareExtension',
    'PRODUCT_NAME' => '$(TARGET_NAME)',
    'INFOPLIST_FILE' => "#{name}/Info.plist",
    'CODE_SIGN_ENTITLEMENTS' => "#{name}/#{name}.entitlements",
    'CODE_SIGN_STYLE' => 'Automatic',
    'SWIFT_VERSION' => '5.0',
    'IPHONEOS_DEPLOYMENT_TARGET' => '15.0',
    'TARGETED_DEVICE_FAMILY' => '1,2',
    'SKIP_INSTALL' => 'YES',
    'GENERATE_INFOPLIST_FILE' => 'NO',
    'SWIFT_OBJC_BRIDGING_HEADER' => "#{name}/#{name}-Bridging-Header.h",
    # The core's share calls live in the Rust core, which the
    # switchboard_core pod force-loads into its framework. The app embeds
    # that framework; the extension links it from there rather than
    # building the core a second time. Naming it here also makes Xcode
    # build the pod first.
    'FRAMEWORK_SEARCH_PATHS' => ['$(inherited)', '$(BUILT_PRODUCTS_DIR)/switchboard_core'],
    'OTHER_LDFLAGS' => ['$(inherited)', '-framework', 'switchboard_core'],
    'LD_RUNPATH_SEARCH_PATHS' => ['$(inherited)', '@executable_path/Frameworks', '@executable_path/../../Frameworks'],
  )
end

group = project.main_group.find_subpath(name, true)
group.set_source_tree('<group>')
group.set_path(name)
sources = %w[ShareViewController.swift ShareCore.swift MediaStager.swift].map { |f| group.new_reference(f) }
ext.add_file_references(sources)
group.new_reference('Info.plist')
group.new_reference("#{name}.entitlements")
group.new_reference("#{name}-Bridging-Header.h")

# The shared keychain items (the session the extension sends as) and the
# store migration.
runner_group = project.main_group['Runner']
shared = runner_group.files.find { |f| f.path == 'SharedSession.swift' }
ext.add_file_references([shared])
migration = runner_group.files.find { |f| f.path == 'StoreMigration.swift' } || runner_group.new_reference('StoreMigration.swift')
app.add_file_references([migration]) unless app.source_build_phase.files_references.include?(migration)
unit = project.targets.find { |t| t.name == 'RunnerTests' }
tests_group = project.main_group['RunnerTests']
migration_tests = tests_group.files.find { |f| f.path == 'StoreMigrationTests.swift' } || tests_group.new_reference('StoreMigrationTests.swift')
unit.add_file_references([migration_tests]) unless unit.source_build_phase.files_references.include?(migration_tests)

# Embed it beside the notification extension.
embed = app.copy_files_build_phases.find { |p| p.name == 'Embed Foundation Extensions' }
embed.add_file_reference(ext.product_reference).settings = { 'ATTRIBUTES' => ['RemoveHeadersOnCopy'] }
app.add_dependency(ext)

project.save
puts "Added #{name}"
