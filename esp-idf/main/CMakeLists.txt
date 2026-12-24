idf_component_register(
    SRCS "zig_cimport.c"
    PRIV_REQUIRES esp_driver_i2s esp_driver_spi esp_lcd esp_timer
    LDFRAGMENTS "linker.lf"
)

if(NOT CONFIG_IDF_TARGET_ARCH_XTENSA)
    message(FATAL_ERROR "The Zig build targets Xtensa only, found ${CONFIG_IDF_TARGET}")
endif()
if(NOT DEFINED ENV{XTENSA_ZIG})
    message(FATAL_ERROR "XTENSA_ZIG must point to the Espressif-fork zig binary, see mise.toml")
endif()
if(NOT ROM)
    message(FATAL_ERROR "Select the iNES ROM with idf.py -DROM=<path>")
endif()
get_filename_component(rom_path "${ROM}" ABSOLUTE BASE_DIR "${CMAKE_SOURCE_DIR}")
set(ZIG_OPTIMIZE "ReleaseFast" CACHE STRING "Zig optimize mode of the frontend library")

set(zig_package_dir "${CMAKE_SOURCE_DIR}")
set(cimport_include_dir "${CMAKE_BINARY_DIR}/zig_cimport")
set(cimport_bundle "${cimport_include_dir}/zig_cimport_bundle.h")
set(cimport_flags_file "${CMAKE_BINARY_DIR}/zig_cimport_flags.rsp")
set(zig_prefix "${CMAKE_BINARY_DIR}/zig-out")
set(zig_library "${zig_prefix}/lib/libnestalgie-esp.a")

# The bundle only needs the include directories and definitions of the C build. Toolchain search
# paths come from the cross compiler itself.
file(GENERATE
    OUTPUT "${cimport_flags_file}"
    CONTENT "-I$<JOIN:$<TARGET_PROPERTY:${COMPONENT_LIB},INCLUDE_DIRECTORIES>, -I> $<$<BOOL:$<TARGET_PROPERTY:${COMPONENT_LIB},COMPILE_DEFINITIONS>>:-D$<JOIN:$<TARGET_PROPERTY:${COMPONENT_LIB},COMPILE_DEFINITIONS>, -D>>\n"
    TARGET ${COMPONENT_LIB}
)

# -dD keeps the #define directives so that translate-c exposes IDF constants.
add_custom_command(
    OUTPUT "${cimport_bundle}"
    COMMAND ${CMAKE_COMMAND} -E make_directory "${cimport_include_dir}"
    COMMAND ${CMAKE_C_COMPILER} "@${cimport_flags_file}" -DZIG_CIMPORT_BUNDLE -E -dD -o "${cimport_bundle}" "${COMPONENT_DIR}/zig_cimport.c"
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
        -Drom=${rom_path}
        -Dcimport-include=${cimport_include_dir}
        --cache-dir "${CMAKE_BINARY_DIR}/zig-cache"
        --prefix "${zig_prefix}"
    DEPENDS "${cimport_bundle}"
    BYPRODUCTS "${zig_library}"
    WORKING_DIRECTORY "${zig_package_dir}"
    VERBATIM
)

add_prebuilt_library(nestalgie_zig "${zig_library}" PRIV_REQUIRES esp_driver_i2s esp_driver_spi esp_lcd esp_timer log esp_system)
add_dependencies(nestalgie_zig nestalgie_zig_build)
target_link_libraries(${COMPONENT_LIB} PRIVATE nestalgie_zig)
