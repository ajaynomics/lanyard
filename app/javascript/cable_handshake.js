import { cable } from "@hotwired/turbo-rails"

// ActionCable close() skips connecting sockets (rails/rails#44304), deadlocking reopen(); no upstream issue yet — delete once fixed.
const HANDSHAKE_TIMEOUT_MS = 2500

cable.getConsumer().then(({ connection }) => {
  const close = connection.close.bind(connection)
  let connectingSocket, connectingSince

  connection.close = ({ allowReconnect = true } = {}) => {
    if (!allowReconnect) connection.monitor.stop()
    if (connection.isState("connecting")) {
      connection.uninstallEventHandlers()
      connection.webSocket = null
      return
    }
    return close({ allowReconnect })
  }

  setInterval(() => {
    if (document.hidden || !navigator.onLine) return
    const socket = connection.webSocket
    if (!socket || socket.readyState !== WebSocket.CONNECTING) return (connectingSocket = null)
    if (socket !== connectingSocket) [ connectingSocket, connectingSince ] = [ socket, Date.now() ]
    if (Date.now() - connectingSince >= HANDSHAKE_TIMEOUT_MS) connection.reopen()
  }, 500)
}).catch(error => console.error("Cable handshake watcher failed:", error))
