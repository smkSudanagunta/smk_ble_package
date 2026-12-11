#include "ble_l2cap.h"

#include <bluetooth/bluetooth.h>
#include <bluetooth/l2cap.h>
#include <glib-unix.h>
#include <sys/socket.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <map>
#include <utility>
#include <vector>

namespace {
class Socket {
 public:
  explicit Socket(int fd = -1) : fd_(fd) {}
  ~Socket() { if (fd_ >= 0) close(fd_); }
  Socket(const Socket&) = delete;
  Socket& operator=(const Socket&) = delete;
  int get() const { return fd_; }
  int release() { return std::exchange(fd_, -1); }
 private:
  int fd_;
};

void Remove(guint& source) { if (source) g_source_remove(std::exchange(source, 0)); }

void Text(FlValue* map, const char* key, const std::string& text) {
  fl_value_set_string_take(map, key, fl_value_new_string(text.c_str()));
}

FlValue* Field(FlValue* map, const char* key) {
  return map && fl_value_get_type(map) == FL_VALUE_TYPE_MAP ? fl_value_lookup_string(map, key) : nullptr;
}

std::string Arg(FlValue* args, const char* key) {
  auto* value = Field(args, key);
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_STRING ? fl_value_get_string(value) : "";
}

bool Encrypted(FlValue* args) {
  auto* value = Field(args, "encrypted");
  return !value || fl_value_get_type(value) != FL_VALUE_TYPE_BOOL || fl_value_get_bool(value);
}

void Success(FlMethodCall* call, FlValue* data = nullptr) {
  g_autoptr(FlValue) value = data;
  fl_method_call_respond_success(call, value, nullptr);
}

void Error(FlMethodCall* call, const char* code, const char* message) {
  fl_method_call_respond_error(call, code, message, nullptr, nullptr);
}

void SocketError(FlMethodCall* call, const char* code, int error) {
  if (error == EAFNOSUPPORT || error == EPROTONOSUPPORT || error == EOPNOTSUPP) code = "unsupported";
  if (error == EACCES || error == EPERM) code = "unauthorized";
  Error(call, code, g_strerror(error));
}

bool Address(const std::string& input, bdaddr_t& output) {
  if (input.size() != 17) return false;
  for (size_t i = 0; i < 6; ++i) {
    const auto offset = i * 3;
    if (!g_ascii_isxdigit(input[offset]) || !g_ascii_isxdigit(input[offset + 1]) ||
        (i < 5 && input[offset + 2] != ':')) return false;
    output.b[5 - i] = static_cast<uint8_t>(g_ascii_xdigit_value(input[offset]) * 16 +
                                            g_ascii_xdigit_value(input[offset + 1]));
  }
  return true;
}

std::string AddressString(const bdaddr_t& address) {
  char result[18]{};
  std::snprintf(result, sizeof(result), "%02X:%02X:%02X:%02X:%02X:%02X",
      address.b[5], address.b[4], address.b[3], address.b[2], address.b[1], address.b[0]);
  return result;
}

int CreateSocket(bool encrypted) {
  Socket sock(socket(AF_BLUETOOTH, SOCK_SEQPACKET | SOCK_NONBLOCK | SOCK_CLOEXEC, BTPROTO_L2CAP));
  if (sock.get() < 0) return -1;
  struct bt_security security{};
  security.level = encrypted ? BT_SECURITY_MEDIUM : BT_SECURITY_LOW;
  if (setsockopt(sock.get(), SOL_BLUETOOTH, BT_SECURITY, &security, sizeof(security)) != 0) {
    const int saved = errno;
    close(sock.release());
    errno = saved;
    return -1;
  }
  return sock.release();
}

constexpr auto kInput = static_cast<GIOCondition>(G_IO_IN | G_IO_ERR | G_IO_HUP | G_IO_NVAL);
constexpr auto kOutput = static_cast<GIOCondition>(G_IO_OUT | G_IO_ERR | G_IO_HUP | G_IO_NVAL);
}  // namespace

class BluezL2cap::State {
 public:
  explicit State(Emitter emit) : emit_(std::move(emit)) {}
  ~State() { Reset("detached"); }

  void Handle(FlMethodCall* call, const std::string& local_address, bool peer_random) {
    const std::string method = fl_method_call_get_name(call);
    auto* args = fl_method_call_get_args(call);
    if (method == "stopL2capListener") {
      StopListener("stopped");
      return Success(call);
    }
    if (method == "listenL2cap") return Listen(call, local_address, Encrypted(args));
    if (method == "openL2cap") return Open(call, args, local_address, peer_random);
    const auto id = Arg(args, "channelId");
    auto link = channels_.find(id);
    if (method == "closeL2cap") {
      if (link != channels_.end()) Close(id, "closed");
      return Success(call);
    }
    if (link == channels_.end()) return Error(call, "channel_closed", "L2CAP channel is closed.");
    Write(call, *link->second, args);
  }

  void Reset(const char* reason) {
    StopListener(reason);
    while (!opening_.empty()) FinishOpen(opening_.begin()->first, ECANCELED);
    while (!channels_.empty()) Close(channels_.begin()->first, reason);
  }

 private:
  struct Opening {
    State* state;
    std::string id, peer;
    int fd, psm;
    FlMethodCall* call;
    guint watch = 0, timer = 0;
    ~Opening() {
      Remove(watch);
      Remove(timer);
      if (fd >= 0) close(fd);
      g_object_unref(call);
    }
  };

  struct Send {
    explicit Send(FlMethodCall* request) : call(FL_METHOD_CALL(g_object_ref(request))) {}
    ~Send() {
      Remove(watch);
      Remove(timer);
      g_object_unref(call);
    }
    FlMethodCall* call;
    std::vector<uint8_t> data;
    size_t offset = 0;
    guint watch = 0, timer = 0;
  };

  struct Link {
    State* state;
    std::string id, peer;
    int fd, psm;
    unsigned mtu;
    guint watch = 0;
    std::unique_ptr<Send> send;
    ~Link() {
      Remove(watch);
      close(fd);
    }
  };

  void Listen(FlMethodCall* call, const std::string& local_address, bool encrypted) {
    if (listener_ >= 0) return Error(call, "busy", "An L2CAP listener is active.");
    struct sockaddr_l2 address{};
    address.l2_family = AF_BLUETOOTH;
    address.l2_bdaddr_type = BDADDR_LE_PUBLIC;
    if (!Address(local_address, address.l2_bdaddr)) {
      return Error(call, "bluetooth_unavailable", "No powered BlueZ adapter is available.");
    }
    Socket sock(CreateSocket(encrypted));
    if (sock.get() < 0) return SocketError(call, "l2cap_listen_failed", errno);
    // LE dynamic PSMs occupy 0x80 through 0xff. Bind any free one on this adapter.
    int psm = 0;
    for (int candidate = 0x80; candidate <= 0xff; ++candidate) {
      address.l2_psm = htobs(static_cast<uint16_t>(candidate));
      if (bind(sock.get(), reinterpret_cast<const sockaddr*>(&address), sizeof(address)) == 0) {
        psm = candidate;
        break;
      }
      if (errno != EADDRINUSE) return SocketError(call, "l2cap_listen_failed", errno);
    }
    if (!psm || listen(sock.get(), 8) != 0) return SocketError(call, "l2cap_listen_failed", errno);
    listener_ = sock.release();
    psm_ = psm;
    listener_watch_ = g_unix_fd_add(listener_, kInput, Accept, this);
    Success(call, fl_value_new_int(psm));
    ListenerEvent("l2capListening", psm);
  }

  static gboolean Accept(gint fd, GIOCondition condition, gpointer data) {
    auto* state = static_cast<State*>(data);
    if (condition & (G_IO_HUP | G_IO_ERR | G_IO_NVAL)) {
      state->StopListener("acceptFailed");
      return G_SOURCE_REMOVE;
    }
    for (int budget = 0; budget < 8; ++budget) {
      struct sockaddr_l2 address{};
      socklen_t size = sizeof(address);
      Socket peer(accept4(fd, reinterpret_cast<sockaddr*>(&address), &size, SOCK_NONBLOCK | SOCK_CLOEXEC));
      if (peer.get() < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return G_SOURCE_CONTINUE;
        state->StopListener(g_strerror(errno));
        return G_SOURCE_REMOVE;
      }
      if (state->channels_.size() + state->opening_.size() < 8) {
        state->Attach(peer.release(), AddressString(address.l2_bdaddr), state->psm_);
      }
    }
    return G_SOURCE_CONTINUE;
  }

  void StopListener(const char* reason) {
    if (listener_ < 0) return;
    Remove(listener_watch_);
    close(std::exchange(listener_, -1));
    ListenerEvent("l2capListenerStopped", std::exchange(psm_, 0), reason);
  }

  void Open(FlMethodCall* call, FlValue* args, const std::string& local_address, bool random) {
    if (channels_.size() + opening_.size() >= 8) return Error(call, "busy", "Too many L2CAP channels.");
    auto* psm_value = Field(args, "psm");
    const auto psm = psm_value && fl_value_get_type(psm_value) == FL_VALUE_TYPE_INT ? fl_value_get_int(psm_value) : 0;
    const auto peer = Arg(args, "deviceId");
    struct sockaddr_l2 local{}, remote{};
    local.l2_family = remote.l2_family = AF_BLUETOOTH;
    local.l2_bdaddr_type = BDADDR_LE_PUBLIC;
    remote.l2_bdaddr_type = random ? BDADDR_LE_RANDOM : BDADDR_LE_PUBLIC;
    if (!Address(local_address, local.l2_bdaddr)) return Error(call, "bluetooth_unavailable", "No powered BlueZ adapter is available.");
    if (psm < 1 || psm > 255 || !Address(peer, remote.l2_bdaddr)) return Error(call, "invalid_argument", "Expected a peer address and valid LE PSM.");
    remote.l2_psm = htobs(static_cast<uint16_t>(psm));
    Socket sock(CreateSocket(Encrypted(args)));
    if (sock.get() < 0) return SocketError(call, "l2cap_open_failed", errno);
    if (bind(sock.get(), reinterpret_cast<const sockaddr*>(&local), sizeof(local)) != 0) {
      return SocketError(call, "l2cap_open_failed", errno);
    }
    if (connect(sock.get(), reinterpret_cast<const sockaddr*>(&remote), sizeof(remote)) == 0) {
      return Success(call, fl_value_new_string(Attach(sock.release(), peer, static_cast<int>(psm)).c_str()));
    }
    if (errno != EINPROGRESS && errno != EAGAIN) return SocketError(call, "l2cap_open_failed", errno);
    g_autofree gchar* id = g_uuid_string_random();
    auto request = std::unique_ptr<Opening>(new Opening{
      this, id, peer, sock.release(), static_cast<int>(psm), FL_METHOD_CALL(g_object_ref(call)),
    });
    const auto key = request->id;
    request->watch = g_unix_fd_add(request->fd, kOutput, Connected, request.get());
    request->timer = g_timeout_add_seconds(20, OpenTimeout, request.get());
    opening_.emplace(key, std::move(request));
  }

  static gboolean Connected(gint fd, GIOCondition, gpointer data) {
    auto* request = static_cast<Opening*>(data);
    request->watch = 0;
    int error = 0;
    socklen_t length = sizeof(error);
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) != 0) error = errno;
    request->state->FinishOpen(request->id, error);
    return G_SOURCE_REMOVE;
  }

  static gboolean OpenTimeout(gpointer data) {
    auto* request = static_cast<Opening*>(data);
    request->timer = 0;
    request->state->FinishOpen(request->id, ETIMEDOUT);
    return G_SOURCE_REMOVE;
  }

  void FinishOpen(const std::string& id, int error) {
    auto node = opening_.extract(id);
    if (node.empty()) return;
    auto& request = *node.mapped();
    if (error == ETIMEDOUT) return Error(request.call, "timeout", "L2CAP connection timed out.");
    if (error == ECANCELED) return Error(request.call, "cancelled", "L2CAP connection cancelled.");
    if (error) return SocketError(request.call, "l2cap_open_failed", error);
    const auto channel = Attach(std::exchange(request.fd, -1), request.peer, request.psm);
    Success(request.call, fl_value_new_string(channel.c_str()));
  }

  std::string Attach(int fd, const std::string& peer, int psm) {
    g_autofree gchar* id = g_uuid_string_random();
    uint16_t mtu = 0;
    socklen_t size = sizeof(mtu);
    if (getsockopt(fd, SOL_BLUETOOTH, BT_SNDMTU, &mtu, &size) != 0 || mtu == 0) mtu = 23;
    auto link = std::make_unique<Link>();
    link->state = this;
    link->id = id;
    link->peer = peer;
    link->fd = fd;
    link->psm = psm;
    link->mtu = mtu;
    link->watch = g_unix_fd_add(fd, kInput, Receive, link.get());
    ChannelEvent(*link, "opened");
    channels_.emplace(id, std::move(link));
    return id;
  }

  static gboolean Receive(gint fd, GIOCondition condition, gpointer data) {
    auto& link = *static_cast<Link*>(data);
    std::array<uint8_t, 65535> buffer{};
    for (int budget = 0; budget < 16; ++budget) {
      const auto size = recv(fd, buffer.data(), buffer.size(), MSG_TRUNC);
      if (size > 0 && static_cast<size_t>(size) <= buffer.size()) {
        link.state->ChannelEvent(link, "data", nullptr, buffer.data(), static_cast<size_t>(size));
        continue;
      }
      if (size < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) &&
          !(condition & (G_IO_HUP | G_IO_ERR | G_IO_NVAL))) return G_SOURCE_CONTINUE;
      const auto* reason = size == 0 ? "peerClosed" : size > 0 ? "packetTooLarge" : g_strerror(errno);
      link.watch = 0;
      link.state->Close(link.id, reason);
      return G_SOURCE_REMOVE;
    }
    return G_SOURCE_CONTINUE;
  }

  void Write(FlMethodCall* call, Link& link, FlValue* args) {
    if (link.send) return Error(call, "busy", "A write is already active for this channel.");
    auto* value = Field(args, "data");
    if (!value || fl_value_get_type(value) != FL_VALUE_TYPE_UINT8_LIST ||
        !fl_value_get_length(value) || fl_value_get_length(value) > 65536) {
      return Error(call, "invalid_argument", "Send between 1 and 65536 bytes.");
    }
    const auto* bytes = fl_value_get_uint8_list(value);
    link.send = std::make_unique<Send>(call);
    link.send->data.assign(bytes, bytes + fl_value_get_length(value));
    link.send->timer = g_timeout_add_seconds(15, WriteTimeout, &link);
    Flush(link);
  }

  void Flush(Link& link) {
    auto& pending = *link.send;
    while (pending.offset < pending.data.size()) {
      const auto count = std::min<size_t>(link.mtu, pending.data.size() - pending.offset);
      const auto sent = send(link.fd, pending.data.data() + pending.offset, count, MSG_NOSIGNAL);
      if (sent == static_cast<ssize_t>(count)) {
        pending.offset += count;
        continue;
      }
      if (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
        pending.watch = g_unix_fd_add(link.fd, kOutput, Writable, &link);
        return;
      }
      return Close(link.id, sent < 0 ? g_strerror(errno) : "partialPacket");
    }
    Success(pending.call);
    link.send.reset();
  }

  static gboolean Writable(gint, GIOCondition condition, gpointer data) {
    auto& link = *static_cast<Link*>(data);
    link.send->watch = 0;
    if (condition & (G_IO_HUP | G_IO_ERR | G_IO_NVAL)) link.state->Close(link.id, "peerClosed");
    else link.state->Flush(link);
    return G_SOURCE_REMOVE;
  }

  static gboolean WriteTimeout(gpointer data) {
    auto& link = *static_cast<Link*>(data);
    link.send->timer = 0;
    link.state->Close(link.id, "writeTimeout");
    return G_SOURCE_REMOVE;
  }

  void Close(const std::string& id, const char* reason) {
    auto node = channels_.extract(id);
    if (node.empty()) return;
    auto& link = *node.mapped();
    if (link.send) Error(link.send->call, "channel_closed", reason);
    ChannelEvent(link, "closed", reason);
  }

  void ListenerEvent(const char* type, int psm, const char* reason = nullptr) {
    auto* event = fl_value_new_map();
    Text(event, "type", type);
    fl_value_set_string_take(event, "psm", fl_value_new_int(psm));
    if (reason) Text(event, "reason", reason);
    emit_("peripheralEvent", event);
  }

  void ChannelEvent(const Link& link, const char* type, const char* reason = nullptr,
                    const uint8_t* bytes = nullptr, size_t size = 0) {
    auto* event = fl_value_new_map();
    Text(event, "type", type);
    Text(event, "channelId", link.id);
    Text(event, "peerId", link.peer);
    fl_value_set_string_take(event, "psm", fl_value_new_int(link.psm));
    if (reason) Text(event, "reason", reason);
    if (bytes) fl_value_set_string_take(event, "data", fl_value_new_uint8_list(bytes, size));
    emit_("l2capEvent", event);
  }

  Emitter emit_;
  int listener_ = -1, psm_ = 0;
  guint listener_watch_ = 0;
  std::map<std::string, std::unique_ptr<Link>> channels_;
  std::map<std::string, std::unique_ptr<Opening>> opening_;
};

BluezL2cap::BluezL2cap(Emitter emit) : state_(std::make_unique<State>(std::move(emit))) {}
BluezL2cap::~BluezL2cap() = default;
void BluezL2cap::Handle(FlMethodCall* call, const std::string& local_address, bool peer_random) {
  state_->Handle(call, local_address, peer_random);
}
void BluezL2cap::Reset(const char* reason) { state_->Reset(reason); }
