defmodule AutoNuke.Operator.CondenserCoolingTest do
  use ExUnit.Case, async: true

  alias AutoNuke.Operator.CondenserCooling

  test "basin temperature follows the game's cooling-tower model" do
    # Neutral weather: basin == ambient.
    assert_in_delta CondenserCooling.basin_temperature(20), 20.0, 0.001
    # Sub-zero ambient: basin stays well above it (live game: ~11°C at -2.8°C).
    assert_in_delta CondenserCooling.basin_temperature(-2.8), 11.24, 0.01
    # Clamped to the game's 8..30°C range.
    assert CondenserCooling.basin_temperature(-40) == 8.0
    assert CondenserCooling.basin_temperature(60) == 30.0
  end
end
