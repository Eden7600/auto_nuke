defmodule AutoNuke.Operator.PressurizerTest do
  use ExUnit.Case, async: false

  alias AutoNuke.Operator.Pressurizer
  alias AutoNuke.Test.MockAPI

  @tick AutoNuke.Operator.assigned_tick(Pressurizer)

  @spray_key "Valvula_Pressurizer_Spray"
  @vent_key "Valvula_Pressurizer_Vent"

  setup do
    start_supervised!(PubSub)

    # Both valves shut and idle; read whenever the valve driver looks.
    %{
      "valves" => %{
        @spray_key => %{"Value" => 0.0, "Actuator" => "OFF"},
        @vent_key => %{"Value" => 0.0, "Actuator" => "OFF"}
      }
    }
    |> Jason.encode!()
    |> then(&MockAPI.mock_get("VALVE_PANEL_JSON", &1, times: :any))

    :ok
  end

  defp init(pressure, target \\ 180.0) do
    MockAPI.mock_get("PRESSURIZER_PRESSURE", pressure, times: 1)
    {:ok, state} = Pressurizer.init(target)
    state
  end

  defp tick(state, pressure) do
    MockAPI.mock_get("PRESSURIZER_PRESSURE", pressure, times: 1)
    {:noreply, state} = Pressurizer.handle_info({:tick, @tick}, state)
    state
  end

  defp refute_valve_commands do
    for action <- ~w(VALVE_OPEN VALVE_CLOSE VALVE_OFF) do
      assert_raise RuntimeError, ~r/not received/, fn ->
        MockAPI.mock_put_value(action)
      end
    end
  end

  test "on-target ticks touch nothing" do
    init(180.0)
    |> tick(180.0)
    |> tick(179.2)

    refute_valve_commands()
  end

  test "overpressure opens the spray but not the vent" do
    init(180.0)
    |> tick(186.0)

    assert MockAPI.mock_put_value("VALVE_OPEN") == @spray_key

    # No second open order — the vent stays shut below its threshold.
    assert_raise RuntimeError, ~r/not received/, fn ->
      MockAPI.mock_put_value("VALVE_OPEN")
    end
  end

  test "inside the hysteresis band an open spray stays open, silently" do
    state =
      init(180.0)
      |> tick(186.0)

    assert MockAPI.mock_put_value("VALVE_OPEN") == @spray_key

    tick(state, 183.0)
    refute_valve_commands()
  end

  test "the spray closes once pressure recovers, then the actuator rests" do
    state =
      init(180.0)
      |> tick(186.0)

    assert MockAPI.mock_put_value("VALVE_OPEN") == @spray_key

    state = tick(state, 180.5)
    assert MockAPI.mock_put_value("VALVE_CLOSE") == @spray_key

    # Next tick sees the valve fully shut (panel Value 0) and rests it.
    tick(state, 180.2)
    assert MockAPI.mock_put_value("VALVE_OFF") == @spray_key
  end

  test "runaway pressure vents as a last resort" do
    init(180.0)
    |> tick(196.0)

    assert MockAPI.mock_put_value("VALVE_OPEN") == @spray_key
    assert MockAPI.mock_put_value("VALVE_OPEN") == @vent_key
  end

  test "sagging pressure with heaters off warns once per episode" do
    state = init(180.0)

    MockAPI.mock_get("PRESSURIZER_HEATERS_ON", "False", times: 1)
    state = tick(state, 165.0)
    assert state.heater_warned

    # Already warned: the heaters are not even read this tick.
    state = tick(state, 165.0)
    assert state.heater_warned

    # Recovery arms the warning again.
    state = tick(state, 180.0)
    refute state.heater_warned
  end
end
