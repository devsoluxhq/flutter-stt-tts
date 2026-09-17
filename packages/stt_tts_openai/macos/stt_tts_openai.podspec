require_relative '../cmake/apple_support'
Pod::Spec.new do |spec|
  SttTtsOpenAiPod.configure(spec, __dir__, 'macos')
end
