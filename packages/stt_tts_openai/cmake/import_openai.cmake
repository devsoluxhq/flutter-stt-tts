# Prebuilt artifacts are produced by the reviewed Rust CI matrix, never fetched
# during an application build. A sidecar hash and membership in the complete
# application's reviewed native inventory are both required release inputs.
function(stt_tts_openai_verify FILE_PATH EXPECTED_TARGET)
  if(NOT EXISTS "${FILE_PATH}" OR NOT EXISTS "${FILE_PATH}.sha256")
    message(FATAL_ERROR "Missing reviewed stt_tts_openai artifact and SHA-256 sidecar: ${FILE_PATH}")
  endif()
  file(READ "${FILE_PATH}.sha256" EXPECTED)
  string(STRIP "${EXPECTED}" EXPECTED)
  string(LENGTH "${EXPECTED}" EXPECTED_LENGTH)
  if(NOT EXPECTED_LENGTH EQUAL 64 OR NOT EXPECTED MATCHES "^[a-f0-9]+$")
    message(FATAL_ERROR "Malformed native artifact SHA-256 sidecar")
  endif()
  file(SHA256 "${FILE_PATH}" ACTUAL)
  if(NOT ACTUAL STREQUAL EXPECTED)
    message(FATAL_ERROR "stt_tts_openai native artifact digest mismatch")
  endif()
  get_filename_component(artifact_directory "${FILE_PATH}" DIRECTORY)
  file(REAL_PATH "${artifact_directory}" artifact_directory_real)
  file(REAL_PATH "${FILE_PATH}" artifact_real)
  file(REAL_PATH "${FILE_PATH}.sha256" digest_real)
  cmake_path(IS_PREFIX artifact_directory_real "${artifact_real}" NORMALIZE binary_contained)
  cmake_path(IS_PREFIX artifact_directory_real "${digest_real}" NORMALIZE digest_contained)
  if(NOT binary_contained OR NOT digest_contained)
    message(FATAL_ERROR "OpenAI artifact or checksum symlink escapes its target directory")
  endif()
  foreach(setting IN ITEMS STT_TTS_NATIVE_AUDIT_ROOT STT_TTS_NATIVE_AUDIT_MANIFEST STT_TTS_NATIVE_AUDIT_TOOL)
    if(NOT DEFINED ${setting} OR "${${setting}}" STREQUAL "")
      message(FATAL_ERROR "Set ${setting}; the optional OpenAI artifact must pass the same native audit as the core.")
    endif()
  endforeach()
  find_package(Python3 3.10 REQUIRED COMPONENTS Interpreter)
  execute_process(
    COMMAND "${Python3_EXECUTABLE}" "${STT_TTS_NATIVE_AUDIT_TOOL}"
      --root "${STT_TTS_NATIVE_AUDIT_ROOT}" --manifest "${STT_TTS_NATIVE_AUDIT_MANIFEST}"
      --stage native-inputs --target "${EXPECTED_TARGET}" --require-file "${FILE_PATH}"
    RESULT_VARIABLE audit_status OUTPUT_VARIABLE audit_output ERROR_VARIABLE audit_error
    OUTPUT_STRIP_TRAILING_WHITESPACE)
  if(NOT audit_status EQUAL 0)
    message(FATAL_ERROR "OpenAI native input audit rejected this build: ${audit_error}")
  endif()
  string(JSON audit_file_count LENGTH "${audit_output}" verified_files)
  math(EXPR audit_last_file "${audit_file_count} - 1")
  foreach(index RANGE 0 ${audit_last_file})
    string(JSON audit_file GET "${audit_output}" verified_files ${index})
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${audit_file}")
  endforeach()
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
    "${FILE_PATH}" "${FILE_PATH}.sha256" "${STT_TTS_NATIVE_AUDIT_TOOL}")
  file(GLOB_RECURSE stt_tts_openai_audit_members CONFIGURE_DEPENDS LIST_DIRECTORIES true
    "${STT_TTS_NATIVE_AUDIT_ROOT}/*")
endfunction()
