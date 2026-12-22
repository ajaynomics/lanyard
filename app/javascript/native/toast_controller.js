import { BridgeComponent } from "@hotwired/hotwire-native-bridge"

// A flash as the app's own toast (layouts/_flash, NoticeComponent), in place
// of Bridge Components' toast, which sends only the words: this sends the
// flash's kind too, so an alert stays until tapped, as on the web.
export default class extends BridgeComponent {
  static component = "toast"

  show(event) {
    event.stopImmediatePropagation()
    event.preventDefault()
    this.send("show", { message: this.bridgeElement.bridgeAttribute("message"), kind: this.element.dataset.kind }, () => {})
  }
}
