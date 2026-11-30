# SPDX-FileCopyrightText: 2026 Blender Authors
#
# SPDX-License-Identifier: GPL-2.0-or-later

# Stage the Gradle project and installed Blender build artifacts for APK assembly.
# Run as a script by the `gradle_stage` target, see platform/platform_android_gradle.cmake.
#
# Caller must define:
# - GRADLE_SOURCE_DIR:  Source of the Gradle project to stage (release/android)
# - GRADLE_STAGING_DIR: Directory to stage the Gradle project into.
# - INSTALL_TARGET_DIR: Installed target version runtime directory to stage.
# - ANDROID_NDK_ROOT:   Root of the Android NDK used while building.
# - ANDROID_ABI:        Android ABI the libraries were built for (e.g. arm64-v8a, x86_64).
# - ANDROID_ARCH_TRIPLE: Android architecture triple of that ABI, naming the NDK sysroot
#                        library directory (e.g. aarch64-linux-android, x86_64-linux-android).
#
# Staged into `GRADLE_STAGING_DIR` within the Gradle project itself:
# - jniLibs/<abi>/:     Stripped native libraries, extracted by the package installer at install
#                       time (see the useLegacyPackaging note in app/build.gradle).
# - assets/<target>/:   Runtime files, unpacked into the application's private storage on
#                       first launch by BlenderActivity.
#
# NOTE: Since this file is only ran as a CMake script, there is no need to unset variables nor prefix them with _.

foreach(required_var
  GRADLE_SOURCE_DIR
  GRADLE_STAGING_DIR
  INSTALL_TARGET_DIR
  ANDROID_NDK_ROOT
  ANDROID_ABI
  ANDROID_ARCH_TRIPLE
)
  if(NOT DEFINED ${required_var})
    message(FATAL_ERROR "Gradle staging: ${required_var} is not set")
  endif()
endforeach()


# -----------------------------------------------------------------------------
# Paths/File defines

get_filename_component(sdk_dir "${ANDROID_NDK_ROOT}/../.." ABSOLUTE)

set(main_dir "${GRADLE_STAGING_DIR}/app/src/main")
set(jni_dir "${main_dir}/jniLibs/${ANDROID_ABI}")
set(assets_dir "${main_dir}/assets")

# The NDK toolchain directory is named after the build host, only the one is ever installed.
file(GLOB ndk_toolchain_dirs "${ANDROID_NDK_ROOT}/toolchains/llvm/prebuilt/*")
if(NOT ndk_toolchain_dirs)
  message(FATAL_ERROR "Gradle staging: No LLVM toolchain in ${ANDROID_NDK_ROOT}")
endif()
list(POP_BACK ndk_toolchain_dirs ndk_toolchain_dir)

# `libc++_shared.so` must be bundled as we used the shared STL due to the use of multiple shared libraries.
set(libcxx_shared "${ndk_toolchain_dir}/sysroot/usr/lib/${ANDROID_ARCH_TRIPLE}/libc++_shared.so")
set(strip_command "${ndk_toolchain_dir}/bin/llvm-strip")
if(CMAKE_HOST_SYSTEM_NAME STREQUAL "Windows")
  string(APPEND strip_command ".exe")
endif()

# TODO: Could add more patterns, see the source/creator install_dir macro.
set(copy_excludes
  PATTERN ".DS_Store" EXCLUDE
)

# -----------------------------------------------------------------------------
# Copy base Gradle project

# Clean to ensure no stale added/removed files linger on rebuilds, keep the base ${GRADLE_STAGING_DIR}
# to keep the .gradle folder and allow the Gradle project to be incrementally rebuilt.
file(REMOVE_RECURSE "${GRADLE_STAGING_DIR}/app/src")

# NOTE: `file(COPY)` preserves input permissions, which allows gradlew to stay executable.
file(COPY "${GRADLE_SOURCE_DIR}/" DESTINATION "${GRADLE_STAGING_DIR}" ${copy_excludes})
message(STATUS "Gradle staging: Base Gradle project staged")


# -----------------------------------------------------------------------------
# Copy/Strip built Blender native shared libraries and STL

file(GLOB bundled_libs "${INSTALL_TARGET_DIR}/../lib/*.so")
set(libs ${bundled_libs} "${INSTALL_TARGET_DIR}/../libblender.so" "${libcxx_shared}")

# Strip and copy the native libraries to the staged JNI libraries directory.
file(MAKE_DIRECTORY "${jni_dir}")
foreach(src IN LISTS libs)
  if(NOT EXISTS "${src}")
    message(FATAL_ERROR "Gradle staging: Missing library ${src} (incomplete install?)")
  endif()
  get_filename_component(name "${src}" NAME)

  execute_process(
    COMMAND "${strip_command}" --strip-unneeded "${src}" -o "${jni_dir}/${name}"
    RESULT_VARIABLE strip_result
    ERROR_VARIABLE strip_error
  )
  if(NOT strip_result EQUAL 0)
    message(FATAL_ERROR "Gradle staging: Failed to strip library ${name}: ${strip_error}")
  endif()
endforeach()
message(STATUS "Gradle staging: Native libraries staged")

# -----------------------------------------------------------------------------
# Mesa Turnip driver, for builds configured with ADRENOTOOLS_ROOT

if(ADRENOTOOLS_ROOT)
  if(NOT TURNIP_DRIVER OR NOT EXISTS "${TURNIP_DRIVER}")
    message(FATAL_ERROR "Gradle staging: a Turnip build needs TURNIP_DRIVER to point at "
                        "libvulkan_freedreno.so (got: '${TURNIP_DRIVER}')")
  endif()
  # Android only extracts native libraries named lib*.so, and the soname must match the file
  # name for vk_backend.cc to load it by that name.
  file(COPY_FILE "${TURNIP_DRIVER}" "${jni_dir}/libvulkan_turnip.so")
  execute_process(
    COMMAND patchelf --set-soname libvulkan_turnip.so "${jni_dir}/libvulkan_turnip.so"
    RESULT_VARIABLE patchelf_result
  )
  if(NOT patchelf_result EQUAL 0)
    message(FATAL_ERROR "Gradle staging: patchelf failed on the Turnip driver")
  endif()

  # The driver links two private platform libraries an app namespace does not expose, so it
  # cannot be dlopened without stand-ins next to it.
  get_filename_component(shim_src
    "${CMAKE_CURRENT_LIST_DIR}/../../android/turnip_shim/shim.c" ABSOLUTE)
  foreach(part CUTILS:libcutils.so HARDWARE:libhardware.so)
    string(REPLACE ":" ";" part_list "${part}")
    list(GET part_list 0 shim_define)
    list(GET part_list 1 shim_name)
    execute_process(
      COMMAND "${ndk_toolchain_dir}/bin/clang"
              "--target=${ANDROID_ARCH_TRIPLE}${ANDROID_API_LEVEL}"
              -shared -fPIC -O2 "-DSHIM_${shim_define}"
              -o "${jni_dir}/${shim_name}" "${shim_src}" "-Wl,-soname,${shim_name}"
      RESULT_VARIABLE shim_result
      ERROR_VARIABLE shim_error
    )
    if(NOT shim_result EQUAL 0)
      message(FATAL_ERROR "Gradle staging: failed to build ${shim_name}: ${shim_error}")
    endif()
  endforeach()

  # libadrenotools loads its hook libraries by name from the native library directory.
  file(GLOB adrenotools_hooks
    "${ADRENOTOOLS_ROOT}/hooks/*.so"
    "${ADRENOTOOLS_ROOT}/lib/*hook*.so"
    "${ADRENOTOOLS_ROOT}/build/src/hook/*.so"
    "${ADRENOTOOLS_ROOT}/src/hook/*.so"
  )
  if(NOT adrenotools_hooks)
    message(FATAL_ERROR "Gradle staging: no adrenotools hook libraries under ${ADRENOTOOLS_ROOT}")
  endif()
  file(COPY ${adrenotools_hooks} DESTINATION "${jni_dir}")
  message(STATUS "Gradle staging: Mesa Turnip, platform shims and adrenotools hooks staged")
endif()


# -----------------------------------------------------------------------------
# Blender portable version runtime directory, staged as an APK asset

# Copy the portable target version directory tree for it to be extracted by BlenderActivity on app startup.
file(COPY "${INSTALL_TARGET_DIR}" DESTINATION "${assets_dir}/extract/" ${copy_excludes})
message(STATUS "Gradle staging: Runtime files staged")


# -----------------------------------------------------------------------------
# Gradle configuration

file(WRITE "${GRADLE_STAGING_DIR}/local.properties" "sdk.dir=${sdk_dir}\n")
