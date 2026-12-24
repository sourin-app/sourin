# Portable Windows bundles need the compiler's redistributable runtime beside
# the executable. Use CMake's toolchain discovery so architecture and version
# follow this build, and include the files in the normal install inventory.
if(MSVC)
  set(CMAKE_INSTALL_DEBUG_LIBRARIES OFF)
  set(CMAKE_INSTALL_DEBUG_LIBRARIES_ONLY OFF)
  # Flutter's install prefix contains a target generator expression. The
  # built-in relative destination would preserve it literally at install time.
  # Discover the redistributables here, then use Flutter's explicit bundle path.
  set(CMAKE_INSTALL_SYSTEM_RUNTIME_LIBS_SKIP TRUE)
  include(InstallRequiredSystemLibraries)

  foreach(required_runtime msvcp140.dll vcruntime140.dll vcruntime140_1.dll)
    set(runtime_found FALSE)
    foreach(runtime_path IN LISTS CMAKE_INSTALL_SYSTEM_RUNTIME_LIBS)
      get_filename_component(runtime_name "${runtime_path}" NAME)
      string(TOLOWER "${runtime_name}" runtime_name)
      if(runtime_name STREQUAL required_runtime AND EXISTS "${runtime_path}")
        set(runtime_found TRUE)
        break()
      endif()
    endforeach()
    if(NOT runtime_found)
      message(FATAL_ERROR
        "Cannot package the Windows runtime: ${required_runtime} is missing "
        "from the selected MSVC redistributables.")
    endif()
  endforeach()

  install(PROGRAMS ${CMAKE_INSTALL_SYSTEM_RUNTIME_LIBS}
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
endif()
