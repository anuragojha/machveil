cmake_minimum_required(VERSION 3.24)
project(Ptr32Arm64 LANGUAGES C CXX)

get_filename_component(_PTR32_LLVM_BIN "${CMAKE_C_COMPILER}" REALPATH)
get_filename_component(_PTR32_LLVM_BIN "${_PTR32_LLVM_BIN}" DIRECTORY)
find_program(PTR32_LLVM_CONFIG llvm-config HINTS "${_PTR32_LLVM_BIN}" NO_DEFAULT_PATH)
if(NOT PTR32_LLVM_CONFIG)
    find_program(PTR32_LLVM_CONFIG llvm-config REQUIRED)
endif()

execute_process(
    COMMAND "${PTR32_LLVM_CONFIG}" --includedir
    OUTPUT_VARIABLE PTR32_LLVM_INCLUDE_DIR
    OUTPUT_STRIP_TRAILING_WHITESPACE
)

add_library(ptr32_arm64_plugin MODULE "${CMAKE_CURRENT_SOURCE_DIR}/src/xg2_ptr32.cpp")
target_include_directories(ptr32_arm64_plugin SYSTEM PRIVATE "${PTR32_LLVM_INCLUDE_DIR}")
target_compile_features(ptr32_arm64_plugin PRIVATE cxx_std_17)
target_compile_options(ptr32_arm64_plugin PRIVATE -fno-rtti -fno-exceptions)
target_compile_definitions(ptr32_arm64_plugin PRIVATE
    __STDC_CONSTANT_MACROS
    __STDC_FORMAT_MACROS
    __STDC_LIMIT_MACROS
)

if(APPLE)
    set(_PTR32_SUFFIX ".dylib")
    target_link_options(ptr32_arm64_plugin PRIVATE -undefined dynamic_lookup)
else()
    set(_PTR32_SUFFIX ".so")
endif()

set(PTR32_ARM64_PLUGIN_FILE "${CMAKE_CURRENT_BINARY_DIR}/xg2ptr32${_PTR32_SUFFIX}")
set(PTR32_ARM64_PLUGIN_FILE "${PTR32_ARM64_PLUGIN_FILE}" PARENT_SCOPE)
set_target_properties(ptr32_arm64_plugin PROPERTIES
    PREFIX ""
    SUFFIX "${_PTR32_SUFFIX}"
    OUTPUT_NAME "xg2ptr32"
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}"
)

add_library(ptr32_arm64_headers INTERFACE)
target_include_directories(ptr32_arm64_headers INTERFACE "${CMAKE_CURRENT_SOURCE_DIR}/include")

function(ptr32_arm64_enable target_name)
    target_link_libraries(${target_name} PRIVATE ptr32_arm64_headers)
    target_compile_options(${target_name} PRIVATE
        $<$<COMPILE_LANGUAGE:C,CXX>:-fms-extensions -fpass-plugin=${PTR32_ARM64_PLUGIN_FILE}>
    )
    add_dependencies(${target_name} ptr32_arm64_plugin)
    get_target_property(_ptr32_srcs ${target_name} SOURCES)
    if(_ptr32_srcs)
        get_target_property(_ptr32_src_dir ${target_name} SOURCE_DIR)
        foreach(_s IN LISTS _ptr32_srcs)
            if(NOT _s MATCHES "^\\$<")
                if(NOT IS_ABSOLUTE "${_s}")
                    set(_s "${_ptr32_src_dir}/${_s}")
                endif()
                set_property(SOURCE "${_s}" APPEND PROPERTY OBJECT_DEPENDS "${PTR32_ARM64_PLUGIN_FILE}")
            endif()
        endforeach()
    endif()
endfunction()
