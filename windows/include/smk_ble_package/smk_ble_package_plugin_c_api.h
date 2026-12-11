#ifndef FLUTTER_PLUGIN_SMK_BLE_PACKAGE_PLUGIN_C_API_H_
#define FLUTTER_PLUGIN_SMK_BLE_PACKAGE_PLUGIN_C_API_H_

#include <flutter_plugin_registrar.h>

#ifdef FLUTTER_PLUGIN_IMPL
#define SMK_BLE_EXPORT __declspec(dllexport)
#else
#define SMK_BLE_EXPORT __declspec(dllimport)
#endif

#ifdef __cplusplus
extern "C" {
#endif

SMK_BLE_EXPORT void SmkBlePackagePluginCApiRegisterWithRegistrar(FlutterDesktopPluginRegistrarRef registrar);

#ifdef __cplusplus
}
#endif

#endif
