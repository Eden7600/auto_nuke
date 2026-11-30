defmodule AutoNuke.Operator.PrimaryPumpsTest do
  use ExUnit.Case, async: false

  alias AutoNuke.LoopIntent
  alias AutoNuke.Operator.PrimaryPumps
  alias AutoNuke.Test.MockAPI

  @tick AutoNuke.Operator.assigned_tick(PrimaryPumps)

  setup do
    start_supervised!(PubSub)
    start_supervised!(LoopIntent)
    :ok
  end

  defp init do
    for pump <- 0..2 do
      MockAPI.mock_get("COOLANT_CORE_CIRCULATION_PUMP_#{pump}_ORDERED_SPEED", 20, times: :any)
      MockAPI.mock_get("COOLANT_CORE_CIRCULATION_PUMP_#{pump}_SPEED", 20.0, times: :any)
    end

    MockAPI.mock_get("GAME_DIFFICULTY", 1)
    MockAPI.mock_get("CORE_TEMP", 340.0)
    {:ok, state} = PrimaryPumps.init(nil)
    state
  end

  # A big target change forces a speed command on the next tick.
  defp force_speed_change(state) do
    {:noreply, state} = PrimaryPumps.handle_info({:core_temp, 390.0}, state)
    {:noreply, state} = PrimaryPumps.handle_info({:tick, @tick}, state)
    state
  end

  test "drives all pumps when every loop is in service" do
    init() |> force_speed_change()

    for pump <- 0..2 do
      assert MockAPI.mock_put_value("COOLANT_CORE_CIRCULATION_PUMP_#{pump}_ORDERED_SPEED") == 46
    end
  end

  test "does not drive the pump of an out-of-service loop" do
    state = init()
    LoopIntent.set_stopped(3)
    force_speed_change(state)

    assert MockAPI.mock_put_value("COOLANT_CORE_CIRCULATION_PUMP_0_ORDERED_SPEED") == 46
    assert MockAPI.mock_put_value("COOLANT_CORE_CIRCULATION_PUMP_1_ORDERED_SPEED") == 46

    assert_raise RuntimeError, ~r/not received/, fn ->
      MockAPI.mock_put_value("COOLANT_CORE_CIRCULATION_PUMP_2_ORDERED_SPEED")
    end
  end

  describe "floor_for/2 (the game's SCRAM line is on effective speed)" do
    test "healthy pumps: just over the line" do
      assert PrimaryPumps.floor_for(20.0, [{25.0, 25}]) == 21
      assert PrimaryPumps.floor_for(15.0, [{25.0, 25}]) == 16
    end

    test "a worn pump is ordered higher so its effective speed clears the line" do
      # 90% integrity: ordered 22 reads 19.8 — under the Advanced line.
      assert PrimaryPumps.floor_for(20.0, [{19.8, 22}]) == 23
    end

    test "the fastest pump is the one the game checks" do
      assert PrimaryPumps.floor_for(20.0, [{18.0, 22}, {22.0, 22}]) == 21
    end

    test "a pump still spinning up is not chased" do
      assert PrimaryPumps.floor_for(20.0, [{5.0, 22}]) == 21
    end

    test "no running pumps: assume healthy" do
      assert PrimaryPumps.floor_for(20.0, []) == 21
      assert PrimaryPumps.floor_for(20.0, [{0.0, 0}]) == 21
    end
  end
end
