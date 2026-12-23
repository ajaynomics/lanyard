import { Controller } from "@hotwired/stimulus"

// The username form (usernames/edit): as a username is typed, or a suggestion
// tapped, the page asks again with it and its check frame says whether it is free.
// It sends the browser's time zone with it, which the first claim gives the agent.
export default class extends Controller {
  static targets = [ "input", "frame", "zone" ]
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

  pick(event) {
    event.preventDefault()
    this.inputTarget.value = event.params.username
    this.check()
  }

  disconnect() {
    clearTimeout(this.timer)
  }
}
