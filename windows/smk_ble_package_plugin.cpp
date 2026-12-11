#include "include/smk_ble_package/smk_ble_package_plugin_c_api.h"
#include "ble_peripheral.h"

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <winrt/Windows.Devices.Bluetooth.Advertisement.h>
#include <winrt/Windows.Devices.Bluetooth.GenericAttributeProfile.h>
#include <winrt/Windows.Devices.Radios.h>
#include <winrt/Windows.Storage.Streams.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Foundation.Collections.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cctype>
#include <functional>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <unordered_map>
#include <utility>
#include <vector>

namespace {
using namespace winrt;
using namespace Windows::Devices::Bluetooth;
using namespace Windows::Devices::Bluetooth::Advertisement;
using namespace Windows::Devices::Bluetooth::GenericAttributeProfile;
using namespace Windows::Devices::Radios;
using namespace Windows::Storage::Streams;
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
using List = flutter::EncodableList;
using Result = std::shared_ptr<flutter::MethodResult<Value>>;
using Bytes = std::vector<uint8_t>;

const Value* Field(const Map& map, const char* key) {
  const auto value = map.find(Value(key));
  return value == map.end() ? nullptr : &value->second;
}

template <typename T>
T Arg(const Map& map, const char* key, T fallback = {}) {
  const auto* field = Field(map, key);
  const auto* typed = field ? std::get_if<T>(field) : nullptr;
  return typed ? *typed : std::move(fallback);
}

void Put(Map& map, const char* key, Value value) {
  map.emplace(Value(key), std::move(value));
}

std::string Uuid(const guid& value) {
  auto uuid = to_string(to_hstring(value));
  if (uuid.size() == 38) uuid = uuid.substr(1, 36);
  for (auto& c : uuid) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  return uuid;
}

std::string NormalizeUuid(std::string value) {
  for (auto& c : value) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  if (value.size() == 4) value = "0000" + value;
  if (value.size() == 8) value += "-0000-1000-8000-00805f9b34fb";
  return value;
}

Bytes ReadBytes(const IBuffer& buffer) {
  Bytes bytes(buffer.Length());
  if (!bytes.empty()) DataReader::FromBuffer(buffer).ReadBytes(bytes);
  return bytes;
}

IBuffer WriteBytes(const Bytes& bytes) {
  DataWriter writer;
  if (!bytes.empty()) writer.WriteBytes(bytes);
  return writer.DetachBuffer();
}

std::string Address(uint64_t value) {
  char buffer[18]{};
  std::snprintf(buffer, sizeof(buffer), "%02X:%02X:%02X:%02X:%02X:%02X",
                static_cast<unsigned>((value >> 40) & 255), static_cast<unsigned>((value >> 32) & 255),
                static_cast<unsigned>((value >> 24) & 255), static_cast<unsigned>((value >> 16) & 255),
                static_cast<unsigned>((value >> 8) & 255), static_cast<unsigned>(value & 255));
  return buffer;
}

uint64_t ParseAddress(const std::string& address) {
  if (address.size() != 17) throw hresult_invalid_argument(L"Expected a Bluetooth address.");
  std::string hex;
  for (size_t i = 0; i < address.size(); ++i) {
    const char c = address[i];
    if (i % 3 == 2) {
      if (c != ':') throw hresult_invalid_argument(L"Expected a Bluetooth address.");
    } else {
      if (!std::isxdigit(static_cast<unsigned char>(c))) throw hresult_invalid_argument(L"Invalid Bluetooth address.");
      hex.push_back(c);
    }
  }
  return std::stoull(hex, nullptr, 16);
}

void RequireSuccess(GattCommunicationStatus status) {
  if (status != GattCommunicationStatus::Success) {
    throw hresult_error(E_FAIL, to_hstring("Windows GATT status " + std::to_string(static_cast<int>(status))));
  }
}

// Windows Bluetooth callbacks can arrive on a worker. Flutter replies and events use its UI thread.
class Dispatcher {
 public:
  Dispatcher() {
    WNDCLASSW cls{};
    cls.lpfnWndProc = WindowProc;
    cls.hInstance = GetModuleHandleW(nullptr);
    cls.lpszClassName = L"SmkBleUiDispatch";
    RegisterClassW(&cls);
    window_ = CreateWindowExW(0, cls.lpszClassName, L"", 0, 0, 0, 0, 0, HWND_MESSAGE,
                              nullptr, cls.hInstance, this);
    if (!window_) throw hresult_error(HRESULT_FROM_WIN32(GetLastError()));
  }

  bool Post(std::function<void()> action) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!window_) return false;
    queue_.push_back(std::move(action));
    return PostMessageW(window_, kDispatch, 0, 0) != FALSE;
  }

  HWND window() const { return window_; }

  void Close() {
    HWND window = nullptr;
    std::vector<std::function<void()>> abandoned;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      window = std::exchange(window_, nullptr);
      abandoned.swap(queue_);
    }
    if (window) DestroyWindow(window);
  }

 private:
  static constexpr UINT kDispatch = WM_APP + 42;

  static LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
    if (message == WM_NCCREATE) {
      const auto* create = reinterpret_cast<CREATESTRUCTW*>(lparam);
      SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    }
    auto* data = reinterpret_cast<Dispatcher*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (message == kDispatch && data) {
      std::vector<std::function<void()>> tasks;
      {
        std::lock_guard<std::mutex> lock(data->mutex_);
        tasks.swap(data->queue_);
      }
      for (auto& task : tasks) task();
      return 0;
    }
    return DefWindowProcW(window, message, wparam, lparam);
  }

  std::mutex mutex_;
  HWND window_ = nullptr;
  std::vector<std::function<void()>> queue_;
};

struct Attribute {
  GattCharacteristic native{nullptr};
  std::string service;
  std::string handle;
  std::vector<GattDescriptor> descriptors;
  event_token token{};
  bool notifying = false;

  Map Metadata(const std::string& device_id) const {
    Map result;
    Put(result, "deviceId", Value(device_id));
    Put(result, "serviceUuid", Value(service));
    Put(result, "characteristicUuid", Value(Uuid(native.Uuid())));
    Put(result, "handle", Value(handle));
    Put(result, "isNotifying", Value(notifying));
    List flags;
    const auto properties = native.CharacteristicProperties();
    const auto append = [&](GattCharacteristicProperties flag, const char* name) {
      if ((properties & flag) == flag) flags.emplace_back(name);
    };
    append(GattCharacteristicProperties::Read, "read");
    append(GattCharacteristicProperties::Write, "write");
    append(GattCharacteristicProperties::WriteWithoutResponse, "writeWithoutResponse");
    append(GattCharacteristicProperties::Notify, "notify");
    append(GattCharacteristicProperties::Indicate, "indicate");
    Put(result, "properties", Value(flags));
    List ids;
    for (const auto& descriptor : descriptors) ids.emplace_back(Uuid(descriptor.Uuid()));
    Put(result, "descriptorUuids", Value(ids));
    return result;
  }
};

struct Link {
  BluetoothLEDevice device{nullptr};
  GattSession session{nullptr};
  event_token connection_token{};
  event_token services_token{};
  bool busy = false;
  uint64_t generation = 0;
  std::vector<GattDeviceService> services;
  std::vector<Attribute> attributes;

  void ClearGatt() {
    ++generation;
    for (auto& attribute : attributes) {
      if (attribute.notifying) attribute.native.ValueChanged(attribute.token);
    }
    attributes.clear();
    for (const auto& service : services) service.Close();
    services.clear();
  }

  void Close() {
    ClearGatt();
    if (device) {
      device.ConnectionStatusChanged(connection_token);
      device.GattServicesChanged(services_token);
    }
    if (session) {
      session.MaintainConnection(false);
      session.Close();
    }
    if (device) device.Close();
  }
};

class WindowsHost : public flutter::Plugin, public std::enable_shared_from_this<WindowsHost> {
 public:
  explicit WindowsHost(flutter::BinaryMessenger* messenger)
      : channel_(messenger, "com.smk.smk_ble_package/ble", &flutter::StandardMethodCodec::GetInstance()) {}

  void Install() {
    peripheral_ = std::make_unique<WinrtPeripheral>(
        [weak = weak_from_this()](std::function<void()> action) {
          const auto host = weak.lock();
          return host && host->dispatcher_.Post(std::move(action));
        },
        [weak = weak_from_this()](const char* event, const Map& value) {
          if (const auto host = weak.lock()) host->Emit(event, value);
        });
    channel_.SetMethodCallHandler([weak = weak_from_this()](const auto& call, auto result) {
      if (auto host = weak.lock()) host->Handle(call, Result(std::move(result)));
    });
  }

  void Stop() {
    channel_.SetMethodCallHandler(nullptr);
    peripheral_->Stop();
    StopScan("detached");
    for (auto& entry : links_) {
      try { entry.second.Close(); } catch (...) {}
    }
    links_.clear();
    dispatcher_.Close();
  }

 private:
  void Handle(const flutter::MethodCall<Value>& call, const Result& result) {
    const auto method = call.method_name();
    const auto* map = call.arguments() ? std::get_if<Map>(call.arguments()) : nullptr;
    const Map args = map ? *map : Map{};
    try {
      if (method == "initialize") return result->Success();
      if (WinrtPeripheral::Handles(method)) return peripheral_->Handle(method, args, result);
      if (method == "status" || method == "requestPermissions") return Status(method, result);
      if (method == "isScanning") return result->Success(Value(watcher_ != nullptr));
      if (method == "startScan") return StartScan(args, result);
      if (method == "stopScan") {
        StopScan("stopped");
        return result->Success();
      }
      if (method == "connectedDevices") {
        List ids;
        for (const auto& entry : links_) ids.emplace_back(entry.first);
        return result->Success(Value(ids));
      }
      if (method != "connect" && method != "disconnect" && method != "maximumWriteLength" &&
          method != "discoverServices" && method != "read" && method != "write" &&
          method != "readDescriptor" && method != "writeDescriptor" && method != "setNotifications") {
        return result->Error("unsupported", "This operation is not exposed by the Windows backend.");
      }
      const auto id = Address(ParseAddress(Arg<std::string>(args, "deviceId")));
      if (method == "connect") return Connect(id, args, result);
      if (method == "disconnect") {
        if (connecting_.count(id)) cancelled_.insert(id);
        Drop(id, "disconnected");
        return result->Success();
      }
      auto link = links_.find(id);
      if (method == "maximumWriteLength" && link != links_.end()) {
        const auto pdu = link->second.session ? link->second.session.MaxPduSize() : 23;
        return result->Success(Value(static_cast<int32_t>(pdu > 3 ? pdu - 3 : 20)));
      }
      if (link == links_.end()) return result->Error("disconnected", "Connect the peripheral first.");
      if (link->second.busy) return result->Error("busy", "A GATT operation is in progress.");
      if (method == "discoverServices") return Discover(id, link->second, result);
      Operate(id, link->second, method, args, result);
    } catch (const hresult_invalid_argument& error) {
      result->Error("invalid_argument", to_string(error.message()));
    } catch (const hresult_error& error) {
      result->Error("bluetooth_error", to_string(error.message()));
    } catch (const std::exception& error) {
      result->Error("bluetooth_error", error.what());
    }
  }

  template <typename Work, typename Failure>
  void Worker(Work task, Failure failure) {
    std::thread([weak = weak_from_this(), task = std::move(task), failure = std::move(failure)]() mutable {
      try {
        init_apartment(apartment_type::multi_threaded);
        const auto leave = std::shared_ptr<void>(nullptr, [](void*) { uninit_apartment(); });
        if (auto self = weak.lock()) task(*self);
      } catch (const hresult_error& error) {
        if (auto self = weak.lock()) self->dispatcher_.Post([failure, message = to_string(error.message())] { failure(message); });
      } catch (const std::exception& error) {
        if (auto self = weak.lock()) self->dispatcher_.Post([failure, message = std::string(error.what())] { failure(message); });
      }
    }).detach();
  }

  void Status(const std::string& method, const Result& result) {
    Worker([method, result](WindowsHost& host) {
      const auto adapter = BluetoothAdapter::GetDefaultAsync().get();
      const bool supported = adapter && adapter.IsLowEnergySupported();
      const auto radio = supported ? adapter.GetRadioAsync().get() : Radio{nullptr};
      const auto state = !supported ? "unsupported" : !radio ? "unknown" :
          radio.State() == RadioState::On ? "on" : "off";
      host.dispatcher_.Post([result, method, supported, state] {
        result->Success(method == "status" ? Value(state) : Value(supported));
      });
    }, [result](const std::string& error) { result->Error("bluetooth_error", error); });
  }

  void StartScan(const Map& args, const Result& result) {
    if (watcher_) return result->Error("busy", "A scan is already active.");
    seen_.clear();
    filters_.clear();
    const auto generation = ++scan_generation_;
    const auto uuids = Arg<List>(args, "serviceUuids");
    for (const auto& uuid : uuids) filters_.insert(NormalizeUuid(std::get<std::string>(uuid)));
    duplicates_ = Arg<bool>(args, "allowDuplicates");
    BluetoothLEAdvertisementWatcher watcher;
    watcher.ScanningMode(BluetoothLEScanningMode::Active);
    received_ = watcher.Received([weak = weak_from_this(), generation](auto const&, auto const& info) {
      if (auto self = weak.lock()) {
        self->dispatcher_.Post([weak, generation, info] {
          if (auto host = weak.lock(); host && host->watcher_ && host->scan_generation_ == generation) host->Advertisement(info);
        });
      }
    });
    stopped_ = watcher.Stopped([weak = weak_from_this(), generation](auto const&, auto const& info) {
      if (auto self = weak.lock()) {
        self->dispatcher_.Post([weak, generation, code = info.Error()] {
          auto host = weak.lock();
          if (!host || host->scan_generation_ != generation || !host->watcher_) return;
          host->StopScan(code == BluetoothError::Success ? "stopped" : "failed");
          if (code != BluetoothError::Success) {
            Map error;
            Put(error, "message", Value("Windows advertisement watcher stopped"));
            host->Emit("scanError", error);
          }
        });
      }
    });
    watcher_ = watcher;
    try {
      watcher_.Start();
    } catch (...) {
      StopScan("failed");
      throw;
    }
    ScanState(true, "");
    result->Success();
    const auto delay = Arg<int32_t>(args, "timeoutMs");
    if (delay > 0) {
      std::thread([weak = weak_from_this(), generation, delay] {
        std::this_thread::sleep_for(std::chrono::milliseconds(delay));
        if (auto self = weak.lock()) self->dispatcher_.Post([weak, generation] {
          if (auto host = weak.lock(); host && host->scan_generation_ == generation) host->StopScan("timeout");
        });
      }).detach();
    }
  }

  void StopScan(const std::string& reason) {
    if (!watcher_) return;
    ++scan_generation_;
    auto watcher = watcher_;
    watcher_ = nullptr;
    try {
      watcher.Received(received_);
      watcher.Stopped(stopped_);
      watcher.Stop();
    } catch (...) {}
    ScanState(false, reason);
  }

  void Advertisement(const BluetoothLEAdvertisementReceivedEventArgs& info) {
    const auto data = info.Advertisement();
    List services;
    bool matches = filters_.empty();
    for (const auto& item : data.ServiceUuids()) {
      const auto uuid = Uuid(item);
      if (filters_.count(uuid)) matches = true;
      services.emplace_back(uuid);
    }
    const auto id = Address(info.BluetoothAddress());
    if (!matches || (!duplicates_ && !seen_.insert(id).second)) return;
    Map value, manufacturer;
    Put(value, "deviceId", Value(id));
    if (!data.LocalName().empty()) Put(value, "name", Value(to_string(data.LocalName())));
    Put(value, "rssi", Value(static_cast<int32_t>(info.RawSignalStrengthInDBm())));
    Put(value, "serviceUuids", Value(services));
    Put(value, "serviceData", Value(Map{}));
    for (const auto& item : data.ManufacturerData()) {
      manufacturer.emplace(Value(static_cast<int32_t>(item.CompanyId())), Value(ReadBytes(item.Data())));
    }
    Put(value, "manufacturerEntries", Value(manufacturer));
    Emit("advertisement", value);
  }

  void Connect(const std::string& id, const Map& args, const Result& result) {
    if (links_.count(id)) return result->Success();
    if (!connecting_.insert(id).second) return result->Error("busy", "Connection is in progress.");
    Connection(id, "connecting");
    const auto completed = std::make_shared<std::atomic_bool>(false);
    const auto timeout = Arg<int32_t>(args, "timeoutMs", 20000);
    std::thread([weak = weak_from_this(), id, timeout, completed, result] {
      std::this_thread::sleep_for(std::chrono::milliseconds(timeout));
      if (completed->load()) return;
      if (const auto host = weak.lock()) host->dispatcher_.Post([weak, id, completed, result] {
        const auto self = weak.lock();
        if (!self || completed->exchange(true)) return;
        self->cancelled_.insert(id);
        self->Connection(id, "disconnected");
        result->Error("timeout", "Windows is still cancelling the pending GATT connection.");
      });
    }).detach();
    Worker([id, result, completed, weak = weak_from_this()](WindowsHost& host) {
      auto device = BluetoothLEDevice::FromBluetoothAddressAsync(ParseAddress(id)).get();
      if (!device) throw hresult_error(E_FAIL, L"Scan for the peripheral before connecting.");
      auto session = GattSession::FromDeviceIdAsync(device.BluetoothDeviceId()).get();
      if (session.CanMaintainConnection()) session.MaintainConnection(true);
      const auto discovery = device.GetGattServicesAsync(BluetoothCacheMode::Uncached).get();
      RequireSuccess(discovery.Status());
      for (const auto& service : discovery.Services()) service.Close();
      host.dispatcher_.Post([weak, id, device, session, completed, result] {
        const auto self = weak.lock();
        if (!self) return;
        self->connecting_.erase(id);
        const bool cancelled = self->cancelled_.erase(id) != 0;
        const bool did_timeout = completed->exchange(true);
        if (cancelled || did_timeout || device.ConnectionStatus() != BluetoothConnectionStatus::Connected) {
          session.MaintainConnection(false);
          session.Close();
          device.Close();
          if (!did_timeout) {
            self->Connection(id, "disconnected");
            result->Error("disconnected", "Connection did not complete.");
          }
          return;
        }
        Link link;
        link.generation = ++self->next_generation_;
        link.device = device;
        link.session = session;
        link.connection_token = device.ConnectionStatusChanged([weak, id](auto const& sender, auto const&) {
          if (sender.ConnectionStatus() != BluetoothConnectionStatus::Disconnected) return;
          if (const auto host = weak.lock()) host->dispatcher_.Post([weak, id, sender] {
            if (const auto self = weak.lock()) {
              const auto current = self->links_.find(id);
              if (current != self->links_.end() && current->second.device == sender) self->Drop(id, "disconnected");
            }
          });
        });
        link.services_token = device.GattServicesChanged([weak, id](auto const& sender, auto const&) {
          if (const auto host = weak.lock()) host->dispatcher_.Post([weak, id, sender] {
            const auto self = weak.lock();
            if (!self) return;
            const auto current = self->links_.find(id);
            if (current == self->links_.end() || current->second.device != sender) return;
            current->second.ClearGatt();
            Map change;
            Put(change, "deviceId", Value(id));
            self->Emit("servicesChanged", change);
          });
        });
        self->links_.emplace(id, std::move(link));
        self->Connection(id, "connected");
        result->Success();
      });
    }, [weak = weak_from_this(), id, completed, result](const std::string& error) {
      if (const auto self = weak.lock()) {
        self->connecting_.erase(id);
        self->cancelled_.erase(id);
        if (!completed->exchange(true)) {
          self->Connection(id, "disconnected");
          result->Error("connect_failed", error);
        }
      }
    });
  }

  void Discover(const std::string& id, Link& link, const Result& result) {
    link.ClearGatt();
    link.busy = true;
    const auto generation = link.generation;
    const auto snapshot = ++next_generation_;
    Worker([id, device = link.device, generation, snapshot, result, weak = weak_from_this()](WindowsHost& host) {
      const auto found = device.GetGattServicesAsync(BluetoothCacheMode::Uncached).get();
      RequireSuccess(found.Status());
      List response;
      std::vector<GattDeviceService> services;
      std::vector<Attribute> attributes;
      for (const auto& service : found.Services()) {
        services.push_back(service);
        List members;
        const auto discovered = service.GetCharacteristicsAsync().get();
        RequireSuccess(discovered.Status());
        for (const auto& characteristic : discovered.Characteristics()) {
          Attribute item;
          item.native = characteristic;
          item.service = Uuid(service.Uuid());
          item.handle = std::to_string(snapshot) + ":" + std::to_string(characteristic.AttributeHandle());
          const auto descriptors = characteristic.GetDescriptorsAsync().get();
          if (descriptors.Status() == GattCommunicationStatus::Success) {
            for (const auto& descriptor : descriptors.Descriptors()) item.descriptors.push_back(descriptor);
          }
          members.emplace_back(item.Metadata(id));
          attributes.push_back(std::move(item));
        }
        Map entry;
        Put(entry, "uuid", Value(Uuid(service.Uuid())));
        Put(entry, "characteristics", Value(members));
        response.emplace_back(entry);
      }
      host.dispatcher_.Post([weak, id, device, generation, services, attributes, response, result]() mutable {
        const auto self = weak.lock();
        if (!self) return;
        auto* current = self->Current(id, device);
        if (current) current->busy = false;
        if (!current || current->generation != generation) {
          for (const auto& service : services) service.Close();
          return result->Error("stale_attribute", "GATT services changed while discovery was running.");
        }
        current->services = std::move(services);
        current->attributes = std::move(attributes);
        result->Success(Value(response));
      });
    }, OperationError(id, link.device, result));
  }

  void Operate(const std::string& id, Link& link, const std::string& method, const Map& args, const Result& result) {
    const auto service = NormalizeUuid(Arg<std::string>(args, "serviceUuid"));
    const auto uuid = NormalizeUuid(Arg<std::string>(args, "characteristicUuid"));
    const auto handle = Arg<std::string>(args, "handle");
    Attribute* found = nullptr;
    for (auto& item : link.attributes) {
      if (item.service == service && Uuid(item.native.Uuid()) == uuid && (handle.empty() || handle == item.handle)) {
        if (found) return result->Error("characteristic_unavailable", "Characteristic UUIDs are ambiguous.");
        found = &item;
      }
    }
    if (!found) return result->Error("characteristic_unavailable", "Discover services and select a current characteristic.");
    GattDescriptor descriptor{nullptr};
    if (method == "readDescriptor" || method == "writeDescriptor") {
      const auto descriptor_uuid = NormalizeUuid(Arg<std::string>(args, "descriptorUuid"));
      if (method == "writeDescriptor" && descriptor_uuid == NormalizeUuid("2902")) {
        return result->Error("invalid_argument", "Use setNotifications for the client configuration descriptor.");
      }
      for (const auto& item : found->descriptors) {
        if (Uuid(item.Uuid()) != descriptor_uuid) continue;
        if (descriptor) return result->Error("descriptor_unavailable", "Descriptor UUIDs are ambiguous.");
        descriptor = item;
      }
      if (!descriptor) return result->Error("descriptor_unavailable", "Descriptor is not available.");
    }
    const auto item = *found;
    const auto device = link.device;
    const auto generation = link.generation;
    const auto enabled = Arg<bool>(args, "enabled");
    const auto with_response = Arg<bool>(args, "withResponse");
    const auto data = Arg<Bytes>(args, "value");
    link.busy = true;
    Worker([weak = weak_from_this(), id, item, device, generation, method, descriptor, data, enabled, with_response, result](WindowsHost& host) {
      Value value;
      event_token token{};
      if (method == "read" || method == "readDescriptor") {
        const auto reply = descriptor ? descriptor.ReadValueAsync(BluetoothCacheMode::Uncached).get()
                                      : item.native.ReadValueAsync(BluetoothCacheMode::Uncached).get();
        RequireSuccess(reply.Status());
        value = Value(ReadBytes(reply.Value()));
      } else if (method == "write" || method == "writeDescriptor") {
        const auto status = descriptor ? descriptor.WriteValueAsync(WriteBytes(data)).get() :
            item.native.WriteValueAsync(WriteBytes(data), with_response ? GattWriteOption::WriteWithResponse :
                                       GattWriteOption::WriteWithoutResponse).get();
        RequireSuccess(status);
      } else if (enabled != item.notifying) {
        const auto notify = GattCharacteristicProperties::Notify;
        auto mode = GattClientCharacteristicConfigurationDescriptorValue::None;
        if (enabled) {
          mode = (item.native.CharacteristicProperties() & notify) == notify
              ? GattClientCharacteristicConfigurationDescriptorValue::Notify
              : GattClientCharacteristicConfigurationDescriptorValue::Indicate;
          token = item.native.ValueChanged([weak, id, handle = item.handle](auto const&, auto const& event) {
            if (const auto self = weak.lock()) {
              const auto bytes = ReadBytes(event.CharacteristicValue());
              self->dispatcher_.Post([weak, id, handle, bytes] {
                const auto self = weak.lock();
                if (!self) return;
                const auto current = self->links_.find(id);
                if (current == self->links_.end()) return;
                for (const auto& attribute : current->second.attributes) {
                  if (attribute.handle != handle) continue;
                  auto metadata = attribute.Metadata(id);
                  Put(metadata, "value", Value(bytes));
                  self->Emit("notification", metadata);
                  break;
                }
              });
            }
          });
        }
        const auto status = item.native.WriteClientCharacteristicConfigurationDescriptorAsync(mode).get();
        if (status != GattCommunicationStatus::Success && enabled) item.native.ValueChanged(token);
        RequireSuccess(status);
        if (!enabled) item.native.ValueChanged(item.token);
      }
      host.dispatcher_.Post([weak, id, item, device, generation, method, enabled, value, token, result] {
        const auto self = weak.lock();
        if (!self) return;
        auto* current = self->Current(id, device);
        if (current) current->busy = false;
        if (!current || current->generation != generation) {
          if (token.value) item.native.ValueChanged(token);
          return result->Error("stale_attribute", "GATT services changed during this operation.");
        }
        if (method == "setNotifications" && enabled != item.notifying) {
          for (auto& attribute : current->attributes) {
            if (attribute.handle == item.handle) {
              attribute.notifying = enabled;
              attribute.token = token;
            }
          }
        }
        result->Success(value);
      });
    }, OperationError(id, device, result));
  }

  Link* Current(const std::string& id, BluetoothLEDevice device) {
    const auto current = links_.find(id);
    return current != links_.end() && current->second.device == device ? &current->second : nullptr;
  }

  auto OperationError(std::string id, BluetoothLEDevice device, Result result) -> std::function<void(const std::string&)> {
    return [weak = weak_from_this(), id, device, result](const std::string& error) {
      if (const auto self = weak.lock()) if (auto* link = self->Current(id, device)) link->busy = false;
      result->Error("gatt_failed", error);
    };
  }

  void Drop(const std::string& id, const char* state) {
    const auto link = links_.find(id);
    if (link == links_.end()) return;
    try { link->second.Close(); } catch (...) {}
    links_.erase(link);
    Connection(id, state);
  }

  void Connection(const std::string& id, const char* state) {
    Map data;
    Put(data, "deviceId", Value(id));
    Put(data, "state", Value(state));
    Emit("connection", data);
  }

  void ScanState(bool scanning, const std::string& reason) {
    Map data;
    Put(data, "isScanning", Value(scanning));
    if (!reason.empty()) Put(data, "reason", Value(reason));
    Emit("scanState", data);
  }

  void Emit(const char* name, const Map& data) {
    channel_.InvokeMethod(name, std::make_unique<Value>(data));
  }

  Dispatcher dispatcher_;
  flutter::MethodChannel<Value> channel_;
  std::unique_ptr<WinrtPeripheral> peripheral_;
  BluetoothLEAdvertisementWatcher watcher_{nullptr};
  event_token received_{}, stopped_{};
  std::set<std::string> seen_, filters_, connecting_, cancelled_;
  std::unordered_map<std::string, Link> links_;
  uint64_t scan_generation_ = 0;
  uint64_t next_generation_ = 0;
  bool duplicates_ = false;
};

class Registration final : public flutter::Plugin {
 public:
  explicit Registration(flutter::BinaryMessenger* messenger)
      : host_(std::make_shared<WindowsHost>(messenger)) { host_->Install(); }
  ~Registration() override { host_->Stop(); }
 private:
  std::shared_ptr<WindowsHost> host_;
};
}  // namespace

void SmkBlePackagePluginCApiRegisterWithRegistrar(FlutterDesktopPluginRegistrarRef registrar) {
  auto* windows = flutter::PluginRegistrarManager::GetInstance()
      ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar);
  windows->AddPlugin(std::make_unique<Registration>(windows->messenger()));
}
