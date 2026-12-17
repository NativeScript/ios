#include "InspectorServer.h"
#include <Foundation/Foundation.h>
#include <netinet/in.h>
#include <sys/socket.h>

#include <atomic>
#include <cstdlib>
#include <memory>
#include <mutex>

namespace v8_inspector {

namespace {

std::atomic<uint64_t> gLastConnectionId{0};

// A client this far behind that has also read nothing for this long is
// assumed gone (e.g. a half-open socket whose peer vanished without a FIN):
// every client receives broadcast events, so its unsent output would otherwise
// grow without bound. Size alone does not tell: V8 produces a heap snapshot
// much faster than a slow link takes it.
constexpr size_t kMaxPendingWriteBytes = 256 * 1024 * 1024;
uint64_t WriteStallNs() {
  static const uint64_t ns = InspectorTimeoutNs("NS_INSPECTOR_WRITE_STALL_MS", 30000);
  return ns;
}

// How often a write in progress reports back, so that one large message on a
// slow link still counts as progress.
constexpr size_t kWriteProgressBytes = 256 * 1024;

struct Connection {
  uint64_t id;
  dispatch_queue_t queue;
  dispatch_io_t channel;
  // Only changes on `queue`.
  std::atomic<bool> open{true};
  std::atomic<size_t> pendingWriteBytes{0};
  std::atomic<uint64_t> lastWriteProgressNs{0};
  // Makes a send that starts the pending output and its timestamp one step
  // for the stall check.
  std::mutex pendingStartMutex;
  std::atomic<bool> watchingForStall{false};
  std::function<void(uint64_t)> onDisconnected;
  std::function<void(uint64_t, const std::string&)> onMessage;
};

// The peer went away or we closed the channel ourselves (ECANCELED: an
// operation was still queued at close time); routine, not worth a log line.
bool IsDisconnectError(int error) {
  return error == ECANCELED || error == ECONNRESET || error == EPIPE;
}

void CloseConnection(const std::shared_ptr<Connection>& connection) {
  if (!connection->open.exchange(false)) {
    return;
  }
  dispatch_io_close(connection->channel, DISPATCH_IO_STOP);
  connection->onDisconnected(connection->id);
}

// The functions below take the connection by value: a block captures a C++
// reference as a reference, which would dangle once the caller returns.

// Calls onComplete with exactly `length` bytes, or closes the connection if
// the peer goes away (or errors) first.
void ReadExactly(std::shared_ptr<Connection> connection, size_t length,
                 void (^onComplete)(dispatch_data_t data)) {
  __block dispatch_data_t received = dispatch_data_empty;
  dispatch_io_read(connection->channel, 0, length, connection->queue,
                   ^(bool done, dispatch_data_t data, int error) {
                     if (data != nullptr && dispatch_data_get_size(data) > 0) {
                       received = dispatch_data_create_concat(received, data);
                     }
                     if (!done) {
                       return;
                     }
                     if (error != 0 || dispatch_data_get_size(received) < length) {
                       if (error != 0 && !IsDisconnectError(error)) {
                         NSLog(@"InspectorServer read error: %s", strerror(error));
                       }
                       CloseConnection(connection);
                       return;
                     }
                     onComplete(received);
                   });
}

// Closes the connection once it is too far behind and stalled; checks for as
// long as it is too far behind, since no other event need come.
void WatchForStall(std::shared_ptr<Connection> connection, uint64_t delayNs) {
  if (connection->watchingForStall.exchange(true)) {
    return;
  }
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayNs), connection->queue, ^{
    connection->watchingForStall = false;
    if (!connection->open.load() || connection->pendingWriteBytes <= kMaxPendingWriteBytes) {
      return;
    }
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t progress;
    {
      std::lock_guard<std::mutex> lock(connection->pendingStartMutex);
      progress = connection->lastWriteProgressNs;
    }
    uint64_t stalled = now > progress ? now - progress : 0;
    if (stalled >= WriteStallNs()) {
      NSLog(@"InspectorServer: closing a client that stopped reading");
      CloseConnection(connection);
      return;
    }
    WatchForStall(connection, WriteStallNs() - stalled);
  });
}

// Messages are a big-endian uint32 byte length followed by UTF-16LE text.
void ReadNextMessage(std::shared_ptr<Connection> connection) {
  ReadExactly(connection, sizeof(uint32_t), ^(dispatch_data_t header) {
    uint32_t length = 0;
    [(NSData*)header getBytes:&length length:sizeof(length)];
    length = ntohl(length);
    if (length == 0) {
      CloseConnection(connection);
      return;
    }

    ReadExactly(connection, length, ^(dispatch_data_t body) {
      NSString* payload = [[NSString alloc] initWithData:(NSData*)body
                                                encoding:NSUTF16LittleEndianStringEncoding];
      // A write error may have closed the connection after this read
      // completed; onMessage must never follow onDisconnected.
      if (!connection->open.load()) {
        return;
      }
      const char* utf8 = [payload UTF8String];
      if (utf8 != nullptr) {
        connection->onMessage(connection->id, utf8);
      }
      ReadNextMessage(connection);
    });
  });
}

void Send(std::shared_ptr<Connection> connection, const std::string& message) {
  if (!connection->open.load()) {
    return;
  }

  NSString* str = [NSString stringWithUTF8String:message.c_str()];
  NSUInteger length = [str lengthOfBytesUsingEncoding:NSUTF16LittleEndianStringEncoding];

  uint8_t* buffer = (uint8_t*)malloc(length + sizeof(uint32_t));

  *(uint32_t*)buffer = htonl(length);

  [str getBytes:&buffer[sizeof(uint32_t)]
           maxLength:length
          usedLength:NULL
            encoding:NSUTF16LittleEndianStringEncoding
             options:0
               range:NSMakeRange(0, str.length)
      remainingRange:NULL];

  size_t size = length + sizeof(uint32_t);
  dispatch_data_t data = dispatch_data_create(buffer, size, connection->queue, ^{
    free(buffer);
  });

  size_t pending;
  {
    std::lock_guard<std::mutex> lock(connection->pendingStartMutex);
    pending = connection->pendingWriteBytes.fetch_add(size);
    if (pending == 0) {
      connection->lastWriteProgressNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    }
  }
  if (pending + size > kMaxPendingWriteBytes) {
    // Checks now, and then when the stall would be long enough.
    WatchForStall(connection, 0);
  }

  // Bytes of this message not yet written; only touched on the connection's
  // queue.
  __block size_t unwritten = size;
  dispatch_io_write(connection->channel, 0, data, connection->queue,
                    ^(bool done, dispatch_data_t remaining, int error) {
                      // `remaining` is what is still to be written; on done,
                      // nothing is left to count, written or not.
                      size_t left =
                          done || remaining == nullptr ? 0 : dispatch_data_get_size(remaining);
                      connection->pendingWriteBytes.fetch_sub(unwritten - left);
                      unwritten = left;
                      connection->lastWriteProgressNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                      if (error == 0) {
                        return;
                      }
                      if (!IsDisconnectError(error)) {
                        NSLog(@"InspectorServer::Send error: %s", strerror(error));
                      }
                      CloseConnection(connection);
                    });
}

}  // namespace

in_port_t InspectorServer::Init(
    std::function<void(uint64_t connectionId, Sender sender)> onClientConnected,
    std::function<void(uint64_t connectionId)> onClientDisconnected,
    std::function<void(uint64_t connectionId, const std::string&)> onMessage) {
  in_port_t listenPort = 18183;

  int serverSocket = -1;
  if ((serverSocket = socket(PF_INET, SOCK_STREAM, IPPROTO_TCP)) < 0) {
    assert(false);
  }

  struct sockaddr_in serverAddress;
  memset(&serverAddress, 0, sizeof(serverAddress));
  serverAddress.sin_family = AF_INET;
  serverAddress.sin_addr.s_addr = htonl(INADDR_ANY);
  do {
    serverAddress.sin_port = htons(listenPort);
  } while (bind(serverSocket, (struct sockaddr*)&serverAddress, sizeof(serverAddress)) < 0 &&
           ++listenPort);

  // Make the socket non-blocking
  if (fcntl(serverSocket, F_SETFL, O_NONBLOCK) < 0) {
    shutdown(serverSocket, SHUT_RDWR);
    close(serverSocket);
    assert(false);
  }

  // Set up the dispatch source that will alert us to new incoming connections
  dispatch_queue_t q = dispatch_queue_create("server_queue", DISPATCH_QUEUE_CONCURRENT);
  dispatch_source_t acceptSource =
      dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, serverSocket, 0, q);
  dispatch_source_set_event_handler(acceptSource, ^{
    const unsigned long numPendingConnections = dispatch_source_get_data(acceptSource);
    for (unsigned long i = 0; i < numPendingConnections; i++) {
      int clientSocket = -1;
      struct sockaddr_in echoClntAddr;
      unsigned int clntLen = sizeof(echoClntAddr);

      // Wait for a client to connect
      if ((clientSocket = accept(serverSocket, (struct sockaddr*)&echoClntAddr, &clntLen)) < 0) {
        NSLog(@"InspectorServer accept() failed");
        continue;
      }

      // A write racing the peer's close must fail with EPIPE, not kill the app.
      int noSigPipe = 1;
      setsockopt(clientSocket, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));

      auto connection = std::make_shared<Connection>();
      connection->id = ++gLastConnectionId;
      // Serial, so the read handlers that assemble one message never overlap.
      connection->queue =
          dispatch_queue_create("NativeScript.v8.inspector.connection", DISPATCH_QUEUE_SERIAL);
      connection->onDisconnected = onClientDisconnected;
      connection->onMessage = onMessage;
      connection->channel =
          dispatch_io_create(DISPATCH_IO_STREAM, clientSocket, connection->queue, ^(int error) {
            if (error) {
              NSLog(@"InspectorServer channel cleanup error: %s", strerror(error));
            }
            close(clientSocket);
          });

      if (connection->channel == nullptr) {
        close(clientSocket);
        continue;
      }
      dispatch_io_set_high_water(connection->channel, kWriteProgressBytes);
      // Otherwise a slow reader's progress may go unreported until a whole
      // high-water chunk is through.
      dispatch_io_set_low_water(connection->channel, 1);

      // Reads start only after this returns, so the client's first message
      // cannot overtake its own connect.
      onClientConnected(connection->id,
                        [connection](const std::string& message) { Send(connection, message); });

      dispatch_async(connection->queue, ^{
        ReadNextMessage(connection);
      });
    }
  });

  // Resume the source so we're ready to accept once we listen()
  dispatch_resume(acceptSource);

  // Listen() on the socket
  if (listen(serverSocket, SOMAXCONN) < 0) {
    shutdown(serverSocket, SHUT_RDWR);
    close(serverSocket);
    assert(false);
  }

  return listenPort;
}

uint64_t InspectorTimeoutNs(const char* name, uint64_t defaultMs) {
#ifdef DEBUG
  if (const char* value = getenv(name)) {
    char* end = nullptr;
    unsigned long long ms = strtoull(value, &end, 10);
    if (end != value && *end == '\0') {
      return ms * NSEC_PER_MSEC;
    }
  }
#endif
  return defaultMs * NSEC_PER_MSEC;
}

}  // namespace v8_inspector
