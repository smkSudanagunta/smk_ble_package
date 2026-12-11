#include "ble_peripheral.h"

#include <algorithm>
#include <cctype>
#include <map>
#include <set>
#include <utility>
#include <vector>

namespace {

constexpr char kManager[] = "org.freedesktop.DBus.ObjectManager";
constexpr char kService[] = "org.bluez.GattService1";
constexpr char kCharacteristic[] = "org.bluez.GattCharacteristic1";
constexpr char kAdvertisement[] = "org.bluez.LEAdvertisement1";

constexpr char kXml[] = R"(
<node>
  <interface name="org.freedesktop.DBus.ObjectManager">
    <method name="GetManagedObjects"><arg direction="out" type="a{oa{sa{sv}}}"/></method>
  </interface>
  <interface name="org.bluez.GattService1">
    <property name="UUID" type="s" access="read"/>
    <property name="Primary" type="b" access="read"/>
  </interface>
  <interface name="org.bluez.GattCharacteristic1">
    <property name="UUID" type="s" access="read"/>
    <property name="Service" type="o" access="read"/>
    <property name="Flags" type="as" access="read"/>
    <property name="Value" type="ay" access="read"/>
    <property name="Notifying" type="b" access="read"/>
    <method name="ReadValue"><arg direction="in" type="a{sv}"/><arg direction="out" type="ay"/></method>
    <method name="WriteValue"><arg direction="in" type="ay"/><arg direction="in" type="a{sv}"/></method>
    <method name="StartNotify"/>
    <method name="StopNotify"/>
    <method name="Confirm"/>
  </interface>
  <interface name="org.bluez.LEAdvertisement1">
    <property name="Type" type="s" access="read"/>
    <property name="ServiceUUIDs" type="as" access="read"/>
    <property name="ManufacturerData" type="a{qv}" access="read"/>
    <property name="LocalName" type="s" access="read"/>
    <method name="Release"/>
  </interface>
</node>)";

using Bytes = std::vector<uint8_t>;
using Completion = std::function<void(FlMethodCall*, const GError*)>;

void Text(FlValue* map, const char* key, const std::string& value) {
  fl_value_set_string_take(map, key, fl_value_new_string(value.c_str()));
}

FlValue* Field(FlValue* map, const char* name) {
  return map && fl_value_get_type(map) == FL_VALUE_TYPE_MAP ? fl_value_lookup_string(map, name) : nullptr;
}

std::string String(FlValue* value) {
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_STRING ? fl_value_get_string(value) : "";
}

bool Flag(FlValue* args, const char* name, bool fallback = false) {
  auto* value = Field(args, name);
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_BOOL ? fl_value_get_bool(value) : fallback;
}

bool HasString(FlValue* args, const char* name) {
  auto* value = Field(args, name);
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_STRING;
}

Bytes FromFlutter(FlValue* value) {
  if (!value || fl_value_get_type(value) != FL_VALUE_TYPE_UINT8_LIST || !fl_value_get_length(value)) return {};
  const auto* data = fl_value_get_uint8_list(value);
  return Bytes(data, data + fl_value_get_length(value));
}

Bytes FromVariant(GVariant* value) {
  gsize length = 0;
  const auto* data = static_cast<const uint8_t*>(g_variant_get_fixed_array(value, &length, 1));
  return length ? Bytes(data, data + length) : Bytes{};
}

GVariant* Array(const Bytes& bytes) {
  return g_variant_new_fixed_array(G_VARIANT_TYPE_BYTE, bytes.data(), bytes.size(), sizeof(uint8_t));
}

std::string Uuid(std::string id) {
  std::transform(id.begin(), id.end(), id.begin(), [](unsigned char c) { return g_ascii_tolower(c); });
  if (id.size() == 4) id = "0000" + id;
  if (id.size() == 8) id += "-0000-1000-8000-00805f9b34fb";
  return g_uuid_string_is_valid(id.c_str()) ? id : "";
}

GVariant* StringArray(const std::vector<std::string>& strings) {
  GVariantBuilder builder;
  g_variant_builder_init(&builder, G_VARIANT_TYPE("as"));
  for (const auto& string : strings) g_variant_builder_add(&builder, "s", string.c_str());
  return g_variant_builder_end(&builder);
}

void Success(FlMethodCall* call, FlValue* result = nullptr) {
  g_autoptr(FlValue) owned = result;
  fl_method_call_respond_success(call, owned, nullptr);
}

void Fail(FlMethodCall* call, const char* code, const char* message) {
  fl_method_call_respond_error(call, code, message, nullptr, nullptr);
}

void FailBus(FlMethodCall* call, const GError* error) {
  g_autofree gchar* name = g_dbus_error_get_remote_error(error);
  const char* code = "peripheral_error";
  if (name && (g_str_has_suffix(name, ".NotSupported") || g_str_has_suffix(name, ".UnknownInterface") ||
               g_str_has_suffix(name, ".UnknownMethod"))) code = "unsupported";
  if (name && (g_str_has_suffix(name, ".NotAuthorized") || g_str_has_suffix(name, ".AccessDenied"))) code = "unauthorized";
  if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT)) code = "timeout";
  Fail(call, code, error->message);
}

void DbusError(GDBusMethodInvocation* call, const char* code, const char* message) {
  g_dbus_method_invocation_return_dbus_error(call, code, message);
}

std::string Peer(GVariant* options) {
  const gchar* path = nullptr;
  if (!g_variant_lookup(options, "device", "&o", &path)) return {};
  std::string id = path;
  const auto start = id.rfind("/dev_");
  if (start == std::string::npos) return id;
  id.erase(0, start + 5);
  std::replace(id.begin(), id.end(), '_', ':');
  return id;
}
}  // namespace

class BluezPeripheral::State : public std::enable_shared_from_this<BluezPeripheral::State> {
 public:
  explicit State(Emitter emit) : emit_(std::move(emit)) {
    introspection_ = g_dbus_node_info_new_for_xml(kXml, nullptr);
    g_autofree gchar* id = g_uuid_string_random();
    std::string segment = id;
    std::replace(segment.begin(), segment.end(), '-', '_');
    root_ = "/com/smk/ble/p" + segment;
    ad_path_ = root_ + "/advertisement";
  }

  ~State() {
    UnexportServer();
    UnexportAdvertisement();
    g_clear_pointer(&introspection_, g_dbus_node_info_unref);
    g_clear_object(&bus_);
  }

  void Handle(FlMethodCall* call, GDBusConnection* bus, const std::string& owner,
              const std::string& adapter, const std::string& adapter_name) {
    const std::string method = fl_method_call_get_name(call);
    auto* args = fl_method_call_get_args(call);
    if (!bus || owner.empty() || adapter.empty()) {
      if (method == "stopAdvertising" || method == "stopGattServer") return Success(call);
      return Fail(call, "bluetooth_unavailable", "No powered BlueZ adapter is available.");
    }
    if (bus_ != bus || owner_ != owner || adapter_ != adapter) {
      Reset("adapterChanged");
      g_set_object(&bus_, bus);
      owner_ = owner;
      adapter_ = adapter;
    }
    if (method == "startAdvertising") return StartAdvertisement(call, args, adapter_name);
    if (method == "stopAdvertising") return StopAdvertisement(call);
    if (method == "startGattServer") return StartServer(call, args);
    if (method == "stopGattServer") return StopServer(call);
    if (!server_active_) return Fail(call, "server_unavailable", "Start the GATT server first.");
    const auto service = Uuid(String(Field(args, "serviceUuid")));
    const auto characteristic = Uuid(String(Field(args, "characteristicUuid")));
    auto* item = Find(service, characteristic);
    if (!item) return Fail(call, "characteristic_unavailable", "No matching server characteristic.");
    if (method == "setServerValue") {
      auto value = FromFlutter(Field(args, "value"));
      if (value.size() > 512) return Fail(call, "value_too_long", "A GATT value is limited to 512 bytes.");
      item->value = std::move(value);
      return Success(call);
    }
    if (HasString(args, "peerId")) {
      return Fail(call, "unsupported", "BlueZ notifications address all subscribers, not an individual central.");
    }
    if (!item->notifying) return Success(call, fl_value_new_int(0));
    if (!Changed(*item, "Value", Array(item->value))) {
      return Fail(call, "notification_failed", "The BlueZ notification signal was not queued.");
    }
    Success(call, fl_value_new_int(1));
  }

  void Reset(const char* reason) {
    ++generation_;
    if (advertising_ || ad_pending_) {
      if (advertising_) Withdraw("org.bluez.LEAdvertisingManager1", "UnregisterAdvertisement", ad_path_);
      UnexportAdvertisement();
      Event("advertisingStopped", reason);
    }
    if (server_active_ || server_pending_) {
      if (server_active_) Withdraw("org.bluez.GattManager1", "UnregisterApplication", root_);
      UnexportServer();
      Event("serverStopped", reason);
    }
  }

 private:
  struct Service {
    std::string path, uuid;
  };

  struct Attribute {
    std::string path, parent, service, uuid;
    std::vector<std::string> flags;
    Bytes value;
    bool notifying = false;

    bool Has(const char* flag) const {
      return std::find(flags.begin(), flags.end(), flag) != flags.end();
    }
  };

  struct Advertisement {
    std::string name;
    std::vector<std::string> uuids;
    std::map<uint16_t, Bytes> manufacturer;
    bool connectable = true;
  };

  void Event(const char* type, const char* reason = nullptr) {
    auto* event = fl_value_new_map();
    Text(event, "type", type);
    if (reason) Text(event, "reason", reason);
    emit_("peripheralEvent", event);
  }

  void AttributeEvent(const char* type, const Attribute& item, const std::string& peer, const Bytes* value = nullptr) {
    auto* event = fl_value_new_map();
    Text(event, "type", type);
    Text(event, "serviceUuid", item.service);
    Text(event, "characteristicUuid", item.uuid);
    if (!peer.empty()) Text(event, "peerId", peer);
    if (value) fl_value_set_string_take(event, "value", fl_value_new_uint8_list(value->data(), value->size()));
    emit_("peripheralEvent", event);
  }

  void Call(const char* interface, const char* method, GVariant* args, FlMethodCall* call,
            Completion completion) {
    const auto generation = generation_;
    auto callback = new Completion(
        [self = shared_from_this(), generation, completion = std::move(completion),
         owned = FL_METHOD_CALL(g_object_ref(call))](FlMethodCall*, const GError* error) {
          if (self->generation_ != generation) Fail(owned, "cancelled", "Bluetooth adapter or daemon changed.");
          else completion(owned, error);
          g_object_unref(owned);
        });
    g_dbus_connection_call(bus_, owner_.c_str(), adapter_.c_str(), interface, method, args, nullptr,
      G_DBUS_CALL_FLAGS_NONE, 15000, nullptr,
      [](GObject* source, GAsyncResult* result, gpointer data) {
        std::unique_ptr<Completion> callback(static_cast<Completion*>(data));
        g_autoptr(GError) error = nullptr;
        g_autoptr(GVariant) output = g_dbus_connection_call_finish(G_DBUS_CONNECTION(source), result, &error);
        (*callback)(nullptr, error);
      }, callback);
  }

  void Withdraw(const char* interface, const char* method, const std::string& path) {
    if (bus_ && !owner_.empty() && !adapter_.empty()) {
      g_dbus_connection_call(bus_, owner_.c_str(), adapter_.c_str(), interface, method,
                            g_variant_new("(o)", path.c_str()), nullptr,
                            G_DBUS_CALL_FLAGS_NONE, 5000, nullptr, nullptr, nullptr);
    }
  }

  guint Export(const std::string& path, const char* interface) {
    static const GDBusInterfaceVTable vtable = {Method, Property, nullptr, {nullptr}};
    return g_dbus_connection_register_object(bus_, path.c_str(),
        g_dbus_node_info_lookup_interface(introspection_, interface),
        &vtable, this, nullptr, nullptr);
  }

  void StartAdvertisement(FlMethodCall* call, FlValue* args, const std::string& adapter_name) {
    if (ad_registration_) return Fail(call, "busy", "An advertisement is active or changing.");
    if (HasString(args, "localName") && Flag(args, "includeDeviceName")) {
      return Fail(call, "invalid_argument", "Choose either a local name or the adapter name.");
    }
    Advertisement next;
    next.name = Flag(args, "includeDeviceName") ? adapter_name : String(Field(args, "localName"));
    next.connectable = Flag(args, "connectable", true);
    auto* uuids = Field(args, "serviceUuids");
    if (uuids && fl_value_get_type(uuids) == FL_VALUE_TYPE_LIST) {
      for (size_t i = 0; i < fl_value_get_length(uuids); ++i) {
        auto uuid = Uuid(String(fl_value_get_list_value(uuids, i)));
        if (uuid.empty()) return Fail(call, "invalid_argument", "Invalid advertising UUID.");
        next.uuids.push_back(std::move(uuid));
      }
    }
    auto* data = Field(args, "manufacturerData");
    if (data && fl_value_get_type(data) == FL_VALUE_TYPE_MAP) {
      for (size_t i = 0; i < fl_value_get_length(data); ++i) {
        auto* key = fl_value_get_map_key(data, i);
        if (fl_value_get_type(key) != FL_VALUE_TYPE_INT || fl_value_get_int(key) < 0 ||
            fl_value_get_int(key) > 65535) return Fail(call, "invalid_argument", "Invalid manufacturer ID.");
        next.manufacturer.emplace(static_cast<uint16_t>(fl_value_get_int(key)), FromFlutter(fl_value_get_map_value(data, i)));
      }
    }
    advertisement_ = std::move(next);
    ad_registration_ = Export(ad_path_, kAdvertisement);
    if (!ad_registration_) return Fail(call, "advertising_failed", "Cannot export the BlueZ advertisement object.");
    ad_pending_ = true;
    Call("org.bluez.LEAdvertisingManager1", "RegisterAdvertisement",
         g_variant_new("(o@a{sv})", ad_path_.c_str(), g_variant_new_array(G_VARIANT_TYPE("{sv}"), nullptr, 0)), call,
         [this](FlMethodCall* result, const GError* error) {
           if (!ad_pending_) return Fail(result, "cancelled", "BlueZ released the advertisement.");
           ad_pending_ = false;
           if (error) {
             if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT)) {
               Withdraw("org.bluez.LEAdvertisingManager1", "UnregisterAdvertisement", ad_path_);
             }
             UnexportAdvertisement();
             return FailBus(result, error);
           }
           advertising_ = true;
           Success(result);
           Event("advertisingStarted");
         });
  }

  void StopAdvertisement(FlMethodCall* call) {
    if (ad_pending_) return Fail(call, "busy", "The advertisement is changing.");
    if (!advertising_) return Success(call);
    ad_pending_ = true;
    Call("org.bluez.LEAdvertisingManager1", "UnregisterAdvertisement", g_variant_new("(o)", ad_path_.c_str()), call,
         [this](FlMethodCall* result, const GError* error) {
           ad_pending_ = false;
           if (error && advertising_) return FailBus(result, error);
           const bool active = advertising_;
           UnexportAdvertisement();
           Success(result);
           if (active) Event("advertisingStopped", "stopped");
         });
  }

  void UnexportAdvertisement() {
    advertising_ = false;
    ad_pending_ = false;
    if (ad_registration_) g_dbus_connection_unregister_object(bus_, std::exchange(ad_registration_, 0));
  }

  bool DecodeDatabase(FlValue* args) {
    auto* definitions = Field(args, "services");
    if (!definitions || fl_value_get_type(definitions) != FL_VALUE_TYPE_LIST) return false;
    std::set<std::string> service_ids;
    for (size_t i = 0; i < fl_value_get_length(definitions); ++i) {
      auto* service = fl_value_get_list_value(definitions, i);
      const auto uuid = Uuid(String(Field(service, "uuid")));
      if (uuid.empty() || !service_ids.insert(uuid).second) return false;
      const auto path = root_ + "/service" + std::to_string(i);
      services_.emplace(path, Service{path, uuid});
      auto* characteristics = Field(service, "characteristics");
      if (!characteristics || fl_value_get_type(characteristics) != FL_VALUE_TYPE_LIST ||
          !fl_value_get_length(characteristics)) return false;
      std::set<std::string> characteristic_ids;
      for (size_t j = 0; j < fl_value_get_length(characteristics); ++j) {
        auto* input = fl_value_get_list_value(characteristics, j);
        const auto id = Uuid(String(Field(input, "uuid")));
        if (id.empty() || !characteristic_ids.insert(id).second) return false;
        Attribute item{path + "/char" + std::to_string(j), path, uuid, id, {}, FromFlutter(Field(input, "value")), false};
        if (item.value.size() > 512) return false;
        auto* properties = Field(input, "properties");
        if (!properties || fl_value_get_type(properties) != FL_VALUE_TYPE_LIST ||
            !fl_value_get_length(properties)) return false;
        for (size_t k = 0; k < fl_value_get_length(properties); ++k) {
          auto flag = String(fl_value_get_list_value(properties, k));
          if (flag == "writeWithoutResponse") flag = "write-without-response";
          if (flag != "read" && flag != "write" && flag != "write-without-response" &&
              flag != "notify" && flag != "indicate") return false;
          item.flags.push_back(std::move(flag));
        }
        const auto attribute_path = item.path;
        attributes_.emplace(attribute_path, std::move(item));
      }
    }
    return !services_.empty();
  }

  void StartServer(FlMethodCall* call, FlValue* args) {
    if (server_active_ || server_pending_) return Fail(call, "busy", "A GATT server is active or changing.");
    if (!DecodeDatabase(args)) {
      UnexportServer();
      return Fail(call, "invalid_argument", "Invalid or duplicate GATT definition, or a value exceeds 512 bytes.");
    }
    registrations_.push_back(Export(root_, kManager));
    for (const auto& entry : services_) registrations_.push_back(Export(entry.first, kService));
    for (const auto& entry : attributes_) registrations_.push_back(Export(entry.first, kCharacteristic));
    if (std::find(registrations_.begin(), registrations_.end(), 0) != registrations_.end()) {
      UnexportServer();
      return Fail(call, "server_failed", "Cannot export the BlueZ GATT objects.");
    }
    server_pending_ = true;
    Call("org.bluez.GattManager1", "RegisterApplication",
         g_variant_new("(o@a{sv})", root_.c_str(), g_variant_new_array(G_VARIANT_TYPE("{sv}"), nullptr, 0)), call,
         [this](FlMethodCall* result, const GError* error) {
           server_pending_ = false;
           if (error) {
             if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT)) {
               Withdraw("org.bluez.GattManager1", "UnregisterApplication", root_);
             }
             UnexportServer();
             return FailBus(result, error);
           }
           server_active_ = true;
           Success(result);
           Event("serverStarted");
         });
  }

  void StopServer(FlMethodCall* call) {
    if (server_pending_) return Fail(call, "busy", "The GATT server is changing.");
    if (!server_active_) return Success(call);
    server_pending_ = true;
    Call("org.bluez.GattManager1", "UnregisterApplication", g_variant_new("(o)", root_.c_str()), call,
         [this](FlMethodCall* result, const GError* error) {
           server_pending_ = false;
           if (error) return FailBus(result, error);
           UnexportServer();
           Success(result);
           Event("serverStopped", "stopped");
         });
  }

  void UnexportServer() {
    for (auto id : registrations_) if (id) g_dbus_connection_unregister_object(bus_, id);
    registrations_.clear();
    attributes_.clear();
    services_.clear();
    server_active_ = false;
    server_pending_ = false;
  }

  Attribute* Find(const std::string& service, const std::string& uuid) {
    for (auto& item : attributes_) {
      if (item.second.service == service && item.second.uuid == uuid) return &item.second;
    }
    return nullptr;
  }

  bool Changed(const Attribute& item, const char* name, GVariant* value) {
    if (!bus_ || owner_.empty()) return false;
    GVariantBuilder properties;
    g_variant_builder_init(&properties, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&properties, "{sv}", name, value);
    return g_dbus_connection_emit_signal(bus_, owner_.c_str(), item.path.c_str(),
      "org.freedesktop.DBus.Properties", "PropertiesChanged",
      g_variant_new("(sa{sv}@as)", kCharacteristic, &properties, g_variant_new_strv(nullptr, 0)), nullptr);
  }

  void ManagedObjects(GDBusMethodInvocation* call) {
    GVariantBuilder objects;
    g_variant_builder_init(&objects, G_VARIANT_TYPE("a{oa{sa{sv}}}"));
    for (const auto& service : services_) {
      GVariantBuilder values, interfaces;
      g_variant_builder_init(&values, G_VARIANT_TYPE_VARDICT);
      g_variant_builder_add(&values, "{sv}", "UUID", g_variant_new_string(service.second.uuid.c_str()));
      g_variant_builder_add(&values, "{sv}", "Primary", g_variant_new_boolean(true));
      g_variant_builder_init(&interfaces, G_VARIANT_TYPE("a{sa{sv}}"));
      g_variant_builder_add(&interfaces, "{sa{sv}}", kService, &values);
      g_variant_builder_add(&objects, "{oa{sa{sv}}}", service.first.c_str(), &interfaces);
    }
    for (const auto& entry : attributes_) {
      const auto& item = entry.second;
      GVariantBuilder values, interfaces;
      g_variant_builder_init(&values, G_VARIANT_TYPE_VARDICT);
      g_variant_builder_add(&values, "{sv}", "UUID", g_variant_new_string(item.uuid.c_str()));
      g_variant_builder_add(&values, "{sv}", "Service", g_variant_new_object_path(item.parent.c_str()));
      g_variant_builder_add(&values, "{sv}", "Flags", StringArray(item.flags));
      g_variant_builder_add(&values, "{sv}", "Notifying", g_variant_new_boolean(item.notifying));
      g_variant_builder_init(&interfaces, G_VARIANT_TYPE("a{sa{sv}}"));
      g_variant_builder_add(&interfaces, "{sa{sv}}", kCharacteristic, &values);
      g_variant_builder_add(&objects, "{oa{sa{sv}}}", item.path.c_str(), &interfaces);
    }
    g_dbus_method_invocation_return_value(call, g_variant_new("(a{oa{sa{sv}}})", &objects));
  }

  static void Method(GDBusConnection*, const char* sender, const char* path, const char* interface,
                     const char* name, GVariant* parameters, GDBusMethodInvocation* call, gpointer data) {
    auto& self = *static_cast<State*>(data);
    if (self.owner_ != sender) return DbusError(call, "org.bluez.Error.NotAuthorized", "Only BlueZ may access this server.");
    const std::string method = name;
    if (g_str_equal(interface, kManager) && method == "GetManagedObjects") return self.ManagedObjects(call);
    if (g_str_equal(interface, kAdvertisement) && method == "Release") {
      g_dbus_method_invocation_return_value(call, nullptr);
      self.UnexportAdvertisement();
      self.Event("advertisingStopped", "released");
      return;
    }
    auto found = self.attributes_.find(path);
    if (found == self.attributes_.end()) return DbusError(call, "org.bluez.Error.Failed", "Attribute unavailable.");
    self.AttributeMethod(found->second, method, parameters, call);
  }

  void AttributeMethod(Attribute& item, const std::string& method, GVariant* parameters, GDBusMethodInvocation* call) {
    if (method == "ReadValue") {
      if (!item.Has("read")) return DbusError(call, "org.bluez.Error.NotPermitted", "Not readable.");
      g_autoptr(GVariant) options = g_variant_get_child_value(parameters, 0);
      guint16 offset = 0;
      g_variant_lookup(options, "offset", "q", &offset);
      if (offset > item.value.size()) return DbusError(call, "org.bluez.Error.InvalidOffset", "Read offset exceeds value.");
      const Bytes bytes(item.value.begin() + offset, item.value.end());
      g_dbus_method_invocation_return_value(call, g_variant_new("(@ay)", Array(bytes)));
      return AttributeEvent("read", item, Peer(options), &bytes);
    }
    if (method == "WriteValue") {
      g_autoptr(GVariant) input = g_variant_get_child_value(parameters, 0);
      g_autoptr(GVariant) options = g_variant_get_child_value(parameters, 1);
      const gchar* type = nullptr;
      gboolean prepare = false;
      guint16 offset = 0;
      g_variant_lookup(options, "type", "&s", &type);
      g_variant_lookup(options, "prepare-authorize", "b", &prepare);
      g_variant_lookup(options, "offset", "q", &offset);
      if (prepare || g_strcmp0(type, "reliable") == 0) {
        return DbusError(call, "org.bluez.Error.NotSupported", "Prepared writes are unsupported.");
      }
      const bool writable = type ? item.Has(g_str_equal(type, "command") ? "write-without-response" : "write")
                                 : item.Has("write") || item.Has("write-without-response");
      if (!writable) {
        return DbusError(call, "org.bluez.Error.NotPermitted", "Write mode is not enabled.");
      }
      if (offset) return DbusError(call, "org.bluez.Error.InvalidOffset", "Writes must start at offset zero.");
      auto value = FromVariant(input);
      if (value.size() > 512) return DbusError(call, "org.bluez.Error.InvalidValueLength", "Value exceeds 512 bytes.");
      item.value = std::move(value);
      g_dbus_method_invocation_return_value(call, nullptr);
      return AttributeEvent("write", item, Peer(options), &item.value);
    }
    if (method == "StartNotify" || method == "StopNotify") {
      if (!item.Has("notify") && !item.Has("indicate")) return DbusError(call, "org.bluez.Error.NotSupported", "Updates are not enabled.");
      const bool enabled = method == "StartNotify";
      if (enabled != item.notifying) {
        item.notifying = enabled;
        Changed(item, "Notifying", g_variant_new_boolean(enabled));
        AttributeEvent(enabled ? "subscribed" : "unsubscribed", item, "");
      }
      return g_dbus_method_invocation_return_value(call, nullptr);
    }
    if (method == "Confirm") return g_dbus_method_invocation_return_value(call, nullptr);
    DbusError(call, "org.bluez.Error.NotSupported", "Unsupported GATT server method.");
  }

  static GVariant* Property(GDBusConnection*, const char* sender, const char* path, const char* interface,
                            const char* property, GError** error, gpointer data) {
    auto& self = *static_cast<State*>(data);
    if (self.owner_ != sender) {
      g_set_error_literal(error, G_DBUS_ERROR, G_DBUS_ERROR_ACCESS_DENIED, "Only BlueZ may access this server.");
      return nullptr;
    }
    const std::string key = property;
    if (g_str_equal(interface, kAdvertisement)) {
      const auto& ad = self.advertisement_;
      if (key == "Type") return g_variant_new_string(ad.connectable ? "peripheral" : "broadcast");
      if (key == "ServiceUUIDs") return StringArray(ad.uuids);
      if (key == "LocalName" && !ad.name.empty()) return g_variant_new_string(ad.name.c_str());
      if (key == "ManufacturerData") {
        GVariantBuilder values;
        g_variant_builder_init(&values, G_VARIANT_TYPE("a{qv}"));
        for (const auto& entry : ad.manufacturer) g_variant_builder_add(&values, "{qv}", entry.first, Array(entry.second));
        return g_variant_builder_end(&values);
      }
    } else if (g_str_equal(interface, kService)) {
      const auto item = self.services_.find(path);
      if (item != self.services_.end()) {
        if (key == "UUID") return g_variant_new_string(item->second.uuid.c_str());
        if (key == "Primary") return g_variant_new_boolean(true);
      }
    } else if (g_str_equal(interface, kCharacteristic)) {
      const auto item = self.attributes_.find(path);
      if (item != self.attributes_.end()) {
        if (key == "UUID") return g_variant_new_string(item->second.uuid.c_str());
        if (key == "Service") return g_variant_new_object_path(item->second.parent.c_str());
        if (key == "Flags") return StringArray(item->second.flags);
        if (key == "Value") return Array(item->second.value);
        if (key == "Notifying") return g_variant_new_boolean(item->second.notifying);
      }
    }
    g_set_error_literal(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_PROPERTY, "No value for this property.");
    return nullptr;
  }

  Emitter emit_;
  GDBusNodeInfo* introspection_ = nullptr;
  GDBusConnection* bus_ = nullptr;
  std::string root_, ad_path_, adapter_, owner_;
  std::map<std::string, Service> services_;
  std::map<std::string, Attribute> attributes_;
  Advertisement advertisement_;
  std::vector<guint> registrations_;
  guint ad_registration_ = 0;
  uint64_t generation_ = 0;
  bool server_active_ = false, server_pending_ = false, advertising_ = false, ad_pending_ = false;
};

BluezPeripheral::BluezPeripheral(Emitter emit) : state_(std::make_shared<State>(std::move(emit))) {}
BluezPeripheral::~BluezPeripheral() { state_->Reset("detached"); }

void BluezPeripheral::Handle(FlMethodCall* call, GDBusConnection* bus, const std::string& owner,
                             const std::string& adapter, const std::string& adapter_name) {
  state_->Handle(call, bus, owner, adapter, adapter_name);
}

void BluezPeripheral::Reset(const char* reason) { state_->Reset(reason); }
