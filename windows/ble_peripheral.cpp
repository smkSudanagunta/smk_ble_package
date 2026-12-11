#include "ble_peripheral.h"

#include <windows.h>
#include <winrt/Windows.Devices.Bluetooth.Advertisement.h>
#include <winrt/Windows.Devices.Bluetooth.GenericAttributeProfile.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Storage.Streams.h>

#include <atomic>
#include <cctype>
#include <chrono>
#include <cstdint>
#include <map>
#include <mutex>
#include <set>
#include <thread>
#include <utility>
#include <vector>

namespace {
using namespace winrt;
using namespace Windows::Devices::Bluetooth;
using namespace Windows::Devices::Bluetooth::Advertisement;
using namespace Windows::Devices::Bluetooth::GenericAttributeProfile;
using namespace Windows::Storage::Streams;
using Value = WinrtPeripheral::Value;
using Map = WinrtPeripheral::Map;
using Result = WinrtPeripheral::Result;
using List = flutter::EncodableList;
using Bytes = std::vector<uint8_t>;

const Value* Field(const Map& args, const char* key) {
  const auto found = args.find(Value(key));
  return found == args.end() ? nullptr : &found->second;
}

template <typename T>
T Arg(const Map& args, const char* key, T fallback = {}) {
  const auto* value = Field(args, key);
  const auto* typed = value ? std::get_if<T>(value) : nullptr;
  return typed ? *typed : std::move(fallback);
}

const Map& Object(const Value& data) {
  const auto* object = std::get_if<Map>(&data);
  if (!object) throw hresult_invalid_argument(L"Expected a GATT definition.");
  return *object;
}

void Put(Map& map, const char* key, Value value) {
  map.emplace(Value(key), std::move(value));
}

std::string Uuid(std::string value) {
  for (auto& c : value) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  if (value.size() == 4) value.insert(0, "0000");
  if (value.size() == 8) value += "-0000-1000-8000-00805f9b34fb";
  if (value.size() != 36) throw hresult_invalid_argument(L"Expected a Bluetooth UUID.");
  for (size_t i = 0; i < value.size(); ++i) {
    if (i == 8 || i == 13 || i == 18 || i == 23) {
      if (value[i] != '-') throw hresult_invalid_argument(L"Invalid Bluetooth UUID.");
    } else if (!std::isxdigit(static_cast<unsigned char>(value[i]))) {
      throw hresult_invalid_argument(L"Invalid Bluetooth UUID.");
    }
  }
  return value;
}

guid NativeUuid(const std::string& id) {
  return guid(to_hstring("{" + id + "}"));
}

IBuffer ToBuffer(const Bytes& bytes) {
  DataWriter writer;
  if (!bytes.empty()) writer.WriteBytes(bytes);
  return writer.DetachBuffer();
}

Bytes BytesFrom(const IBuffer& buffer) {
  Bytes data(buffer.Length());
  if (!data.empty()) DataReader::FromBuffer(buffer).ReadBytes(data);
  return data;
}

struct Definition {
  std::string id;
  GattCharacteristicProperties properties = GattCharacteristicProperties::None;
  Bytes value;
};

struct ServiceDefinition {
  std::string id;
  std::vector<Definition> attributes;
};

std::vector<ServiceDefinition> Decode(const Map& args) {
  std::vector<ServiceDefinition> services;
  std::set<std::string> service_ids;
  for (const auto& entry : Arg<List>(args, "services")) {
    const auto& map = Object(entry);
    ServiceDefinition service;
    service.id = Uuid(Arg<std::string>(map, "uuid"));
    if (!service_ids.insert(service.id).second) throw hresult_invalid_argument(L"Duplicate GATT service UUID.");
    std::set<std::string> ids;
    for (const auto& item : Arg<List>(map, "characteristics")) {
      const auto& data = Object(item);
      Definition definition;
      definition.id = Uuid(Arg<std::string>(data, "uuid"));
      if (!ids.insert(definition.id).second) throw hresult_invalid_argument(L"Duplicate GATT characteristic UUID.");
      for (const auto& property : Arg<List>(data, "properties")) {
        const auto* name = std::get_if<std::string>(&property);
        if (!name) throw hresult_invalid_argument(L"Expected a characteristic property.");
        if (*name == "read") definition.properties |= GattCharacteristicProperties::Read;
        else if (*name == "write") definition.properties |= GattCharacteristicProperties::Write;
        else if (*name == "writeWithoutResponse") definition.properties |= GattCharacteristicProperties::WriteWithoutResponse;
        else if (*name == "notify") definition.properties |= GattCharacteristicProperties::Notify;
        else if (*name == "indicate") definition.properties |= GattCharacteristicProperties::Indicate;
        else throw hresult_invalid_argument(L"Unknown characteristic property.");
      }
      if (definition.properties == GattCharacteristicProperties::None) {
        throw hresult_invalid_argument(L"Provide at least one characteristic property.");
      }
      definition.value = Arg<Bytes>(data, "value");
      if (definition.value.size() > 512) throw hresult_invalid_argument(L"A GATT attribute is limited to 512 bytes.");
      service.attributes.push_back(std::move(definition));
    }
    if (service.attributes.empty()) throw hresult_invalid_argument(L"Provide at least one characteristic.");
    services.push_back(std::move(service));
  }
  if (services.empty()) throw hresult_invalid_argument(L"Provide at least one GATT service.");
  return services;
}

bool Has(GattCharacteristicProperties properties, GattCharacteristicProperties property) {
  return (properties & property) == property;
}

struct RequestDeferral {
  Windows::Foundation::Deferral value;
  ~RequestDeferral() { try { value.Complete(); } catch (...) {} }
};
}  // namespace

class WinrtPeripheral::State : public std::enable_shared_from_this<WinrtPeripheral::State> {
 public:
  State(Post post, Emit emit) : post_(std::move(post)), emit_(std::move(emit)) {}

  void Handle(const std::string& method, const Map& args, const Result& result) {
    try {
      if (method == "requestPeripheralPermissions") return CheckAdapter(result);
      if (method == "startGattServer") return StartServer(args, result);
      if (method == "stopGattServer") {
        if (server_start_) return result->Error("busy", "The GATT server is registering.");
        StopServer("stopped");
        return result->Success();
      }
      if (method == "startAdvertising") return StartAdvertisement(args, result);
      if (method == "stopAdvertising") {
        StopAdvertisement("stopped");
        return result->Success();
      }
      if (method != "setServerValue" && method != "notifyServerValue") {
        return result->Error("unsupported", "Windows provides no public user-mode BLE L2CAP channel API.");
      }
      const auto service_id = Uuid(Arg<std::string>(args, "serviceUuid"));
      const auto uuid = Uuid(Arg<std::string>(args, "characteristicUuid"));
      const auto service = services_.find(service_id);
      if (service == services_.end() || !service->second.attributes.count(uuid)) {
        return result->Error("characteristic_unavailable", "No matching local GATT characteristic.");
      }
      auto item = service->second.attributes.at(uuid);
      if (method == "setServerValue") {
        auto value = Arg<Bytes>(args, "value");
        if (value.size() > 512) return result->Error("value_too_long", "A GATT attribute is limited to 512 bytes.");
        std::lock_guard<std::mutex> lock(item->mutex);
        item->value = std::move(value);
        return result->Success();
      }
      Notify(item, Arg<std::string>(args, "peerId"), result);
    } catch (const hresult_invalid_argument& error) {
      result->Error("invalid_argument", to_string(error.message()));
    } catch (const hresult_error& error) {
      result->Error("peripheral_error", to_string(error.message()));
    } catch (const std::exception& error) {
      result->Error("peripheral_error", error.what());
    }
  }

  void Stop() {
    StopAdvertisement("detached");
    StopServer("detached");
    if (server_start_) {
      auto result = std::exchange(server_start_, {});
      result->Error("cancelled", "Flutter engine detached.");
    }
  }

 private:
  struct Attribute {
    std::string service, id;
    GattLocalCharacteristic native{nullptr};
    event_token read{}, write{}, subscription{};
    std::mutex mutex;
    std::atomic_bool active{true};
    Bytes value;
    std::set<std::string> subscribers;
    ~Attribute() {
      try {
        if (read.value) native.ReadRequested(read);
        if (write.value) native.WriteRequested(write);
        if (subscription.value) native.SubscribedClientsChanged(subscription);
      } catch (...) {}
    }
  };

  struct Service {
    GattServiceProvider native{nullptr};
    std::map<std::string, std::shared_ptr<Attribute>> attributes;
  };

  using Services = std::map<std::string, Service>;

  template <typename Work, typename Failure>
  void Worker(Work work, Failure failure) {
    std::thread([weak = weak_from_this(), work = std::move(work), failure = std::move(failure)]() mutable {
      const auto state = weak.lock();
      if (!state) return;
      try {
        init_apartment(apartment_type::multi_threaded);
        const auto apartment = std::shared_ptr<void>(nullptr, [](void*) { uninit_apartment(); });
        work(*state);
      } catch (const hresult_error& error) {
        state->post_([failure, message = to_string(error.message())] { failure(message); });
      } catch (const std::exception& error) {
        state->post_([failure, message = std::string(error.what())] { failure(message); });
      }
    }).detach();
  }

  void CheckAdapter(const Result& result) {
    Worker([result](State& self) {
      const auto adapter = BluetoothAdapter::GetDefaultAsync().get();
      const bool supported = adapter && adapter.IsPeripheralRoleSupported();
      self.post_([result, supported] { result->Success(Value(supported)); });
    }, [result](const std::string& error) { result->Error("bluetooth_unavailable", error); });
  }

  void StartServer(const Map& args, const Result& result) {
    if (server_start_ || !services_.empty()) return result->Error("busy", "A GATT server is active or registering.");
    const auto definitions = Decode(args);
    server_start_ = result;
    const auto generation = ++server_generation_;
    Deadline([generation](State& self) {
      if (self.server_generation_ == generation && self.server_start_) {
        auto pending = std::exchange(self.server_start_, {});
        pending->Error("timeout", "Windows did not register the GATT services in time.");
      }
    });
    Worker([definitions, generation](State& self) {
      Services services;
      for (const auto& definition : definitions) {
        const auto created = GattServiceProvider::CreateAsync(NativeUuid(definition.id)).get();
        if (created.Error() != BluetoothError::Success) {
          throw hresult_error(E_FAIL, L"Windows refused to create the local GATT service.");
        }
        Service service;
        service.native = created.ServiceProvider();
        for (const auto& item : definition.attributes) {
          GattLocalCharacteristicParameters parameters;
          parameters.CharacteristicProperties(item.properties);
          parameters.ReadProtectionLevel(GattProtectionLevel::Plain);
          parameters.WriteProtectionLevel(GattProtectionLevel::Plain);
          const auto response = service.native.Service().CreateCharacteristicAsync(NativeUuid(item.id), parameters).get();
          if (response.Error() != BluetoothError::Success) {
            throw hresult_error(E_FAIL, L"Windows refused to create the local characteristic.");
          }
          auto attribute = std::make_shared<Attribute>();
          attribute->service = definition.id;
          attribute->id = item.id;
          attribute->native = response.Characteristic();
          attribute->value = item.value;
          self.InstallAttribute(attribute, item.properties);
          service.attributes.emplace(item.id, std::move(attribute));
        }
        services.emplace(definition.id, std::move(service));
      }
      self.post_([weak = self.weak_from_this(), generation, services = std::move(services)]() mutable {
        const auto state = weak.lock();
        if (!state || state->server_generation_ != generation || !state->server_start_) return;
        state->services_ = std::move(services);
        auto pending = std::exchange(state->server_start_, {});
        pending->Success();
        state->Event("serverStarted");
      });
    }, [weak = weak_from_this(), generation](const std::string& error) {
      const auto self = weak.lock();
      if (self && self->server_generation_ == generation && self->server_start_) {
        auto pending = std::exchange(self->server_start_, {});
        pending->Error("server_failed", error);
      }
    });
  }

  void StopServer(const char* reason) {
    if (services_.empty()) return;
    if (advertised_) StopAdvertisement(reason);
    for (auto& service : services_) {
      for (auto& entry : service.second.attributes) entry.second->active = false;
    }
    services_.clear();
    if (notify_) std::exchange(notify_, {})->Error("cancelled", reason);
    notification_in_flight_ = false;
    ++notify_generation_;
    Event("serverStopped", reason);
  }

  void InstallAttribute(const std::shared_ptr<Attribute>& item, GattCharacteristicProperties properties) {
    const auto attribute = std::weak_ptr<Attribute>(item);
    const auto self = weak_from_this();
    if (Has(properties, GattCharacteristicProperties::Read)) {
      item->read = item->native.ReadRequested([self, attribute](auto const&, auto const& args) {
        Read(self, attribute, args);
      });
    }
    if (Has(properties, GattCharacteristicProperties::Write) ||
        Has(properties, GattCharacteristicProperties::WriteWithoutResponse)) {
      item->write = item->native.WriteRequested([self, attribute](auto const&, auto const& args) {
        Write(self, attribute, args);
      });
    }
    if (Has(properties, GattCharacteristicProperties::Notify) ||
        Has(properties, GattCharacteristicProperties::Indicate)) {
      item->subscription = item->native.SubscribedClientsChanged([self, attribute](auto const& sender, auto const&) {
        const auto endpoint = attribute.lock();
        const auto state = self.lock();
        if (!endpoint || !state || !endpoint->active) return;
        try {
          std::set<std::string> next;
          for (const auto& peer : sender.SubscribedClients()) next.insert(to_string(peer.Session().DeviceId().Id()));
          std::set<std::string> previous;
          {
            std::lock_guard<std::mutex> lock(endpoint->mutex);
            previous = endpoint->subscribers;
            endpoint->subscribers = next;
          }
          for (const auto& peer : next) if (!previous.count(peer)) state->AttributeEvent("subscribed", endpoint, peer);
          for (const auto& peer : previous) if (!next.count(peer)) state->AttributeEvent("unsubscribed", endpoint, peer);
        } catch (...) {}
      });
    }
  }

  static fire_and_forget Read(std::weak_ptr<State> weak, std::weak_ptr<Attribute> endpoint,
                              GattReadRequestedEventArgs args) {
    try {
      RequestDeferral deferral{args.GetDeferral()};
      const auto request = co_await args.GetRequestAsync();
      if (!request) co_return;
      const auto item = endpoint.lock();
      if (!item || !item->active) { request.RespondWithProtocolError(0x02); co_return; }
      Bytes value;
      {
        std::lock_guard<std::mutex> lock(item->mutex);
        if (request.Offset() > item->value.size()) {
          request.RespondWithProtocolError(0x07);
          co_return;
        }
        value.assign(item->value.begin() + request.Offset(), item->value.end());
      }
      request.RespondWithValue(ToBuffer(value));
      if (const auto self = weak.lock()) {
        self->AttributeEvent("read", item, to_string(args.Session().DeviceId().Id()), &value);
      }
    } catch (...) {}
  }

  static fire_and_forget Write(std::weak_ptr<State> weak, std::weak_ptr<Attribute> endpoint,
                               GattWriteRequestedEventArgs args) {
    try {
      RequestDeferral deferral{args.GetDeferral()};
      const auto request = co_await args.GetRequestAsync();
      if (!request) co_return;
      const bool respond = request.Option() == GattWriteOption::WriteWithResponse;
      const auto item = endpoint.lock();
      if (!item || !item->active) { if (respond) request.RespondWithProtocolError(0x03); co_return; }
      if (request.Offset() != 0) { if (respond) request.RespondWithProtocolError(0x07); co_return; }
      auto value = BytesFrom(request.Value());
      if (value.size() > 512) { if (respond) request.RespondWithProtocolError(0x0d); co_return; }
      {
        std::lock_guard<std::mutex> lock(item->mutex);
        item->value = value;
      }
      if (respond) request.Respond();
      if (const auto self = weak.lock()) {
        self->AttributeEvent("write", item, to_string(args.Session().DeviceId().Id()), &value);
      }
    } catch (...) {}
  }

  void Notify(const std::shared_ptr<Attribute>& item, const std::string& peer, const Result& result) {
    if (notification_in_flight_) return result->Error("busy", "A server notification is already pending.");
    Bytes value;
    { std::lock_guard<std::mutex> lock(item->mutex); value = item->value; }
    std::vector<GattSubscribedClient> targets;
    for (const auto& client : item->native.SubscribedClients()) {
      if (peer.empty() || peer == to_string(client.Session().DeviceId().Id())) targets.push_back(client);
    }
    if (targets.empty()) return result->Success(Value(int32_t{0}));
    for (const auto& client : targets) {
      if (value.size() > client.MaxNotificationSize()) {
        return result->Error("value_too_long", "Value exceeds the notification size for a subscriber.");
      }
    }
    notify_ = result;
    notification_in_flight_ = true;
    const auto generation = ++notify_generation_;
    Deadline([generation](State& self) {
      if (self.notify_ && self.notify_generation_ == generation) {
        std::exchange(self.notify_, {})->Error("timeout", "The GATT update did not complete.");
      }
    });
    Worker([item, value, targets, generation](State& self) {
      int32_t sent = 0;
      for (const auto& client : targets) {
        if (!item->active) break;
        const auto reply = item->native.NotifyValueAsync(ToBuffer(value), client).get();
        if (reply.Status() == GattCommunicationStatus::Success) ++sent;
      }
      self.post_([weak = self.weak_from_this(), sent, total = targets.size(), generation] {
        const auto state = weak.lock();
        if (!state || state->notify_generation_ != generation) return;
        state->notification_in_flight_ = false;
        if (!state->notify_) return;
        const auto pending = std::exchange(state->notify_, {});
        if (static_cast<size_t>(sent) == total) pending->Success(Value(sent));
        else pending->Error("notification_failed", "Windows rejected an update for one or more subscribers.", Value(sent));
      });
    }, [weak = weak_from_this(), generation](const std::string& error) {
      const auto self = weak.lock();
      if (self && self->notify_generation_ == generation) {
        self->notification_in_flight_ = false;
        if (self->notify_) std::exchange(self->notify_, {})->Error("notification_failed", error);
      }
    });
  }

  void StartAdvertisement(const Map& args, const Result& result) {
    if (advertising_ || ad_start_) return result->Error("busy", "An advertisement is active or changing.");
    if (std::get_if<std::string>(Field(args, "localName")) || Arg<bool>(args, "includeDeviceName")) {
      return result->Error("unsupported", "Windows controls local names in BLE advertisements.");
    }
    const auto uuids = Arg<List>(args, "serviceUuids");
    const auto data = Arg<Map>(args, "manufacturerData");
    const bool connectable = Arg<bool>(args, "connectable", true);
    if (connectable && (uuids.size() != 1 || !data.empty())) {
      return result->Error("unsupported", "Windows connectable advertising requires one local GATT service and no manufacturer data.");
    }
    if (!connectable && (!uuids.empty() || data.empty())) {
      return result->Error("unsupported", "Windows standalone advertising requires manufacturer data without service UUIDs.");
    }
    const auto generation = ++ad_generation_;
    if (connectable) {
      const auto* id = std::get_if<std::string>(&uuids.front());
      if (!id) return result->Error("invalid_argument", "Invalid service UUID.");
      const auto found = services_.find(Uuid(*id));
      if (found == services_.end()) return result->Error("server_unavailable", "Register this service before advertising it.");
      advertised_ = found->second.native;
      ad_token_ = advertised_.AdvertisementStatusChanged([weak = weak_from_this(), generation](auto const&, auto const& change) {
        if (auto self = weak.lock()) {
          const auto status = change.Status();
          self->post_([weak, generation, status] {
            if (const auto state = weak.lock()) state->ServiceAdvertisement(generation, status);
          });
        }
      });
    } else {
      BluetoothLEAdvertisementPublisher publisher;
      for (const auto& entry : data) {
        const auto* company = std::get_if<int32_t>(&entry.first);
        const auto* bytes = std::get_if<Bytes>(&entry.second);
        if (!company || *company < 0 || *company > 65535 || !bytes) {
          return result->Error("invalid_argument", "Expected manufacturer ID and bytes.");
        }
        publisher.Advertisement().ManufacturerData().Append(BluetoothLEManufacturerData(static_cast<uint16_t>(*company), ToBuffer(*bytes)));
      }
      publisher_ = publisher;
      ad_token_ = publisher_.StatusChanged([weak = weak_from_this(), generation](auto const&, auto const& change) {
        if (auto self = weak.lock()) {
          const auto status = change.Status();
          self->post_([weak, generation, status] {
            if (const auto state = weak.lock()) state->PublisherAdvertisement(generation, status);
          });
        }
      });
    }
    ad_start_ = result;
    try {
      if (advertised_) {
        GattServiceProviderAdvertisingParameters parameters;
        parameters.IsConnectable(true);
        parameters.IsDiscoverable(true);
        advertised_.StartAdvertising(parameters);
      } else {
        publisher_.Start();
      }
    } catch (...) {
      ad_start_.reset();
      StopAdvertisement("failed");
      throw;
    }
    Deadline([generation](State& self) {
      if (self.ad_generation_ == generation && self.ad_start_) {
        std::exchange(self.ad_start_, {})->Error("timeout", "Windows did not start advertising in time.");
        self.StopAdvertisement("timeout");
      }
    });
  }

  void ServiceAdvertisement(uint64_t generation, GattServiceProviderAdvertisementStatus status) {
    if (generation != ad_generation_) return;
    if (status == GattServiceProviderAdvertisementStatus::Started ||
        status == GattServiceProviderAdvertisementStatus::StartedWithoutAllAdvertisementData) {
      AdvertisingStarted(status == GattServiceProviderAdvertisementStatus::StartedWithoutAllAdvertisementData);
    } else if (status == GattServiceProviderAdvertisementStatus::Aborted ||
               status == GattServiceProviderAdvertisementStatus::Stopped) {
      AdvertisingEnded();
    }
  }

  void PublisherAdvertisement(uint64_t generation, BluetoothLEAdvertisementPublisherStatus status) {
    if (generation != ad_generation_) return;
    if (status == BluetoothLEAdvertisementPublisherStatus::Started) AdvertisingStarted(false);
    else if (status == BluetoothLEAdvertisementPublisherStatus::Aborted ||
             status == BluetoothLEAdvertisementPublisherStatus::Stopped) AdvertisingEnded();
  }

  void AdvertisingStarted(bool partial) {
    if (advertising_) return;
    advertising_ = true;
    if (ad_start_) std::exchange(ad_start_, {})->Success();
    Event("advertisingStarted", partial ? "partialAdvertisementData" : nullptr);
  }

  void AdvertisingEnded() {
    if (ad_start_) std::exchange(ad_start_, {})->Error("advertising_failed", "Windows stopped the advertisement.");
    StopAdvertisement("systemStopped");
  }

  void StopAdvertisement(const char* reason) {
    ++ad_generation_;
    if (ad_start_) std::exchange(ad_start_, {})->Error("cancelled", "Advertising stopped during startup.");
    if (advertised_) {
      try { advertised_.AdvertisementStatusChanged(ad_token_); advertised_.StopAdvertising(); } catch (...) {}
      advertised_ = nullptr;
    }
    if (publisher_) {
      try { publisher_.StatusChanged(ad_token_); publisher_.Stop(); } catch (...) {}
      publisher_ = nullptr;
    }
    if (std::exchange(advertising_, false)) Event("advertisingStopped", reason);
  }

  void Deadline(std::function<void(State&)> action) {
    std::thread([weak = weak_from_this(), action = std::move(action)] {
      std::this_thread::sleep_for(std::chrono::seconds(15));
      if (const auto self = weak.lock()) {
        self->post_([weak, action] { if (const auto state = weak.lock()) action(*state); });
      }
    }).detach();
  }

  void Event(const char* type, const char* reason = nullptr) {
    Map data;
    Put(data, "type", Value(type));
    if (reason) Put(data, "reason", Value(reason));
    emit_("peripheralEvent", data);
  }

  void AttributeEvent(const char* type, const std::shared_ptr<Attribute>& item, const std::string& peer,
                      const Bytes* bytes = nullptr) {
    Map data;
    Put(data, "type", Value(type));
    Put(data, "serviceUuid", Value(item->service));
    Put(data, "characteristicUuid", Value(item->id));
    Put(data, "peerId", Value(peer));
    if (bytes) Put(data, "value", Value(*bytes));
    post_([weak = weak_from_this(), attribute = std::weak_ptr<Attribute>(item), data] {
      const auto state = weak.lock();
      const auto item = attribute.lock();
      if (state && item && item->active) state->emit_("peripheralEvent", data);
    });
  }

  Post post_;
  Emit emit_;
  Services services_;
  GattServiceProvider advertised_{nullptr};
  BluetoothLEAdvertisementPublisher publisher_{nullptr};
  event_token ad_token_{};
  Result server_start_, ad_start_, notify_;
  bool advertising_ = false;
  bool notification_in_flight_ = false;
  uint64_t server_generation_ = 0, ad_generation_ = 0, notify_generation_ = 0;
};

WinrtPeripheral::WinrtPeripheral(Post post, Emit emit)
    : state_(std::make_shared<State>(std::move(post), std::move(emit))) {}
WinrtPeripheral::~WinrtPeripheral() { state_->Stop(); }

bool WinrtPeripheral::Handles(const std::string& method) {
  return method == "requestPeripheralPermissions" || method == "startGattServer" ||
      method == "stopGattServer" || method == "setServerValue" || method == "notifyServerValue" ||
      method == "startAdvertising" || method == "stopAdvertising" ||
      method == "listenL2cap" || method == "stopL2capListener" || method == "openL2cap" ||
      method == "writeL2cap" || method == "closeL2cap";
}

void WinrtPeripheral::Handle(const std::string& method, const Map& args, const Result& result) {
  state_->Handle(method, args, result);
}

void WinrtPeripheral::Stop() { state_->Stop(); }
