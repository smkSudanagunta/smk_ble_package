#ifndef SMK_BLE_LINUX_L2CAP_H_
#define SMK_BLE_LINUX_L2CAP_H_

#include <flutter_linux/flutter_linux.h>

#include <functional>
#include <memory>
#include <string>

class BluezL2cap {
 public:
  using Emitter = std::function<void(const char*, FlValue*)>;

  explicit BluezL2cap(Emitter emit);
  ~BluezL2cap();

  void Handle(FlMethodCall* call, const std::string& local_address, bool peer_random);
  void Reset(const char* reason);

 private:
  class State;
  std::unique_ptr<State> state_;
};

#endif
