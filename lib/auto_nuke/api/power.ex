defmodule AutoNuke.API.Power do
  alias AutoNuke.API

  def get_demand_mw, do: API.get_float("POWER_DEMAND_MW")
  def get_demand_kw, do: get_demand_mw() * 1000
  def get_used_kw, do: API.get_float("POWER_FROM_TURBINE_KW")
  def get_external_used_kw, do: API.get_float("POWER_FROM_EXTERNAL_KW")
  # Despite the name this is the switched-on banks' *capacity*
  # (GetEnergiaAbsorbible, game WebServer.cs:796), not what they absorb —
  # that's RES_EFFECTIVELY_DERIVED_ENERGY_MW (:795). In the game's
  # automatic divert mode everything above current demand goes into the
  # banks (TransformacionInternaDeEnergia.cs:189-198, 477), so the grid
  # never receives more than 100% while banks are on and diverting —
  # DemandTracker's 102% hard cap follows from that, and an hour that's
  # behind budget can't be caught up until divert is off or manual.
  def get_active_resistor_mw, do: API.get_float("RES_ABSORPTION_CAPACITY_MW")
  def get_active_resistor_kw, do: get_active_resistor_mw() * 1000
end
