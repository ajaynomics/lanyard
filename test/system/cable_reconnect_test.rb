require "application_system_test_case"
require "socket"

# A WebSocket handshake stuck in CONNECTING never recovered in ActionCable:
# Connection#close ignored "connecting" sockets (rails/rails#44304 Safari bug),
# so Connection#reopen left the stalled socket active and Connection#open
# returned false forever (#1022, #1082). With cable_handshake.js detaching a
# stalled CONNECTING socket without calling close() and reopening, the page
# connects on the next try without tripping Safari's NSURLSession bug.
class CableReconnectTest < ApplicationSystemTestCase
  setup { sign_in_via_ajent }
  teardown { OmniAuth.config.mock_auth[:ajent] = nil }

  test "a cable handshake stuck connecting is detached without calling close() and reopened so stream sources connect" do
    # A real TCP listener that accepts the connection and never answers HTTP 101,
    # leaving Chromium's real WebSocket genuinely in readyState === CONNECTING.
    silent = TCPServer.new("127.0.0.1", 0)
    accepted = []
    acceptor = Thread.new do
      loop { accepted << silent.accept }
    rescue IOError
      nil
    end

    script_id = page.driver.browser.execute_cdp("Page.addScriptToEvaluateOnNewDocument", source: <<~JS)["identifier"]
      (() => {
        const NativeWebSocket = window.WebSocket
        const nativeClose = NativeWebSocket.prototype.close
        window.__closedWhileConnecting = 0
        NativeWebSocket.prototype.close = function(...args) {
          if (this.readyState === NativeWebSocket.CONNECTING) window.__closedWhileConnecting += 1
          return nativeClose.apply(this, args)
        }
        let cableAttempts = 0
        window.WebSocket = function(url, protocols) {
          if (String(url).includes("/cable") && ++cableAttempts === 1) {
            url = "ws://127.0.0.1:#{silent.addr[1]}/cable"
          }
          return protocols === undefined ? new NativeWebSocket(url) : new NativeWebSocket(url, protocols)
        }
        Object.setPrototypeOf(window.WebSocket, NativeWebSocket)
        window.WebSocket.prototype = NativeWebSocket.prototype
      })()
    JS

    page.visit root_path
    assert_selector "turbo-cable-stream-source[connected]", visible: :all
    assert_equal 0, page.evaluate_script("window.__closedWhileConnecting"),
      "must detach a CONNECTING socket without calling WebSocket#close() (rails/rails#44304 Safari bug)"
  ensure
    page.driver.browser.execute_cdp("Page.removeScriptToEvaluateOnNewDocument", identifier: script_id) if script_id
    silent.close if silent && !silent.closed?
    accepted&.each { it.close unless it.closed? }
    acceptor&.kill
  end

  test "a cable whose first subscribe is lost still confirms when ActionCable retries subscribing" do
    script_id = page.driver.browser.execute_cdp("Page.addScriptToEvaluateOnNewDocument", source: <<~JS)["identifier"]
      (() => {
        const send = WebSocket.prototype.send
        let dropped = false
        WebSocket.prototype.send = function(data) {
          if (!dropped && typeof data === "string" && data.includes('"command":"subscribe"')) {
            dropped = true
            return
          }
          return send.call(this, data)
        }
      })()
    JS

    page.visit root_path
    assert_selector "turbo-cable-stream-source[connected]", visible: :all
  ensure
    page.driver.browser.execute_cdp("Page.removeScriptToEvaluateOnNewDocument", identifier: script_id) if script_id
  end
end
