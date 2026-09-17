include_guard(GLOBAL)

# This file is installed at <package>/cmake/stt_tts_native.cmake.
# STT_TTS_ARTIFACT_ROOT selects one target's audited prebuilt directory.
function(stt_tts_json_get out)
  string(JSON value ERROR_VARIABLE error GET "${STT_TTS_ARTIFACT_JSON}" ${ARGN})
  if(NOT error STREQUAL "NOTFOUND")
    message(FATAL_ERROR "Invalid stt_tts artifact manifest: ${error}")
  endif()
  set(${out} "${value}" PARENT_SCOPE)
endfunction()

function(stt_tts_verified_file out relative_path)
  if(relative_path STREQUAL "" OR IS_ABSOLUTE "${relative_path}" OR relative_path MATCHES "(^|/)\\.\\.?(/|$)" OR relative_path MATCHES "[;:\\\\]" OR relative_path MATCHES "//")
    message(FATAL_ERROR "Artifact path must remain inside its target directory: ${relative_path}")
  endif()
  set(candidate "${STT_TTS_ARTIFACT_ROOT}/${relative_path}")
  if(NOT EXISTS "${candidate}" OR IS_DIRECTORY "${candidate}")
    message(FATAL_ERROR "Required native artifact is missing: ${candidate}")
  endif()
  file(REAL_PATH "${STT_TTS_ARTIFACT_ROOT}" artifact_root_real)
  file(REAL_PATH "${candidate}" candidate_real)
  cmake_path(IS_PREFIX artifact_root_real "${candidate_real}" NORMALIZE inside_root)
  if(NOT inside_root)
    message(FATAL_ERROR "Native artifact symlink escapes its target directory: ${candidate}")
  endif()
  stt_tts_json_get(expected sha256 "${relative_path}")
  string(LENGTH "${expected}" digest_length)
  if(NOT digest_length EQUAL 64 OR NOT expected MATCHES "^[a-f0-9]+$")
    message(FATAL_ERROR "A real SHA-256 is required for ${relative_path}")
  endif()
  file(SHA256 "${candidate}" actual)
  if(NOT actual STREQUAL expected)
    message(FATAL_ERROR "Native artifact checksum mismatch: ${candidate}")
  endif()
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${candidate}")
  set(${out} "${candidate}" PARENT_SCOPE)
endfunction()

function(stt_tts_add_audio target expected_target)
  get_filename_component(package_root "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/.." ABSOLUTE)
  if(NOT DEFINED STT_TTS_ARTIFACT_ROOT)
    message(FATAL_ERROR "Set STT_TTS_ARTIFACT_ROOT to the audited ${expected_target} artifact directory.")
  endif()
  get_filename_component(STT_TTS_ARTIFACT_ROOT "${STT_TTS_ARTIFACT_ROOT}" ABSOLUTE)
  set(manifest "${STT_TTS_ARTIFACT_ROOT}/artifacts.json")
  if(NOT EXISTS "${manifest}")
    message(FATAL_ERROR "Missing ${manifest}; see build_templates/compatibility/artifacts.schema.json.")
  endif()
  file(READ "${manifest}" STT_TTS_ARTIFACT_JSON)
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${manifest}")
  stt_tts_json_get(schema schema)
  stt_tts_json_get(project_version project_version)
  stt_tts_json_get(sherpa_version sherpa_version)
  stt_tts_json_get(ort_version onnxruntime_version)
  stt_tts_json_get(artifact_target target)
  if(NOT schema EQUAL 1 OR NOT project_version STREQUAL "1.0.0" OR NOT sherpa_version STREQUAL "1.13.8" OR ort_version STREQUAL "")
    message(FATAL_ERROR "Artifact manifest does not match stt_tts 1.0.0 / sherpa-onnx 1.13.8.")
  endif()
  if(NOT artifact_target STREQUAL expected_target)
    message(FATAL_ERROR "Target mismatch: requested ${expected_target}, artifact is ${artifact_target}.")
  endif()

  stt_tts_verified_file(sherpa_header "include/sherpa-onnx/c-api/c-api.h")
  file(SHA256 "${sherpa_header}" sherpa_header_sha256)
  if(NOT sherpa_header_sha256 STREQUAL "2a1b95084be8fd1deb3228fcad2fd3f7f0258b64582f7402281ec174c7b7f4ce")
    message(FATAL_ERROR "The supplied C header is not the reviewed sherpa-onnx v1.13.8 header.")
  endif()
  stt_tts_json_get(sherpa_relative sherpa_library)
  stt_tts_json_get(ort_relative onnxruntime_library)
  if(sherpa_relative STREQUAL ort_relative)
    message(FATAL_ERROR "Sherpa C API and ONNX Runtime must be distinct files for this packaging route.")
  endif()
  stt_tts_verified_file(sherpa_runtime "${sherpa_relative}")
  stt_tts_verified_file(ort_runtime "${ort_relative}")
  set(audit_required --require-file "${sherpa_runtime}" --require-file "${ort_runtime}")
  if(WIN32)
    stt_tts_json_get(sherpa_implib_relative sherpa_implib)
    stt_tts_json_get(ort_implib_relative onnxruntime_implib)
    stt_tts_verified_file(sherpa_implib "${sherpa_implib_relative}")
    stt_tts_verified_file(ort_implib "${ort_implib_relative}")
    list(APPEND audit_required --require-file "${sherpa_implib}" --require-file "${ort_implib}")
  endif()

  # Linker garbage collection cannot remove embedded visual code from a
  # prebuilt LiteRT runtime. Require the reviewed, hash-bound input inventory
  # for the complete audio + LLM graph before accepting these inputs.
  foreach(audit_setting IN ITEMS STT_TTS_NATIVE_AUDIT_ROOT STT_TTS_NATIVE_AUDIT_MANIFEST)
    if(NOT DEFINED ${audit_setting} OR "${${audit_setting}}" STREQUAL "")
      message(FATAL_ERROR "Set ${audit_setting}; strict text/audio packaging requires native audit evidence.")
    endif()
  endforeach()
  find_package(Python3 3.10 REQUIRED COMPONENTS Interpreter)
  set(audit_tool "${package_root}/tool/audit_native_artifacts.py")
  execute_process(
    COMMAND "${Python3_EXECUTABLE}" "${audit_tool}"
      --root "${STT_TTS_NATIVE_AUDIT_ROOT}"
      --manifest "${STT_TTS_NATIVE_AUDIT_MANIFEST}"
      --stage native-inputs --target "${expected_target}"
      ${audit_required}
    RESULT_VARIABLE audit_status OUTPUT_VARIABLE audit_output ERROR_VARIABLE audit_error
    OUTPUT_STRIP_TRAILING_WHITESPACE)
  if(NOT audit_status EQUAL 0)
    message(FATAL_ERROR "Native text/audio audit rejected this build: ${audit_error}")
  endif()
  string(JSON audited_ort GET "${audit_output}" native_packages onnxruntime)
  if(NOT audited_ort STREQUAL ort_version)
    message(FATAL_ERROR "Artifact and native audit disagree on the ONNX Runtime version")
  endif()
  string(JSON audit_file_count LENGTH "${audit_output}" verified_files)
  math(EXPR audit_last_file "${audit_file_count} - 1")
  foreach(index RANGE 0 ${audit_last_file})
    string(JSON audit_file GET "${audit_output}" verified_files ${index})
    set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${audit_file}")
  endforeach()
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${audit_tool}")
  # Watch membership as well as bytes: a newly inserted library must force a
  # fresh inventory check on the next build, even when existing files match.
  file(GLOB_RECURSE stt_tts_audit_members CONFIGURE_DEPENDS LIST_DIRECTORIES true
    "${STT_TTS_NATIVE_AUDIT_ROOT}/*")

  add_library(stt_tts_sherpa_c_api SHARED IMPORTED GLOBAL)
  add_library(stt_tts_onnxruntime SHARED IMPORTED GLOBAL)
  set_target_properties(stt_tts_sherpa_c_api PROPERTIES IMPORTED_LOCATION "${sherpa_runtime}")
  set_target_properties(stt_tts_onnxruntime PROPERTIES IMPORTED_LOCATION "${ort_runtime}")
  if(WIN32)
    set_target_properties(stt_tts_sherpa_c_api PROPERTIES IMPORTED_IMPLIB "${sherpa_implib}")
    set_target_properties(stt_tts_onnxruntime PROPERTIES IMPORTED_IMPLIB "${ort_implib}")
  endif()

  foreach(source IN ITEMS "native/include/stt_tts_audio.h" "native/src/stt_tts_audio.cc")
    if(NOT EXISTS "${package_root}/${source}")
      message(FATAL_ERROR "Missing native bridge source: ${package_root}/${source}")
    endif()
  endforeach()
  add_library(${target} SHARED "${package_root}/native/src/stt_tts_audio.cc")
  target_compile_features(${target} PRIVATE cxx_std_17)
  target_compile_definitions(${target} PRIVATE STT_TTS_AUDIO_BUILD)
  target_include_directories(${target} PRIVATE
    "${package_root}/native/include"
    "${STT_TTS_ARTIFACT_ROOT}/include")
  target_link_libraries(${target} PRIVATE stt_tts_sherpa_c_api stt_tts_onnxruntime)
  set_target_properties(${target} PROPERTIES
    OUTPUT_NAME stt_tts_audio
    CXX_VISIBILITY_PRESET hidden
    VISIBILITY_INLINES_HIDDEN YES
    POSITION_INDEPENDENT_CODE YES)

  if(MSVC)
    target_compile_options(${target} PRIVATE /W4 /EHsc)
    set_property(TARGET ${target} PROPERTY MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>DLL")
    target_link_options(${target} PRIVATE "$<$<CONFIG:Release>:/OPT:REF>" "$<$<CONFIG:Release>:/OPT:ICF>")
  else()
    target_compile_options(${target} PRIVATE -Wall -Wextra -Wpedantic -ffunction-sections -fdata-sections)
    target_link_options(${target} PRIVATE -Wl,--gc-sections -Wl,-z,defs -Wl,-z,relro -Wl,-z,now)
    set_target_properties(${target} PROPERTIES
      BUILD_RPATH "$ORIGIN"
      INSTALL_RPATH "$ORIGIN"
      BUILD_WITH_INSTALL_RPATH YES)
    if(ANDROID)
      # This affects the shim. Both imported runtimes must already be 16 KB aligned.
      target_link_options(${target} PRIVATE -Wl,-z,max-page-size=16384)
    endif()
  endif()

  # This package owns only its audio runtime. The LLM engine owns LiteRT assets.
  set(STT_TTS_RUNTIME_FILES "${sherpa_runtime};${ort_runtime}" PARENT_SCOPE)
endfunction()
