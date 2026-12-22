import { Controller } from "@hotwired/stimulus"

// A frame whose fetch failed (no answer, a dropped connection) shows the template's words instead of its placeholder.
export default class extends Controller {
  static targets = [ "frame", "failed" ]

  show() {
    this.frameTarget.replaceChildren(this.failedTarget.content.cloneNode(true))
  }
}
