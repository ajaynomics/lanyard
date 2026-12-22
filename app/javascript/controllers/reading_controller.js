import { Controller } from "@hotwired/stimulus"

// A reply that arrives on the open thread is read once in view (Conversation::Standing),
// and so is the thread itself when Rails couldn't read it on opening: a page
// Turbo fetched ahead of the click (ConversationsController#show).
export default class extends Controller {
  static values = { url: String, unseen: Boolean }

  connect() {
    this.unseen = this.unseenValue
    this.observer = new MutationObserver(records => {
      if (records.some(record => [ ...record.addedNodes ].some(node => node.dataset?.role === "assistant"))) this.unseen = true
      this.read()
    })
    this.observer.observe(this.element, { childList: true })
    this.read = this.read.bind(this)
    document.addEventListener("visibilitychange", this.read)
    this.read()
  }

  disconnect() {
    this.observer.disconnect()
    document.removeEventListener("visibilitychange", this.read)
  }

  async read() {
    if (!this.unseen || document.visibilityState !== "visible") return
    if (this.reading) return (this.queued = true)
    this.reading = true
    try {
      const response = await fetch(this.urlValue, { method: "POST", headers: { "X-CSRF-Token": document.querySelector("meta[name=csrf-token]")?.content } })
      if (response.ok) this.unseen = false
      else console.error("Reading failed:", response.status)
    } catch {
      console.error("Reading failed: network error")
    } finally {
      this.reading = false
      if (this.queued && this.element.isConnected) {
        this.queued = false
        this.read()
      }
    }
  }
}
