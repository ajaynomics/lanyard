// Long text has an explicit Save. Leaving with changes unsaved asks first:
// the browser's own question on closing or reloading the tab, the app's
// dialog (layouts/_confirm) on going to another page or closing the canvas.
// Loaded only with Settings, workspace instructions and the canvas, so a
// thread's first load does not carry it.
import { Controller } from "@hotwired/stimulus"
import { application } from "controllers/application"

application.register("unsaved", class extends Controller {
  static values = { message: { type: String, default: "Leave without saving? Your changes will be lost." } }

  change() {
    this.dirty = true
  }

  save() {
    this.dirty = false
  }

  warn(event) {
    if (!this.dirty) return
    event.preventDefault()
    event.returnValue = ""
  }

  // A link clicked (turbo:click) comes just before its visit.
  clicked(event) {
    this.clickedUrl = event.detail.url
  }

  confirm(event) {
    const url = event.detail.url
    const clicked = this.clickedUrl === url
    this.clickedUrl = null
    // A refresh is not leaving: skipped while unsaved, without asking. A click
    // to the same page is a choice, so it asks.
    if (this.dirty && !clicked && withoutHash(url) === withoutHash(location.href)) return event.preventDefault()
    this.guard(event, () => Turbo.visit(url))
  }

  // A cancelable leaving that says how to go on (canvas-done:close).
  guard(event, proceed = event.detail.proceed) {
    if (!this.dirty) return
    event.preventDefault()
    Turbo.config.forms.confirm(this.messageValue, this.element, { textContent: "Leave" }).then(leave => {
      if (!leave) return
      this.dirty = false
      proceed()
    }).catch(error => console.error("Unsaved confirmation failed:", error))
  }
})

const withoutHash = url => url.split("#")[0]
