Pod::Spec.new do |s|
  s.name = 'stt_tts_audio_device'
  s.version = '1.0.0'
  s.summary = 'Bounded native microphone capture and PCM playback.'
  s.description = 'AVAudioEngine device I/O for the stt_tts offline voice pipeline.'
  s.homepage = 'https://example.invalid/stt-tts'
  s.license = { :type => 'Proprietary', :text => 'Application-owned source; set a distribution license before publication.' }
  s.author = { 'stt-tts contributors' => 'maintainer@example.invalid' }
  s.source = { :path => '.' }
  s.source_files = 'stt_tts_audio_device/Sources/stt_tts_audio_device/**/*.swift'
  s.dependency 'FlutterMacOS'
  s.platform = :osx, '12.0'
  s.frameworks = 'AVFoundation'
  s.swift_version = '5.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end
