cmake_minimum_required(VERSION 3.22.1)
project(stt_tts LANGUAGES CXX)

if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|amd64|AMD64)$")
  set(STT_TTS_ARCH x64)
elseif(CMAKE_SYSTEM_PROCESSOR MATCHES "^(aarch64|arm64)$")
  set(STT_TTS_ARCH arm64)
else()
  message(FATAL_ERROR "stt_tts 1.0.0 Linux artifacts support x64 and arm64 only.")
endif()
if(NOT DEFINED STT_TTS_ARTIFACT_ROOT)
  set(STT_TTS_ARTIFACT_ROOT "${CMAKE_CURRENT_LIST_DIR}/../native/prebuilt/linux/${STT_TTS_ARCH}" CACHE PATH "Audited audio artifact directory")
endif()
include("${CMAKE_CURRENT_LIST_DIR}/../cmake/stt_tts_native.cmake")
stt_tts_add_audio(stt_tts_audio "linux-${STT_TTS_ARCH}")

set(stt_tts_bundled_libraries
  "$<TARGET_FILE:stt_tts_audio>"
  ${STT_TTS_RUNTIME_FILES}
  PARENT_SCOPE)
