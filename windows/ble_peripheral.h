#ifndef SMK_BLE_WINDOWS_PERIPHERAL_H_
#define SMK_BLE_WINDOWS_PERIPHERAL_H_

#include <flutter/encodable_value.h>

#include <flutter/method_channel.h>

#include <functional>
#include <memory>
#include <string>

class WinrtPeripheral {
 public:
  using Value = flutter::EncodableValue;
  using Map = flutter::EncodableMap;
  using Result = std::shared_ptr<flutter::MethodResult<Value>>;
  using Post = std::function<bool(std::function<void()>)>;
  using Emit = std::function<void(const char*, const Map&)>;

  WinrtPeripheral(Post post, Emit emit);
  ~WinrtPeripheral();

  static bool Handles(const std::string& method);
  void Handle(const std::string& method, const Map& args, const Result& result);
  void Stop();

 private:
  class State;
  std::shared_ptr<State> state_;
};

#endif
