# Portable Windows bundles need the compiler's redistributable runtime beside
# the executable. Use CMake's toolchain discovery so architecture and version
# follow this build, and include the files in the normal install inventory.
if(MSVC)
  set(CMAKE_INSTALL_DEBUG_LIBRARIES OFF)
  set(CMAKE_INSTALL_DEBUG_LIBRARIES_ONLY OFF)
  set(CMAKE_INSTALL_SYSTEM_RUNTIME_DESTINATION ".")
  set(CMAKE_INSTALL_SYSTEM_RUNTIME_COMPONENT Runtime)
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
endif()
