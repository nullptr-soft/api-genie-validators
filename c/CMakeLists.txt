# The C OpenAPI validator (ADR-294). Built on its own, like packages/lua and packages/java: nothing
# here reaches outside packages/c, and the repository's C++ build doesn't include it.
#
#   cmake -S packages/c -B <build dir> -DCMAKE_BUILD_TYPE=Release
#   cmake --build <build dir> && ctest --test-dir <build dir>
#
# Options: APG_SANITIZE (AddressSanitizer and UndefinedBehaviorSanitizer), APG_FUZZ (libFuzzer
# targets, Clang only).

cmake_minimum_required(VERSION 3.16)
project(apigenie_openapi VERSION 0.1.0 LANGUAGES C)

option(APG_SANITIZE "Build with AddressSanitizer and UndefinedBehaviorSanitizer" OFF)
option(APG_FUZZ "Build the libFuzzer targets (Clang)" OFF)
option(APG_TESTS "Build the tests" ON)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_C_EXTENSIONS OFF)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

find_package(PkgConfig REQUIRED)
pkg_check_modules(PCRE2 REQUIRED IMPORTED_TARGET libpcre2-8)

set(APG_SOURCES
  src/api.c
  src/formats.c
  src/ids.c
  src/json.c
  src/media.c
  src/params.c
  src/regex.c
  src/router.c
  src/schema.c
  src/spec.c
  src/uri.c
  src/util.c
)

set(APG_WARNINGS -Wall -Wextra -Wshadow -Wstrict-prototypes -Wmissing-prototypes -Wpointer-arith
  -Wvla -Wformat=2)

function(apg_configure target)
  target_include_directories(${target} PUBLIC include PRIVATE src)
  target_compile_definitions(${target} PRIVATE _DEFAULT_SOURCE _GNU_SOURCE)
  target_compile_options(${target} PRIVATE ${APG_WARNINGS})
  target_link_libraries(${target} PUBLIC PkgConfig::PCRE2 m)
  if(APG_SANITIZE)
    target_compile_options(${target} PUBLIC -fsanitize=address,undefined -fno-omit-frame-pointer
      -fno-sanitize-recover=all)
    target_link_options(${target} PUBLIC -fsanitize=address,undefined)
  endif()
endfunction()

add_library(apigenie_openapi SHARED ${APG_SOURCES})
apg_configure(apigenie_openapi)
set_target_properties(apigenie_openapi PROPERTIES C_VISIBILITY_PRESET hidden VERSION ${PROJECT_VERSION}
  SOVERSION 0)
target_compile_definitions(apigenie_openapi PRIVATE APG_BUILDING)

add_library(apigenie_openapi_static STATIC ${APG_SOURCES})
apg_configure(apigenie_openapi_static)

if(APG_TESTS)
  enable_testing()
  add_executable(apg_tests tests/tests.c)
  target_link_libraries(apg_tests PRIVATE apigenie_openapi_static)
  target_include_directories(apg_tests PRIVATE src)
  target_compile_definitions(apg_tests PRIVATE _DEFAULT_SOURCE _GNU_SOURCE)
  target_compile_options(apg_tests PRIVATE ${APG_WARNINGS})
  add_test(NAME apg_tests COMMAND apg_tests)

  add_executable(apg_test_suite tests/test_suite.c)
  target_link_libraries(apg_test_suite PRIVATE apigenie_openapi_static)
  target_include_directories(apg_test_suite PRIVATE src)
  target_compile_definitions(apg_test_suite PRIVATE _DEFAULT_SOURCE _GNU_SOURCE)
  target_compile_options(apg_test_suite PRIVATE ${APG_WARNINGS})
  # the JSON Schema Test Suite (github.com/json-schema-org/JSON-Schema-Test-Suite) with the
  # meta-schemas (this repository's src/spec/jv_schema/resources), when both are given
  set(APG_TEST_SUITE_DIR "" CACHE PATH "A checkout of the JSON Schema Test Suite")
  set(APG_META_SCHEMA_DIR "" CACHE PATH "The directory of the JSON Schema meta-schemas")
  if(APG_TEST_SUITE_DIR AND APG_META_SCHEMA_DIR)
    add_test(NAME apg_test_suite COMMAND apg_test_suite ${APG_TEST_SUITE_DIR} ${APG_META_SCHEMA_DIR}
      ${CMAKE_CURRENT_SOURCE_DIR}/tests/test-suite-skips.txt)
  endif()
endif()

if(APG_FUZZ)
  foreach(name json request schema regex spec)
    add_executable(fuzz_${name} fuzz/fuzz_${name}.c)
    target_link_libraries(fuzz_${name} PRIVATE apigenie_openapi_static)
    target_include_directories(fuzz_${name} PRIVATE src)
    target_compile_definitions(fuzz_${name} PRIVATE _DEFAULT_SOURCE _GNU_SOURCE)
    target_compile_options(fuzz_${name} PRIVATE -fsanitize=fuzzer)
    target_link_options(fuzz_${name} PRIVATE -fsanitize=fuzzer)
  endforeach()
endif()
