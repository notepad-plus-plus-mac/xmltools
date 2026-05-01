cmake_minimum_required(VERSION 3.20)
project(xmltools LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)

set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64" CACHE STRING "" FORCE)

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

set(NPP_MACOS_DIR "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(SCINTILLA_INCLUDE "${NPP_MACOS_DIR}/scintilla/include")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")

# libxml2 / libxslt / libexslt headers ship in the macOS SDK.
execute_process(COMMAND xcrun --show-sdk-path OUTPUT_VARIABLE SDK_PATH OUTPUT_STRIP_TRAILING_WHITESPACE)
set(LIBXML_INCLUDE "${SDK_PATH}/usr/include/libxml2")

add_library(xmltools SHARED
    src/xmltools.mm
    src/QuickXml/XmlParser.cpp
    src/QuickXml/XmlFormater.cpp
)
target_include_directories(xmltools PRIVATE
    ${NPP_PLUGIN_INCLUDE}
    ${SCINTILLA_INCLUDE}
    ${LIBXML_INCLUDE}
    src
    src/QuickXml
)
target_link_libraries(xmltools PRIVATE
    "-framework Cocoa"
    "-lxml2"
    "-lxslt"
    "-lexslt"
)
set_target_properties(xmltools PROPERTIES PREFIX "" SUFFIX ".dylib")

set(PLUGIN_INSTALL_DIR "$ENV{HOME}/.notepad++/plugins/xmltools")
install(TARGETS xmltools DESTINATION "${PLUGIN_INSTALL_DIR}")
