cmake_minimum_required(VERSION 3.28)
project(ZenzBackend LANGUAGES C CXX ASM)

if(NOT CMAKE_SYSTEM_NAME MATCHES "^(Darwin|iOS|tvOS|visionOS)$" OR NOT AZK_LLAMA_SOURCE)
    message(FATAL_ERROR "Set AZK_LLAMA_SOURCE to the pinned llama.cpp source and select a supported Apple platform.")
endif()

set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(GGML_BACKEND_DL OFF CACHE BOOL "" FORCE)
set(GGML_METAL ON CACHE BOOL "" FORCE)
set(GGML_METAL_EMBED_LIBRARY ON CACHE BOOL "" FORCE)
set(GGML_METAL_USE_BF16 ON CACHE BOOL "" FORCE)
set(GGML_NATIVE OFF CACHE BOOL "" FORCE)
set(GGML_OPENMP OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_COMMON OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_SERVER OFF CACHE BOOL "" FORCE)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
add_compile_definitions(GGMLMetalClass=AZKZenzMetalClass)

# The pinned ggml build sets _XOPEN_SOURCE but only enables Darwin extensions
# for the older Apple targets. Its sysctl includes need them on visionOS too.
if(CMAKE_SYSTEM_NAME STREQUAL "visionOS")
    add_compile_definitions(_DARWIN_C_SOURCE)
endif()

add_subdirectory("${AZK_LLAMA_SOURCE}" llama EXCLUDE_FROM_ALL)
set(AZK_BRIDGE_SOURCE "../../Sources/CZenzBackend")
add_library(ZenzBackend SHARED "${AZK_BRIDGE_SOURCE}/backend.c")
target_include_directories(ZenzBackend PRIVATE "${AZK_BRIDGE_SOURCE}/include")
target_compile_definitions(ZenzBackend PRIVATE AZK_ZENZ_BACKEND_ENABLED AZK_ZENZ_BUNDLED_LLAMA)
target_link_libraries(ZenzBackend PRIVATE llama)
target_link_options(ZenzBackend PRIVATE "LINKER:-exported_symbol,_azk_neural_backend_v1")
set_target_properties(ZenzBackend PROPERTIES
    FRAMEWORK TRUE
    FRAMEWORK_VERSION A
    MACOSX_FRAMEWORK_IDENTIFIER org.azookey.ZenzBackend
    INSTALL_NAME_DIR "@rpath"
    BUILD_WITH_INSTALL_NAME_DIR YES
)
