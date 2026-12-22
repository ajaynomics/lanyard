// Submits its form as soon as the page shows it: the phone app's sign-in sheet
// goes straight on to the provider. The button stays, for a browser without scripts.
import { Controller } from "@hotwired/stimulus"
import { application } from "controllers/application"

application.register("auto-submit", class extends Controller {
  connect() {
    this.element.requestSubmit()
  }
})
