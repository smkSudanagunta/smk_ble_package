#ifndef FLUTTER_PLUGIN_SMK_BLE_PACKAGE_PLUGIN_H_
#define FLUTTER_PLUGIN_SMK_BLE_PACKAGE_PLUGIN_H_

#include <flutter_linux/flutter_linux.h>

G_BEGIN_DECLS

G_DECLARE_FINAL_TYPE(SmkBlePackagePlugin, smk_ble_package_plugin, SMK, BLE_PACKAGE_PLUGIN, GObject)

__attribute__((visibility("default")))
void smk_ble_package_plugin_register_with_registrar(FlPluginRegistrar* registrar);

G_END_DECLS

#endif
