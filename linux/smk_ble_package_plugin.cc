#include "include/smk_ble_package/smk_ble_package_plugin.h"

#include <gio/gio.h>

#include "ble_peripheral.h"
#include "ble_l2cap.h"

#include <algorithm>
#include <functional>
#include <memory>
#include <set>
#include <string>
#include <utility>
#include <unordered_map>
#include <vector>

namespace {
constexpr char kChannel[] = "com.smk.smk_ble_package/ble";
constexpr char kAdapter[] = "org.bluez.Adapter1";
constexpr char kDevice[] = "org.bluez.Device1";
constexpr char kService[] = "org.bluez.GattService1";
constexpr char kCharacteristic[] = "org.bluez.GattCharacteristic1";
constexpr char kDescriptor[] = "org.bluez.GattDescriptor1";

using Reply = std::function<void(GVariant*, const GError*)>;

void Put(FlValue* map, const char* key, FlValue* value) {
  fl_value_set_take(map, fl_value_new_string(key), value);
}

void Text(FlValue* map, const char* key, const std::string& value) {
  Put(map, key, fl_value_new_string(value.c_str()));
}

std::string Arg(FlValue* args, const char* key) {
  auto* value = args ? fl_value_lookup_string(args, key) : nullptr;
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(value)
             : "";
}

bool Flag(FlValue* args, const char* key) {
  auto* value = args ? fl_value_lookup_string(args, key) : nullptr;
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_BOOL && fl_value_get_bool(value);
}

int64_t Number(FlValue* args, const char* key, int64_t fallback) {
  auto* value = args ? fl_value_lookup_string(args, key) : nullptr;
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_INT ? fl_value_get_int(value) : fallback;
}

std::string Uuid(std::string value) {
  std::transform(value.begin(), value.end(), value.begin(), [](unsigned char c) { return g_ascii_tolower(c); });
  if (value.size() == 4) value = "0000" + value;
  if (value.size() == 8) value += "-0000-1000-8000-00805f9b34fb";
  return value;
}

std::string StringProperty(GDBusProxy* proxy, const char* name) {
  g_autoptr(GVariant) value = g_dbus_proxy_get_cached_property(proxy, name);
  return value ? g_variant_get_string(value, nullptr) : "";
}

bool BoolProperty(GDBusProxy* proxy, const char* name, bool fallback = false) {
  g_autoptr(GVariant) value = g_dbus_proxy_get_cached_property(proxy, name);
  return value ? g_variant_get_boolean(value) : fallback;
}

FlValue* Bytes(GVariant* value) {
  gsize size = 0;
  const auto* data = static_cast<const uint8_t*>(g_variant_get_fixed_array(value, &size, 1));
  return fl_value_new_uint8_list(data, size);
}

FlValue* ByteProperty(GDBusProxy* proxy) {
  g_autoptr(GVariant) value = g_dbus_proxy_get_cached_property(proxy, "Value");
  return value ? Bytes(value) : fl_value_new_uint8_list(nullptr, 0);
}

void Success(FlMethodCall* call, FlValue* result = nullptr) {
  g_autoptr(FlValue) owned = result;
  fl_method_call_respond_success(call, owned, nullptr);
}

void Failure(FlMethodCall* call, const char* code, const char* message) {
  fl_method_call_respond_error(call, code, message, nullptr, nullptr);
}

void BluezError(FlMethodCall* call, const GError* error) {
  g_autofree char* name = g_dbus_error_get_remote_error(error);
  const char* code = "bluetooth_error";
  if (name && g_str_has_suffix(name, ".InProgress")) code = "busy";
  if (name && g_str_has_suffix(name, ".NotAuthorized")) code = "unauthorized";
  if (name && g_str_has_suffix(name, ".NotSupported")) code = "unsupported";
  if (name && g_str_has_suffix(name, ".NotConnected")) code = "disconnected";
  if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT)) code = "timeout";
  Failure(call, code, error->message);
}
}  // namespace

class BluezHost {
 public:
  explicit BluezHost(FlMethodChannel* channel)
      : channel_(FL_METHOD_CHANNEL(g_object_ref(channel))),
        peripheral_([this](const char* method, FlValue* data) { Emit(method, data); }),
        l2cap_([this](const char* method, FlValue* data) { Emit(method, data); }) {}

  ~BluezHost() {
    lifetime_.reset();
    peripheral_.Reset("detached");
    l2cap_.Reset("detached");
    if (manager_) g_signal_handlers_disconnect_by_data(manager_, this);
    g_clear_object(&manager_);
    g_clear_object(&channel_);
  }

  void Handle(FlMethodCall* call) {
    const std::string method = fl_method_call_get_name(call);
    auto* args = fl_method_call_get_args(call);
    if (method == "initialize") return Success(call);
    if (!EnsureManager()) {
      if (method == "status") return Success(call, fl_value_new_string("unsupported"));
      if (method == "requestPermissions" || method == "requestPeripheralPermissions") {
        return Success(call, fl_value_new_bool(false));
      }
      return Failure(call, "bluetooth_unavailable", "BlueZ is unavailable on the system D-Bus.");
    }
    g_autoptr(GDBusProxy) adapter = FindAdapter();
    if (method == "status") {
      return Success(call, fl_value_new_string(!adapter ? "unsupported" : BoolProperty(adapter, "Powered") ? "on" : "off"));
    }
    if (method == "requestPermissions") return Success(call, fl_value_new_bool(adapter != nullptr));
    if (method == "requestPeripheralPermissions") {
      return Success(call, fl_value_new_bool(adapter != nullptr));
    }
    if (method == "startGattServer" || method == "stopGattServer" || method == "setServerValue" ||
        method == "notifyServerValue" || method == "startAdvertising" || method == "stopAdvertising") {
      auto* client = G_DBUS_OBJECT_MANAGER_CLIENT(manager_);
      g_autofree gchar* owner = g_dbus_object_manager_client_get_name_owner(client);
      const bool powered = adapter && BoolProperty(adapter, "Powered");
      peripheral_.Handle(call, g_dbus_object_manager_client_get_connection(client), owner ? owner : "",
          powered ? g_dbus_proxy_get_object_path(adapter) : "", powered ? StringProperty(adapter, "Alias") : "");
      return;
    }
    if (method == "listenL2cap" || method == "stopL2capListener" || method == "openL2cap" ||
        method == "writeL2cap" || method == "closeL2cap") {
      g_autoptr(GDBusProxy) peer = method == "openL2cap" ? FindDevice(Arg(args, "deviceId")) : nullptr;
      const bool powered = adapter && BoolProperty(adapter, "Powered");
      l2cap_.Handle(call, powered ? StringProperty(adapter, "Address") : "",
          peer && StringProperty(peer, "AddressType") == "random");
      return;
    }
    if (method == "isScanning") return Success(call, fl_value_new_bool(scanning_));
    if (method == "stopScan") return StopScan(adapter, call, "stopped");
    if (method == "startScan") return StartScan(adapter, call, args);
    if (method == "connectedDevices") {
      auto* list = fl_value_new_list();
      for (const auto& id : owned_) fl_value_append_take(list, fl_value_new_string(id.c_str()));
      return Success(call, list);
    }
    if (method != "connect" && method != "disconnect" && method != "discoverServices" &&
        method != "read" && method != "write" && method != "readDescriptor" &&
        method != "writeDescriptor" && method != "setNotifications") {
      return Failure(call, "unsupported", "The BlueZ backend does not expose this operation.");
    }
    auto id = Arg(args, "deviceId");
    std::transform(id.begin(), id.end(), id.begin(), [](unsigned char c) { return g_ascii_toupper(c); });
    g_autoptr(GDBusProxy) device = FindDevice(id);
    if (!device) {
      if (method == "disconnect") return Success(call);
      return Failure(call, "device_not_found", "Scan for this device on this adapter first.");
    }
    if (method == "connect") return Connect(device, id, call, args);
    if (method == "disconnect") {
      if (!owned_.count(id) && !connecting_.count(id)) return Success(call);
      if (connecting_.count(id)) cancelled_.insert(id);
      return Call(device, "Disconnect", nullptr, 15000, call);
    }
    if (!owned_.count(id) || !BoolProperty(device, "Connected")) {
      return Failure(call, "disconnected", "Connect the peripheral first.");
    }
    if (method == "discoverServices") return Discover(device, id, call);
    Attribute(device, id, method, call, args);
  }

  void Stop() {
    if (scan_timer_) { g_source_remove(scan_timer_); scan_timer_ = 0; }
    if (scanning_ || scan_pending_) {
      g_autoptr(GDBusProxy) adapter = FindAdapter();
      if (adapter) g_dbus_proxy_call(adapter, "StopDiscovery", nullptr, G_DBUS_CALL_FLAGS_NONE, 5000, nullptr, nullptr, nullptr);
    }
  }

 private:
  bool EnsureManager() {
    if (manager_) return true;
    g_autoptr(GError) error = nullptr;
    manager_ = g_dbus_object_manager_client_new_for_bus_sync(
        G_BUS_TYPE_SYSTEM, G_DBUS_OBJECT_MANAGER_CLIENT_FLAGS_DO_NOT_AUTO_START,
        "org.bluez", "/", nullptr, nullptr, nullptr, nullptr, &error);
    if (!manager_) return false;
    g_signal_connect(manager_, "notify::name-owner", G_CALLBACK(OwnerChanged), this);
    g_signal_connect(manager_, "object-added", G_CALLBACK(ObjectAdded), this);
    g_signal_connect(manager_, "object-removed", G_CALLBACK(ObjectRemoved), this);
    g_signal_connect(manager_, "interface-proxy-properties-changed", G_CALLBACK(PropertiesChanged), this);
    return true;
  }

  template <typename Action>
  void Each(const char* interface, Action action) {
    GList* objects = g_dbus_object_manager_get_objects(manager_);
    for (auto* entry = objects; entry; entry = entry->next) {
      auto* object = G_DBUS_OBJECT(entry->data);
      g_autoptr(GDBusInterface) proxy = g_dbus_object_get_interface(object, interface);
      if (proxy) action(G_DBUS_PROXY(proxy));
    }
    g_list_free_full(objects, g_object_unref);
  }

  GDBusProxy* FindAdapter() {
    GDBusProxy* selected = nullptr;
    Each(kAdapter, [&](GDBusProxy* adapter) {
      if (!selected || (!BoolProperty(selected, "Powered") && BoolProperty(adapter, "Powered"))) {
        g_clear_object(&selected);
        selected = G_DBUS_PROXY(g_object_ref(adapter));
      }
    });
    return selected;
  }

  GDBusProxy* FindDevice(const std::string& id) {
    GDBusProxy* device = nullptr;
    Each(kDevice, [&](GDBusProxy* proxy) {
      if (!device && g_ascii_strcasecmp(StringProperty(proxy, "Address").c_str(), id.c_str()) == 0) {
        device = G_DBUS_PROXY(g_object_ref(proxy));
      }
    });
    return device;
  }

  void Call(GDBusProxy* proxy, const char* method, GVariant* parameters, int timeout, FlMethodCall* call,
            Reply reply = {}) {
    auto* callback = new Reply([call = FL_METHOD_CALL(g_object_ref(call)), reply = std::move(reply),
                                lifetime = std::weak_ptr<bool>(lifetime_)](GVariant* value, const GError* error) {
      if (lifetime.expired()) {
        g_object_unref(call);
        return;
      }
      if (reply) reply(value, error);
      else if (error) BluezError(call, error);
      else Success(call);
      g_object_unref(call);
    });
    g_dbus_proxy_call(proxy, method, parameters, G_DBUS_CALL_FLAGS_NONE, timeout, nullptr,
      [](GObject* source, GAsyncResult* result, gpointer user_data) {
        std::unique_ptr<Reply> callback(static_cast<Reply*>(user_data));
        g_autoptr(GError) error = nullptr;
        g_autoptr(GVariant) value = g_dbus_proxy_call_finish(G_DBUS_PROXY(source), result, &error);
        (*callback)(value, error);
      }, callback);
  }

  void StartScan(GDBusProxy* adapter, FlMethodCall* call, FlValue* args) {
    if (!adapter || !BoolProperty(adapter, "Powered")) {
      return Failure(call, "bluetooth_unavailable", "Enable a BlueZ Bluetooth adapter first.");
    }
    if (scanning_ || scan_pending_) return Failure(call, "busy", "A scan is already running.");
    scan_pending_ = true;
    filters_.clear();
    auto* uuids = fl_value_lookup_string(args, "serviceUuids");
    if (uuids && fl_value_get_type(uuids) == FL_VALUE_TYPE_LIST) {
      for (size_t i = 0; i < fl_value_get_length(uuids); ++i) {
        filters_.insert(Uuid(fl_value_get_string(fl_value_get_list_value(uuids, i))));
      }
    }
    auto held_adapter = std::shared_ptr<GDBusProxy>(G_DBUS_PROXY(g_object_ref(adapter)), g_object_unref);
    const auto timeout = Number(args, "timeoutMs", 0);
    duplicates_ = Flag(args, "allowDuplicates");
    GVariantBuilder filter;
    g_variant_builder_init(&filter, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&filter, "{sv}", "Transport", g_variant_new_string("le"));
    g_variant_builder_add(&filter, "{sv}", "DuplicateData", g_variant_new_boolean(duplicates_));
    Call(adapter, "SetDiscoveryFilter", g_variant_new("(a{sv})", &filter), 5000, call,
         [this, call, held_adapter, timeout](GVariant*, const GError* error) {
      if (error) {
        scan_pending_ = false;
        return BluezError(call, error);
      }
      Call(held_adapter.get(), "StartDiscovery", nullptr, 8000, call,
           [this, call, timeout](GVariant*, const GError* start_error) {
        scan_pending_ = false;
        if (start_error) return BluezError(call, start_error);
        scanning_ = true;
        seen_.clear();
        Success(call);
        ScanState(true, nullptr);
        if (timeout > 0) {
          scan_timer_ = g_timeout_add(static_cast<guint>(timeout), [](gpointer data) -> gboolean {
            auto* host = static_cast<BluezHost*>(data);
            host->scan_timer_ = 0;
            g_autoptr(GDBusProxy) active = host->FindAdapter();
            host->StopScan(active, nullptr, "timeout");
            return G_SOURCE_REMOVE;
          }, this);
        }
      });
    });
  }

  void StopScan(GDBusProxy* adapter, FlMethodCall* call, const char* reason) {
    if (scan_pending_) {
      if (call) Failure(call, "busy", "Scan startup is in progress.");
      return;
    }
    if (scan_timer_) { g_source_remove(scan_timer_); scan_timer_ = 0; }
    if (scanning_) {
      scanning_ = false;
      if (adapter) {
        g_dbus_proxy_call(adapter, "StopDiscovery", nullptr, G_DBUS_CALL_FLAGS_NONE, 5000, nullptr, nullptr, nullptr);
      }
      ScanState(false, reason);
    }
    if (call) Success(call);
  }

  void Connect(GDBusProxy* device, const std::string& id, FlMethodCall* call, FlValue* args) {
    if (owned_.count(id)) return Success(call);
    if (!connecting_.insert(id).second) return Failure(call, "busy", "Connection is already in progress.");
    Connection(id, "connecting");
    auto retained = std::shared_ptr<GDBusProxy>(G_DBUS_PROXY(g_object_ref(device)), g_object_unref);
    Call(device, "Connect", nullptr, static_cast<int>(Number(args, "timeoutMs", 20000)), call,
         [this, call, id, retained](GVariant*, const GError* error) {
      auto* device_ref = retained.get();
      connecting_.erase(id);
      const bool cancelled = cancelled_.erase(id) != 0;
      g_autofree char* name = error ? g_dbus_error_get_remote_error(error) : nullptr;
      const bool existing = name && g_str_has_suffix(name, ".AlreadyConnected") && BoolProperty(device_ref, "Connected");
      if (cancelled || (error && !existing)) {
        Connection(id, "disconnected");
        if (cancelled || g_error_matches(error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT)) {
          g_dbus_proxy_call(device_ref, "Disconnect", nullptr, G_DBUS_CALL_FLAGS_NONE, 5000, nullptr, nullptr, nullptr);
        }
        if (cancelled) return Failure(call, "cancelled", "Connection was cancelled.");
        return BluezError(call, error);
      }
      owned_.insert(id);
      Connection(id, "connected");
      Success(call);
    });
  }

  void Discover(GDBusProxy* device, const std::string& id, FlMethodCall* call) {
    if (!BoolProperty(device, "ServicesResolved")) {
      return Failure(call, "busy", "BlueZ is still resolving GATT services; try again when ready.");
    }
    snapshots_[id] = ++next_snapshot_;
    const std::string path = g_dbus_proxy_get_object_path(device);
    auto* services = fl_value_new_list();
    Each(kService, [&](GDBusProxy* service) {
      if (StringProperty(service, "Device") != path || !BoolProperty(service, "Primary")) return;
      const std::string service_path = g_dbus_proxy_get_object_path(service);
      auto* item = fl_value_new_map();
      Text(item, "uuid", StringProperty(service, "UUID"));
      auto* characteristics = fl_value_new_list();
      Each(kCharacteristic, [&](GDBusProxy* proxy) {
        if (StringProperty(proxy, "Service") == service_path) {
          fl_value_append_take(characteristics, Metadata(id, proxy));
        }
      });
      Put(item, "characteristics", characteristics);
      fl_value_append_take(services, item);
    });
    Success(call, services);
  }

  FlValue* Metadata(const std::string& id, GDBusProxy* proxy) {
    auto* result = fl_value_new_map();
    const auto path = g_dbus_proxy_get_object_path(proxy);
    Text(result, "deviceId", id);
    const auto snapshot = snapshots_.find(id);
    if (snapshot != snapshots_.end()) {
      Text(result, "handle", std::to_string(snapshot->second) + ":" + path);
    }
    Text(result, "characteristicUuid", StringProperty(proxy, "UUID"));
    const auto service_path = StringProperty(proxy, "Service");
    g_autoptr(GDBusInterface) service = g_dbus_object_manager_get_interface(manager_, service_path.c_str(), kService);
    Text(result, "serviceUuid", service ? StringProperty(G_DBUS_PROXY(service), "UUID") : "");
    Put(result, "isNotifying", fl_value_new_bool(BoolProperty(proxy, "Notifying")));
    auto* properties = fl_value_new_list();
    g_autoptr(GVariant) flags = g_dbus_proxy_get_cached_property(proxy, "Flags");
    if (flags) {
      GVariantIter iter;
      const char* flag = nullptr;
      g_variant_iter_init(&iter, flags);
      while (g_variant_iter_next(&iter, "&s", &flag)) {
        if (g_strcmp0(flag, "write-without-response") == 0) flag = "writeWithoutResponse";
        if (g_strcmp0(flag, "read") == 0 || g_strcmp0(flag, "write") == 0 ||
            g_strcmp0(flag, "writeWithoutResponse") == 0 || g_strcmp0(flag, "notify") == 0 ||
            g_strcmp0(flag, "indicate") == 0) {
          fl_value_append_take(properties, fl_value_new_string(flag));
        }
      }
    }
    Put(result, "properties", properties);
    auto* descriptors = fl_value_new_list();
    Each(kDescriptor, [&](GDBusProxy* descriptor) {
      if (StringProperty(descriptor, "Characteristic") == path) {
        fl_value_append_take(descriptors, fl_value_new_string(StringProperty(descriptor, "UUID").c_str()));
      }
    });
    Put(result, "descriptorUuids", descriptors);
    return result;
  }

  void Attribute(GDBusProxy* device, const std::string& id, const std::string& method,
                 FlMethodCall* call, FlValue* args) {
    const std::string path = g_dbus_proxy_get_object_path(device);
    const auto service_uuid = Uuid(Arg(args, "serviceUuid"));
    const auto characteristic_uuid = Uuid(Arg(args, "characteristicUuid"));
    const auto handle = Arg(args, "handle");
    const auto snapshot = snapshots_.find(id);
    if (snapshot == snapshots_.end()) return Failure(call, "services_required", "Discover GATT services first.");
    const auto prefix = std::to_string(snapshot->second) + ":";
    if (!handle.empty() && handle.rfind(prefix, 0) != 0) {
      return Failure(call, "stale_attribute", "Use a characteristic from the latest discovery.");
    }
    GDBusProxy* selected = nullptr;
    int matches = 0;
    Each(kCharacteristic, [&](GDBusProxy* proxy) {
      if (StringProperty(proxy, "UUID") != characteristic_uuid) return;
      if (!handle.empty() && handle != prefix + g_dbus_proxy_get_object_path(proxy)) return;
      const auto service_path = StringProperty(proxy, "Service");
      g_autoptr(GDBusInterface) service = g_dbus_object_manager_get_interface(manager_, service_path.c_str(), kService);
      if (!service || StringProperty(G_DBUS_PROXY(service), "Device") != path ||
          StringProperty(G_DBUS_PROXY(service), "UUID") != service_uuid) return;
      ++matches;
      if (!selected) selected = G_DBUS_PROXY(g_object_ref(proxy));
    });
    g_autoptr(GDBusProxy) attribute = selected;
    if (matches != 1) return Failure(call, "characteristic_unavailable", "Select one discovered characteristic.");
    if (method == "setNotifications") {
      return Call(attribute, Flag(args, "enabled") ? "StartNotify" : "StopNotify", nullptr, 15000, call);
    }
    if (method == "readDescriptor" || method == "writeDescriptor") {
      const auto descriptor_uuid = Uuid(Arg(args, "descriptorUuid"));
      if (method == "writeDescriptor" && descriptor_uuid == Uuid("2902")) {
        return Failure(call, "invalid_argument", "Use setNotifications for the client configuration descriptor.");
      }
      const std::string item_path = g_dbus_proxy_get_object_path(attribute);
      GDBusProxy* descriptor = nullptr;
      matches = 0;
      Each(kDescriptor, [&](GDBusProxy* proxy) {
        if (StringProperty(proxy, "Characteristic") == item_path && StringProperty(proxy, "UUID") == descriptor_uuid) {
          ++matches;
          if (!descriptor) descriptor = G_DBUS_PROXY(g_object_ref(proxy));
        }
      });
      g_clear_object(&attribute);
      attribute = descriptor;
      if (matches != 1) return Failure(call, "descriptor_unavailable", "Descriptor is missing or ambiguous.");
    }
    GVariantBuilder options;
    g_variant_builder_init(&options, G_VARIANT_TYPE_VARDICT);
    if (method == "read" || method == "readDescriptor") {
      return Call(attribute, "ReadValue", g_variant_new("(a{sv})", &options), 15000, call,
                  [call](GVariant* value, const GError* error) {
        if (error) return BluezError(call, error);
        g_autoptr(GVariant) bytes = g_variant_get_child_value(value, 0);
        Success(call, Bytes(bytes));
      });
    }
    auto* value = fl_value_lookup_string(args, "value");
    if (!value || fl_value_get_type(value) != FL_VALUE_TYPE_UINT8_LIST) {
      return Failure(call, "invalid_argument", "Expected write bytes.");
    }
    if (method == "write") {
      g_variant_builder_add(&options, "{sv}", "type", g_variant_new_string(Flag(args, "withResponse") ? "request" : "command"));
    }
    auto* bytes = g_variant_new_fixed_array(G_VARIANT_TYPE_BYTE, fl_value_get_uint8_list(value), fl_value_get_length(value), 1);
    return Call(attribute, "WriteValue", g_variant_new("(@aya{sv})", bytes, &options), 15000, call);
  }

  void Advertisement(GDBusProxy* device) {
    if (!scanning_) return;
    const auto id = StringProperty(device, "Address");
    g_autoptr(GVariant) rssi = g_dbus_proxy_get_cached_property(device, "RSSI");
    if (id.empty() || !rssi) return;
    auto* uuids = fl_value_new_list();
    bool matches = filters_.empty();
    g_autoptr(GVariant) services = g_dbus_proxy_get_cached_property(device, "UUIDs");
    if (services) {
      GVariantIter iter;
      const char* uuid = nullptr;
      g_variant_iter_init(&iter, services);
      while (g_variant_iter_next(&iter, "&s", &uuid)) {
        matches = matches || filters_.count(uuid);
        fl_value_append_take(uuids, fl_value_new_string(uuid));
      }
    }
    if (!matches || (!duplicates_ && !seen_.insert(id).second)) { fl_value_unref(uuids); return; }
    auto* data = fl_value_new_map();
    Text(data, "deviceId", id);
    const auto name = StringProperty(device, "Name");
    if (!name.empty()) Text(data, "name", name);
    Put(data, "rssi", fl_value_new_int(g_variant_get_int16(rssi)));
    Put(data, "serviceUuids", uuids);
    auto* service_data = fl_value_new_map();
    g_autoptr(GVariant) native_data = g_dbus_proxy_get_cached_property(device, "ServiceData");
    if (native_data) {
      GVariantIter iter;
      const char* key = nullptr;
      GVariant* value = nullptr;
      g_variant_iter_init(&iter, native_data);
      while (g_variant_iter_next(&iter, "{&sv}", &key, &value)) {
        Put(service_data, key, Bytes(value));
        g_variant_unref(value);
      }
    }
    Put(data, "serviceData", service_data);
    auto* manufacturer = fl_value_new_map();
    g_autoptr(GVariant) native_manufacturer = g_dbus_proxy_get_cached_property(device, "ManufacturerData");
    if (native_manufacturer) {
      GVariantIter iter;
      guint16 key = 0;
      GVariant* value = nullptr;
      g_variant_iter_init(&iter, native_manufacturer);
      while (g_variant_iter_next(&iter, "{qv}", &key, &value)) {
        fl_value_set_take(manufacturer, fl_value_new_int(key), Bytes(value));
        g_variant_unref(value);
      }
    }
    Put(data, "manufacturerEntries", manufacturer);
    g_autoptr(GVariant) tx = g_dbus_proxy_get_cached_property(device, "TxPower");
    if (tx) Put(data, "txPower", fl_value_new_int(g_variant_get_int16(tx)));
    Emit("advertisement", data);
  }

  static void OwnerChanged(GObject* manager, GParamSpec*, gpointer data) {
    auto* host = static_cast<BluezHost*>(data);
    g_autofree gchar* owner = g_dbus_object_manager_client_get_name_owner(G_DBUS_OBJECT_MANAGER_CLIENT(manager));
    if (!owner) {
      host->peripheral_.Reset("daemonUnavailable");
      host->l2cap_.Reset("daemonUnavailable");
    }
  }

  static void ObjectAdded(GDBusObjectManager*, GDBusObject* object, gpointer data) {
    auto* host = static_cast<BluezHost*>(data);
    g_autoptr(GDBusInterface) device = g_dbus_object_get_interface(object, kDevice);
    if (device) host->Advertisement(G_DBUS_PROXY(device));
  }

  static void ObjectRemoved(GDBusObjectManager*, GDBusObject* object, gpointer data) {
    auto* host = static_cast<BluezHost*>(data);
    g_autoptr(GDBusInterface) device = g_dbus_object_get_interface(object, kDevice);
    if (device) {
      const auto id = StringProperty(G_DBUS_PROXY(device), "Address");
      if (host->owned_.erase(id)) {
        host->snapshots_.erase(id);
        host->Connection(id, "disconnected");
      }
    }
  }

  static void PropertiesChanged(GDBusObjectManagerClient*, GDBusObjectProxy*, GDBusProxy* proxy,
                                GVariant* changes, const gchar* const*, gpointer data) {
    auto* host = static_cast<BluezHost*>(data);
    const std::string interface = g_dbus_proxy_get_interface_name(proxy);
    if (interface == kAdapter) {
      g_autoptr(GVariant) powered = g_variant_lookup_value(changes, "Powered", G_VARIANT_TYPE_BOOLEAN);
      if (powered) {
        auto* status = fl_value_new_map();
        Text(status, "status", g_variant_get_boolean(powered) ? "on" : "off");
        host->Emit("status", status);
        if (!g_variant_get_boolean(powered)) {
          host->StopScan(proxy, nullptr, "adapterUnavailable");
          host->peripheral_.Reset("adapterUnavailable");
          host->l2cap_.Reset("adapterUnavailable");
        }
      }
    } else if (interface == kDevice) {
      const auto id = StringProperty(proxy, "Address");
      g_autoptr(GVariant) connected = g_variant_lookup_value(changes, "Connected", G_VARIANT_TYPE_BOOLEAN);
      if (connected && !g_variant_get_boolean(connected) && host->owned_.erase(id)) {
        host->snapshots_.erase(id);
        host->Connection(id, "disconnected");
      }
      g_autoptr(GVariant) resolved = g_variant_lookup_value(changes, "ServicesResolved", G_VARIANT_TYPE_BOOLEAN);
      if (resolved && !g_variant_get_boolean(resolved) && host->owned_.count(id)) {
        host->snapshots_.erase(id);
        auto* changed = fl_value_new_map();
        Text(changed, "deviceId", id);
        host->Emit("servicesChanged", changed);
      }
      host->Advertisement(proxy);
    } else if (interface == kCharacteristic && BoolProperty(proxy, "Notifying")) {
      g_autoptr(GVariant) value = g_variant_lookup_value(changes, "Value", G_VARIANT_TYPE("ay"));
      if (!value) return;
      const auto path = StringProperty(proxy, "Service");
      g_autoptr(GDBusInterface) service = g_dbus_object_manager_get_interface(host->manager_, path.c_str(), kService);
      if (!service) return;
      const auto device_path = StringProperty(G_DBUS_PROXY(service), "Device");
      g_autoptr(GDBusInterface) device = g_dbus_object_manager_get_interface(host->manager_, device_path.c_str(), kDevice);
      if (!device) return;
      const auto id = StringProperty(G_DBUS_PROXY(device), "Address");
      if (!host->owned_.count(id)) return;
      auto* event = host->Metadata(id, proxy);
      Put(event, "value", ByteProperty(proxy));
      host->Emit("notification", event);
    }
  }

  void Connection(const std::string& id, const char* state) {
    auto* value = fl_value_new_map();
    Text(value, "deviceId", id);
    Text(value, "state", state);
    Emit("connection", value);
  }

  void ScanState(bool active, const char* reason) {
    auto* value = fl_value_new_map();
    Put(value, "isScanning", fl_value_new_bool(active));
    if (reason) Text(value, "reason", reason);
    Emit("scanState", value);
  }

  void Emit(const char* method, FlValue* value) {
    g_autoptr(FlValue) owned = value;
    fl_method_channel_invoke_method(channel_, method, owned, nullptr, nullptr, nullptr);
  }

  FlMethodChannel* channel_;
  BluezPeripheral peripheral_;
  BluezL2cap l2cap_;
  std::shared_ptr<bool> lifetime_ = std::make_shared<bool>(true);
  GDBusObjectManager* manager_ = nullptr;
  bool scanning_ = false;
  bool scan_pending_ = false;
  bool duplicates_ = false;
  guint scan_timer_ = 0;
  std::set<std::string> seen_, filters_, owned_, connecting_, cancelled_;
  std::unordered_map<std::string, uint64_t> snapshots_;
  uint64_t next_snapshot_ = 0;
};

struct _SmkBlePackagePlugin {
  GObject parent_instance;
  BluezHost* host;
};

G_DEFINE_TYPE(SmkBlePackagePlugin, smk_ble_package_plugin, G_TYPE_OBJECT)

static void smk_ble_package_plugin_dispose(GObject* object) {
  auto* plugin = SMK_BLE_PACKAGE_PLUGIN(object);
  if (plugin->host) {
    plugin->host->Stop();
    delete plugin->host;
    plugin->host = nullptr;
  }
  G_OBJECT_CLASS(smk_ble_package_plugin_parent_class)->dispose(object);
}

static void smk_ble_package_plugin_class_init(SmkBlePackagePluginClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = smk_ble_package_plugin_dispose;
}

static void smk_ble_package_plugin_init(SmkBlePackagePlugin*) {}

void smk_ble_package_plugin_register_with_registrar(FlPluginRegistrar* registrar) {
  auto* plugin = SMK_BLE_PACKAGE_PLUGIN(g_object_new(smk_ble_package_plugin_get_type(), nullptr));
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  auto* channel = fl_method_channel_new(fl_plugin_registrar_get_messenger(registrar), kChannel, FL_METHOD_CODEC(codec));
  plugin->host = new BluezHost(channel);
  fl_method_channel_set_method_call_handler(channel,
    [](FlMethodChannel*, FlMethodCall* call, gpointer data) {
      SMK_BLE_PACKAGE_PLUGIN(data)->host->Handle(call);
    }, plugin, g_object_unref);
  g_object_unref(channel);
}
