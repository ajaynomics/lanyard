import { BridgeComponent } from "@hotwired/hotwire-native-bridge"

// How many cards wait on the person (layouts/_badge, re-broadcast as it
// changes), for the phone app's badge on the tab this names and on its icon
// (Phone/Bridge/TabBadgeComponent.swift). The web's badge reads the same.
export default class extends BridgeComponent {
  static component = "tab-badge"
  static values = { count: Number, tab: String }

  connect() {
    super.connect()
    if (!this.hasCountValue) this.sync()
  }

  countValueChanged() {
    this.sync()
  }

  sync() {
    this.send("set", { count: this.hasCountValue ? this.countValue : (Number(this.element.dataset.badgeCountValue) || 0), tab: this.tabValue })
  }
}
