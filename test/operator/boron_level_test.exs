defmodule AutoNuke.Operator.BoronLevelTest do
  use ExUnit.Case, async: true

  alias AutoNuke.Operator.BoronLevel

  # The boron-heavy strategy: dose when the rods sit deep, filter only
  # when a wave has pushed them near the bottom, touch nothing in
  # between.  Both bands carry hysteresis — boron keeps acting for
  # minutes after the pumps stop, so lag-driven overshoot must land in
  # a deadband, not on the opposite trigger.

  describe "dosing_engaged?/2" do
    test "engages only past the engage line" do
      refute BoronLevel.dosing_engaged?(40.0, false)
      assert BoronLevel.dosing_engaged?(40.1, false)
    end

    test "once engaged, works down to the release line" do
      assert BoronLevel.dosing_engaged?(35.0, true)
      assert BoronLevel.dosing_engaged?(30.1, true)
      refute BoronLevel.dosing_engaged?(30.0, true)
    end

    test "between the lines, stays as it was" do
      refute BoronLevel.dosing_engaged?(35.0, false)
      assert BoronLevel.dosing_engaged?(35.0, true)
    end
  end

  describe "filtering_engaged?/2" do
    test "engages only under the engage line" do
      refute BoronLevel.filtering_engaged?(5.0, false)
      assert BoronLevel.filtering_engaged?(4.9, false)
    end

    test "once engaged, works up to the release line" do
      assert BoronLevel.filtering_engaged?(10.0, true)
      assert BoronLevel.filtering_engaged?(14.9, true)
      refute BoronLevel.filtering_engaged?(15.0, true)
    end

    test "between the lines, stays as it was" do
      refute BoronLevel.filtering_engaged?(10.0, false)
      assert BoronLevel.filtering_engaged?(10.0, true)
    end
  end

  describe "temperature gates" do
    test "dosing holds when the core is already under target" do
      refute BoronLevel.dosing_gated?(0.0)
      refute BoronLevel.dosing_gated?(-1.0)
      assert BoronLevel.dosing_gated?(-1.1)
      # A hot core is exactly when dosing is wanted.
      refute BoronLevel.dosing_gated?(5.0)
    end

    test "filtering holds when the core is already over target" do
      refute BoronLevel.filter_gated?(0.0)
      refute BoronLevel.filter_gated?(1.0)
      assert BoronLevel.filter_gated?(1.1)
      # A cold core is exactly when filtering is wanted.
      refute BoronLevel.filter_gated?(-5.0)
    end

    test "no published target means no gate" do
      refute BoronLevel.dosing_gated?(nil)
      refute BoronLevel.filter_gated?(nil)
    end
  end

  describe "dosing_rate_for/2" do
    test "quiet at or below the release line" do
      assert BoronLevel.dosing_rate_for(30.0, 0.0) == 0
      assert BoronLevel.dosing_rate_for(20.0, 0.0) == 0
    end

    test "climbs from gentle near the release line to max rate at 100%" do
      assert BoronLevel.dosing_rate_for(40.0, 0.0) == 1
      assert BoronLevel.dosing_rate_for(65.0, 0.0) == 3
      assert BoronLevel.dosing_rate_for(100.0, 0.0) == 10
    end

    test "throttles to the remaining headroom below 3500 ppm" do
      assert BoronLevel.dosing_rate_for(100.0, 3495.0) == 5
      assert BoronLevel.dosing_rate_for(100.0, 3500.0) == 0
      # Overshot ppm never yields a negative rate.
      assert BoronLevel.dosing_rate_for(100.0, 3600.0) == 0
    end
  end

  describe "filter_rate_for/2" do
    test "quiet at or above the release line" do
      assert BoronLevel.filter_rate_for(15.0, 2000.0) == 0
      assert BoronLevel.filter_rate_for(25.0, 2000.0) == 0
    end

    test "climbs from gentle under the line to full speed at 0% rods" do
      assert BoronLevel.filter_rate_for(10.0, 2000.0) == 12
      assert BoronLevel.filter_rate_for(5.0, 2000.0) == 45
      assert BoronLevel.filter_rate_for(0.0, 2000.0) == 100
    end

    test "throttles back as boron runs out" do
      assert BoronLevel.filter_rate_for(0.0, 40.2) == 40
      assert BoronLevel.filter_rate_for(0.0, 0.0) == 0
    end
  end

  # Advanced: boron doesn't touch xenon there, and core wear is lowest at
  # 1000 ppm — so boron only trims, and drifts home to 1000 ppm.
  describe ":trim strategy" do
    test "doses only when the rods are nearly bottomed in" do
      refute BoronLevel.dosing_engaged?(92.0, false, :trim)
      assert BoronLevel.dosing_engaged?(92.1, false, :trim)
      assert BoronLevel.dosing_engaged?(88.1, true, :trim)
      refute BoronLevel.dosing_engaged?(88.0, true, :trim)
    end

    test "dosing curve starts at the trim release line" do
      assert BoronLevel.dosing_rate_for(88.0, 1000.0, :trim) == 0
      assert BoronLevel.dosing_rate_for(100.0, 1000.0, :trim) == 10
    end

    test "homes down toward 1000 ppm while the rods have room to go deeper" do
      assert BoronLevel.homing_rate(:filter, :trim, 60.0, 2400.0) > 0
      assert BoronLevel.homing_rate(:filter, :trim, 85.0, 2400.0) == 0
      assert BoronLevel.homing_rate(:filter, :trim, 60.0, 1100.0) == 0
    end

    test "homes up toward 1000 ppm while the rods have room to come out" do
      assert BoronLevel.homing_rate(:dose, :trim, 60.0, 500.0) > 0
      assert BoronLevel.homing_rate(:dose, :trim, 20.0, 500.0) == 0
      assert BoronLevel.homing_rate(:dose, :trim, 60.0, 900.0) == 0
    end

    test "never homes on the boron-heavy strategy" do
      assert BoronLevel.homing_rate(:filter, :boron_heavy, 60.0, 3000.0) == 0
      assert BoronLevel.homing_rate(:dose, :boron_heavy, 60.0, 500.0) == 0
    end
  end
end
