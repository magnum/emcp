import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  log(event) {
    const response = event.detail.fetchResponse?.response
    if (!event.detail.success) {
      console.warn("[emcp] service check failed", {
        status: event.detail.fetchResponse?.statusCode || response?.status,
      })
      return
    }

    const raw = response?.headers?.get("X-Emcp-Service-Check")
    if (!raw) return

    let detail
    try {
      detail = JSON.parse(raw)
    } catch (_error) {
      detail = { raw: raw }
    }

    if (detail.state === "connected") return

    console.warn("[emcp] service check", detail)
  }
}
