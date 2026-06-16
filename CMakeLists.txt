cmake_minimum_required(VERSION 3.20)
project(xmltools VERSION 1.0.1 LANGUAGES CXX OBJCXX)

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
# Stamp version into the dylib Mach-O current_version (Plugins Admin reads it).
target_link_options(xmltools PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/xmltools")
install(TARGETS xmltools DESTINATION "${PLUGIN_INSTALL_DIR}")

# Toolbar icons. The plugin passes bare light-mode filenames (e.g.
# "CheckXml.png") to NPPM_ADDTOOLBARICON_FORDARKMODE; the host resolves them
# relative to this install dir and probes "<base>_dark.png" in dark mode.
# Install both the light and _dark PNG sets flat at the plugin root.
file(GLOB XMLTOOLS_ICONS "${CMAKE_SOURCE_DIR}/res/*.png")
install(FILES ${XMLTOOLS_ICONS} DESTINATION "${PLUGIN_INSTALL_DIR}")
