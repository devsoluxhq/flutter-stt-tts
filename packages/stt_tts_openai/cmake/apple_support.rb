require 'digest'
require 'json'
require 'pathname'
require 'find'
require 'open3'
require 'shellwords'
require 'rbconfig'

module SttTtsOpenAiPod
  # directory is the platform directory that holds the podspec. The Swift
  # package below it (stt_tts_openai/Package.swift) and its build-tool plugin
  # call this with spec = nil, so both Apple routes verify the same inputs.
  # With spec = nil it returns the verified link settings.
  def self.configure(spec, directory, platform)
    raise 'Unsupported OpenAI Apple platform' unless %w[ios macos].include?(platform)
    package = File.expand_path('..', directory)
    # CocoaPods file patterns must remain below the podspec directory, and
    # Swift Package Manager binary targets below the package directory.
    relative = 'stt_tts_openai/Frameworks/stt_tts_openai.xcframework'
    framework = File.join(directory, relative)
    unless File.directory?(framework)
      raise "Missing #{framework}; supply the reviewed OpenAI XCFramework before CocoaPods or Swift Package Manager integration."
    end
    framework_real = File.realpath(framework)
    inventory_path = "#{framework}.files.json"
    link_path = "#{framework}.link.json"
    raise 'Missing reviewed OpenAI XCFramework inventory' unless File.file?(inventory_path)
    inventory = JSON.parse(File.read(inventory_path))
    raise 'Invalid OpenAI XCFramework inventory' unless inventory.is_a?(Hash) && !inventory.empty?
    actual = []
    Find.find(framework) do |path|
      real = File.realpath(path)
      unless real == framework_real || real.start_with?(framework_real + File::SEPARATOR)
        raise "OpenAI XCFramework symlink escapes its target directory: #{path}"
      end
      actual << path.delete_prefix("#{framework}/") if File.file?(path)
    end
    raise 'Unexpected OpenAI XCFramework files' unless inventory.keys.sort == actual.sort
    native_files = []
    inventory.each do |relative_path, expected|
      unless relative_path.is_a?(String) && !Pathname.new(relative_path).absolute? &&
             !(relative_path.split('/') & ['.', '..']).any? &&
             !relative_path.include?('\\') && !relative_path.include?(':') &&
             !relative_path.include?('//')
        raise 'Invalid OpenAI inventory path'
      end
      resolved = File.realpath(File.join(framework, relative_path))
      raise 'Invalid OpenAI inventory path' unless resolved.start_with?(framework_real + File::SEPARATOR)
      raise 'Invalid artifact hash' unless expected.is_a?(String) && expected.match?(/\A[a-f0-9]{64}\z/)
      raise 'OpenAI XCFramework digest mismatch' unless Digest::SHA256.file(resolved).hexdigest == expected
      prefix = File.binread(resolved, 8)
      native_magic = ["!<arch>\n".b, "!<thin>\n".b] +
        [0xfeedface, 0xcefaedfe, 0xfeedfacf, 0xcffaedfe,
         0xcafebabe, 0xbebafeca, 0xcafebabf, 0xbfbafeca].map { |value| [value].pack('N') }
      if native_magic.any? { |magic| prefix.start_with?(magic) } || resolved.end_with?('.a', '.dylib')
        # The supported arm64 device/simulator slices are individual static
        # archives. Dynamic or fat inputs need a revised artifact contract.
        raise 'OpenAI Apple slice must be a regular static archive' unless prefix == "!<arch>\n".b
        native_files << resolved
      end
    end
    raise 'OpenAI XCFramework contains no static native slice' if native_files.empty?

    raise 'Missing reviewed Rust static-link requirements' unless File.file?(link_path)
    linkage = JSON.parse(File.read(link_path))
    unless linkage.is_a?(Hash) && linkage['schema'] == 1 && linkage['platform'] == platform &&
           linkage['linkage'] == 'static'
      raise 'Invalid Rust static-link requirements'
    end
    %w[libraries frameworks].each do |field|
      entries = linkage[field]
      unless entries.is_a?(Array) && entries.uniq == entries &&
             entries.all? { |name| name.is_a?(String) && name.match?(/\A[A-Za-z][A-Za-z0-9_+.-]*\z/) }
        raise "Invalid Rust #{field} requirements"
      end
    end

    audit_root = File.realpath(ENV.fetch('STT_TTS_NATIVE_AUDIT_ROOT'))
    audit_manifest = File.realpath(ENV.fetch('STT_TTS_NATIVE_AUDIT_MANIFEST'))
    audit_tool = File.realpath(ENV.fetch('STT_TTS_NATIVE_AUDIT_TOOL'))
    interpreter = ENV.fetch('STT_TTS_AUDIT_PYTHON', 'python3')
    command = [interpreter, audit_tool, '--root', audit_root, '--manifest', audit_manifest,
               '--stage', 'native-inputs', '--target', platform]
    native_files.uniq.each { |path| command.concat(['--require-file', path]) }
    _output, error, status = Open3.capture3(*command)
    raise "OpenAI native audit rejected this build: #{error}" unless status.success?

    header = File.join(package, 'native/include/stt_tts_openai.h')
    license = File.join(package, 'LICENSE')
    unless File.file?(license)
      raise 'Supply the chosen adapter LICENSE before CocoaPods or Swift Package Manager integration'
    end
    retained_symbols = File.read(header).scan(/\b(stt_openai_[a-z0-9_]+)\s*\(/).flatten.uniq
    raise 'OpenAI bridge header declares no FFI functions' if retained_symbols.empty?
    if spec.nil?
      return {
        'libraries' => linkage['libraries'], 'frameworks' => linkage['frameworks'],
        'retained_symbols' => retained_symbols
      }
    end

    spec.name = 'stt_tts_openai'
    spec.version = '1.0.0'
    spec.summary = 'Optional text-only OpenAI worker bridge.'
    spec.description = 'A C ABI around a pinned async-openai text streaming implementation.'
    spec.homepage = ENV.fetch('STT_TTS_HOMEPAGE')
    spec.license = { :type => ENV.fetch('STT_TTS_LICENSE_SPDX'), :file => '../LICENSE' }
    spec.author = { ENV.fetch('STT_TTS_AUTHOR_NAME') => ENV.fetch('STT_TTS_AUTHOR_EMAIL') }
    spec.source = { :path => '.' }
    spec.vendored_frameworks = relative
    spec.static_framework = true
    spec.libraries = linkage['libraries'] unless linkage['libraries'].empty?
    spec.frameworks = linkage['frameworks'] unless linkage['frameworks'].empty?
    spec.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
    # Runtime symbol lookup cannot pull static archive members into the app.
    # These flags must reach the final application link, not only the pod.
    spec.user_target_xcconfig = {
      'OTHER_LDFLAGS' => '$(inherited) ' + retained_symbols.map { |name| "-Wl,-u,_#{name}" }.join(' ')
    }
    guard_environment = {
      'STT_TTS_NATIVE_AUDIT_ROOT' => audit_root,
      'STT_TTS_NATIVE_AUDIT_MANIFEST' => audit_manifest,
      'STT_TTS_NATIVE_AUDIT_TOOL' => audit_tool,
      'STT_TTS_AUDIT_PYTHON' => interpreter
    }
    script = "set -eu\n" + guard_environment.map do |key, value|
      "export #{key}=#{Shellwords.escape(value)}\n"
    end.join
    script += Shellwords.join([
      RbConfig.ruby, '-r', File.realpath(__FILE__), '-e',
      "SttTtsOpenAiPod.configure(nil, #{File.realpath(directory).inspect}, #{platform.inspect})"
    ])
    spec.script_phase = {
      :name => 'Verify OpenAI native inputs', :script => script,
      :execution_position => :before_compile, :shell_path => '/bin/sh'
    }
    if platform == 'ios'
      spec.platform = :ios, '16.0'
      spec.dependency 'Flutter'
    else
      spec.platform = :osx, '13.0'
      spec.dependency 'FlutterMacOS'
    end
  end

  # Swift Package Manager manifest: verifies the inputs, as `pod install`
  # does, and prints the verified link settings as the last output line.
  def self.swift_package_manifest(directory, platform)
    $stdout.puts JSON.generate(configure(nil, directory, platform))
  rescue StandardError => e
    swift_package_reject(e)
  end

  # Swift Package Manager build-tool plugin: verifies the inputs before every
  # build, as the before_compile script phase does. Xcode caches the evaluated
  # manifest across builds, so the plugin also passes the link settings that
  # this cached evaluation applied; they must still match the verified inputs.
  def self.swift_package_build(directory, platform, applied_json)
    verified = configure(nil, directory, platform)
    applied = JSON.parse(applied_json)
    return if applied == verified
    raise "The cached Swift package manifest links #{JSON.generate(applied)}, but the verified " \
          "inputs require #{JSON.generate(verified)}. Xcode re-evaluates Package.swift only when " \
          'it or the build environment changes, not after flutter clean. Remove Swift Package ' \
          "Manager's manifest cache (~/Library/Caches/org.swift.swiftpm/manifests) and build again."
  rescue StandardError => e
    swift_package_reject(e)
  end

  # Xcode reports "error:" lines from a prebuild command as build errors, so
  # Flutter shows the reason instead of only the plugin's exit status.
  def self.swift_package_reject(error)
    $stderr.puts "error: stt_tts_openai: #{error.message.split.join(' ')}"
    exit 1
  end
end
