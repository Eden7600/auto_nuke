defmodule AutoNuke.API.Misc do
  alias AutoNuke.API

  def get_time_stamp, do: API.get_integer("TIME_STAMP")

  # -1 apprentice, 0 easy, 1 normal, 2 advanced (game WebServer.cs:374).
  # Advanced swaps in a different core physics model — see AutoNuke.CoreModel.
  def difficulty, do: API.get_integer("GAME_DIFFICULTY")
  def advanced?, do: difficulty() >= 2
  def ambient_temperature, do: API.get_float("AMBIENT_TEMPERATURE")

  # Momentary buttons: the game ignores the value, POSTing presses them.
  def press_scram, do: API.put("CORE_SCRAM_BUTTON", "PRESS")
  def trip_turbines, do: API.put("STEAM_TURBINE_TRIP", "PRESS")
end
