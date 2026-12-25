set(idf_requirements ble_pad esp_driver_gpio esp_driver_i2s esp_driver_ledc esp_driver_sdspi esp_driver_spi esp_lcd esp_psram esp_timer fatfs nvs_flash)

idf_component_register(
    SRCS "zig_cimport.c"
    PRIV_REQUIRES ${idf_requirements}
    LDFRAGMENTS "linker.lf"
)

if(NOT CONFIG_IDF_TARGET_ARCH_XTENSA)
    message(FATAL_ERROR "The Zig build targets Xtensa only, found ${CONFIG_IDF_TARGET}")
endif()
if(NOT DEFINED ENV{XTENSA_ZIG})
    message(FATAL_ERROR "XTENSA_ZIG must point to the Espressif-fork zig binary, see mise.toml")
endif()
set(ZIG_OPTIMIZE "ReleaseFast" CACHE STRING "Zig optimize mode of the frontend library")

set(zig_package_dir "${CMAKE_SOURCE_DIR}")
set(cimport_include_dir "${CMAKE_BINARY_DIR}/zig_cimport")
set(cimport_bundle "${cimport_include_dir}/zig_cimport_bundle.h")
set(cimport_flags_file "${CMAKE_BINARY_DIR}/zig_cimport_flags.rsp")
set(zig_prefix "${CMAKE_BINARY_DIR}/zig-out")
set(zig_library "${zig_prefix}/lib/libnestalgie-esp.a")

# The bundle needs the include directories and definitions of the C build. The IDF toolchain flags select the
# headers of the configured C library.
file(GENERATE
    OUTPUT "${cimport_flags_file}"
    CONTENT "-I$<JOIN:$<TARGET_PROPERTY:${COMPONENT_LIB},INCLUDE_DIRECTORIES>, -I> $<$<BOOL:$<TARGET_PROPERTY:${COMPONENT_LIB},COMPILE_DEFINITIONS>>:-D$<JOIN:$<TARGET_PROPERTY:${COMPONENT_LIB},COMPILE_DEFINITIONS>, -D>>\n"
    TARGET ${COMPONENT_LIB}
)

# -dD keeps the #define directives so that translate-c exposes IDF constants. In C23, the default of GCC 15, the
# compiler headers use `nullptr`, which translate-c cannot parse.
add_custom_command(
    OUTPUT "${cimport_bundle}"
    COMMAND ${CMAKE_COMMAND} -E make_directory "${cimport_include_dir}"
    COMMAND ${CMAKE_C_COMPILER} "@${CMAKE_BINARY_DIR}/toolchain/cflags" "@${cimport_flags_file}" -std=gnu17
        -DZIG_CIMPORT_BUNDLE -E -dD -o "${cimport_bundle}" "${COMPONENT_DIR}/zig_cimport.c"
    DEPENDS "${COMPONENT_DIR}/zig_cimport.c" "${cimport_flags_file}" "${SDKCONFIG_HEADER}"
    COMMENT "Preprocessing the Zig cImport bundle"
    VERBATIM
)

# The target always runs. Zig's cache decides what to rebuild.
add_custom_target(nestalgie_zig_build
    COMMAND "$ENV{XTENSA_ZIG}" build install
        -Dtarget=xtensa-freestanding-none
        -Dcpu=${IDF_TARGET}
        -Doptimize=${ZIG_OPTIMIZE}
        -Dcimport-include=${cimport_include_dir}
        --cache-dir "${CMAKE_BINARY_DIR}/zig-cache"
        --prefix "${zig_prefix}"
    DEPENDS "${cimport_bundle}"
    BYPRODUCTS "${zig_library}"
    WORKING_DIRECTORY "${zig_package_dir}"
    VERBATIM
)

add_prebuilt_library(nestalgie_zig "${zig_library}" PRIV_REQUIRES ${idf_requirements} log esp_system)
add_dependencies(nestalgie_zig nestalgie_zig_build)
target_link_libraries(${COMPONENT_LIB} PRIVATE nestalgie_zig)
