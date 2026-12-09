import Config

config :auto_nuke,
  start: true,
  # The Nucleares webserver bound to loopback (its "localhost") listens on
  # IPv6 ::1 only under Wine/Proton, so we must use the hostname (to match
  # the HttpListener Host prefix) and force IPv6 in AutoNuke.API.Web.
  api_url: "http://localhost:8785"
