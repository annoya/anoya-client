find_package(Python3 3.9 REQUIRED COMPONENTS Interpreter)
get_filename_component(ANOYA_ROOT "${CMAKE_CURRENT_LIST_DIR}/.." ABSOLUTE)
if(WIN32)
  set(GO_PLATFORM windows)
  set(GATEWAY_LIBRARY libagw.dll)
else()
  set(GO_PLATFORM linux)
  set(GATEWAY_LIBRARY libagw.so)
endif()

add_custom_target(prepare_go
  COMMAND "${Python3_EXECUTABLE}" "${ANOYA_ROOT}/scripts/ensure-native.py" "${GO_PLATFORM}"
  WORKING_DIRECTORY "${ANOYA_ROOT}"
  VERBATIM)
add_dependencies(${BINARY_NAME} prepare_go)
install(FILES "${ANOYA_ROOT}/native/libagw/build/${GO_PLATFORM}/${GATEWAY_LIBRARY}"
  DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
