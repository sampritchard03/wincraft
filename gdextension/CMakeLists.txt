cmake_minimum_required(VERSION 3.17)
project(wincraft_native LANGUAGES CXX)

if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# template_debug is what the editor and debug runs load; template_release is for exports.
set(GODOTCPP_TARGET "template_debug" CACHE STRING "")

find_package(Threads REQUIRED)
add_subdirectory(godot-cpp SYSTEM)

add_library(wincraft_native SHARED
    src/register_types.cpp
    src/sculpt_terrain.cpp
    src/clip_gpu.cpp
    src/clip_brush.cpp
    src/clip_generate.cpp
    src/clipmap.cpp
    src/voxel_world.cpp
    src/biomes.cpp
    src/noise.cpp
    src/density_body.cpp
    src/density_shape.cpp
    src/sculpt_mesh.cpp
    src/selection.cpp
    src/water.cpp
    src/ground_tops.cpp
)
target_link_libraries(wincraft_native PRIVATE godot-cpp Threads::Threads)

set(WINCRAFT_ARCH x86_64)
if(ANDROID)
    # Android phones: arm64. Built with the NDK's
    # toolchain file and ANDROID_STL=c++_static (see build.sh), so the APK
    # needs no libc++_shared.so beside it.
    set(WINCRAFT_PLATFORM android)
    set(WINCRAFT_ARCH arm64)
elseif(WIN32)
    set(WINCRAFT_PLATFORM windows)
    if(MINGW)
        # Self-contained DLL: no libstdc++ / libgcc / winpthread DLLs needed beside it.
        target_link_options(wincraft_native PRIVATE -static)
    endif()
else()
    set(WINCRAFT_PLATFORM linux)
endif()

set_target_properties(wincraft_native PROPERTIES
    CXX_STANDARD 17
    CXX_EXTENSIONS OFF
    CXX_VISIBILITY_PRESET hidden
    POSITION_INDEPENDENT_CODE ON
    PREFIX "lib"
    OUTPUT_NAME "wincraft_native.${WINCRAFT_PLATFORM}.${GODOTCPP_TARGET}.${WINCRAFT_ARCH}"
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/bin"
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/bin"
)
