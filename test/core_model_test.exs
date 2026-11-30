defmodule AutoNuke.CoreModelTest do
  use ExUnit.Case, async: true

  alias AutoNuke.CoreModel, as: M

  test "boron is linear to zero at 3500 ppm" do
    assert M.boron_factor(0) == 1.0
    assert_in_delta M.boron_factor(1750), 0.5, 1.0e-9
    assert M.boron_factor(3500) == 0.0
    assert M.boron_factor(5000) == 0.0
  end

  test "reproduces the live CORE_FACTOR reading (3 bays, rods 0%, 2228 ppm)" do
    # Game read 116.75 on 2026-11-26.
    predicted = 1.1 * 3 * 100 * M.plant_gain(2228, 0, 0, true)
    assert_in_delta predicted, 116.75, 5
  end

  test "xenon weighs more on Advanced" do
    assert_in_delta M.xenon_factor(20, true), 0.68, 1.0e-9
    assert_in_delta M.xenon_factor(20, false), 0.75, 1.0e-9
    assert M.xenon_factor(80, true) == 0.0
  end

  test "iodine only absorbs on simplified" do
    assert M.iodine_factor(50, true) == 1.0
    assert_in_delta M.iodine_factor(50, false), 0.75, 1.0e-9
  end

  test "committed xenon counts iodine on hand" do
    assert_in_delta M.committed_xenon(5, 10, true, 2000), 15.5, 1.0e-9
    # Simplified: boron trims the yield, floored at half.
    assert_in_delta M.committed_xenon(5, 10, false, 2000), 5 + 10 * 0.6, 1.0e-9
    assert_in_delta M.committed_xenon(5, 10, false, 9000), 5 + 10 * 0.375, 1.0e-9
  end

  test "Advanced chemistry wear bottoms out at the operative 1000 ppm" do
    assert M.chemistry_wear_factor(1000, true) == 0.4
    assert M.chemistry_wear_factor(0, true) == 0.8
    assert M.chemistry_wear_factor(2000, true) == 0.8
    assert_in_delta M.chemistry_wear_factor(1640, true), 0.656, 1.0e-9
    # Simplified is flat until far from operative.
    assert M.chemistry_wear_factor(2400, false) == 0.4
  end

  test "primary pump SCRAM line" do
    assert M.primary_scram_speed(true) == 20.0
    assert M.primary_scram_speed(false) == 15.0
  end
end
