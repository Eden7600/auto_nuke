defmodule AutoNuke.Operator.ControlRodsTest do
  use ExUnit.Case, async: false

  alias AutoNuke.Operator.ControlRods
  alias AutoNuke.Test.MockAPI

  # Callbacks are driven directly in the test process so MockAPI's
  # per-process mocks apply without alias gymnastics.

  @tick AutoNuke.Operator.assigned_tick(ControlRods)

  setup do
    start_supervised!(PubSub)

    # Isolated persistent settings per test:
    File.mkdir_p!("tmp")
    File.rm(Application.get_env(:auto_nuke, :settings_file))

    # Three installed banks at 40%, six empty slots.
    for bank <- 0..2, do: MockAPI.mock_get("ROD_BANK_POS_#{bank}_ACTUAL", 40.0, times: :any)
    for bank <- 3..8, do: MockAPI.mock_get("ROD_BANK_POS_#{bank}_ACTUAL", "null", times: :any)

    # Boron present -> the high-gain PID profile (worst case for hunting).
    MockAPI.mock_get("CHEM_BORON_PPM", 3000.0, times: :any)
    # No xenon: with 3000 ppm that's exactly the boron profile's tuning
    # point, so gain scheduling leaves these tests' gains untouched.
    MockAPI.mock_get("CORE_XENON_CUMULATIVE", 0.0, times: :any)
    MockAPI.mock_get("CORE_IODINE_CUMULATIVE", 0.0, times: :any)
    MockAPI.mock_get("GAME_DIFFICULTY", 1, times: :any)

    :ok
  end

  # A stable reaction: the slew governor's criticality trigger stays
  # out of the way.  (`times: :any` shadows any later mock for the key,
  # so tests that need a specific reactivity must NOT use this.)
  defp steady_reactivity(_context) do
    MockAPI.mock_get("CORE_STATE_CRITICALITY", 0.0, times: :any)
    :ok
  end

  defp init(core_temp, target) do
    set_temp(core_temp, 2)
    {:ok, state} = ControlRods.init({target, :direct})
    state
  end

  defp tick(state) do
    {:noreply, state} = ControlRods.handle_info({:tick, @tick}, state)
    state
  end

  # The verified-read loop consumes exactly ONE reading when the value
  # matches the previous tick's, and TWO when it changed; `times: :any`
  # would shadow later changes, so counts must be exact.
  defp set_temp(temp, reads) do
    MockAPI.mock_get("CORE_TEMP", temp, times: reads)
  end

  # Same exact-count rule applies to reactivity: one read per tick.
  defp set_reactivity(value) do
    MockAPI.mock_get("CORE_STATE_CRITICALITY", value, times: 1)
  end

  defp refute_rod_commands do
    for bank <- 0..2 do
      assert_raise RuntimeError, ~r/not received/, fn ->
        MockAPI.mock_put_value("ROD_BANK_POS_#{bank}_ORDERED")
      end
    end
  end

  describe "rod control" do
    setup :steady_reactivity

    test "on-target ticks issue no rod commands" do
      state = init(340.0, 340.0)
      set_temp(340.0, 1)
      state = tick(state)
      set_temp(340.0, 1)
      tick(state)

      refute_rod_commands()
    end

    test "small jitter inside the calm zone is held, not commanded" do
      state = init(340.0, 340.0)
      set_temp(340.0, 1)
      state = tick(state)

      # ±0.1°C of measurement noise — under the old behaviour this issued a
      # fractional rod move every tick.
      set_temp(339.9, 2)
      state = tick(state)
      set_temp(340.1, 2)
      tick(state)

      refute_rod_commands()
    end

    test "a real deviation still commands the rods immediately" do
      state = init(340.0, 340.0)
      set_temp(340.0, 1)
      state = tick(state)

      # 3°C low — far outside the calm zone.
      set_temp(337.0, 2)
      tick(state)

      # A withdrawal order was issued (fewer % than the 40% start):
      assert MockAPI.mock_put_value("ROD_BANK_POS_0_ORDERED") < 40.0
    end

    test "in :exact tolerance mode, calm-zone jitter commands the rods again" do
      start_supervised!(AutoNuke.Tolerance)
      :ok = AutoNuke.Tolerance.set_mode(:exact)

      state = init(340.0, 340.0)
      set_temp(340.0, 1)
      state = tick(state)

      set_temp(339.9, 2)
      tick(state)

      # The same jitter the gated tests hold back now issues a command:
      assert is_number(MockAPI.mock_put_value("ROD_BANK_POS_0_ORDERED"))
    end

    test "sub-degree target changes are ignored; real ones accepted" do
      state = init(340.0, 340.0)

      {:noreply, state} = ControlRods.handle_info({:core_temp, 340.05}, state)
      assert state.target == 340.0

      {:noreply, state} = ControlRods.handle_info({:core_temp, 340.9}, state)
      assert state.target == 340.0

      {:noreply, state} = ControlRods.handle_info({:core_temp, 341.2}, state)
      assert state.target == 341.2
    end
  end

  describe "slew governor" do
    test "heating over the reactivity cap blocks withdrawal and brakes the rods in" do
      # Steady 3°C low (no temperature slew — this tests the
      # criticality backstop alone): the PID wants heat, i.e. to
      # withdraw rods — but the gauge says the core is already heating
      # at twice the cap.  Excess of 1.0 over the cap brakes a full 1%
      # the other way: 40% -> 41%.
      state = init(337.0, 340.0)
      set_temp(337.0, 1)
      set_reactivity(2.0)
      state = tick(state)

      assert_in_delta MockAPI.mock_put_value("ROD_BANK_POS_0_ORDERED"), 41.0, 0.11
      assert state.governed
    end

    test "cooling over the reactivity cap blocks insertion and brakes the rods out" do
      # Steady 3°C high: the PID wants to insert rods — but the gauge
      # says the core is already cooling at twice the cap, so brake out.
      state = init(343.0, 340.0)
      set_temp(343.0, 1)
      set_reactivity(-2.0)
      state = tick(state)

      assert_in_delta MockAPI.mock_put_value("ROD_BANK_POS_0_ORDERED"), 39.0, 0.11
      assert state.governed
    end

    test "a fast temperature rise brakes even with criticality quiet" do
      # The 6+23:54 failure mode: the criticality gauge sat inside ±1
      # while the core slewed ~2.7°C/tick.  Temp below target and
      # rising hard — the PID wants to keep withdrawing, but the rate
      # trigger brakes the rods in at the full per-tick clamp:
      # 40% + 2.5% = 42.5%.
      state = init(335.0, 340.0)
      set_temp(337.7, 2)
      set_reactivity(0.0)
      state = tick(state)

      assert_in_delta MockAPI.mock_put_value("ROD_BANK_POS_0_ORDERED"), 42.5, 0.11
      assert state.governed
    end

    test "a fast temperature fall brakes the rods out with criticality quiet" do
      # Mirror image: above target but collapsing at 2.7°C/tick — the
      # PID wants to insert, the rate trigger brakes the rods out:
      # 40% - 2.5% = 37.5%.
      state = init(345.0, 340.0)
      set_temp(342.3, 2)
      set_reactivity(0.0)
      state = tick(state)

      assert_in_delta MockAPI.mock_put_value("ROD_BANK_POS_0_ORDERED"), 37.5, 0.11
      assert state.governed
    end

    test "brakes even with zero temperature error (the overshoot killer)" do
      state = init(340.0, 340.0)

      # Dead on target, PID idle — but the core is slewing through the
      # target.  The governor still leans against the slew.
      set_temp(340.0, 1)
      set_reactivity(1.5)
      state = tick(state)

      assert_in_delta MockAPI.mock_put_value("ROD_BANK_POS_0_ORDERED"), 40.5, 0.11
      assert state.governed
    end

    test "within the caps the PID runs free" do
      # Steady 3°C low with modest criticality: nothing to govern.
      state = init(337.0, 340.0)

      set_temp(337.0, 1)
      set_reactivity(0.5)
      state = tick(state)

      assert MockAPI.mock_put_value("ROD_BANK_POS_0_ORDERED") < 40.0
      refute state.governed
    end

    test "a correction already stronger than the brake passes untouched" do
      state = init(340.0, 340.0)
      set_temp(340.0, 1)
      set_reactivity(0.0)
      state = tick(state)

      # Jumped 5°C high: both triggers ask for a brake in — but the
      # PID's own insertion order is already deeper than the brake
      # bound, so it passes through and counts as no intervention.
      set_temp(345.0, 2)
      set_reactivity(1.1)
      state = tick(state)

      assert MockAPI.mock_put_value("ROD_BANK_POS_0_ORDERED") > 41.0
      refute state.governed
    end

    test "the governor releases once the slew is back under the cap" do
      state = init(340.0, 340.0)

      set_temp(340.0, 1)
      set_reactivity(1.5)
      state = tick(state)
      assert state.governed

      set_temp(340.0, 1)
      set_reactivity(0.0)
      state = tick(state)
      refute state.governed
    end
  end

  describe "gain scheduling" do
    @profile {0.05, 0.005, 1.0 - 3000 / 3500}

    test "the tuning point keeps the tuned gains" do
      {kp, ki} = ControlRods.scheduled_gains(@profile, 1.0 - 3000 / 3500)
      assert_in_delta kp, 0.05, 1.0e-9
      assert_in_delta ki, 0.005, 1.0e-9
    end

    test "more rod leverage (less boron) means proportionally gentler gains" do
      # 1000 ppm: rods have 5x the leverage they had at 3000 ppm.
      {kp, _ki} = ControlRods.scheduled_gains(@profile, 1.0 - 1000 / 3500)
      assert_in_delta kp, 0.01, 1.0e-9
    end

    test "xenon eating leverage raises the gains to match" do
      gain = (1.0 - 3000 / 3500) * AutoNuke.CoreModel.xenon_factor(25, true)
      {kp, _ki} = ControlRods.scheduled_gains(@profile, gain)
      assert_in_delta kp, 0.05 / 0.6, 1.0e-9
    end

    test "scaling is bounded both ways" do
      {kp, _} = ControlRods.scheduled_gains(@profile, 0.0)
      assert_in_delta kp, 0.5, 1.0e-9
      {kp, _} = ControlRods.scheduled_gains({0.05, 0.005, 1.0e-3}, 1.0)
      assert_in_delta kp, 0.005, 1.0e-9
    end
  end
end
