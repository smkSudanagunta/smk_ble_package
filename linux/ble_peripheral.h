#ifndef SMK_BLE_LINUX_PERIPHERAL_H_
#define SMK_BLE_LINUX_PERIPHERAL_H_

#include <flutter_linux/flutter_linux.h>
#include <gio/gio.h>

#include <functional>
#include <memory>
#include <string>

class BluezPeripheral {
 public:
  using Emitter = std::function<void(const char*, FlValue*)>;

  explicit BluezPeripheral(Emitter emit);
  ~BluezPeripheral();

  void Handle(FlMethodCall* call, GDBusConnection* bus, const std::string& owner,
              const std::string& adapter, const std::string& adapter_name);
  void Reset(const char* reason);

 private:
  class State;
  std::shared_ptr<State> state_;
};

#endif
