package com.swarm.configs

import org.scalajs.dom.window

// The SPA is served by the backend (also in dev: pagereload4s only reloads
// the page of http://localhost:5151): the API and the websocket are of the
// same origin as the page
object AppConfigs {
  def serverUrl = ""
  def wsUrl =
    val scheme = if window.location.protocol == "https:" then "wss" else "ws"
    s"$scheme://${window.location.host}/ws"
}
