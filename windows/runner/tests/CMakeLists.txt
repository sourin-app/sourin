cmake_minimum_required(VERSION 3.14)
project(windows_runner_tests LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 17)
set(WRAPPER "" CACHE PATH "Flutter C++ wrapper")
if(NOT EXISTS "${WRAPPER}/standard_codec.cc")
  message(FATAL_ERROR "Set WRAPPER to the installed Flutter C++ wrapper path")
endif()

add_executable(windows_motion_fixture windows_motion_test.cpp
  "${WRAPPER}/standard_codec.cc" "${WRAPPER}/core_implementations.cc")
target_include_directories(windows_motion_fixture PRIVATE "${WRAPPER}/include" "${WRAPPER}/..")
target_compile_definitions(windows_motion_fixture PRIVATE NOMINMAX UNICODE _UNICODE)
target_compile_options(windows_motion_fixture PRIVATE /W4 /WX /wd4100)
target_link_libraries(windows_motion_fixture PRIVATE user32 "${WRAPPER}/../flutter_windows.dll.lib")
add_custom_command(TARGET windows_motion_fixture POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E copy_if_different "${WRAPPER}/../flutter_windows.dll" "$<TARGET_FILE_DIR:windows_motion_fixture>")

add_executable(windows_restore_fixture windows_restore_test.cpp
  "${WRAPPER}/standard_codec.cc" "${WRAPPER}/core_implementations.cc")
target_include_directories(windows_restore_fixture PRIVATE "${WRAPPER}/include" "${WRAPPER}/..")
target_compile_definitions(windows_restore_fixture PRIVATE NOMINMAX UNICODE _UNICODE)
target_compile_options(windows_restore_fixture PRIVATE /W4 /WX /wd4100)
target_link_libraries(windows_restore_fixture PRIVATE user32 "${WRAPPER}/../flutter_windows.dll.lib")
add_custom_command(TARGET windows_restore_fixture POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E copy_if_different "${WRAPPER}/../flutter_windows.dll" "$<TARGET_FILE_DIR:windows_restore_fixture>")

add_executable(window_corners_fixture window_corners_test.cpp
  ../win32_window.cpp ../window_shadow.cpp)
target_include_directories(window_corners_fixture PRIVATE "${WRAPPER}/..")
target_compile_definitions(window_corners_fixture PRIVATE NOMINMAX UNICODE _UNICODE)
target_compile_options(window_corners_fixture PRIVATE /W4 /WX /wd4100 /utf-8)
target_link_libraries(window_corners_fixture PRIVATE user32 gdi32 dwmapi imm32
  "${WRAPPER}/../flutter_windows.dll.lib")
add_custom_command(TARGET window_corners_fixture POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E copy_if_different "${WRAPPER}/../flutter_windows.dll" "$<TARGET_FILE_DIR:window_corners_fixture>")
enable_testing()
add_test(NAME window_corners COMMAND window_corners_fixture)
