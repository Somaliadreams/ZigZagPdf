# Adaptador de ZigZagPdf (zpdf) para pdf-arena. No hay copia del motor en este repositorio: CMake lo descarga de
# su repositorio público, en la versión fijada abajo, y compila con Zig 0.15.2 la biblioteca estática
# (API en C, zpdf.h) junto al adaptador. Lo invoca `medir/arena.py compilar`.
#
#   cmake -S medir/adaptadores/zigzagpdf -B lectores/zigzagpdf -DCMAKE_BUILD_TYPE=Release
#   cmake --build lectores/zigzagpdf
#
# -DZPDF_FUENTE=/ruta/al/codigo compila una copia local en lugar de descargarla.
# -DZIG=/ruta/a/zig usa ese Zig. Si no, busca zig 0.15.2 en el PATH y en lectores/zig; si no lo
# encuentra, descarga el binario oficial de ziglang.org (SHA-256 fijado) en la carpeta de compilación.
cmake_minimum_required(VERSION 3.22)
project(arena_zigzagpdf C)

# Marcadores: el repositorio aún no está publicado.
set(ZPDF_GIT https://example.invalid/zpdf.git CACHE STRING "Repositorio de zpdf")
set(ZPDF_REF v0.1.0 CACHE STRING "Etiqueta o commit de zpdf")
set(ZPDF_FUENTE "" CACHE PATH "Código local de zpdf (en lugar de descargarlo)")
set(ZIG "" CACHE FILEPATH "Ejecutable de Zig 0.15.2")
set(ZZ_NOMBRE zigzagpdf CACHE STRING "Nombre del ejecutable del adaptador")
# Opciones extra de zig build (p. ej. -Da64jit=true para probar el JIT AArch64)
set(ZPDF_ZIG_EXTRA "" CACHE STRING "Opciones extra de zig build")

set(ZIG_VERSION 0.15.2)

# ---------------------------------------------------------------------------------------- el motor
include(FetchContent)
if(ZPDF_FUENTE)
  set(FETCHCONTENT_SOURCE_DIR_ZPDF ${ZPDF_FUENTE})
endif()
FetchContent_Declare(zpdf GIT_REPOSITORY ${ZPDF_GIT} GIT_TAG ${ZPDF_REF} GIT_SHALLOW ON)
# El motor no tiene CMakeLists.txt: MakeAvailable solo lo descarga (se compila con zig build, abajo).
FetchContent_MakeAvailable(zpdf)
if(NOT EXISTS ${zpdf_SOURCE_DIR}/build.zig)
  message(FATAL_ERROR "zpdf: no hay build.zig en ${zpdf_SOURCE_DIR}")
endif()

# ------------------------------------------------------------------------------------------- Zig
function(zpdf_version_zig exe out)
  execute_process(COMMAND ${exe} version OUTPUT_VARIABLE v OUTPUT_STRIP_TRAILING_WHITESPACE
                  RESULT_VARIABLE rc ERROR_QUIET)
  if(rc EQUAL 0)
    set(${out} "${v}" PARENT_SCOPE)
  else()
    set(${out} "" PARENT_SCOPE)
  endif()
endfunction()

set(_zig "")
if(ZIG)
  zpdf_version_zig(${ZIG} _v)
  if(NOT _v STREQUAL ZIG_VERSION)
    message(FATAL_ERROR "zpdf: ZIG=${ZIG} es la versión '${_v}'; hace falta ${ZIG_VERSION}")
  endif()
  set(_zig ${ZIG})
endif()
if(NOT _zig)
  # PATH y lectores/zig (este fichero está en medir/adaptadores/zigzagpdf)
  get_filename_component(_lectores ${CMAKE_CURRENT_SOURCE_DIR}/../../../lectores ABSOLUTE)
  file(GLOB _en_lectores ${_lectores}/zig/zig ${_lectores}/zig/zig.exe
                         ${_lectores}/zig/*/zig ${_lectores}/zig/*/zig.exe)
  find_program(_zig_path NAMES zig NO_CACHE)
  foreach(_c ${_zig_path} ${_en_lectores})
    if(_c AND NOT _zig)
      zpdf_version_zig(${_c} _v)
      if(_v STREQUAL ZIG_VERSION)
        set(_zig ${_c})
      endif()
    endif()
  endforeach()
endif()
if(NOT _zig)
  # Binario oficial (https://ziglang.org/download/index.json, versión 0.15.2)
  string(TOLOWER "${CMAKE_HOST_SYSTEM_PROCESSOR}" _cpu)
  if(_cpu MATCHES "^(arm64|aarch64)$")
    set(_cpu aarch64)
  elseif(_cpu MATCHES "^(x86_64|amd64)$")
    set(_cpu x86_64)
  endif()
  if(CMAKE_HOST_APPLE AND _cpu STREQUAL aarch64)
    set(_sha 3cc2bab367e185cdfb27501c4b30b1b0653c28d9f73df8dc91488e66ece5fa6b)
    set(_os macos)
  elseif(CMAKE_HOST_APPLE AND _cpu STREQUAL x86_64)
    set(_sha 375b6909fc1495d16fc2c7db9538f707456bfc3373b14ee83fdd3e22b3d43f7f)
    set(_os macos)
  elseif(CMAKE_HOST_SYSTEM_NAME STREQUAL Linux AND _cpu STREQUAL x86_64)
    set(_sha 02aa270f183da276e5b5920b1dac44a63f1a49e55050ebde3aecc9eb82f93239)
    set(_os linux)
  elseif(CMAKE_HOST_SYSTEM_NAME STREQUAL Linux AND _cpu STREQUAL aarch64)
    set(_sha 958ed7d1e00d0ea76590d27666efbf7a932281b3d7ba0c6b01b0ff26498f667f)
    set(_os linux)
  else()
    message(FATAL_ERROR "zpdf: no hay Zig ${ZIG_VERSION} para ${CMAKE_HOST_SYSTEM_NAME}/${_cpu}; "
                        "pásalo con -DZIG=/ruta/a/zig")
  endif()
  set(_nombre zig-${_cpu}-${_os}-${ZIG_VERSION})
  set(_dir ${CMAKE_BINARY_DIR}/zig)
  if(NOT EXISTS ${_dir}/${_nombre}/zig)
    message(STATUS "zpdf: descargando ${_nombre}.tar.xz")
    file(DOWNLOAD https://ziglang.org/download/${ZIG_VERSION}/${_nombre}.tar.xz
         ${_dir}/${_nombre}.tar.xz EXPECTED_HASH SHA256=${_sha} SHOW_PROGRESS STATUS _st)
    list(GET _st 0 _st0)
    if(NOT _st0 EQUAL 0)
      message(FATAL_ERROR "zpdf: no se pudo descargar Zig: ${_st}")
    endif()
    file(ARCHIVE_EXTRACT INPUT ${_dir}/${_nombre}.tar.xz DESTINATION ${_dir})
    file(REMOVE ${_dir}/${_nombre}.tar.xz)
  endif()
  set(_zig ${_dir}/${_nombre}/zig)
endif()
message(STATUS "zpdf: Zig ${ZIG_VERSION} en ${_zig}")

# ---------------------------------------------------------------------------- la biblioteca (zig build)
set(_pref ${CMAKE_BINARY_DIR}/zpdf)
if(WIN32)
  set(_lib ${_pref}/lib/zpdf.lib)
else()
  set(_lib ${_pref}/lib/libzpdf.a)
endif()
set(_zig_args lib -Doptimize=ReleaseFast -Dcpu=native --prefix ${_pref}
              --cache-dir ${CMAKE_BINARY_DIR}/zig-cache --global-cache-dir ${CMAKE_BINARY_DIR}/zig-global-cache)
if(ZPDF_ZIG_EXTRA)
  list(APPEND _zig_args ${ZPDF_ZIG_EXTRA})
endif()
if(MSVC)
  list(APPEND _zig_args -Dtarget=native-windows-msvc)
endif()
file(GLOB_RECURSE _fuentes CONFIGURE_DEPENDS ${zpdf_SOURCE_DIR}/src/*.zig)
add_custom_command(
  OUTPUT ${_lib} ${_pref}/include/zpdf.h
  COMMAND ${_zig} build ${_zig_args}
  WORKING_DIRECTORY ${zpdf_SOURCE_DIR}
  DEPENDS ${_fuentes} ${zpdf_SOURCE_DIR}/build.zig ${zpdf_SOURCE_DIR}/include/zpdf.h
  COMMENT "zig build lib (zpdf)"
  VERBATIM
)
add_custom_target(zpdf_zig DEPENDS ${_lib} ${_pref}/include/zpdf.h)

add_library(zpdf_lib STATIC IMPORTED)
set_target_properties(zpdf_lib PROPERTIES IMPORTED_LOCATION ${_lib})
add_dependencies(zpdf_lib zpdf_zig)
if(WIN32)
  target_link_libraries(zpdf_lib INTERFACE ntdll)
else()
  find_package(Threads REQUIRED)
  target_link_libraries(zpdf_lib INTERFACE Threads::Threads m)
endif()

# ---------------------------------------------------------------------------------------- el adaptador
add_executable(adaptador zigzagpdf.c)
add_dependencies(adaptador zpdf_zig)
set_target_properties(adaptador PROPERTIES
  OUTPUT_NAME ${ZZ_NOMBRE}
  C_STANDARD 11
  C_STANDARD_REQUIRED ON
  C_EXTENSIONS OFF
)
target_include_directories(adaptador PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/.. ${_pref}/include)
target_link_libraries(adaptador PRIVATE zpdf_lib)
