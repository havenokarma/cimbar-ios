cmake_minimum_required(VERSION 3.16)
project(cfc_ios C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_C_STANDARD 11)

# libcimbar subprojects skip their unit tests when this is defined
set(DISABLE_TESTS true CACHE BOOL "" FORCE)
set(CPPFILESYSTEM "" CACHE STRING "" FORCE)
set(CMAKE_INTERPROCEDURAL_OPTIMIZATION FALSE)

if(CMAKE_SYSTEM_NAME STREQUAL "iOS")
  add_compile_definitions(IOS)
endif()

set(CFC_DIR ${CMAKE_CURRENT_SOURCE_DIR}/cfc)
set(libcimbar_SOURCE_DIR ${CFC_DIR}/libcimbar)

if(NOT DEFINED OPENCV_HEADERS)
  message(FATAL_ERROR "pass -DOPENCV_HEADERS=/path/to/opencv2.framework/Headers")
endif()

include_directories(
  ${OPENCV_HEADERS}
  ${CFC_DIR}
  ${libcimbar_SOURCE_DIR}/src/lib
  ${libcimbar_SOURCE_DIR}/src/third_party_lib
  ${libcimbar_SOURCE_DIR}/src/third_party_lib/wirehair/include
  ${libcimbar_SOURCE_DIR}/src/third_party_lib/libcorrect/include
)

set(PROJECTS
  src/lib/bit_file
  src/lib/chromatic_adaptation
  src/lib/cimb_translator
  src/lib/compression
  src/lib/encoder
  src/lib/extractor
  src/lib/fountain
  src/lib/image_hash
  src/lib/serialize
  src/lib/util
  src/third_party_lib/base91
  src/third_party_lib/cxxopts
  src/third_party_lib/intx
  src/third_party_lib/libcorrect
  src/third_party_lib/libpopcnt
  src/third_party_lib/wirehair
  src/third_party_lib/zstd
)

foreach(proj ${PROJECTS})
  add_subdirectory(${libcimbar_SOURCE_DIR}/${proj} ${CMAKE_BINARY_DIR}/${proj})
endforeach()

add_subdirectory(${CFC_DIR}/concurrent ${CMAKE_BINARY_DIR}/concurrent)

add_library(cfc_bridge STATIC cfc_bridge.cpp)
# zstd skippable-frame API used by libcimbar's header check
target_compile_definitions(cfc_bridge PRIVATE ZSTD_STATIC_LINKING_ONLY)
