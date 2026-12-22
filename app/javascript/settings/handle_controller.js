import { Controller } from "@hotwired/stimulus"

// The username form (usernames/edit): as a username is typed, or a suggestion
// tapped, the page asks again with it and its check frame says whether it is free.
// It sends the browser's time zone with it, which the first claim gives the agent.
// On the sign-up card, their name is signed on the line as they type it.
export default class extends Controller {
  static targets = [ "input", "frame", "zone", "signature" ]
  static values = { url: String }

  connect() {
    if (this.hasZoneTarget) this.zoneTarget.value = Intl.DateTimeFormat().resolvedOptions().timeZone || ""
  }

  check() {
    clearTimeout(this.timer)
    this.timer = setTimeout(() => {
      this.frameTarget.src = `${this.urlValue}?${new URLSearchParams({ username: this.inputTarget.value })}`
    }, 200)
  }

  sign(event) {
    this.signatureTarget.textContent = event.target.value
  }

  pick(event) {
    event.preventDefault()
    this.inputTarget.value = event.params.username
    this.check()
  }

  disconnect() {
    clearTimeout(this.timer)
  }
}
