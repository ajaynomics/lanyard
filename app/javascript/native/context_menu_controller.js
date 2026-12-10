import { BridgeComponent, BridgeElement } from "@hotwired/hotwire-native-bridge"

// An agent's row menu or a workspace's menu (conversations/_row_menu, _group)
// as the phone app's own action sheet (Phone/Bridge/ContextMenuComponent.swift),
// opened by holding the row or the name, as iOS's own lists are, or by its ⋯
// button. The app shows the items in the page's words and answers with the one
// chosen, and the page presses its own, so each does exactly what the web's
// menu does. Bridge Components' menu is the bar's, one a page; these are one
// a row, so the component is the app's.
export default class extends BridgeComponent {
  static component = "context-menu"
  static targets = [ "item" ]
  static values = { title: String }

  open(event) {
    event.preventDefault()
    // A hold on the button has opened the sheet already; its click opens no second.
    if (!this.held) this.#show(false)
  }

  // As long as iOS's own long press, held still within a finger's width.
  press(event) {
    this.held = false
    if (!event.isPrimary) return
    this.from = { x: event.clientX, y: event.clientY }
    clearTimeout(this.timer)
    this.timer = setTimeout(() => {
      this.held = true
      this.#show(true)
    }, 500)
  }

  move(event) {
    if (this.from && Math.hypot(event.clientX - this.from.x, event.clientY - this.from.y) > 10) this.release()
  }

  release() {
    clearTimeout(this.timer)
    this.from = null
  }

  // The finger lifting after a hold may click the row's link: the sheet is the hold's answer, not the thread.
  swallow(event) {
    if (!this.held) return
    this.held = false
    event.preventDefault()
  }

  disconnect() {
    this.release()
    super.disconnect()
  }

  // The answer names an item by its place in the sheet; the list may have redrawn since, so it is found again by its words.
  #show(held) {
    const items = this.itemTargets.map(item => {
      const element = new BridgeElement(item)
      return { title: element.title, destructive: element.bridgeAttribute("destructive") === "true" }
    })
    this.send("show", { title: this.titleValue, items, held }, message => {
      const chosen = items[message.data.index]?.title
      this.itemTargets.find(item => new BridgeElement(item).title === chosen)?.click()
    })
  }
}
