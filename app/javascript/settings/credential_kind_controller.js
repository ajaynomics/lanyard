import { Controller } from "@hotwired/stimulus"

// The Models page's form (Workspaces::CredentialsController): a gateway's
// address only for a gateway, the Claude token how-to only for Claude, and
// the key's placeholder its kind's. The server renders the same for the kind
// it was given, so a refused save shows what was chosen.
export default class extends Controller {
  static targets = [ "kind", "gateway", "claude", "secret" ]

  connect() { this.show() }

  show() {
    const gateway = this.kindTarget.value === "gateway"
    this.gatewayTargets.forEach(each => each.hidden = !gateway)
    this.claudeTargets.forEach(each => each.hidden = gateway)
    this.secretTarget.placeholder = gateway ? "The gateway’s key" : "sk-ant-…"
  }
}
