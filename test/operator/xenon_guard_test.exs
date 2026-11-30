defmodule AutoNuke.Operator.XenonGuardTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AutoNuke.Operator.XenonGuard
  alias AutoNuke.Test.MockAPI

  @tick AutoNuke.Operator.assigned_tick(XenonGuard)

  setup do
    start_supervised!(PubSub)
    :ok
  end

  # Both trend windows must fill before the operator trusts its readings,
  # so warm up with a flat history at the starting levels.
  # Difficulty 1 = Normal (xenon weight 1.25), 2 = Advanced (1.6).
  defp init(xenon, opts \\ []) do
    iodine = Keyword.get(opts, :iodine, 0.0)
    factor = Keyword.get(opts, :factor, 30.0)
    rods = Keyword.get(opts, :rods, 50.0)

    MockAPI.mock_get("GAME_DIFFICULTY", Keyword.get(opts, :difficulty, 1))
    MockAPI.mock_get("CORE_XENON_CUMULATIVE", xenon)
    MockAPI.mock_get("CORE_IODINE_CUMULATIVE", iodine)
    MockAPI.mock_get("CORE_FACTOR", factor)
    {:ok, state} = XenonGuard.init(nil)

    Enum.reduce(1..30, state, fn _, acc -> tick(acc, xenon, iodine, factor, rods) end)
  end

  defp tick(state, xenon, iodine \\ 0.0, factor \\ 30.0, rods \\ 50.0) do
    MockAPI.mock_get("CORE_XENON_CUMULATIVE", xenon)
    MockAPI.mock_get("CORE_IODINE_CUMULATIVE", iodine)
    MockAPI.mock_get("CORE_FACTOR", factor)
    MockAPI.mock_get("RODS_POS_ACTUAL", rods)
    {:noreply, state} = XenonGuard.handle_info({:tick, @tick}, state)
    state
  end

  defp refute_put(key) do
    assert_raise RuntimeError, ~r/not received/, fn -> MockAPI.mock_put_value(key) end
  end

  test "the ceiling is a reactivity cost, so it's lower on Advanced" do
    assert_in_delta XenonGuard.xenon_ceiling(false), 20.0, 1.0e-9
    assert_in_delta XenonGuard.xenon_ceiling(true), 15.625, 1.0e-9
  end

  test "committed xenon counts the iodine on hand" do
    assert_in_delta XenonGuard.committed(5.0, 10.0, true), 15.5, 1.0e-9
    assert_in_delta XenonGuard.committed(5.0, 10.0, false), 12.5, 1.0e-9
  end

  # The guard is a watchdog: it warns on trouble but never commands the plant.

  test "a quiet plant raises no flags" do
    state = init(15.0, iodine: 2.0, rods: 20.0)

    refute state.wave
    refute state.building
    assert state.next_spiral_alarm == 0
  end

  test "xenon costing over a quarter of fission flags a wave" do
    {state, log} = with_log(fn -> init(15.0) |> tick(21.0) end)

    assert state.wave
    assert log =~ "costing 26% of fission"
  end

  test "the same xenon is a wave on Advanced but not on Normal" do
    refute init(17.0).wave
    assert init(17.0, difficulty: 2).wave
  end

  test "a wave clears below the hysteresis band" do
    state = init(15.0) |> tick(21.0)
    assert state.wave

    # Under the ceiling but not yet under the all-clear — still the same wave.
    state = tick(state, 17.0)
    assert state.wave

    state = tick(state, 14.0)
    refute state.wave
  end

  test "iodine on hand that will push xenon past the ceiling warns early" do
    {state, log} = with_log(fn -> init(10.0, iodine: 15.0, difficulty: 2) end)

    assert state.building
    refute state.wave
    assert log =~ "Xenon building"
    assert log =~ "4-10 game hours"
  end

  test "the building flag clears once the pipeline drains" do
    state = init(10.0, iodine: 15.0)
    assert state.building

    state = tick(state, 10.0, 10.0)
    assert state.building

    state = tick(state, 10.0, 1.0)
    refute state.building
  end

  test "the guard never touches banks or steam" do
    state = init(15.0) |> tick(30.0, 5.0)

    assert state.wave
    refute_put("RESISTOR_BANKS_MAIN_SWITCH")
    refute_put("STEAM_TURBINE_TRIP")
  end

  # Spiral: no rod travel, no boron reserve, fission falling, xenon rising.

  test "exhausted reserves with rising xenon and falling fission fire the spiral alarm" do
    MockAPI.mock_get("CHEM_BORON_PPM", 20.0)

    {state, log} =
      with_log(fn ->
        init(70.0, rods: 3.0, factor: 10.0) |> tick(78.0, 0.0, 8.0, 3.0)
      end)

    assert state.next_spiral_alarm > 0
    assert log =~ "XENON SPIRAL"
  end

  test "bottomed rods with boron left is not a spiral" do
    MockAPI.mock_get("CHEM_BORON_PPM", 1800.0)

    state = init(70.0, rods: 3.0, factor: 10.0) |> tick(78.0, 0.0, 8.0, 3.0)

    assert state.next_spiral_alarm == 0
  end

  test "rising xenon while fission holds up is not a spiral" do
    MockAPI.mock_get("CHEM_BORON_PPM", 20.0, times: :any)

    state = init(70.0, rods: 3.0, factor: 10.0) |> tick(78.0, 0.0, 12.0, 3.0)

    assert state.next_spiral_alarm == 0
  end
end
