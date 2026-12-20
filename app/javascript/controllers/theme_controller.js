import { Controller } from "@hotwired/stimulus"

const STORAGE_KEY = "emcp-theme"

export default class extends Controller {
  toggle() {
    const apply = () => this.applyTheme()
    const root = document.documentElement

    if (!document.startViewTransition) {
      apply()
      return
    }

    const x = innerWidth / 2
    const y = innerHeight / 2
    const radius = Math.hypot(x, y)

    root.style.setProperty("--vt-x", `${x}px`)
    root.style.setProperty("--vt-y", `${y}px`)
    root.style.setProperty("--vt-max", `${radius}px`)
    root.classList.add("theme-transition")

    const transition = document.startViewTransition(apply)
    transition.finished.finally(() => root.classList.remove("theme-transition"))
  }

  applyTheme() {
    const isDark = document.documentElement.classList.toggle("dark")
    try {
      localStorage.setItem(STORAGE_KEY, isDark ? "dark" : "light")
    } catch (_error) {
      // ignore quota / private mode
    }
  }
}
