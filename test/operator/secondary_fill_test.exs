defmodule AutoNuke.Operator.SecondaryFillTest do
  use ExUnit.Case, async: false

  alias AutoNuke.LoopIntent
  alias AutoNuke.Operator.SecondaryFill
  alias AutoNuke.Test.MockAPI

  @tick AutoNuke.Operator.assigned_tick(SecondaryFill)

  setup do
    start_supervised!(PubSub)
    start_supervised!(LoopIntent)
    :ok
  end

  defp init(loop, volume \\ 30_000.0) do
    installed =
      for l <- 1..3, into: %{} do
        {"Loop_#{l - 1}",
         %{
           "Primary_Pump" => true,
           "Secondary_Pump" => true,
           "Steam_Generator" => true,
           "Turbine" => true
         }}
      end

    MockAPI.mock_get("INSTALLED_LOOPS_JSON", Jason.encode!(installed))
    MockAPI.mock_get("COOLANT_SEC_CIRCULATION_PUMP_#{loop - 1}_CAPACITY", 3000)
    MockAPI.mock_get("COOLANT_SEC_CIRCULATION_PUMP_#{loop - 1}_ORDERED_SPEED", 20)
    # `times: :any`: whether init reads the fill level depends on the
    # compiled Logger level, so the count must not matter.
    MockAPI.mock_get("COOLANT_SEC_#{loop - 1}_LIQUID_VOLUME", volume, times: :any)
    MockAPI.mock_get("COOLANT_SEC_#{loop - 1}_VOLUME", 60_000.0, times: :any)

    {:ok, state} = SecondaryFill.init(loop)
    LoopIntent.set_active(loop)
    state
  end

  # The pump capacity above is 3000, so an outlet of 600 kg/min is a
  # feedforward term of exactly 20% pump speed. Anything the tick orders
  # away from 20 is the fill-level trim.
  @outlet 600.0
  @feedforward 20

  defp tick(state, outlet \\ @outlet) do
    MockAPI.mock_get("STEAM_GEN_#{state.loop - 1}_OUTLET", outlet)
    {:noreply, state} = SecondaryFill.handle_info({:tick, @tick}, state)
    state
  end

  test "an out-of-service loop's tick touches nothing" do
    state = init(1)
    LoopIntent.set_stopped(1)

    # No mocks are queued: any read or pump command would raise.
    assert {:noreply, ^state} = SecondaryFill.handle_info({:tick, @tick}, state)
  end

  test "a starting loop is already tended" do
    # Steam generator at 30% of volume and no outlet steam: the fill
    # cycle runs and orders the pump to fill towards target.
    state = init(1, 18_000.0)
    LoopIntent.set_starting(1)

    MockAPI.mock_get("STEAM_GEN_0_OUTLET", 0.0)

    assert {:noreply, %SecondaryFill.State{}} =
             SecondaryFill.handle_info({:tick, @tick}, state)

    assert MockAPI.mock_put_value("COOLANT_SEC_CIRCULATION_PUMP_0_ORDERED_SPEED") > 0
  end

  test "the level trim pulls as hard off a high level as onto a low one" do
    # Two loops so the fill-volume mocks don't collide: one sitting on
    # the 30% limit, one on the 70% limit.
    low = init(1, 0.30 * 60_000) |> tick()
    high = init(2, 0.70 * 60_000) |> tick()

    assert low.speed - @feedforward == @feedforward - high.speed
  end

  test "an overfilled generator has its feedwater shut down to the floor" do
    # 75% fill: well past the 70% limit, so the trim more than cancels
    # the feedforward — but the turbine is loaded, so the pump is floored
    # rather than stopped outright.
    state = init(1, 0.75 * 60_000)
    MockAPI.mock_get("GENERATOR_0_KW", 50_000.0)

    assert tick(state).speed == 1
  end

  test "a starved generator has its feedwater driven up" do
    # 25% fill, symmetrically past the 30% limit.
    assert init(1, 0.25 * 60_000) |> tick() |> Map.fetch!(:speed) ==
             @feedforward + 45
  end

  test "the feedforward rides out a single-tick swing in steam outlet" do
    # Held at target, so the trim is zero and the speed is the
    # feedforward alone.
    state =
      init(1, 0.50 * 60_000)
      |> then(&Enum.reduce(1..10, &1, fn _, s -> tick(s) end))

    assert state.speed == @feedforward

    # One tick at 4x the steam draw. Unsmoothed that reads as 80% pump
    # speed; averaged over the window it's worth 6.
    assert tick(state, @outlet * 4).speed == @feedforward + 6
  end
end
