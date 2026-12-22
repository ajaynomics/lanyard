import { Controller } from "@hotwired/stimulus"

// The sidebar's edge sets its width: drag, arrow keys; double-click or Home resets.
// A cookie keeps it, so the page is drawn at it (ConversationsHelper#sidebar_width_style).
// On desktop, the header button or Cmd/Ctrl+\ collapses the sidebar for full-width reading.
export default class extends Controller {
  static values = { min: Number, max: Number }
  static targets = [ "edge", "toggle" ]

  connect() {
    this.restoreCollapsed()
    this.show()
  }

  grab(event) {
    if (event.button) return
    event.preventDefault()
    event.currentTarget.setPointerCapture(event.pointerId)
    this.left = this.element.getBoundingClientRect().left
    this.element.dataset.resizing = ""
  }

  drag(event) {
    if (this.left !== undefined) this.set(event.clientX - this.left)
  }

  release() {
    if (this.left === undefined) return
    this.left = undefined
    delete this.element.dataset.resizing
    this.save()
  }

  key(event) {
    const step = { ArrowLeft: -16, ArrowRight: 16 }[event.key]
    if (event.key !== "Home" && !step) return
    event.preventDefault()
    if (step) (this.set(this.width + step), this.save())
    else this.reset()
  }

  toggle() {
    const collapsed = !("sidebarCollapsed" in this.element.dataset)
    this.applyCollapsed(collapsed)
    try { sessionStorage.setItem("sidebar_collapsed", collapsed ? "1" : "0") } catch {}
  }

  shortcut(event) {
    if (!(event.metaKey || event.ctrlKey) || event.altKey || event.shiftKey || event.key !== "\\") return
    if (!matchMedia("(min-width: 960px)").matches) return
    event.preventDefault()
    this.toggle()
  }

  reset() {
    this.element.style.removeProperty("--sidebar-width")
    this.save(0)
  }

  set(width) {
    const rem = parseFloat(getComputedStyle(document.documentElement).fontSize)
    this.element.style.setProperty("--sidebar-width", `${Math.round(Math.min(Math.max(width, this.minValue * rem), this.maxValue * rem))}px`)
    this.show()
  }

  save(age = 31536000) {
    document.cookie = `sidebar_width=${Math.round(this.width)}; path=/; max-age=${age}; samesite=lax${location.protocol === "https:" ? "; secure" : ""}`
    this.show()
  }

  show() {
    if (this.hasEdgeTarget && this.width) this.edgeTarget.setAttribute("aria-valuenow", Math.round(this.width))
  }

  restoreCollapsed() {
    let collapsed = false
    try { collapsed = sessionStorage.getItem("sidebar_collapsed") === "1" } catch {}
    this.applyCollapsed(collapsed)
  }

  applyCollapsed(collapsed) {
    this.element.toggleAttribute("data-sidebar-collapsed", collapsed)
    if (this.hasToggleTarget) {
      this.toggleTarget.setAttribute("aria-expanded", String(!collapsed))
      this.toggleTarget.setAttribute("aria-label", collapsed ? "Show sidebar" : "Hide sidebar")
    }
  }

  get width() { return this.element.querySelector(".chat-sidebar").getBoundingClientRect().width }
}
