//
//  Generated file. Do not edit.
//

// clang-format off

#include "generated_plugin_registrant.h"

#include <smk_ble_package/smk_ble_package_plugin.h>

void fl_register_plugins(FlPluginRegistry* registry) {
  g_autoptr(FlPluginRegistrar) smk_ble_package_registrar =
      fl_plugin_registry_get_registrar_for_plugin(registry, "SmkBlePackagePlugin");
  smk_ble_package_plugin_register_with_registrar(smk_ble_package_registrar);
}
