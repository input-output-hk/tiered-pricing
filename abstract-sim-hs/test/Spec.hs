module Main (main) where

import Actor (Actor (..), ActorId (..), ActorType (..), LaneLatencyEstimate (..), SubmissionEnv (..), resubmitTransaction)
import Block (BlockSummary (..), BlockUsage (..), EbId (..), InclusionPoint (..), RbSelectionMode (..), selectRbTxs)
import Config (SimConfig (..))
import Control.Exception (ErrorCall, evaluate, finally, try)
import Control.Monad (unless)
import Control.Monad.Reader (runReaderT)
import Control.Monad.State.Strict (runState)
import Curve (curvesDefault)
import Data.Aeson (eitherDecode)
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (toList)
import Data.List.NonEmpty (NonEmpty (..))
import Data.Sequence qualified as Seq
import Design (ControllerConfig (..), ControllerSignal (..), Design (..), Eip1559Controller (..), FeeSemantics (..), LaneStructure (..), PriorityPremiumScope (..), ReservationPolicy (..), SelectionPolicy (..), defaultDesign)
import Event (SimEvent (..))
import Load (BurstEffect (..), arrivalRateAt, severeCongestionLoad, tryBurstEffectAt)
import LoadProfile (LoadProfile (..), loadLoadProfile)
import Metrics.Accumulator (MetricsAcc (..), emptyMetricsAcc)
import Metrics.Price (PriceOscillation (..), PriceStability (..), priceOscillationFrom, priceStabilityFrom)
import Parser (parseDesign, parseSimConfig)
import Pricing (ControllerInput (..), InclusionPath (..), PriceUpdate (..), Prices (..), admissionRequiredFee, cheapestPathQuote, coversPath, coversProducerHeadroom, coversSomePath, feeStillValid, initialPrices, pathQuote, priceStepsAhead, quotedFee, realisedFee, requiredMaxFee, retentionWindow, specifiedAdmissionFee, updatePrices, worstCaseNextPrices)
import Resource (Bytes (..), ExUnits (..), Resources (..))
import Retry (noRetries)
import Run (RandomnessMode (..), Run (..), runWithSeed, runWithSeedToFile)
import Sim (SimSt (..), initSimStWithIndependentRngStreams, step, unSimM)
import Sweep (LoadOverride (..), SweepOverrides (..), SweepSpec (..), SweepVariant (..), applyOverrides, loadSweepSpec, parseSweepArgs)
import System.Directory (getTemporaryDirectory, removeFile)
import System.Exit (exitFailure)
import System.IO (hClose, openTempFile)
import System.Random (mkStdGen)
import Transaction (Demand (..), DemandId (..), Lane (..), Provenance (..), Script (..), Tx (..), TxBody (..), hash)
import Types (Duration (..), Lovelace (..), PerLane (..), SlotNo (..), Urgency (..), atLane)

main :: IO ()
main = do
  assertDesignFixture
  assertSimConfigFixture
  assertSweepFixture
  assertSweepLoadProfileOverride
  assertTracedAndUntracedMetricsEqual
  assertRetryRandomnessDoesNotPerturbExogenousInputs
  assertLiveConfigsParse
  assertLoadProfiles
  assertHeadroomInvariant
  assertWorstCaseNextPrices
  assertPriorityControllerReadsCurrentProduction
  assertCapacityWeightedControllerReadsCurrentProduction
  assertCertGatedControllerSamplesOnlyCertifiedEbs
  assertCertVoidWindowBackfillsVoidCapacity
  assertPriorityReservationWindowUsesRbEquivalentCapacity
  assertPriorityReservationWindowRetention
  assertCapacityWeightedWindowCountsCertifiedEbs
  assertCapacityWeightedWindowUsesExUnits
  assertPremiumScopeChargesByInclusionPoint
  assertCrossLaneFeeInversion
  assertStrictEbThresholdSelection
  assertPriceStabilityExcludesTransient
  assertNeverSettlingPriceNeverConverges
  assertEmptyPriceTraceHasNoStability
  assertEmptyPriceTraceHasNoOscillation
  assertMonotonePriceHasNoOscillation
  assertBurstRecoveryIsNotCompletedOscillation
  assertRepeatedReversalCountsAsOscillation
  assertOscillationIgnoresDeadbandMoves
  assertOscillationAggregatesAcrossLanes
  assertSingleLaneActorHasReservationPrice
  assertActorsPriceTheSignedFee
  assertInclusionPointMempoolChecks

{- The JSON under test/fixtures/ is test-owned data, frozen independently of
config/, which is free to change with whatever experiment is being run. Only
the fixtures carry content assertions.
-}
assertDesignFixture :: IO ()
assertDesignFixture = do
  bytes <- BL.readFile "test/fixtures/design.json"
  case eitherDecode bytes of
    Left err -> do
      putStrLn ("failed to parse design fixture: " <> err)
      exitFailure
    Right actual ->
      assertEqual "design fixture decode" defaultDesign actual
  actualDesign <- parseDesign "test/fixtures/design.json"
  assertEqual "design fixture file parser" defaultDesign actualDesign

assertSimConfigFixture :: IO ()
assertSimConfigFixture = do
  actualConfig <- parseSimConfig "test/fixtures/sim-config.json"
  assertEqual "sim config fixture file parser" expectedFixtureSimConfig actualConfig

expectedFixtureSimConfig :: SimConfig
expectedFixtureSimConfig =
  SimConfig
    { simConfigDesign = defaultDesign
    , simConfigCurves = curvesDefault
    , simConfigF = 0.05
    , simConfigD = 13
    , simConfigLoad = severeCongestionLoad
    , simConfigActors = fixtureActor 0 :| [fixtureActor 1]
    , simConfigRbTxBytesCap = 90_112
    , simConfigRbExUnitsCap = 96_991_334
    , simConfigEbTxBytesCap = 12_000_000
    , simConfigEbStructureBytesCap = 512_000
    , simConfigEbExUnitsCap = 9_499_133_448
    , simConfigMempoolBytesCap = 24_000_000
    , simConfigAdmissionHeadroomUpdates = 1
    , simConfigLaneLatencyEstimate =
        LaneLatencyEstimate
          { expectedStandardLatency = Duration 50
          , expectedPriorityLatency = Duration 25
          }
    , simConfigPriceConvergenceBandPct = 0.05
    , simConfigRetryPolicy = noRetries
    }

fixtureActor :: Int -> Actor
fixtureActor i =
  Actor
    { _actorId = ActorId i
    , actorType = Honest
    , actorFeeBuffer = 2.0
    , actorMinValueFeeMultiple = 1.0
    , actorValueMultiplier = 1.0
    , actorUrgencyMultiplier = 1.0
    }

assertSweepFixture :: IO ()
assertSweepFixture = do
  spec <- loadSweepSpec "test/fixtures/sweep.json"
  assertEqual "sweep fixture" expectedFixtureSweep spec

expectedFixtureSweep :: SweepSpec
expectedFixtureSweep =
  SweepSpec
    { sweepDescription = Just "fixture"
    , sweepSeedStart = 0
    , sweepSeeds = 3
    , sweepSlots = 500
    , sweepOutDir = "/tmp/fixture-sweep"
    , sweepLoadOverride = Just (LoadPreset "low")
    , sweepSummaryOnly = False
    , sweepRandomnessMode = SharedRandomness
    , sweepVariants =
        [ SweepVariant "a" "test/fixtures/sim-config.json"
        , SweepVariant "b" "test/fixtures/sim-config.json"
        ]
    }

assertSweepLoadProfileOverride :: IO ()
assertSweepLoadProfileOverride = do
  let profilePath = "config/loads/eb-capacity-stress.json"
      overrides = SweepOverrides Nothing Nothing Nothing Nothing (Just (LoadProfileFile profilePath)) False
  assertEqual
    "load profile command-line argument"
    (Right ("config/sweeps/mechanisms.json", overrides))
    (parseSweepArgs ["config/sweeps/mechanisms.json", "--load-profile", profilePath])
  assertEqual
    "load profile applied to sweep spec"
    (Just (LoadProfileFile profilePath))
    (applyOverrides overrides expectedFixtureSweep).sweepLoadOverride
  let presetOverrides = SweepOverrides Nothing Nothing Nothing Nothing (Just (LoadPreset "low")) False
  assertEqual
    "load preset command-line argument"
    (Right ("config/sweeps/mechanisms.json", presetOverrides))
    (parseSweepArgs ["config/sweeps/mechanisms.json", "--load", "low"])
  let summaryOnlyOverrides = SweepOverrides Nothing Nothing Nothing Nothing Nothing True
  assertEqual
    "summary-only command-line argument"
    (Right ("config/sweeps/mechanisms.json", summaryOnlyOverrides))
    (parseSweepArgs ["config/sweeps/mechanisms.json", "--summary-only"])
  assertTrue
    "summary-only applied to sweep spec"
    (applyOverrides summaryOnlyOverrides expectedFixtureSweep).sweepSummaryOnly
  let seedStartOverrides = SweepOverrides (Just 100) Nothing Nothing Nothing Nothing False
  assertEqual
    "seed-start command-line argument"
    (Right ("config/sweeps/mechanisms.json", seedStartOverrides))
    (parseSweepArgs ["config/sweeps/mechanisms.json", "--seed-start", "100"])
  assertEqual
    "seed-start applied to sweep spec"
    100
    (applyOverrides seedStartOverrides expectedFixtureSweep).sweepSeedStart

-- | Serialisation is an output concern only: suppressing it must not change
-- the event fold or any final metric for the same config, seed, and horizon.
assertTracedAndUntracedMetricsEqual :: IO ()
assertTracedAndUntracedMetricsEqual = do
  config <- parseSimConfig "test/fixtures/sim-config.json"
  untraced <- runWithSeed config 19 50
  tempDir <- getTemporaryDirectory
  (tracePath, traceHandle) <- openTempFile tempDir "abstract-sim-hs-test.events.jsonl"
  hClose traceHandle
  traced <-
    runWithSeedToFile config tracePath 19 50
      `finally` removeFile tracePath
  assertEqual
    "traced and summary-only runs produce identical metrics"
    traced._runResult
    untraced._runResult

-- | Retry failures are mechanism-dependent, while fresh demand and block
-- opportunities are experiment inputs. Advancing retry jitter must therefore
-- leave both exogenous streams unchanged for a matched seed. The one-byte
-- mempool makes every fresh transaction fail admission, so the right-hand run
-- genuinely consumes retry jitter while the no-retry run does not.
assertRetryRandomnessDoesNotPerturbExogenousInputs :: IO ()
assertRetryRandomnessDoesNotPerturbExogenousInputs = do
  retryConfig <- parseSimConfig "config/variants/flat-fee.json"
  let constrained = retryConfig{simConfigMempoolBytesCap = 1}
      noRetryConfig = constrained{simConfigRetryPolicy = noRetries}
      initial = initSimStWithIndependentRngStreams constrained (mkStdGen 431)
  retryDiverged <- compareSteps (30 :: Int) noRetryConfig constrained initial initial False
  assertTrue "retry fixture consumes mechanism-dependent jitter" retryDiverged
 where
  compareSteps 0 _ _ _ _ retryDiverged = pure retryDiverged
  compareSteps remaining leftConfig rightConfig leftState rightState retryDiverged = do
    let (leftEvents, leftState') = runOne leftConfig leftState
        (rightEvents, rightState') = runOne rightConfig rightState
    assertEqual
      "retry policy does not change sampled fresh demand"
      (freshDemandProjection leftEvents)
      (freshDemandProjection rightEvents)
    assertEqual
      "retry policy does not change ranking-block opportunities"
      (rankingBlockSlots leftEvents)
      (rankingBlockSlots rightEvents)
    assertEqual
      "retry policy does not advance the fresh-demand RNG"
      (show leftState'._simFreshDemandRng)
      (show rightState'._simFreshDemandRng)
    assertEqual
      "retry policy does not advance the block-production RNG"
      (show leftState'._simBlockProductionRng)
      (show rightState'._simBlockProductionRng)
    compareSteps
      (remaining - 1)
      leftConfig
      rightConfig
      leftState'
      rightState'
      (retryDiverged || show leftState'._simRetryRng /= show rightState'._simRetryRng)

  runOne config state =
    runState (runReaderT (unSimM step) config) state

  freshDemandProjection events =
    [ ( slot
      , actorId
      , tx.txDemand.demandValue
      , tx.txDemand.demandUrgency
      , tx.txDemand.demandSize
      , tx.txDemand.demandScript._scriptSize
      , tx.txDemand.demandScript._scriptExUnits
      )
    | TxSubmitted slot actorId tx <- toList events
    , tx.txProvenance == FreshDemand
    ]

  rankingBlockSlots events =
    [ slot
    | BlockProduced slot summary <- toList events
    , case summary of
        RbPraos{} -> True
        RbCertifying{} -> True
        _ -> False
    ]

{- The live configs are not generally content-asserted — only that they still
parse, that the mechanism set remains complete, and that selecting a workload
at run time has not mutated their embedded historical load.
-}
assertLiveConfigsParse :: IO ()
assertLiveConfigsParse = do
  _ <- parseDesign "config/default-design.json"
  defaultConfig <- parseSimConfig "config/default-sim-config.json"
  assertEqual "default config retains its original load" severeCongestionLoad defaultConfig.simConfigLoad
  sweepSpec <- loadSweepSpec "config/sweeps/example.json"
  mapM_ (parseSimConfig . (.variantConfig)) sweepSpec.sweepVariants
  inversionSmoke <- loadSweepSpec "config/sweeps/cross-lane-inversion-smoke.json"
  assertTrue "cross-lane smoke is summary-only" inversionSmoke.sweepSummaryOnly
  assertEqual "cross-lane smoke uses ten paired seeds" 10 inversionSmoke.sweepSeeds
  mapM_ (parseSimConfig . (.variantConfig)) inversionSmoke.sweepVariants
  inversionD16Smoke <- loadSweepSpec "config/sweeps/cross-lane-inversion-smoke-d16.json"
  assertTrue "D16 cross-lane smoke is summary-only" inversionD16Smoke.sweepSummaryOnly
  assertEqual "D16 cross-lane smoke uses ten paired seeds" 10 inversionD16Smoke.sweepSeeds
  assertEqual "D16 cross-lane smoke has one corrected candidate" 1 (length inversionD16Smoke.sweepVariants)
  mapM_ (parseSimConfig . (.variantConfig)) inversionD16Smoke.sweepVariants
  canonicalFinalSmoke <- loadSweepSpec "config/sweeps/canonical-final-smoke.json"
  assertTrue "canonical final smoke is summary-only" canonicalFinalSmoke.sweepSummaryOnly
  assertEqual
    "archived-reference smoke preserves the shared RNG sequence"
    SharedRandomness
    canonicalFinalSmoke.sweepRandomnessMode
  assertEqual "canonical final smoke uses ten paired seeds" 10 canonicalFinalSmoke.sweepSeeds
  assertEqual "canonical final smoke has one integrated candidate" 1 (length canonicalFinalSmoke.sweepVariants)
  assertEqual
    "canonical final smoke points at the designated recommendation"
    ["config/variants/trickle-aging/thr-k10.json"]
    (map (.variantConfig) canonicalFinalSmoke.sweepVariants)
  mapM_ (parseSimConfig . (.variantConfig)) canonicalFinalSmoke.sweepVariants
  canonicalHeadlines <- loadSweepSpec "config/sweeps/canonical-headlines.json"
  assertTrue "canonical headline refresh is summary-only" canonicalHeadlines.sweepSummaryOnly
  assertEqual "canonical headline refresh uses ten paired seeds" 10 canonicalHeadlines.sweepSeeds
  assertEqual "canonical headline refresh uses 2,000 slots" 2_000 canonicalHeadlines.sweepSlots
  assertEqual
    "canonical headline refresh isolates exogenous randomness"
    IndependentRandomness
    canonicalHeadlines.sweepRandomnessMode
  assertEqual
    "canonical headline refresh pairs a fresh control with the recommendation"
    [ "config/variants/flat-fee.json"
    , "config/variants/trickle-aging/thr-k10.json"
    ]
    (map (.variantConfig) canonicalHeadlines.sweepVariants)
  mapM_ (parseSimConfig . (.variantConfig)) canonicalHeadlines.sweepVariants
  defaultThresholdAblation <- loadSweepSpec "config/sweeps/default-threshold-ablation.json"
  assertTrue "default threshold ablation is summary-only" defaultThresholdAblation.sweepSummaryOnly
  assertEqual "default threshold ablation uses 100 paired seeds" 100 defaultThresholdAblation.sweepSeeds
  assertEqual "default threshold ablation uses 2,000 slots" 2_000 defaultThresholdAblation.sweepSlots
  assertEqual
    "default threshold ablation isolates exogenous randomness"
    IndependentRandomness
    defaultThresholdAblation.sweepRandomnessMode
  assertEqual
    "default threshold ablation changes only the threshold around D16/K10"
    [ "config/variants/default-threshold/threshold-1.json"
    , "config/variants/default-threshold/threshold-quarter-rb.json"
    , "config/variants/trickle-aging/thr-k10.json"
    , "config/variants/default-threshold/threshold-three-quarter-rb.json"
    ]
    (map (.variantConfig) defaultThresholdAblation.sweepVariants)
  mapM_ (parseSimConfig . (.variantConfig)) defaultThresholdAblation.sweepVariants
  standardTargetScreen <- loadSweepSpec "config/sweeps/standard-target-screen.json"
  assertTrue "standard-target screen is summary-only" standardTargetScreen.sweepSummaryOnly
  assertEqual "standard-target screen starts at seed zero" 0 standardTargetScreen.sweepSeedStart
  assertEqual "standard-target screen uses 100 paired seeds" 100 standardTargetScreen.sweepSeeds
  assertEqual "standard-target screen uses 2,000 slots" 2_000 standardTargetScreen.sweepSlots
  assertEqual
    "standard-target screen isolates exogenous randomness"
    IndependentRandomness
    standardTargetScreen.sweepRandomnessMode
  assertEqual
    "standard-target screen contains the census, controls, and independent target arms"
    [ "demand-census"
    , "flat-fee"
    , "canonical-s50-u50"
    , "priority-only-u50"
    , "s625-u50"
    , "s75-u50"
    , "s875-u50"
    ]
    (map (.variantName) standardTargetScreen.sweepVariants)
  mapM_ (parseSimConfig . (.variantConfig)) standardTargetScreen.sweepVariants
  mechanisms <- loadSweepSpec "config/sweeps/mechanisms.json"
  assertEqual
    "mechanism sweep covers controls, phase-2 candidates, and windowed-priority companions"
    [ "flat-fee"
    , "single-lane-eip1559"
    , "priority-only-reserved"
    , "priority-only-open"
    , "both-dynamic-reserved"
    , "both-dynamic-open"
    , "priority-only-reserved-window3"
    , "priority-only-open-window3"
    , "both-dynamic-reserved-window3"
    , "both-dynamic-open-window3"
    , "priority-only-reserved-windowed"
    , "priority-only-strict-threshold-rb2-windowed"
    , "both-dynamic-strict-threshold-rb2-windowed"
    , "priority-only-open-windowed"
    , "both-dynamic-reserved-windowed"
    , "both-dynamic-open-windowed"
    , "priority-only-reserved-window10"
    , "priority-only-open-window10"
    , "both-dynamic-reserved-window10"
    , "both-dynamic-open-window10"
    , "priority-only-reserved-window20"
    , "priority-only-open-window20"
    , "both-dynamic-reserved-window20"
    , "both-dynamic-open-window20"
    ]
    (fmap (.variantName) mechanisms.sweepVariants)
  mechanismConfigs <- traverse (parseSimConfig . (.variantConfig)) mechanisms.sweepVariants
  assertTrue
    "mechanism configs retain their original load"
    (all ((== severeCongestionLoad) . (.simConfigLoad)) mechanismConfigs)

assertLoadProfiles :: IO ()
assertLoadProfiles = do
  severe <- loadLoadProfile "config/loads/severe-congestion.json"
  assertEqual "severe-congestion profile name" "severe-congestion" severe.loadProfileName
  assertEqual
    "standalone severe-congestion profile matches the embedded preset"
    severeCongestionLoad
    severe.loadProfileProcess
  profile <- loadLoadProfile "config/loads/eb-capacity-stress.json"
  assertEqual "EB capacity stress profile name" "eb-capacity-stress" profile.loadProfileName
  let process = profile.loadProfileProcess
  assertEqual
    "EB capacity stress phase rates"
    [40, 40, 320, 320, 20, 20, 400, 400, 20, 20, 320, 320, 20, 20, 400, 400, 40, 40]
    (arrivalRateAt process . SlotNo <$> boundarySamples)
  assertEqual
    "EB capacity stress rate after the 2,000-slot experiment"
    0
    (arrivalRateAt process (SlotNo 2_000))
  assertEqual
    "EB capacity stress phases do not alter value or urgency mix"
    (Just (BurstEffect 1 1))
    (tryBurstEffectAt process (SlotNo 650))
 where
  boundarySamples =
    [ 0
    , 199
    , 200
    , 449
    , 450
    , 649
    , 650
    , 899
    , 900
    , 1_099
    , 1_100
    , 1_349
    , 1_350
    , 1_549
    , 1_550
    , 1_799
    , 1_800
    , 1_999
    ]

{- | The design's central safety argument, as code: the admission fee is
monotone in the headroom horizon, and a tx admitted with a horizon of one
worst-case controller step satisfies the EB producer-headroom bound at the
same prices ('Pricing.coversProducerHeadroom').
-}
assertHeadroomInvariant :: IO ()
assertHeadroomInvariant = do
  let controllers = defaultDesign.designControllers
      prices = initialPrices defaultDesign
      scopesUnderTest = [PremiumEverywhere, PremiumRbOnly]
      semanticsUnderTest =
        [ FixedFee
        , Eip1559
        , HonourSubmissionQuoteFor (Duration 20)
        ]
  sequence_
    [ assertTrue
        ("admission fee monotone in headroom: " <> show scope <> ", " <> show semantics <> ", lane " <> show lane <> ", n=" <> show n)
        ( admissionRequiredFee controllers n scope semantics prices (testTx lane)
            <= admissionRequiredFee controllers (n + 1) scope semantics prices (testTx lane)
        )
    | scope <- scopesUnderTest
    , semantics <- semanticsUnderTest
    , lane <- [Standard, Priority]
    , n <- [0 .. 5]
    ]
  sequence_
    [ assertTrue
        ("admission at horizon 1 implies producer headroom: " <> show scope <> ", " <> show semantics <> ", lane " <> show lane)
        ( let admitted = withFee (admissionRequiredFee controllers 1 scope semantics prices (testTx lane)) (testTx lane)
           in coversProducerHeadroom controllers scope semantics prices admitted
        )
    | scope <- scopesUnderTest
    , semantics <- semanticsUnderTest
    , lane <- [Standard, Priority]
    ]

assertWorstCaseNextPrices :: IO ()
assertWorstCaseNextPrices = do
  let controllerFor signal target denominator =
        Eip1559Controller
          { controllerTargetUtilisation = target
          , controllerMaxChangeDenominator = denominator
          , controllerInitialCoefficient = 1
          , controllerSignal = signal
          }
      controller = controllerFor (CapacityWeightedWindow 1)
      controllers standard priority multiplier floorCoeff =
        ControllerConfig
          { laneControllers = PerLane standard priority
          , multiplierFloor = multiplier
          , absoluteCoeffFloor = floorCoeff
          , headroomLegacyFloor = True
          }
      input standardUsed priorityUsed =
        ControllerInput
          { recentBlocks = Seq.singleton block
          , currentProduction = Seq.singleton block
          }
       where
        capacity = Resources{resBytes = Bytes 100, resExUnits = ExUnits 100}
        used n = Resources{resBytes = Bytes n, resExUnits = ExUnits n}
        block =
          RbPraos
            []
            BlockUsage
              { usageCapacity = capacity
              , usageUsed = used (standardUsed + priorityUsed)
              , usageLanes = PerLane (used standardUsed) (used priorityUsed)
              , usageSignalCapacity = capacity
              }
      noFloor =
        ControllerConfig
          { laneControllers =
              PerLane
                { perStandard = Just (controller 0.25 8)
                , perPriority = Just (controller 0.75 8)
                }
          , multiplierFloor = Nothing
          , absoluteCoeffFloor = 0
          , headroomLegacyFloor = True
          }
      withMultiplierFloor =
        noFloor
          { multiplierFloor = Just 10
          }
      withFasterPriorityFloor =
        withMultiplierFloor
          { laneControllers =
              PerLane
                { perStandard = Just (controller 0.75 8)
                , perPriority = Just (controller 0.25 8)
                }
          }
      clamped target denominator =
        noFloor
          { laneControllers =
              PerLane
                { perStandard = Just (controller target denominator)
                , perPriority = Nothing
                }
          }
  assertEqual
    "target below 0.5 uses the full upward bound while target above 0.5 preserves legacy headroom"
    (Prices (PerLane 11 18))
    (worstCaseNextPrices noFloor (Prices (PerLane 8 16)))
  assertEqual
    "without the legacy floor, target above 0.5 uses the pure upward step and target below 0.5 is unchanged"
    (Prices (PerLane 11 (16 * (1 + (1 - 0.75) / 0.75 / 8))))
    (worstCaseNextPrices noFloor{headroomLegacyFloor = False} (Prices (PerLane 8 16)))
  assertEqual
    "worst-case bound propagates a faster standard lane through the multiplier floor"
    (Prices (PerLane 11 110))
    (worstCaseNextPrices withMultiplierFloor (Prices (PerLane 8 1)))
  assertEqual
    "worst-case bound applies the multiplier floor before scaling the priority lane"
    (Prices (PerLane 9 110))
    (worstCaseNextPrices withFasterPriorityFloor (Prices (PerLane 8 1)))
  assertEqual
    "worst-case bound uses the controller target and denominator clamps"
    (worstCaseNextPrices (clamped 0.000_001 1) (Prices (PerLane 1 1)))
    (worstCaseNextPrices (clamped 0 0) (Prices (PerLane 1 1)))
  let endpointCases =
        [ ( "capacity-window standard target " <> show target <> ", utilisation " <> show utilisation
          , controllers (Just (controller target 8)) Nothing Nothing 0
          , input utilisation 0
          , Prices (PerLane 8 16)
          )
        | target <- [0.25, 0.5, 0.75]
        , utilisation <- [0, 100]
        ]
          <> [ ( "per-block priority target " <> show target <> ", utilisation " <> show utilisation
               , controllers Nothing (Just (controllerFor PriorityReservationUtil target 8)) Nothing 0
               , input 0 utilisation
               , Prices (PerLane 8 16)
               )
             | target <- [0.25, 0.75]
             , utilisation <- [0, 100]
             ]
          <> [ ( "windowed priority target 0.5, utilisation " <> show utilisation
               , controllers Nothing (Just (controllerFor (PriorityReservationWindow 1) 0.5 8)) Nothing 0
               , input 0 utilisation
               , Prices (PerLane 8 16)
               )
             | utilisation <- [0, 100]
             ]
      floorCases =
        [ ( "multiplier floor couples the two updated lanes"
          , controllers
              (Just (controller 0.25 8))
              (Just (controllerFor PriorityReservationUtil 0.75 8))
              (Just 10)
              0
          , input 100 0
          , Prices (PerLane 8 1)
          )
        , ( "absolute floor is applied around a controlled-lane update"
          , controllers (Just (controller 0.5 8)) Nothing Nothing 10
          , input 0 0
          , Prices (PerLane 1 12)
          )
        , ( "absolute floor raises a lane without a controller"
          , controllers Nothing (Just (controllerFor PriorityReservationUtil 0.25 8)) Nothing 7
          , input 0 100
          , Prices (PerLane 1 8)
          )
        ]
  sequence_
    [ let (actual, _) = updatePrices config controllerInput prices
          upperBound = worstCaseNextPrices config prices
       in do
            assertTrue
              (label <> ": standard actual " <> show actual.laneCoeffs.perStandard <> " <= bound " <> show upperBound.laneCoeffs.perStandard)
              (actual.laneCoeffs.perStandard <= upperBound.laneCoeffs.perStandard)
            assertTrue
              (label <> ": priority actual " <> show actual.laneCoeffs.perPriority <> " <= bound " <> show upperBound.laneCoeffs.perPriority)
              (actual.laneCoeffs.perPriority <= upperBound.laneCoeffs.perPriority)
    | (label, config, controllerInput, prices) <- endpointCases <> floorCases
    ]

{- | The windowless priority signal must read this update's own block
production, not the retained history. Under a static-standard (priority-only)
design the retention window holds a single summary, so it can end at a
sample-less EB announcement; the controller must still see the certified
EB's partition fill from the current production rather than a phantom
mean [] = 0.
-}
assertPriorityControllerReadsCurrentProduction :: IO ()
assertPriorityControllerReadsCurrentProduction = do
  let reservation = Resources{resBytes = Bytes 90_112, resExUnits = ExUnits 96_991_334}
      ebCapacity = Resources{resBytes = Bytes 12_000_000, resExUnits = ExUnits 9_499_133_448}
      fullPriorityPartition =
        BlockUsage
          { usageCapacity = ebCapacity
          , usageUsed = Resources{resBytes = Bytes 90_112, resExUnits = ExUnits 0}
          , usageLanes =
              PerLane
                { perStandard = mempty
                , perPriority = Resources{resBytes = Bytes 90_112, resExUnits = ExUnits 0}
                }
          , usageSignalCapacity = reservation
          }
      emptyUsage =
        BlockUsage
          { usageCapacity = ebCapacity
          , usageUsed = mempty
          , usageLanes = pure mempty
          , usageSignalCapacity = reservation
          }
      priorityOnly =
        ControllerConfig
          { laneControllers =
              PerLane
                { perStandard = Nothing
                , perPriority =
                    Just
                      Eip1559Controller
                        { controllerTargetUtilisation = 0.50
                        , controllerMaxChangeDenominator = 8
                        , controllerInitialCoefficient = 16.0
                        , controllerSignal = PriorityReservationUtil
                        }
                }
          , multiplierFloor = Nothing
          , absoluteCoeffFloor = 1.0
          , headroomLegacyFloor = True
          }
      input =
        ControllerInput
          { recentBlocks = Seq.fromList [EbAnnounced (EbId 8) emptyUsage]
          , currentProduction =
              Seq.fromList
                [ RbCertifying (EbId 7)
                , EbCertified (EbId 7) fullPriorityPartition
                , EbAnnounced (EbId 8) emptyUsage
                ]
          }
      (newPrices, updates) = updatePrices priorityOnly input (Prices (PerLane 1.0 16.0))
  case updates of
    [update] -> do
      assertEqual "priority update lane" Priority update.priceUpdateLane
      assertEqual "priority update utilisation" 1.0 update.priceUpdateUtilisation
      assertEqual "priority update old coeff" 16.0 update.priceUpdateOldCoeff
      assertEqual "priority update new coeff" 18.0 update.priceUpdateNewCoeff
      assertEqual "priority coeff after update" 18.0 (atLane Priority newPrices.laneCoeffs)
    _ -> do
      putStrLn ("expected exactly one priority update, got " <> show (length updates))
      exitFailure

{- | The windowless standard signal aggregates this update's complete block
production. A certification update can end with a payload-free EB announcement,
so treating a one-summary history as "windowless" would hide the certified EB.
-}
assertCapacityWeightedControllerReadsCurrentProduction :: IO ()
assertCapacityWeightedControllerReadsCurrentProduction = do
  let ebCapacity = Resources{resBytes = Bytes 100, resExUnits = ExUnits 1_000}
      certifiedHalfStandard =
        BlockUsage
          { usageCapacity = ebCapacity
          , usageUsed = Resources{resBytes = Bytes 50, resExUnits = ExUnits 0}
          , usageLanes =
              PerLane
                { perStandard = Resources{resBytes = Bytes 50, resExUnits = ExUnits 0}
                , perPriority = mempty
                }
          , usageSignalCapacity = mempty
          }
      emptyUsage =
        BlockUsage
          { usageCapacity = ebCapacity
          , usageUsed = mempty
          , usageLanes = pure mempty
          , usageSignalCapacity = mempty
          }
      standardOnly =
        ControllerConfig
          { laneControllers =
              PerLane
                { perStandard =
                    Just
                      Eip1559Controller
                        { controllerTargetUtilisation = 0.50
                        , controllerMaxChangeDenominator = 8
                        , controllerInitialCoefficient = 1.0
                        , controllerSignal = CapacityWeightedUtil
                        }
                , perPriority = Nothing
                }
          , multiplierFloor = Nothing
          , absoluteCoeffFloor = 1.0
          , headroomLegacyFloor = True
          }
      input =
        ControllerInput
          { recentBlocks = Seq.fromList [EbAnnounced (EbId 8) emptyUsage]
          , currentProduction =
              Seq.fromList
                [ RbCertifying (EbId 7)
                , EbCertified (EbId 7) certifiedHalfStandard
                , EbAnnounced (EbId 8) emptyUsage
                ]
          }
      (newPrices, updates) = updatePrices standardOnly input (Prices (PerLane 8.0 1.0))
  case updates of
    [update] -> do
      assertEqual "capacity-util update lane" Standard update.priceUpdateLane
      assertEqual "capacity-util current-production utilisation" 0.5 update.priceUpdateUtilisation
      assertEqual "capacity-util ignores trailing announcement" 8.0 update.priceUpdateNewCoeff
      assertEqual "standard coeff after capacity-util update" 8.0 (atLane Standard newPrices.laneCoeffs)
    _ -> do
      putStrLn ("expected exactly one standard update, got " <> show (length updates))
      exitFailure

{- | The cert-gated signal is a sample-and-hold comparison arm: it must read
the certified EB's capacity-weighted utilisation when one is applied, and it
must leave the coefficient untouched — emitting no update — in every other
block production, where the instant signal would step the price.
-}
assertCertGatedControllerSamplesOnlyCertifiedEbs :: IO ()
assertCertGatedControllerSamplesOnlyCertifiedEbs = do
  let ebCapacity = Resources{resBytes = Bytes 100, resExUnits = ExUnits 1_000}
      certifiedHalfStandard =
        BlockUsage
          { usageCapacity = ebCapacity
          , usageUsed = Resources{resBytes = Bytes 50, resExUnits = ExUnits 0}
          , usageLanes =
              PerLane
                { perStandard = Resources{resBytes = Bytes 50, resExUnits = ExUnits 0}
                , perPriority = mempty
                }
          , usageSignalCapacity = mempty
          }
      rbCapacity = Resources{resBytes = Bytes 10, resExUnits = ExUnits 100}
      emptyRbUsage =
        BlockUsage
          { usageCapacity = rbCapacity
          , usageUsed = mempty
          , usageLanes = pure mempty
          , usageSignalCapacity = rbCapacity
          }
      standardOnly signal =
        ControllerConfig
          { laneControllers =
              PerLane
                { perStandard =
                    Just
                      Eip1559Controller
                        { controllerTargetUtilisation = 0.50
                        , controllerMaxChangeDenominator = 8
                        , controllerInitialCoefficient = 1.0
                        , controllerSignal = signal
                        }
                , perPriority = Nothing
                }
          , multiplierFloor = Nothing
          , absoluteCoeffFloor = 1.0
          , headroomLegacyFloor = True
          }
      certInput =
        ControllerInput
          { recentBlocks = Seq.empty
          , currentProduction =
              Seq.fromList
                [ RbCertifying (EbId 7)
                , EbCertified (EbId 7) certifiedHalfStandard
                ]
          }
      rbOnlyInput =
        ControllerInput
          { recentBlocks = Seq.empty
          , currentProduction = Seq.fromList [RbPraos [] emptyRbUsage]
          }
      prices = Prices (PerLane 8.0 1.0)
  case updatePrices (standardOnly CertGatedCapacityUtil) certInput prices of
    (newPrices, [update]) -> do
      assertEqual "cert-gated update lane" Standard update.priceUpdateLane
      assertEqual "cert-gated utilisation reads the certified EB" 0.5 update.priceUpdateUtilisation
      assertEqual "standard coeff after cert-gated update" 8.0 (atLane Standard newPrices.laneCoeffs)
    (_, updates) -> do
      putStrLn ("expected exactly one cert-gated update, got " <> show (length updates))
      exitFailure
  let (heldPrices, heldUpdates) =
        updatePrices (standardOnly CertGatedCapacityUtil) rbOnlyInput prices
      (instantPrices, _) =
        updatePrices (standardOnly CapacityWeightedUtil) rbOnlyInput prices
  assertEqual "cert-gated hold emits no update" 0 (length heldUpdates)
  assertEqual "cert-gated hold keeps the coefficient" 8.0 (atLane Standard heldPrices.laneCoeffs)
  assertEqual "instant signal steps where cert-gated holds" 7.0 (atLane Standard instantPrices.laneCoeffs)

{- | The cert-void window is 'CapacityWeightedWindow' with the no-cert
contribution replaced: a Praos RB must enter the window with the configured
void capacity instead of its own, while certified EBs, certificate-carrying
RBs, and announcements contribute exactly as in the recommended signal.
-}
assertCertVoidWindowBackfillsVoidCapacity :: IO ()
assertCertVoidWindowBackfillsVoidCapacity = do
  let ebCapacity = Resources{resBytes = Bytes 90, resExUnits = ExUnits 900}
      certifiedFullStandard =
        BlockUsage
          { usageCapacity = ebCapacity
          , usageUsed = Resources{resBytes = Bytes 90, resExUnits = ExUnits 0}
          , usageLanes =
              PerLane
                { perStandard = Resources{resBytes = Bytes 90, resExUnits = ExUnits 0}
                , perPriority = mempty
                }
          , usageSignalCapacity = mempty
          }
      rbCapacity = Resources{resBytes = Bytes 10, resExUnits = ExUnits 100}
      emptyRbUsage =
        BlockUsage
          { usageCapacity = rbCapacity
          , usageUsed = mempty
          , usageLanes = pure mempty
          , usageSignalCapacity = rbCapacity
          }
      standardOnly signal =
        ControllerConfig
          { laneControllers =
              PerLane
                { perStandard =
                    Just
                      Eip1559Controller
                        { controllerTargetUtilisation = 0.75
                        , controllerMaxChangeDenominator = 16
                        , controllerInitialCoefficient = 1.0
                        , controllerSignal = signal
                        }
                , perPriority = Nothing
                }
          , multiplierFloor = Nothing
          , absoluteCoeffFloor = 1.0
          , headroomLegacyFloor = True
          }
      history =
        Seq.fromList
          [ EbCertified (EbId 7) certifiedFullStandard
          , RbCertifying (EbId 7)
          , EbAnnounced (EbId 8) emptyRbUsage
          , RbPraos [] emptyRbUsage
          ]
      input =
        ControllerInput
          { recentBlocks = history
          , currentProduction = Seq.fromList [RbPraos [] emptyRbUsage]
          }
      prices = Prices (PerLane 8.0 1.0)
      -- void capacity 30 bytes: the full 90-byte EB plus one backfilled RB
      -- reads 90 / (90 + 30) = 0.75, exactly on target, so the coefficient
      -- holds; the recommended window reads 90 / (90 + 10) = 0.9 and steps up.
      voidSignal = CertVoidCapacityWindow 20 30 300
  case updatePrices (standardOnly voidSignal) input prices of
    (newPrices, [update]) -> do
      assertEqual "cert-void utilisation backfills the void capacity" 0.75 update.priceUpdateUtilisation
      assertEqual "cert-void on-target coeff holds" 8.0 (atLane Standard newPrices.laneCoeffs)
    (_, updates) -> do
      putStrLn ("expected exactly one cert-void update, got " <> show (length updates))
      exitFailure
  case updatePrices (standardOnly (CapacityWeightedWindow 20)) input prices of
    (_, [update]) ->
      assertEqual "recommended window reads the RB's own capacity" 0.9 update.priceUpdateUtilisation
    (_, updates) -> do
      putStrLn ("expected exactly one windowed update, got " <> show (length updates))
      exitFailure

assertPriorityReservationWindowUsesRbEquivalentCapacity :: IO ()
assertPriorityReservationWindowUsesRbEquivalentCapacity = do
  let reservation = Resources{resBytes = Bytes 100, resExUnits = ExUnits 1_000}
      ebCapacity = Resources{resBytes = Bytes 1_000, resExUnits = ExUnits 10_000}
      rbCapacity = reservation
      usage capacity priorityBytes priorityExUnits =
        BlockUsage
          { usageCapacity = capacity
          , usageUsed = Resources{resBytes = Bytes priorityBytes, resExUnits = ExUnits priorityExUnits}
          , usageLanes =
              PerLane
                { perStandard = mempty
                , perPriority = Resources{resBytes = Bytes priorityBytes, resExUnits = ExUnits priorityExUnits}
                }
          , usageSignalCapacity = reservation
          }
      priorityWindow =
        ControllerConfig
          { laneControllers =
              PerLane
                { perStandard = Nothing
                , perPriority =
                    Just
                      Eip1559Controller
                        { controllerTargetUtilisation = 0.50
                        , controllerMaxChangeDenominator = 8
                        , controllerInitialCoefficient = 2.0
                        , controllerSignal = PriorityReservationWindow 2
                        }
                }
          , multiplierFloor = Nothing
          , absoluteCoeffFloor = 1.0
          , headroomLegacyFloor = True
          }
      input =
        ControllerInput
          { recentBlocks =
              Seq.fromList
                [ RbPraos [] (usage rbCapacity 100 1_000)
                , EbAnnounced (EbId 1) (usage ebCapacity 100 1_000)
                , RbPraos [] (usage rbCapacity 25 0)
                , EbCertified (EbId 2) (usage ebCapacity 200 4_000)
                ]
          , currentProduction = mempty
          }
      (newPrices, updates) = updatePrices priorityWindow input (Prices (PerLane 1.0 8.0))
  case updates of
    [update] -> do
      assertEqual "priority-window update lane" Priority update.priceUpdateLane
      assertEqual "priority-window aggregate utilisation" 0.625 update.priceUpdateUtilisation
      assertEqual "priority-window new coeff" 8.25 update.priceUpdateNewCoeff
      assertEqual "priority coeff after window update" 8.25 (atLane Priority newPrices.laneCoeffs)
    _ -> do
      putStrLn ("expected exactly one priority update, got " <> show (length updates))
      exitFailure

assertPriorityReservationWindowRetention :: IO ()
assertPriorityReservationWindowRetention = do
  let priorityWindow =
        ControllerConfig
          { laneControllers =
              PerLane
                { perStandard = Nothing
                , perPriority =
                    Just
                      Eip1559Controller
                        { controllerTargetUtilisation = 0.50
                        , controllerMaxChangeDenominator = 8
                        , controllerInitialCoefficient = 2.0
                        , controllerSignal = PriorityReservationWindow 20
                        }
                }
          , multiplierFloor = Nothing
          , absoluteCoeffFloor = 1.0
          , headroomLegacyFloor = True
          }
  assertEqual "priority-reservation window retention" 60 (retentionWindow priorityWindow)

assertCapacityWeightedWindowCountsCertifiedEbs :: IO ()
assertCapacityWeightedWindowCountsCertifiedEbs = do
  let ebCapacity = Resources{resBytes = Bytes 100, resExUnits = ExUnits 1_000}
      announcedFullStandard =
        BlockUsage
          { usageCapacity = ebCapacity
          , usageUsed = Resources{resBytes = Bytes 100, resExUnits = ExUnits 0}
          , usageLanes =
              PerLane
                { perStandard = Resources{resBytes = Bytes 100, resExUnits = ExUnits 0}
                , perPriority = mempty
                }
          , usageSignalCapacity = mempty
          }
      certifiedHalfStandard =
        BlockUsage
          { usageCapacity = ebCapacity
          , usageUsed = Resources{resBytes = Bytes 50, resExUnits = ExUnits 0}
          , usageLanes =
              PerLane
                { perStandard = Resources{resBytes = Bytes 50, resExUnits = ExUnits 0}
                , perPriority = mempty
                }
          , usageSignalCapacity = mempty
          }
      standardOnly =
        ControllerConfig
          { laneControllers =
              PerLane
                { perStandard =
                    Just
                      Eip1559Controller
                        { controllerTargetUtilisation = 0.50
                        , controllerMaxChangeDenominator = 8
                        , controllerInitialCoefficient = 1.0
                        , controllerSignal = CapacityWeightedWindow 10
                        }
                , perPriority = Nothing
                }
          , multiplierFloor = Nothing
          , absoluteCoeffFloor = 1.0
          , headroomLegacyFloor = True
          }
      input =
        ControllerInput
          { recentBlocks =
              Seq.fromList
                [ EbAnnounced (EbId 1) announcedFullStandard
                , EbCertified (EbId 1) certifiedHalfStandard
                ]
          , currentProduction = mempty
          }
      (newPrices, updates) = updatePrices standardOnly input (Prices (PerLane 8.0 1.0))
  case updates of
    [update] -> do
      assertEqual "capacity-window update lane" Standard update.priceUpdateLane
      assertEqual "capacity-window certified EB utilisation" 0.5 update.priceUpdateUtilisation
      assertEqual "capacity-window ignores EB announcement" 8.0 update.priceUpdateNewCoeff
      assertEqual "standard coeff after capacity-window update" 8.0 (atLane Standard newPrices.laneCoeffs)
    _ -> do
      putStrLn ("expected exactly one standard update, got " <> show (length updates))
      exitFailure

assertCapacityWeightedWindowUsesExUnits :: IO ()
assertCapacityWeightedWindowUsesExUnits = do
  let ebCapacity = Resources{resBytes = Bytes 100, resExUnits = ExUnits 1_000}
      certifiedExUnitBound =
        BlockUsage
          { usageCapacity = ebCapacity
          , usageUsed = Resources{resBytes = Bytes 10, resExUnits = ExUnits 1_000}
          , usageLanes =
              PerLane
                { perStandard = Resources{resBytes = Bytes 10, resExUnits = ExUnits 1_000}
                , perPriority = mempty
                }
          , usageSignalCapacity = mempty
          }
      standardOnly =
        ControllerConfig
          { laneControllers =
              PerLane
                { perStandard =
                    Just
                      Eip1559Controller
                        { controllerTargetUtilisation = 0.50
                        , controllerMaxChangeDenominator = 8
                        , controllerInitialCoefficient = 1.0
                        , controllerSignal = CapacityWeightedWindow 10
                        }
                , perPriority = Nothing
                }
          , multiplierFloor = Nothing
          , absoluteCoeffFloor = 1.0
          , headroomLegacyFloor = True
          }
      input =
        ControllerInput
          { recentBlocks = Seq.fromList [EbCertified (EbId 1) certifiedExUnitBound]
          , currentProduction = mempty
          }
      (newPrices, updates) = updatePrices standardOnly input (Prices (PerLane 8.0 1.0))
  case updates of
    [update] -> do
      assertEqual "capacity-window update lane" Standard update.priceUpdateLane
      assertEqual "capacity-window ex-unit utilisation" 1.0 update.priceUpdateUtilisation
      assertEqual "capacity-window ex-units can bind" 9.0 update.priceUpdateNewCoeff
      assertEqual "standard coeff after ex-unit-bound update" 9.0 (atLane Standard newPrices.laneCoeffs)
    _ -> do
      putStrLn ("expected exactly one standard update, got " <> show (length updates))
      exitFailure

{- | The Giorgos design ('PremiumRbOnly'): the priority premium buys RB
inclusion specifically, so a priority tx landing in an EB is refunded down
to the standard quote. 'PremiumEverywhere' charges the posted lane's quote
regardless of inclusion point. The rb-only max-fee validity rule is tested
separately below; actual settlement stays inclusion-point-specific, and
non-refunding semantics ('FixedFee') are unaffected.
-}
assertPremiumScopeChargesByInclusionPoint :: IO ()
assertPremiumScopeChargesByInclusionPoint = do
  let prices = initialPrices defaultDesign
      posted = Lovelace 10_000_000
      priorityTx = withFee posted (testTx Priority)
      priorityQuote = quotedFee prices (testTx Priority)
      standardQuote = quotedFee prices (testTx Standard)
  assertTrue
    "fixture quotes are distinct (else this test asserts nothing)"
    (standardQuote < priorityQuote)
  assertEqual
    "everywhere: EB inclusion charges the posted lane's quote"
    priorityQuote
    (realisedFee PremiumEverywhere Eip1559 prices (IncludedInEb (EbId 0)) priorityTx)
  assertEqual
    "rb-only: EB inclusion refunds to the standard quote"
    standardQuote
    (realisedFee PremiumRbOnly Eip1559 prices (IncludedInEb (EbId 0)) priorityTx)
  assertEqual
    "rb-only: RB inclusion still charges the priority quote"
    priorityQuote
    (realisedFee PremiumRbOnly Eip1559 prices IncludedInRb priorityTx)
  assertEqual
    "rb-only: standard txs are unaffected"
    standardQuote
    (realisedFee PremiumRbOnly Eip1559 prices (IncludedInEb (EbId 0)) (withFee posted (testTx Standard)))
  assertEqual
    "rb-only: fixed-fee semantics still charge the posted fee in full"
    posted
    (realisedFee PremiumRbOnly FixedFee prices (IncludedInEb (EbId 0)) priorityTx)

{- | Independently controlled quotes may temporarily invert. An rb-only
priority transaction can land in either block type, so its max fee and the
wallet's priority decision must cover the larger quote while settlement
continues to charge the quote for the actual inclusion point.
-}
assertCrossLaneFeeInversion :: IO ()
assertCrossLaneFeeInversion = do
  let prices = Prices (PerLane 4.0 2.0)
      priorityTx = testTx Priority
      standardQuote = quotedFee prices (testTx Standard)
      priorityQuote = quotedFee prices priorityTx
      sufficientTx = withFee standardQuote priorityTx
      underfundedTx = withFee priorityQuote priorityTx
      controllers = defaultDesign.designControllers
      producerFee = admissionRequiredFee controllers 1 PremiumRbOnly Eip1559 prices priorityTx
      producerFundedTx = withFee producerFee priorityTx
      decisionDemand =
        priorityTx.txDemand
          { demandValue = Lovelace 500_000
          , demandUrgency = Linear 0
          }
      rbOnlyEnv = inversionEnv PremiumRbOnly prices
      everywhereEnv = inversionEnv PremiumEverywhere prices
      impatient = (fixtureActor 0){actorType = Impatient}
  assertTrue "inversion fixture has standard quote above priority" (standardQuote > priorityQuote)
  assertEqual
    "rb-only priority max fee covers both possible inclusion quotes"
    standardQuote
    (requiredMaxFee PremiumRbOnly prices priorityTx)
  assertEqual
    "everywhere priority max fee remains the priority quote"
    priorityQuote
    (requiredMaxFee PremiumEverywhere prices priorityTx)
  assertEqual
    "inversion applies to admission"
    standardQuote
    (admissionRequiredFee controllers 0 PremiumRbOnly Eip1559 prices priorityTx)
  assertTrue
    "priority-only cap is stale during an rb-only inversion"
    (not (feeStillValid PremiumRbOnly Eip1559 (SlotNo 0) prices underfundedTx))
  assertTrue
    "larger cap is current during an rb-only inversion"
    (feeStillValid PremiumRbOnly Eip1559 (SlotNo 0) prices sufficientTx)
  assertTrue
    "one-step max cap satisfies producer headroom"
    (coversProducerHeadroom controllers PremiumRbOnly Eip1559 prices producerFundedTx)
  assertEqual
    "rb-only EB settlement still charges the standard quote"
    standardQuote
    (realisedFee PremiumRbOnly Eip1559 prices (IncludedInEb (EbId 0)) sufficientTx)
  assertEqual
    "rb-only RB settlement still charges the priority quote"
    priorityQuote
    (realisedFee PremiumRbOnly Eip1559 prices IncludedInRb sufficientTx)
  case resubmitTransaction rbOnlyEnv FreshDemand 10 1.0 (fixtureActor 0) decisionDemand of
    Nothing -> pure ()
    Just _ -> do
      putStrLn "rb-only wallet did not apply the larger quote to its priority decision"
      exitFailure
  assertEqual
    "everywhere wallet may still choose priority at its own lower quote"
    (Just Priority)
    (fmap (.txLane) (resubmitTransaction everywhereEnv FreshDemand 11 1.0 (fixtureActor 0) decisionDemand))
  case resubmitTransaction rbOnlyEnv FreshDemand 12 1.0 impatient decisionDemand of
    Nothing -> do
      putStrLn "impatient inversion fixture unexpectedly declined to submit"
      exitFailure
    Just submitted -> do
      assertEqual "impatient inversion fixture chooses priority" Priority submitted.txLane
      assertEqual
        "rb-only wallet bases its posted cap on the larger quote"
        (twice standardQuote)
        submitted.txBody._txFee
  underfundedSettlement <-
    try (evaluate (realisedFee PremiumRbOnly Eip1559 prices (IncludedInEb (EbId 0)) underfundedTx))
      :: IO (Either ErrorCall Lovelace)
  case underfundedSettlement of
    Left _ -> pure ()
    Right fee -> do
      putStrLn ("underfunded EIP-1559 settlement silently returned " <> show fee)
      exitFailure
 where
  inversionEnv scope prices =
    SubmissionEnv
      { envLaneStructure = Two
      , envFeeSemantics = Eip1559
      , envPriorityPremiumScope = scope
      , envF = 0.05
      , envSlot = SlotNo 0
      , envPrices = prices
      , envLatency =
          LaneLatencyEstimate
            { expectedStandardLatency = Duration 50
            , expectedPriorityLatency = Duration 25
            }
      }
  twice (Lovelace amount) = Lovelace (2 * amount)

{- | The strict EB-threshold policy never produces a mixed RB: the RB is
priority-only even when the whole queue would fit, and the threshold gates
only the EB announcement (checked in the simulation, not in selection).
-}
assertStrictEbThresholdSelection :: IO ()
assertStrictEbThresholdSelection = do
  let capacity = Resources{resBytes = Bytes 1_000, resExUnits = ExUnits 10_000_000}
      reservation = PriorityReservationRbEbThreshold 1_000 500 Nothing
      priorityTx = withSize 400 (testTx Priority)
      standardTx = withSize 400 (testTx Standard)
      (selected, remaining, _, mode) =
        selectRbTxs Fifo reservation capacity (Seq.fromList [standardTx, priorityTx])
  assertEqual "strict EB-threshold always reserves the RB" ReservedRb mode
  assertTrue "strict EB-threshold RB contains only priority" (all ((== Priority) . (.txLane)) selected)
  assertEqual "strict EB-threshold leaves standard txs for the EB" 1 (length remaining)

{- Price stability is judged against the final (steady-state) coefficient:
the transient ramp must not count towards settled coefficient range, and a lane
whose price is out of band right up to its last update never converged. -}
assertPriceStabilityExcludesTransient :: IO ()
assertPriceStabilityExcludesTransient = do
  let stability =
        priceStabilityFrom 0.05 $
          priceChangesAcc
            [ (10, Standard, 1.0, 2.0)
            , (20, Standard, 2.0, 4.0)
            , (30, Standard, 4.0, 8.0)
            , (40, Standard, 8.0, 8.25)
            , (50, Standard, 8.25, 8.0)
            , (60, Standard, 8.0, 8.25)
            ]
  assertEqual
    "ramp-then-settle converges where the band is entered for good"
    (Just (Duration 30))
    stability.convergenceTime
  assertEqual
    "settled coefficient range covers the settled tail only"
    0.25
    stability.settledCoefficientRange

assertNeverSettlingPriceNeverConverges :: IO ()
assertNeverSettlingPriceNeverConverges = do
  let stability =
        priceStabilityFrom 0.05 $
          priceChangesAcc
            [ (10, Standard, 1.0, 2.0)
            , (20, Standard, 2.0, 4.0)
            , (30, Standard, 4.0, 8.0)
            , (40, Standard, 8.0, 8.25)
            , (10, Priority, 1.0, 9.0)
            , (20, Priority, 9.0, 1.0)
            , (30, Priority, 1.0, 9.0)
            , (40, Priority, 9.0, 1.0)
            , (50, Priority, 1.0, 9.0)
            ]
  assertEqual
    "one oscillating lane forces overall non-convergence"
    Nothing
    stability.convergenceTime
  assertEqual
    "a never-settling lane reports its full swing"
    8.0
    stability.settledCoefficientRange

assertEmptyPriceTraceHasNoStability :: IO ()
assertEmptyPriceTraceHasNoStability = do
  let stability = priceStabilityFrom 0.05 emptyMetricsAcc
  assertEqual "no price changes: no convergence" Nothing stability.convergenceTime
  assertEqual "no price changes: no settled coefficient range" 0.0 stability.settledCoefficientRange

assertEmptyPriceTraceHasNoOscillation :: IO ()
assertEmptyPriceTraceHasNoOscillation = do
  assertEqual
    "no price changes: no oscillation"
    (PriceOscillation 0 0 0 0)
    (priceOscillationFrom 0.05 emptyMetricsAcc)

assertMonotonePriceHasNoOscillation :: IO ()
assertMonotonePriceHasNoOscillation = do
  assertEqual
    "monotone ramp has no oscillation"
    (PriceOscillation 0 0 0 0)
    ( priceOscillationFrom 0.05 $
        priceChangesAcc
          [ (10, Standard, 1.0, 2.0)
          , (20, Standard, 2.0, 4.0)
          , (30, Standard, 4.0, 8.0)
          ]
    )

assertBurstRecoveryIsNotCompletedOscillation :: IO ()
assertBurstRecoveryIsNotCompletedOscillation = do
  let oscillation =
        priceOscillationFrom 0.05 $
          priceChangesAcc
            [ (10, Standard, 1.0, 2.0)
            , (20, Standard, 2.0, 1.0)
            ]
  assertEqual "burst/recovery reversal count" 1 oscillation.oscillationReversalCount
  assertEqual "burst/recovery has no completed cycle" 0 oscillation.oscillationCycleCount
  assertEqual "burst/recovery amplitude" 1.0 oscillation.maxOscillationAmplitude
  assertClose "burst/recovery excess travel" (2 * log 2) oscillation.oscillationExcessTravel

assertRepeatedReversalCountsAsOscillation :: IO ()
assertRepeatedReversalCountsAsOscillation = do
  let oscillation =
        priceOscillationFrom 0.05 $
          priceChangesAcc
            [ (10, Standard, 1.0, 2.0)
            , (20, Standard, 2.0, 1.0)
            , (30, Standard, 1.0, 2.0)
            ]
  assertEqual "up/down/up reversal count" 2 oscillation.oscillationReversalCount
  assertEqual "up/down/up completed cycle" 1 oscillation.oscillationCycleCount
  assertEqual "up/down/up amplitude" 1.0 oscillation.maxOscillationAmplitude
  assertClose "up/down/up excess travel" (2 * log 2) oscillation.oscillationExcessTravel

assertOscillationIgnoresDeadbandMoves :: IO ()
assertOscillationIgnoresDeadbandMoves = do
  assertEqual
    "deadband moves are ignored"
    (PriceOscillation 0 0 0 0)
    ( priceOscillationFrom 0.05 $
        priceChangesAcc
          [ (10, Standard, 1.0, 1.04)
          , (20, Standard, 1.04, 1.0)
          , (30, Standard, 1.0, 2.0)
          ]
    )

assertOscillationAggregatesAcrossLanes :: IO ()
assertOscillationAggregatesAcrossLanes = do
  let oscillation =
        priceOscillationFrom 0.05 $
          priceChangesAcc
            [ (10, Standard, 1.0, 2.0)
            , (20, Standard, 2.0, 1.0)
            , (30, Standard, 1.0, 2.0)
            , (10, Priority, 4.0, 2.0)
            , (20, Priority, 2.0, 4.0)
            , (30, Priority, 4.0, 2.0)
            ]
  assertEqual "multi-lane reversal count" 4 oscillation.oscillationReversalCount
  assertEqual "multi-lane cycle count" 2 oscillation.oscillationCycleCount
  assertEqual "multi-lane max amplitude" 2.0 oscillation.maxOscillationAmplitude

-- | The accumulator stores price changes newest-first.
priceChangesAcc :: [(Int, Lane, Double, Double)] -> MetricsAcc
priceChangesAcc changes =
  emptyMetricsAcc
    { accPriceChanges =
        [ ( SlotNo slot
          , PriceUpdate
              { priceUpdateLane = lane
              , priceUpdateOldCoeff = oldCoeff
              , priceUpdateNewCoeff = newCoeff
              , priceUpdateUtilisation = 0.5
              }
          )
        | (slot, lane, oldCoeff, newCoeff) <- reverse changes
        ]
    }

{- | A single-lane actor has a value-based reservation price: when the fee
exceeds what its transaction is worth, it declines to submit, exactly as the
two-lane lane choice does ('Actor.chooseLane'). Without this, single-lane
demand is price-inelastic and the EIP-1559 controller has nothing to push
against under congestion, so the base fee compounds without bound.
-}
assertSingleLaneActorHasReservationPrice :: IO ()
assertSingleLaneActorHasReservationPrice = do
  assertEqual
    "single-lane actor declines when the fee exceeds the tx value"
    Nothing
    (submittedLane (singleLaneEnvAt (Prices (PerLane 100.0 100.0))))
  assertEqual
    "single-lane actor submits when the value covers the fee"
    (Just Standard)
    (submittedLane (singleLaneEnvAt (Prices (PerLane 1.0 1.0))))
 where
  submittedLane env =
    fmap (.txLane) (resubmitTransaction env FreshDemand 1 1.2 (fixtureActor 0) reservationDemand)
  singleLaneEnvAt prices =
    SubmissionEnv
      { envLaneStructure = One
      , envFeeSemantics = Eip1559
      , envPriorityPremiumScope = PremiumEverywhere
      , envF = 0.05
      , envSlot = SlotNo 0
      , envPrices = prices
      , envLatency =
          LaneLatencyEstimate
            { expectedStandardLatency = Duration 50
            , expectedPriorityLatency = Duration 25
            }
      }
  reservationDemand =
    Demand
      { demandValue = Lovelace 1_000_000
      , demandUrgency = Exponential 0.04
      , demandSize = 500
      , demandScript = Script{_scriptSize = 0, _scriptExUnits = 0}
      }

assertActorsPriceTheSignedFee :: IO ()
assertActorsPriceTheSignedFee = do
  let prices = Prices (PerLane 1.0 2.0)
      env = SubmissionEnv Two PremiumRbOnly Eip1559NoRefunds 0.05 (SlotNo 0) prices (LaneLatencyEstimate (Duration 50) (Duration 25))
      demand = (testTx Standard).txDemand
      urgent = demand{demandValue = Lovelace 2_000_000, demandUrgency = Linear 0.1}
      marginal = demand{demandValue = Lovelace 400_000, demandUrgency = Linear 0}
      retry = ResubmissionOf (DemandId 0) 2 (SlotNo 0)
      submit policy attempt = resubmitTransaction policy attempt 0 1.2 (fixtureActor 0)
      selected policy attempt = fmap (.txLane) . submit policy attempt
  assertEqual "refundable headroom keeps priority worthwhile" (Just Priority)
    (selected env{envFeeSemantics = Eip1559} FreshDemand urgent)
  assertEqual "charging the signed fee makes standard the better lane" (Just Standard)
    (selected env FreshDemand urgent)
  assertEqual "the fresh standard bid fits the budget" (Just Standard)
    (selected env FreshDemand marginal)
  assertEqual "retry escalation makes both lanes unaffordable" Nothing
    (selected env retry marginal)
  assertEqual "the single-lane actor also prices its signed retry" Nothing
    (selected env{envLaneStructure = One, envFeeSemantics = FixedFee} retry marginal)
  let posted = Lovelace 1_000_000
      signed = withFee posted (testTx Priority)
  assertEqual "no-refund EB settlement collects the signed amount" posted
    (realisedFee PremiumRbOnly Eip1559NoRefunds prices (IncludedInEb (EbId 0)) signed)

{- | The specified node policy checks each mempool step against the quote
that applies where the transaction could go next, rather than requiring an
rb-only priority transaction to cover the larger of the two quotes.
-}
assertInclusionPointMempoolChecks :: IO ()
assertInclusionPointMempoolChecks = do
  let controllers = defaultDesign.designControllers
      normal = Prices (PerLane 1.0 2.0)
      inverted = Prices (PerLane 4.0 2.0)
      urgent = testTx Priority
      standardQuote prices = quotedFee prices (testTx Standard)
      urgentQuote prices = quotedFee prices urgent
      betweenQuotes = withFee (standardQuote normal) urgent
      belowBoth = withFee (Lovelace 1) urgent
      ownQuoteOnly = withFee (urgentQuote inverted) urgent
      oneStepEbQuote = pathQuote PremiumRbOnly (priceStepsAhead controllers 1 normal) EbPath urgent
      covers steps prices = coversPath controllers steps PremiumRbOnly Eip1559NoRefunds prices
      queued = coversSomePath PremiumRbOnly Eip1559NoRefunds (SlotNo 0)
  assertTrue "fixture has the urgent quote above the standard quote" (urgentQuote normal > standardQuote normal)
  assertEqual "admission checks the standard quote for an urgent tx"
    (standardQuote normal)
    (specifiedAdmissionFee controllers 0 Eip1559NoRefunds normal urgent)
  assertTrue "an urgent tx covering only the standard quote stays queued" (queued normal betweenQuotes)
  assertTrue "the historical check evicts it"
    (not (feeStillValid PremiumRbOnly Eip1559NoRefunds (SlotNo 0) normal betweenQuotes))
  assertTrue "it can enter an EB" (covers 0 normal EbPath betweenQuotes)
  assertTrue "it cannot enter an RB" (not (covers 0 normal RbPath betweenQuotes))
  assertTrue "an urgent tx below both quotes is evicted" (not (queued normal belowBoth))
  assertEqual "the eviction threshold is the cheaper path" (standardQuote normal)
    (cheapestPathQuote PremiumRbOnly normal urgent)
  assertTrue "during an inversion an urgent tx covering its own quote stays queued for an RB"
    (queued inverted ownQuoteOnly && covers 0 inverted RbPath ownQuoteOnly)
  assertTrue "but cannot enter an EB" (not (covers 0 inverted EbPath ownQuoteOnly))
  assertTrue "EB selection needs one step of headroom on the EB quote"
    ( not (covers 1 normal EbPath betweenQuotes)
        && covers 1 normal EbPath (withFee oneStepEbQuote urgent)
    )

withFee :: Lovelace -> Tx -> Tx
withFee fee tx =
  tx{txBody = tx.txBody{_txFee = fee}}

withSize :: Int -> Tx -> Tx
withSize size tx =
  tx{txBody = tx.txBody{_txSize = size}}

testTx :: Lane -> Tx
testTx lane =
  Tx
    { txId = hash body
    , txBody = body
    , txSubmitted = SlotNo 0
    , txDemand =
        Demand
          { demandValue = Lovelace 1_000_000
          , demandUrgency = Exponential 0.04
          , demandSize = 500
          , demandScript = script
          }
    , txLane = lane
    , txProvenance = FreshDemand
    }
 where
  script = Script{_scriptSize = 0, _scriptExUnits = 0}
  body =
    TxBody
      { _txSize = 500
      , _txScript = script
      , _txDependsOn = mempty
      , _txFee = Lovelace 0
      , _txNumber = 1
      }

assertEqual :: (Eq a, Show a) => String -> a -> a -> IO ()
assertEqual label expected actual =
  unless (actual == expected) do
    putStrLn ("unexpected " <> label)
    putStrLn ("expected: " <> show expected)
    putStrLn ("actual:   " <> show actual)
    exitFailure

assertTrue :: String -> Bool -> IO ()
assertTrue label cond =
  unless cond do
    putStrLn ("assertion failed: " <> label)
    exitFailure

assertClose :: String -> Double -> Double -> IO ()
assertClose label expected actual =
  unless (abs (actual - expected) < 1.0e-9) do
    putStrLn ("unexpected " <> label)
    putStrLn ("expected: " <> show expected)
    putStrLn ("actual:   " <> show actual)
    exitFailure
