cmake_minimum_required(VERSION 3.22.1)
project(quickscreen_jni LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_C_STANDARD 11)

set(QUICKSCREEN_CORE_INCLUDE "${CMAKE_CURRENT_SOURCE_DIR}/../../../../../core/include")
set(QUICKSCREEN_CORE_SO "${CMAKE_CURRENT_SOURCE_DIR}/../jniLibs/${ANDROID_ABI}/libquickscreen_core.so")

set(THIRD_PARTY_DIR "${CMAKE_CURRENT_SOURCE_DIR}/third_party")
set(LIBPLIST_DIR "${THIRD_PARTY_DIR}/libplist")
set(UXPLAY_LIB_DIR "${THIRD_PARTY_DIR}/uxplay/lib")

find_library(log-lib log)
find_library(android-lib android)

# Build a pinned Apache-2.0 libcrypto instead of shipping OpenSSL 1.x.
get_filename_component(QS_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../../../.." ABSOLUTE)
set(QS_SSL_DIR "${QS_ROOT}/android-tv/.cxx/openssl-3.5.10/${ANDROID_ABI}")
set(QS_SSL_SCRIPT "${QS_ROOT}/scripts/prepare-android-openssl.sh")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${QS_SSL_SCRIPT}")
execute_process(COMMAND bash "${QS_SSL_SCRIPT}" "${ANDROID_ABI}" "${CMAKE_ANDROID_NDK}" "${QS_SSL_DIR}"
    COMMAND_ERROR_IS_FATAL ANY)
add_library(openssl::crypto STATIC IMPORTED)
set_target_properties(openssl::crypto PROPERTIES
    IMPORTED_LOCATION "${QS_SSL_DIR}/libcrypto.a"
    INTERFACE_INCLUDE_DIRECTORIES "${QS_SSL_DIR}/include")

# --- Vendored libplist (C core + libcnary) ---
add_library(qs_libplist STATIC
    "${LIBPLIST_DIR}/libcnary/cnary.c"
    "${LIBPLIST_DIR}/libcnary/node.c"
    "${LIBPLIST_DIR}/libcnary/node_list.c"
    "${LIBPLIST_DIR}/src/base64.c"
    "${LIBPLIST_DIR}/src/bytearray.c"
    "${LIBPLIST_DIR}/src/hashtable.c"
    "${LIBPLIST_DIR}/src/ptrarray.c"
    "${LIBPLIST_DIR}/src/time64.c"
    "${LIBPLIST_DIR}/src/common.c"
    "${LIBPLIST_DIR}/src/xplist.c"
    "${LIBPLIST_DIR}/src/bplist.c"
    "${LIBPLIST_DIR}/src/jsmn.c"
    "${LIBPLIST_DIR}/src/jplist.c"
    "${LIBPLIST_DIR}/src/oplist.c"
    "${LIBPLIST_DIR}/src/out-default.c"
    "${LIBPLIST_DIR}/src/out-plutil.c"
    "${LIBPLIST_DIR}/src/out-limd.c"
    "${LIBPLIST_DIR}/src/plist.c"
)
target_include_directories(qs_libplist PUBLIC
    "${LIBPLIST_DIR}/include"
)
target_include_directories(qs_libplist PRIVATE
    "${LIBPLIST_DIR}"
    "${LIBPLIST_DIR}/src"
    "${LIBPLIST_DIR}/libcnary/include"
)
target_compile_definitions(qs_libplist PRIVATE
    HAVE_CONFIG_H=1
)
target_compile_options(qs_libplist PRIVATE -O2 -fPIC -Wno-everything)

# --- Vendored UxPlay sub-libraries (llhttp, playfair, fairplay_v2) ---
add_library(qs_llhttp STATIC
    "${UXPLAY_LIB_DIR}/llhttp/api.c"
    "${UXPLAY_LIB_DIR}/llhttp/http.c"
    "${UXPLAY_LIB_DIR}/llhttp/llhttp.c"
)
target_include_directories(qs_llhttp PUBLIC "${UXPLAY_LIB_DIR}/llhttp")
target_compile_options(qs_llhttp PRIVATE -O2 -fPIC -Wno-everything)

add_library(qs_playfair STATIC
    "${UXPLAY_LIB_DIR}/playfair/hand_garble.c"
    "${UXPLAY_LIB_DIR}/playfair/modified_md5.c"
    "${UXPLAY_LIB_DIR}/playfair/omg_hax.c"
    "${UXPLAY_LIB_DIR}/playfair/playfair.c"
    "${UXPLAY_LIB_DIR}/playfair/sap_hash.c"
)
target_include_directories(qs_playfair PUBLIC "${UXPLAY_LIB_DIR}/playfair")
target_compile_options(qs_playfair PRIVATE -O2 -fPIC -Wno-everything)

add_library(qs_fairplay_v2 STATIC
    "${UXPLAY_LIB_DIR}/fairplay_v2/fairplay_v2.c"
)
target_include_directories(qs_fairplay_v2 PUBLIC "${UXPLAY_LIB_DIR}/fairplay_v2")
target_link_libraries(qs_fairplay_v2 PRIVATE openssl::crypto)
target_compile_definitions(qs_fairplay_v2 PRIVATE OPENSSL_API_COMPAT=0x10101000L)
target_compile_options(qs_fairplay_v2 PRIVATE -O2 -fPIC -Wno-everything)

# --- Vendored UxPlay AirPlay / RAOP C Core + Android NsdManager DNS-SD Shim ---
file(GLOB UXPLAY_CORE_C_SOURCES "${UXPLAY_LIB_DIR}/*.c")

add_library(qs_uxplay_core STATIC
    ${UXPLAY_CORE_C_SOURCES}
    "${CMAKE_CURRENT_SOURCE_DIR}/android_dnssd_shim.c"
)
target_include_directories(qs_uxplay_core PUBLIC
    "${UXPLAY_LIB_DIR}"
    "${CMAKE_CURRENT_SOURCE_DIR}"
)
target_include_directories(qs_uxplay_core PRIVATE
    "${UXPLAY_LIB_DIR}/llhttp"
    "${UXPLAY_LIB_DIR}/playfair"
    "${UXPLAY_LIB_DIR}/fairplay_v2"
    "${LIBPLIST_DIR}/include"
)
target_compile_definitions(qs_uxplay_core PRIVATE
    QS_TV_MIRROR_MODE=1
    STANDALONE=1
    TARGET_POSIX=1
    _LINUX=1
    _REENTRANT=1
    NOHOLD=1
    PLIST_210=1
    PLIST_230=1
    OPENSSL_API_COMPAT=0x10101000L
)
target_compile_options(qs_uxplay_core PRIVATE -O2 -fPIC -Wno-everything)
target_link_libraries(qs_uxplay_core PUBLIC
    qs_llhttp
    qs_playfair
    qs_fairplay_v2
    qs_libplist
    openssl::crypto
    ${log-lib}
)

# --- Main QuickScreen JNI Shared Library ---
add_library(quickscreen_jni SHARED
    uxplay_jni.cpp
    quickscreen_core_jni.cpp
)

target_include_directories(quickscreen_jni PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}"
    "${QUICKSCREEN_CORE_INCLUDE}"
    "${UXPLAY_LIB_DIR}"
)

target_compile_definitions(quickscreen_jni PRIVATE
    HAVE_UXPLAY_CORE=1
)

target_link_libraries(quickscreen_jni
    qs_uxplay_core
    ${log-lib}
    ${android-lib}
)

if(EXISTS "${QUICKSCREEN_CORE_SO}")
    message(STATUS "Linking prebuilt quickscreen-core for ${ANDROID_ABI}: ${QUICKSCREEN_CORE_SO}")
    add_library(quickscreen_core SHARED IMPORTED)
    set_target_properties(quickscreen_core PROPERTIES IMPORTED_LOCATION "${QUICKSCREEN_CORE_SO}")
    target_compile_definitions(quickscreen_jni PRIVATE HAVE_QUICKSCREEN_CORE=1)
    target_link_libraries(quickscreen_jni quickscreen_core)
else()
    message(FATAL_ERROR "Missing quickscreen-core for ${ANDROID_ABI}. Run scripts/build-apk.sh to build both ARM libraries.")
endif()
