require 'digest'
require 'json'
require 'pathname'
require 'open3'
require 'find'
require 'shellwords'
require 'rbconfig'

module SttTtsPodSupport
  # pod_directory is the platform directory that holds the podspec. The Swift
  # package below it (stt_tts/Package.swift) calls this with spec = nil, so
  # both Apple routes verify the same artifact root.
  def self.configure(spec, pod_directory, platform)
    artifact_root = File.join(pod_directory, 'stt_tts', 'Frameworks')
    manifest_path = File.join(artifact_root, 'artifacts.json')
    unless File.file?(manifest_path)
      raise "Missing #{manifest_path}; supply the audited Apple artifacts before CocoaPods or Swift Package Manager integration."
    end
    artifact_root_real = File.realpath(artifact_root)
    manifest = JSON.parse(File.read(manifest_path))
    unless manifest['schema'] == 1 && manifest['project_version'] == '1.0.0' &&
           manifest['sherpa_version'] == '1.13.8' && manifest['platform'] == platform &&
           manifest['onnxruntime_version'].is_a?(String) && !manifest['onnxruntime_version'].empty?
      raise 'Apple artifact manifest does not match stt_tts 1.0.0 / sherpa-onnx 1.13.8.'
    end
    checksums = manifest.fetch('sha256')
    raise 'Apple artifact sha256 must be a nonempty object.' unless checksums.is_a?(Hash) && !checksums.empty?
    listed_files = []
    checksums.each do |relative, expected|
      unless relative.is_a?(String) && !Pathname.new(relative).absolute? &&
             !(relative.split('/') & ['.', '..']).any? && !relative.include?('\\') &&
             !relative.include?(':') && !relative.include?('//') &&
             expected.is_a?(String) && expected.match?(/\A[a-f0-9]{64}\z/)
        raise "Invalid Apple artifact path or SHA-256: #{relative}"
      end
      candidate = File.join(artifact_root, relative)
      unless File.realpath(candidate).start_with?(artifact_root_real + File::SEPARATOR)
        raise "Apple native artifact symlink escapes its target directory: #{candidate}"
      end
      unless File.file?(candidate) && Digest::SHA256.file(candidate).hexdigest == expected
        raise "Missing or changed Apple native artifact: #{candidate}"
      end
      listed_files << File.expand_path(candidate)
    end
    # No wildcard distribution of unreviewed framework content.
    actual_files = []
    Find.find(artifact_root) do |path|
      resolved = File.realpath(path)
      unless resolved == artifact_root_real || resolved.start_with?(artifact_root_real + File::SEPARATOR)
        raise "Apple artifact symlink escapes its target directory: #{path}"
      end
      actual_files << File.expand_path(path) if File.file?(path) && path != manifest_path
    end
    unless (actual_files - listed_files).empty?
      raise "Apple artifact manifest omits files: #{(actual_files - listed_files).join(', ')}"
    end
    %w[SherpaOnnxC.xcframework OnnxRuntime.xcframework].each do |framework|
      unless File.directory?(File.join(artifact_root, framework)) &&
             checksums.keys.any? { |entry| entry.start_with?(framework + '/') }
        raise "Missing verified static XCFramework: #{framework}"
      end
    end
    required_header = 'include/sherpa-onnx/c-api/c-api.h'
    raise "Manifest must verify #{required_header}." unless checksums.key?(required_header)
    unless checksums[required_header] == '2a1b95084be8fd1deb3228fcad2fd3f7f0258b64582f7402281ec174c7b7f4ce'
      raise 'The supplied C header is not the reviewed sherpa-onnx v1.13.8 header.'
    end

    # Evidence covers the complete native inputs, including the separately
    # owned LiteRT engine. -dead_strip alone cannot certify a text-only binary.
    audit_root = File.realpath(ENV.fetch('STT_TTS_NATIVE_AUDIT_ROOT'))
    audit_manifest = File.realpath(ENV.fetch('STT_TTS_NATIVE_AUDIT_MANIFEST'))
    audit_tool = File.expand_path('../tool/audit_native_artifacts.py', pod_directory)
    output, error, status = Open3.capture3(
      ENV.fetch('STT_TTS_AUDIT_PYTHON', 'python3'), audit_tool,
      '--root', audit_root, '--manifest', audit_manifest,
      '--stage', 'native-inputs', '--target', platform
    )
    raise "Native text/audio audit rejected this build: #{error}" unless status.success?
    audit_result = JSON.parse(output)
    unless audit_result.fetch('native_packages').fetch('onnxruntime') == manifest['onnxruntime_version']
      raise 'Apple artifact and native audit disagree on the ONNX Runtime version'
    end
    audited_paths = audit_result.fetch('binary_files')
                        .map { |path| File.realpath(path) }
    # Require every native framework binary to participate in that inventory.
    listed_files.each do |path|
      next unless path.include?('.xcframework/')
      bytes = File.binread(path, 8)
      native_magic = ["!<arch>\n".b, "!<thin>\n".b,
                      [0xfeedface, 0xcefaedfe, 0xfeedfacf, 0xcffaedfe,
                       0xcafebabe, 0xbebafeca, 0xcafebabf, 0xbfbafeca]
                        .map { |value| [value].pack('N') }].flatten
      next unless native_magic.any? { |magic| bytes.start_with?(magic) } ||
                  path.end_with?('.a', '.dylib')
      # Baseline XCFramework slices are arm64 regular static archives.
      # static_framework on the pod does not convert a vendored dylib.
      unless bytes == "!<arch>\n".b
        raise "Expected a regular static archive in the Apple artifact contract: #{path}"
      end
      unless audited_paths.include?(File.realpath(path))
        raise "Framework binary is absent from the native audit: #{path}"
      end
    end

    shim_header = File.expand_path('../native/include/stt_tts_audio.h', pod_directory)
    shim_source = File.expand_path('../native/src/stt_tts_audio.cc', pod_directory)
    license_file = File.expand_path('../LICENSE', pod_directory)
    [shim_header, shim_source, license_file].each do |path|
      raise "Required package file is missing: #{path}" unless File.file?(path)
    end
    retained_symbols = File.read(shim_header).scan(/\b(stt_tts_[a-z0-9_]+)\s*\(/).flatten.uniq
    raise 'No exported bridge functions found in stt_tts_audio.h.' if retained_symbols.empty?
    # The same verification runs at build time. pod install alone is not a
    # gate for changed frameworks or a previously generated Pods project.
    return if spec.nil?

    guard_environment = {
      'STT_TTS_NATIVE_AUDIT_ROOT' => audit_root,
      'STT_TTS_NATIVE_AUDIT_MANIFEST' => audit_manifest,
      'STT_TTS_AUDIT_PYTHON' => ENV.fetch('STT_TTS_AUDIT_PYTHON', 'python3')
    }
    guard_script = "set -eu\n" + guard_environment.map do |key, value|
      "export #{key}=#{Shellwords.escape(value)}\n"
    end.join
    guard_script += Shellwords.join([
      RbConfig.ruby, '-r', File.realpath(__FILE__), '-e',
      "SttTtsPodSupport.configure(nil, #{File.realpath(pod_directory).inspect}, #{platform.inspect})"
    ])
    spec.script_phase = {
      :name => 'Verify stt_tts native inputs', :script => guard_script,
      :execution_position => :before_compile, :shell_path => '/bin/sh'
    }

    # These values are project metadata, not invented publication coordinates.
    spec.name = 'stt_tts'
    spec.version = '1.0.0'
    spec.summary = 'Offline speech C API binding for stt_tts.'
    spec.homepage = ENV.fetch('STT_TTS_HOMEPAGE')
    spec.author = { ENV.fetch('STT_TTS_AUTHOR_NAME') => ENV.fetch('STT_TTS_AUTHOR_EMAIL') }
    spec.license = { :type => ENV.fetch('STT_TTS_LICENSE_SPDX'), :file => '../LICENSE' }
    spec.source = { :path => '.' }
    spec.source_files = 'stt_tts/Sources/stt_tts/**/*.cc'
    spec.vendored_frameworks = 'stt_tts/Frameworks/SherpaOnnxC.xcframework', 'stt_tts/Frameworks/OnnxRuntime.xcframework'
    spec.static_framework = true
    spec.libraries = 'c++'
    spec.frameworks = 'Foundation', 'Accelerate'
    spec.pod_target_xcconfig = {
      'CLANG_CXX_LANGUAGE_STANDARD' => 'c++17',
      'CLANG_CXX_LIBRARY' => 'libc++',
      'GCC_ENABLE_CPP_EXCEPTIONS' => 'YES',
      'GCC_SYMBOLS_PRIVATE_EXTERN' => 'YES',
      'DEAD_CODE_STRIPPING' => 'YES',
      'HEADER_SEARCH_PATHS' => '$(inherited) "$(PODS_TARGET_SRCROOT)/../native/include" "$(PODS_TARGET_SRCROOT)/stt_tts/Frameworks/include"'
    }
    # Dart's runtime lookup does not give the static linker a reference. Keep
    # only this bridge's explicit C surface; never force-load every dependency.
    spec.user_target_xcconfig = {
      'OTHER_LDFLAGS' => '$(inherited) ' + retained_symbols.map { |name| "-Wl,-u,_#{name}" }.join(' ')
    }
    if platform == 'ios'
      spec.ios.deployment_target = '16.0'
      spec.dependency 'Flutter'
    elsif platform == 'macos'
      spec.osx.deployment_target = '13.0'
      spec.dependency 'FlutterMacOS'
    else
      raise "Unsupported Apple platform: #{platform}"
    end
  end
end
