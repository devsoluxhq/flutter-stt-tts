require_relative '../cmake/apple_pod_support'

Pod::Spec.new do |spec|
  SttTtsPodSupport.configure(spec, __dir__, 'macos')
end
