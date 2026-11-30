defmodule AutoNuke.CoreModel do
  @moduledoc """
  The game's own core formulas, as pure functions.

  Everything here was read out of the decompiled game
  (`Nucleares_Data/Managed/Assembly-CSharp.dll`, build of 2026-11-25,
  decompiled with ilspycmd). Citations are `File.cs:line` in that
  decompile, so a future game update can be re-checked against them.
  If the game changes, fix the formula here; operators call these
  rather than hard-coding the physics.

  ## Two physics models

  Difficulty picks the model (`CConfiguracion.cs:1183`):
  Apprentice/Easy/Normal run the "simplified" one, Advanced the full
  one. Read it from `AutoNuke.API.Misc.advanced?/0` (`GAME_DIFFICULTY`).
  Most functions below take that `advanced?` flag.

  ## Reactivity (CMotorReactor.cs:2472-2508)

  There is no k-eff. Every fission cycle (10 per game minute, at any
  sim speed) each loaded bay contributes roughly

      particles_i = (100 * fuel_fraction_i - 1.04 * rods_i%) * M * B * X * I

  and `CORE_FACTOR` (the game's `CalorGenerado`, WebServer.cs:888) is
  about 1.1 * sum(particles_i). M is moderation (water share of the
  core, ~1 when full); B, X, I are below. All of it is linear in rods
  and multiplicative in chemistry, and it takes effect the same cycle —
  only *temperature* lags. Live check (3 bays, rods 0%, 2228 ppm):
  predicted CORE_FACTOR ~119, game read 116.75.

  Rod position: 100 = fully inserted (BarraDeControl.cs:392).

  `CORE_STATE_CRITICALITY` is NOT reactivity: it is a 20-sample average
  of core-temperature change, -5 before critical mass, clamped to ±5
  (CMotorReactor.cs:3933). `CORE_CRITICAL_MASS_REACHED` only means
  average fuel temperature has reached 10% of CORE_TEMP_MAX
  (CMotorReactor.cs:3134-3142).

  ## Xenon (CMotorReactor.cs:3971-4103)

  Iodine and xenon are discrete per-minute batches with fixed
  lifetimes — literal timestamps, not exponential decay:

    * Each cycle, iodine += heat * 1.0 (0.75 on Apprentice/Easy).
      "heat" is `CORE_FACTOR` on simplified, `particles * 0.0032`
      (≈ CORE_FACTOR * 0.0029) on Advanced (CMotorReactor.cs:3791,
      CalibracionNucleo.cs:175). Simplified also subtracts ppm/7200.
    * Power spike: if heat jumps by more than 0.5 per cycle (Advanced:
      0.2 of its much smaller heat unit), iodine runs 2.5x for 5 game
      minutes (CMotorReactor.cs:3760, 3985).
    * Iodine lives 360 min (Advanced: random 240-600 per batch), then
      becomes xenon * random 0.7|0.8 * 1.4 on Advanced (CalibracionNucleo.cs:86-100, 155).
      Fuel above 420 °C shaves 0.5%/°C off that, floor 0.5.
      Simplified only: boron also cuts it by ppm * 1e-4, floor 0.5.
    * Xenon lives 540 min (Advanced: random 720-1680 per batch).
    * Advanced only: every minute a fraction 0.0055 * heat of all xenon
      burns off — proportional to *current* power (CalibracionNucleo.cs:165).

  API: `CORE_XENON_CUMULATIVE` / `CORE_IODINE_CUMULATIVE` are inventory
  * 100 / 18000 (WebServer.cs:892-894, CMotorReactor.cs:3312) — same
  scale, so iodine on hand converts ~1:1 into future xenon.
  `CORE_IODINE_GENERATION` is a 10-cycle average of iodine per cycle;
  `CORE_XENON_GENERATION` is gross xenon per minute-batch.

  Consequences for control:

    * Boron does nothing to iodine or xenon on Advanced.
    * On Advanced, xenon is mild at steady power (a few %) because burn
      scales with power. Cutting power hard is what hurts: burn drops at
      once while hours of already-made iodine keep arriving, so xenon
      builds after a power reduction [inferred from the formulas].
    * On simplified there is no burn: xenon holds ~6 h after a trip,
      then fades out by ~15 h.

  ## Wear (CMotorReactor.cs:3891-3897, CalibracionNucleo.cs:131-145)

  Core wear per game hour = fuel temp / operating temp (capped at 1)
  times a chemistry factor, lowest (0.4) when boron sits at the
  operative 1000 ppm and pH 8 — see `chemistry_wear_factor/2`.
  """

  # CConfiguracion.cs:4923 — ppm at which boron absorbs everything.
  @boron_full_absorption 3500.0
  # CConfiguracion.cs:4925 — the wear-neutral boron level.
  @boron_operative 1000.0

  @doc """
  Fraction of fission boron lets through (GetFactorDeAbsorcion,
  CMotorReactor.cs:9294). Linear; zero at 3500 ppm — it does not
  saturate. Assumes pH within 1 of 8 (otherwise boron loses up to 20%
  of its strength).
  """
  def boron_factor(ppm), do: 1.0 - clamp(ppm / @boron_full_absorption, 0.0, 1.0)

  @doc "Wear-neutral boron level (CConfiguracion.cs:4925)."
  def boron_operative, do: @boron_operative

  @doc "Reactivity weight of xenon % (CalibracionNucleo.cs:67)."
  def xenon_weight(true = _advanced?), do: 1.6
  def xenon_weight(false), do: 1.25

  @doc """
  Fraction of fission xenon lets through (FactorAbsorcionPorXenon,
  CMotorReactor.cs:3290). `xenon` is CORE_XENON_CUMULATIVE.
  """
  def xenon_factor(xenon, advanced?),
    do: clamp(1.0 - xenon_weight(advanced?) * xenon / 100, 0.0, 1.0)

  @doc """
  Fraction of fission iodine lets through (CalibracionNucleo.cs:76):
  iodine absorbs only on simplified.
  """
  def iodine_factor(_iodine, true = _advanced?), do: 1.0
  def iodine_factor(iodine, false), do: clamp(1.0 - 0.5 * iodine / 100, 0.0, 1.0)

  @doc """
  Chemical part of the rods' leverage: how much a 1% rod move changes
  CORE_FACTOR scales with this (B * X * I). It swings ~12x between
  1000 and 3300 ppm, which is why fixed PID gains hunt.
  """
  def plant_gain(ppm, xenon, iodine, advanced?) do
    boron_factor(ppm) * xenon_factor(xenon, advanced?) * iodine_factor(iodine, advanced?)
  end

  @doc """
  Average xenon one unit of iodine on hand will turn into
  (CMotorReactor.cs:4022-4036, ignoring the >420 °C fuel reduction):
  0.75 average yield, x1.4 on Advanced, x boron cut on simplified.
  """
  def xenon_per_iodine(true = _advanced?, _ppm), do: 0.75 * 1.4

  def xenon_per_iodine(false, ppm),
    do: 0.75 * clamp(1.0 - ppm * 1.0e-4, 0.5, 1.0)

  @doc """
  Xenon already committed: what's here plus what the iodine on hand
  will become. An upper bound on the coming peak — it ignores decay and
  (on Advanced) burn-off in the meantime.
  """
  def committed_xenon(xenon, iodine, advanced?, ppm),
    do: xenon + iodine * xenon_per_iodine(advanced?, ppm)

  @doc """
  Chemistry multiplier on core wear (CalibracionNucleo.cs:131), pH
  assumed at 8. Advanced: 0.4 at 1000 ppm, rising to the 0.8 cap at
  0 and 2000 ppm. Simplified: flat 0.4 out to ~2600 ppm.
  """
  def chemistry_wear_factor(ppm, true = _advanced?),
    do: clamp(0.4 + 0.4 * abs(ppm - @boron_operative) / @boron_operative, 0.4, 0.8)

  def chemistry_wear_factor(ppm, false),
    do: clamp(abs(ppm - @boron_operative) / @boron_operative / 4, 0.4, 0.8)

  @doc """
  Primary pump speed below which the game wants a SCRAM while fission
  is active (EstatusReactor.cs:91, CMotorReactor.cs:10324). Checked
  against the fastest primary pump's `COOLANT_CORE_CIRCULATION_PUMP_n_SPEED`,
  which is already scaled by pump integrity (BombaDeAgua.cs:1063).
  """
  def primary_scram_speed(true = _advanced?), do: 20.0
  def primary_scram_speed(false), do: 15.0

  defp clamp(v, lo, hi), do: v |> max(lo) |> min(hi)
end
