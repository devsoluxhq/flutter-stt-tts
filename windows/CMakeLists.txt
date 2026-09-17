cmake_minimum_required(VERSION 3.22.1)
project(stt_tts LANGUAGES CXX)

if(NOT CMAKE_SIZEOF_VOID_P EQUAL 8 OR CMAKE_GENERATOR_PLATFORM MATCHES "[Aa][Rr][Mm]" OR
   CMAKE_SYSTEM_PROCESSOR MATCHES "[Aa][Rr][Mm]|aarch64" OR
   CMAKE_CXX_COMPILER_ARCHITECTURE_ID MATCHES "[Aa][Rr][Mm]" OR
   MSVC_CXX_ARCHITECTURE_ID MATCHES "[Aa][Rr][Mm]")
  message(FATAL_ERROR "stt_tts 1.0.0 Windows artifacts require x64.")
endif()
if(NOT DEFINED STT_TTS_ARTIFACT_ROOT)
  set(STT_TTS_ARTIFACT_ROOT "${CMAKE_CURRENT_LIST_DIR}/../native/prebuilt/windows/x64" CACHE PATH "Audited audio artifact directory")
endif()
include("${CMAKE_CURRENT_LIST_DIR}/../cmake/stt_tts_native.cmake")
stt_tts_add_audio(stt_tts_audio "windows-x64")

set(stt_tts_bundled_libraries
  "$<TARGET_FILE:stt_tts_audio>"
  ${STT_TTS_RUNTIME_FILES}
  PARENT_SCOPE)
