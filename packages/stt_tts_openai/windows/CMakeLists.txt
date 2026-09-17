cmake_minimum_required(VERSION 3.22.1)
project(stt_tts_openai LANGUAGES C)
include("${CMAKE_CURRENT_LIST_DIR}/../cmake/import_openai.cmake")
if(NOT CMAKE_SIZEOF_VOID_P EQUAL 8 OR CMAKE_GENERATOR_PLATFORM MATCHES "[Aa][Rr][Mm]" OR
   CMAKE_SYSTEM_PROCESSOR MATCHES "[Aa][Rr][Mm]|aarch64" OR
   CMAKE_C_COMPILER_ARCHITECTURE_ID MATCHES "[Aa][Rr][Mm]" OR
   MSVC_C_ARCHITECTURE_ID MATCHES "[Aa][Rr][Mm]")
  message(FATAL_ERROR "stt_tts_openai Windows requires x64")
endif()
set(STT_OPENAI_LIBRARY "${CMAKE_CURRENT_LIST_DIR}/../artifacts/windows/x86_64/stt_tts_openai.dll")
stt_tts_openai_verify("${STT_OPENAI_LIBRARY}" "windows-x64")
set(stt_tts_openai_bundled_libraries "${STT_OPENAI_LIBRARY}" PARENT_SCOPE)
