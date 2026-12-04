defmodule AutoNuke.LoopIntentTest do
  use ExUnit.Case, async: false

  alias AutoNuke.LoopIntent

  test "records and reports intent" do
    start_supervised!(LoopIntent)

    assert LoopIntent.intents() == %{}
    assert :ok = LoopIntent.set_active(1)
    assert :ok = LoopIntent.set_stopped(3)
    assert LoopIntent.intents() == %{1 => :active, 3 => :stopped}

    # Intent is overwritten, not accumulated:
    assert :ok = LoopIntent.set_active(3)
    assert LoopIntent.intents() == %{1 => :active, 3 => :active}
  end

  describe "seed_from_plant/0" do
    alias AutoNuke.API.Valves
    alias AutoNuke.Test.MockAPI

    # open: %{loop => value of every isolation valve}; others fully open.
    defp mock_panel(values) do
      valves =
        for loop <- 1..3, num <- [1, 2, 3, 5, 6], into: %{} do
          valve = Valves.loop_valve(loop, num)
          {valve.valve_panel_key, %{"Value" => Map.get(values, loop, 100), "Actuator" => "OFF"}}
        end

      MockAPI.mock_get("VALVE_PANEL_JSON", Jason.encode!(%{"valves" => valves}), times: :any)
    end

    test "stops loops whose isolation valves are all closed" do
      start_supervised!(LoopIntent)
      mock_panel(%{2 => 0})

      assert :ok = LoopIntent.seed_from_plant()
      assert LoopIntent.intents() == %{2 => :stopped}
    end

    test "leaves partially open loops alone" do
      start_supervised!(LoopIntent)
      mock_panel(%{1 => 5, 2 => 0})

      LoopIntent.seed_from_plant()
      assert LoopIntent.intents() == %{2 => :stopped}
    end

    test "never overrides an existing intent" do
      start_supervised!(LoopIntent)
      LoopIntent.set_active(2)
      mock_panel(%{2 => 0})

      LoopIntent.seed_from_plant()
      assert LoopIntent.intents() == %{2 => :active}
    end
  end

  test "tolerates not running at all" do
    assert LoopIntent.set_active(1) == {:error, :not_running}
    assert LoopIntent.intents() == %{}
  end
end
