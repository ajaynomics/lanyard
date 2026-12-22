import { Controller } from "@hotwired/stimulus"

// Notifications on this device (settings/notifications/_notifications). The
// browser holds the truth: whether it allows them, and whether it has an
// address with its push service. The row says which (data-state): on, off,
// blocked, unsupported, or install (an iPhone or iPad outside the Home
// Screen, where iOS has no Web Push). It is on only when the browser has an
// address and Rails has it too, so a device removed in the list reads off.
export default class extends Controller {
  static targets = ["switch", "result", "test", "choices"]
  static values = { key: String, url: String, supportAddress: String }

  connect() {
    this.refresh()
  }

  async refresh() {
    const state = await this.state()
    if (this.element.isConnected) this.show(state)
  }

  // The permission is asked from this click and nowhere else: never on load.
  async toggle() {
    const on = this.switchTarget.checked
    this.switchTarget.disabled = true
    let changed = true
    try {
      changed = on ? await this.subscribe() : (await this.unsubscribe(), true)
    } catch (error) {
      console.error("Notifications could not be changed", error)
      if (on && Notification.permission === "denied") {
        this.alert("Your browser is blocking notifications from this site. Allow them in your browser’s settings, then turn this on again.")
      } else {
        this.alertWithSupport(on ? "Couldn’t turn on notifications. Try again. If it still fails, write to " : "Couldn’t turn off notifications. Try again. If it still fails, write to ")
      }
      await this.refresh()
      return
    }
    if (on && Notification.permission === "denied") {
      this.alert("Your browser is blocking notifications from this site. Allow them in your browser’s settings, then turn this on again.")
      await this.refresh()
      return
    }
    if (!changed) {
      await this.refresh()
      return
    }
    // The list of devices follows, morphed in place (this row is kept), and the morph refreshes the switch
    // (turbo:morph). Refreshing before it lands would find this device not yet listed and flip the switch
    // back, then on again; so the switch stays as clicked, disabled, until then.
    if (window.Turbo) window.Turbo.visit(window.location.href, { action: "replace" })
    else await this.refresh()
  }

  // "Turn on" beside the kinds to notify about: the switch above, from this click.
  turnOn() {
    this.switchTarget.checked = true
    return this.toggle()
  }

  // One notice to this device, through the server's real sender; says what its push service answered.
  async test(event) {
    const button = event.currentTarget
    const subscription = await this.subscription()
    const row = subscription && this.row(subscription)
    if (!row) return this.refresh()
    button.disabled = true
    this.resultTarget.textContent = "Sending…"
    try {
      const response = await this.request("POST", row.dataset.pushTestUrl)
      const answer = response.ok ? await response.json() : { message: `Sending failed (HTTP ${response.status}).` }
      this.resultTarget.textContent = answer.message
      // The push service said this address is gone, and the server removed it: the list of devices follows, and
      // the morph turns the switch off (turbo:morph), as turning it off would.
      if (answer.outcome === "expired") window.Turbo?.visit(window.location.href, { action: "replace" })
    } catch {
      this.resultTarget.textContent = "Sending failed: no answer from this app."
    }
    button.disabled = false
  }

  async subscribe() {
    if (await Notification.requestPermission() !== "granted") return false
    const registration = await navigator.serviceWorker.ready
    // A fresh address each time: one made with keys the install has since replaced would never be delivered to.
    await (await registration.pushManager.getSubscription())?.unsubscribe()
    const subscription = await registration.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: decode(this.keyValue) })
    const { endpoint, keys: { p256dh, auth } } = subscription.toJSON()
    const response = await this.request("POST", this.urlValue, { push_subscription: { endpoint, p256dh_key: p256dh, auth_key: auth } })
    if (!response.ok) {
      await subscription.unsubscribe()
      throw new Error(`Couldn’t turn on notifications (HTTP ${response.status}).`)
    }
    return true
  }

  async unsubscribe() {
    const subscription = await this.subscription()
    if (!subscription) return
    const row = this.row(subscription)
    if (row) {
      const response = await this.request("DELETE", row.dataset.pushUrl)
      if (!response.ok) throw new Error(`Couldn’t turn off notifications (HTTP ${response.status}).`)
    }
    await subscription.unsubscribe()
  }

  alert(message) {
    this.showFlash(document.createTextNode(message))
  }

  alertWithSupport(prefix) {
    const fragment = document.createDocumentFragment()
    fragment.append(document.createTextNode(prefix))
    if (this.supportAddressValue) {
      const link = document.createElement("a")
      link.href = `mailto:${this.supportAddressValue}`
      link.textContent = this.supportAddressValue
      fragment.append(link, document.createTextNode("."))
    } else {
      fragment.append(document.createTextNode("support."))
    }
    this.showFlash(fragment)
  }

  showFlash(content) {
    const container = document.getElementById("flash")
    if (!container) return
    const flash = document.createElement("div")
    flash.className = "flash"
    flash.setAttribute("role", "alert")
    flash.dataset.kind = "alert"
    flash.dataset.controller = "toast"
    const text = document.createElement("p")
    text.className = "flash__message"
    text.append(content)
    const close = document.createElement("button")
    close.type = "button"
    close.className = "flash__close"
    close.dataset.action = "toast#close"
    close.setAttribute("aria-label", "Dismiss")
    close.title = "Dismiss"
    flash.append(text, close)
    container.replaceChildren(flash)
  }

  async state() {
    if (appleMobile() && !installed()) return "install"
    if (!("serviceWorker" in navigator && "PushManager" in window && "Notification" in window)) return "unsupported"
    if (Notification.permission === "denied") return "blocked"
    const subscription = await this.subscription()
    document.querySelectorAll("[data-this-device]").forEach(mark => mark.hidden = true)
    const row = subscription && this.row(subscription)
    const mark = row?.querySelector("[data-this-device]")
    if (mark) mark.hidden = false
    return Notification.permission === "granted" && row ? "on" : "off"
  }

  show(state) {
    this.element.dataset.state = state
    this.element.toggleAttribute("data-apple", appleMobile())
    this.switchTarget.checked = state === "on"
    this.switchTarget.disabled = state !== "on" && state !== "off"
    if (this.hasTestTarget) this.testTarget.disabled = state !== "on"
    if (this.hasChoicesTarget) this.choicesTarget.disabled = state !== "on"
  }

  async subscription() {
    const registration = await navigator.serviceWorker.getRegistration("/")
    return registration?.pushManager.getSubscription()
  }

  row(subscription) {
    return document.querySelector(`[data-push-endpoint="${CSS.escape(subscription.endpoint)}"]`)
  }

  request(method, url, body) {
    return fetch(url, {
      method,
      headers: { "Content-Type": "application/json", Accept: "application/json",
                 "X-CSRF-Token": document.querySelector("meta[name=csrf-token]")?.content },
      body: body && JSON.stringify(body)
    })
  }
}

// iPadOS calls itself a Mac; its touch screen gives it away.
const appleMobile = () => /iPhone|iPad|iPod/.test(navigator.userAgent) || (/Macintosh/.test(navigator.userAgent) && navigator.maxTouchPoints > 1)
const installed = () => matchMedia("(display-mode: standalone)").matches || matchMedia("(display-mode: window-controls-overlay)").matches || navigator.standalone === true

// The VAPID public key, base64url, as the bytes pushManager.subscribe wants.
const decode = key => {
  const base64 = key.replace(/-/g, "+").replace(/_/g, "/").padEnd(Math.ceil(key.length / 4) * 4, "=")
  return Uint8Array.from(atob(base64), character => character.charCodeAt(0))
}
