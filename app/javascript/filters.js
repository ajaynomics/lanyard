// Keep the search field in place while the frame redraws the results
// (conversations/_filters, rendered only on the agents list).
import { Controller } from "@hotwired/stimulus"
import { application } from "controllers/application"

application.register("filters", class extends Controller {
  submit() {
    this.element.requestSubmit()
  }

  searchAfterPause(event) {
    this.cancelSearch()
    if (!event.isComposing) this.searchTimer = setTimeout(() => this.submit(), 250)
  }

  cancelSearch() { clearTimeout(this.searchTimer) }
  disconnect() { this.cancelSearch() }
})
