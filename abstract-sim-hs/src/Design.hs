module Design (
  Design (..),
  SelectionPolicy (..),
  FeeSemantics (..),
  PriorityPremiumScope (..),
  ReservationPolicy (..),
  LaneStructure (..),
  Eip1559Controller (..),
  ControllerSignal (..),
  ControllerConfig (..),
  defaultDesign,
  defaultControllerConfig,
) where

import Data.Aeson (FromJSON (..), withObject, (.!=), (.:), (.:?))
import Json (Alt (..), taggedSum)
import Types (Duration (..), PerLane (..))

data Design = Design
  { designLaneStructure :: LaneStructure
  , designReservationPolicy :: ReservationPolicy
  , designSelection :: SelectionPolicy
  , designFeeSemantics :: FeeSemantics
  , designPriorityPremiumScope :: PriorityPremiumScope
  , designControllers :: ControllerConfig
  , designProducerHeadroom :: Bool
  -- ^ When False, EB selection takes any transaction covering the current
  -- quote, without the one-further-step producer headroom; announced EBs can
  -- then fail fee validation at the certification check. True in every real
  -- construction; False exists to measure that failure rate.
  , designAgeResetAtCertification :: Bool
  -- ^ When the EB age-escape count restarts. False (the historical policy)
  -- resets it at every EB announcement, including announcements whose EB is
  -- later dropped without certifying. True resets it only when a certified
  -- EB is applied, matching the specified rule's "Ranking Blocks since an EB
  -- certificate last entered the chain". The announcement decision still
  -- reads the same counter either way.
  , designEbQualifyAtCertification :: Bool
  -- ^ Where the EB threshold-or-age qualification binds. False (the
  -- historical policy) fixes eligibility at announcement, using the count at
  -- the announcing RB, so the earliest below-threshold certificate lands one
  -- RB later than the specified rule allows. True matches the specified
  -- certificate-inclusion rule: a prudent producer announces one RB earlier
  -- (the count at the certifying RB, which the specified interval includes,
  -- is at least one more than at announcement), and certification enforces
  -- the qualification with the certifying RB counted.
  , designInclusionPointMempoolChecks :: Bool
  -- ^ Which quote each mempool fee check uses. False (the historical policy)
  -- requires an rb-only priority transaction to cover the larger of the two
  -- quotes at admission, revalidation, EB selection and EB certification.
  -- True matches the specified node policy: admission checks the standard
  -- quote for either lane; a transaction is evicted only when its fee covers
  -- no permitted inclusion path; EB selection and certification check the
  -- EB inclusion quote; RB selection checks the RB inclusion quote.
  }
  deriving stock (Eq, Show)

instance FromJSON Design where
  parseJSON =
    withObject "Design" \obj -> do
      design <-
        Design
          <$> obj .: "laneStructure"
          <*> obj .: "reservationPolicy"
          <*> obj .: "selection"
          <*> obj .: "feeSemantics"
          <*> obj .: "priorityPremiumScope"
          <*> obj .: "controllers"
          <*> obj .:? "producerHeadroom" .!= True
          <*> obj .:? "ageResetAtCertification" .!= False
          <*> obj .:? "ebQualifyAtCertification" .!= False
          <*> obj .:? "inclusionPointMempoolChecks" .!= False
      if designEbQualifyAtCertification design && not (designAgeResetAtCertification design)
        then
          fail
            "ebQualifyAtCertification requires ageResetAtCertification: with the \
            \announcement-time reset, an age-escape announcement zeroes the counter \
            \the certification check reads, so every below-threshold EB is dropped"
        else pure design

data SelectionPolicy
  = Fifo
  | PriorityFirst
  | FifoWithStandardCap Double
  deriving stock (Eq, Show)

instance FromJSON SelectionPolicy where
  parseJSON =
    taggedSum
      "selection policy"
      [ ("fifo", Nullary Fifo)
      , ("priority-first", Nullary PriorityFirst)
      , ("fifo-with-standard-cap", WithFields \obj -> FifoWithStandardCap <$> obj .: "standardCap")
      ]

data FeeSemantics
  = FixedFee
  | Eip1559 -- User submits max fee they're willing to pay, node refunds difference,
  | Eip1559NoRefunds -- The inclusion quote is a minimum; the full posted fee is charged.
  | HonourSubmissionQuoteFor Duration
  deriving stock (Eq, Show)

instance FromJSON FeeSemantics where
  parseJSON =
    taggedSum
      "fee semantics"
      [ ("fixed-fee", Nullary FixedFee)
      , ("eip1559", Nullary Eip1559)
      , ("eip1559-no-refunds", Nullary Eip1559NoRefunds)
      , ("honour-submission-quote-for", WithFields \obj -> HonourSubmissionQuoteFor . Duration <$> obj .: "durationSlots")
      ]

{- | Where the priority premium applies — what posting a priority fee buys.
'PremiumEverywhere' charges the priority quote wherever the tx lands.
'PremiumRbOnly' charges it only for RB inclusion: a priority tx landing in
an EB received standard service, so it is refunded down to the standard
quote (the Giorgos design). The rb-only priority max fee and validity checks
cover the larger of the two quotes because either inclusion point is possible;
the realised fee remains specific to the actual inclusion point.
-}
data PriorityPremiumScope
  = PremiumEverywhere
  | PremiumRbOnly
  deriving stock (Eq, Show)

instance FromJSON PriorityPremiumScope where
  parseJSON =
    taggedSum
      "priority premium scope"
      [ ("everywhere", Nullary PremiumEverywhere)
      , ("rb-only", Nullary PremiumRbOnly)
      ]

data ReservationPolicy
  = PriorityReservationRb Int
  | -- | Strict RB reservation (never mixed) with a gated EB: an EB may only
    -- be announced when its payload reaches the threshold in bytes. Standard
    -- transactions are served exclusively through EBs, in batches. The
    -- optional age escape lifts the byte gate once at least that many ranking
    -- blocks have been produced since the last EB announcement, so a trickle
    -- below the threshold cannot pool forever ('Nothing' = no escape).
    PriorityReservationRbEbThreshold Int Int (Maybe Int)
  | NoReservation
  deriving stock (Eq, Show)

instance FromJSON ReservationPolicy where
  parseJSON =
    taggedSum
      "reservation policy"
      [ ("no-reservation", Nullary NoReservation)
      , ("priority-reservation-rb", WithFields \obj -> PriorityReservationRb <$> obj .: "bytes")
      ,
        ( "priority-reservation-rb-eb-threshold"
        , WithFields \obj ->
            PriorityReservationRbEbThreshold
              <$> obj .: "bytes"
              <*> obj .: "ebThresholdBytes"
              <*> obj .:? "ebAgeEscapeRbIntervals"
        )
      ]

data LaneStructure = One | Two deriving stock (Eq, Show)

instance FromJSON LaneStructure where
  parseJSON =
    taggedSum
      "lane structure"
      [ ("one", Nullary One)
      , ("two", Nullary Two)
      ]

defaultDesign :: Design
defaultDesign =
  Design
    { designLaneStructure = Two
    , designReservationPolicy = PriorityReservationRb 90_112
    , designSelection = Fifo
    , designFeeSemantics = Eip1559
    , designPriorityPremiumScope = PremiumEverywhere
    , designControllers = defaultControllerConfig
    , designProducerHeadroom = True
    , designAgeResetAtCertification = False
    , designEbQualifyAtCertification = False
    , designInclusionPointMempoolChecks = False
    }

data Eip1559Controller = Eip1559Controller
  { controllerTargetUtilisation :: Double
  , controllerMaxChangeDenominator :: Int
  , controllerInitialCoefficient :: Double
  , controllerSignal :: ControllerSignal
  }
  deriving stock (Eq, Show)

instance FromJSON Eip1559Controller where
  parseJSON =
    withObject "Eip1559Controller" \obj ->
      Eip1559Controller
        <$> obj .: "targetUtilisation"
        <*> obj .: "maxChangeDenominator"
        <*> obj .: "initialCoefficient"
        <*> obj .: "signal"

data ControllerSignal
  = CapacityWeightedUtil
  | CapacityWeightedWindow Int
  | -- | Comparison arm: as 'CapacityWeightedWindow', except the window is
    -- taken over processed-block summaries only — EB announcements are
    -- filtered out before the window is cut, so a zero-width announcement
    -- summary cannot occupy a window position. Certificate-carrying RBs
    -- stay in the window as zero-capacity entries: they are processed
    -- blocks. This is the spec-faithful reading of the CIP's
    -- "twenty most recent block summaries".
    CapacityWeightedBlockWindow Int
  | PriorityReservationUtil
  | PriorityReservationWindow Int
  | -- | Sample-and-hold comparison arm: the controller updates only in a
    -- block production that applies a certified EB, reading that
    -- production's capacity-weighted utilisation; every other production
    -- leaves the coefficient unchanged and emits no update.
    CertGatedCapacityUtil
  | -- | Windowed comparison arm: as 'CapacityWeightedWindow', except a
    -- Praos Ranking Block enters the window with the configured empty
    -- capacity (bytes, then ex-units — for example a third of an EB)
    -- instead of its own capacity. Certified EBs contribute unchanged.
    CertVoidCapacityWindow Int Int Int
  deriving stock (Eq, Show)

instance FromJSON ControllerSignal where
  parseJSON =
    taggedSum
      "controller signal"
      [ ("capacity-weighted-util", Nullary CapacityWeightedUtil)
      , ("priority-reservation-util", Nullary PriorityReservationUtil)
      , ("priority-reservation-window", WithFields \obj -> PriorityReservationWindow <$> obj .: "window")
      , ("capacity-weighted-window", WithFields \obj -> CapacityWeightedWindow <$> obj .: "window")
      , ("capacity-weighted-block-window", WithFields \obj -> CapacityWeightedBlockWindow <$> obj .: "window")
      , ("cert-gated-capacity-util", Nullary CertGatedCapacityUtil)
      , ("cert-void-capacity-window", WithFields \obj -> CertVoidCapacityWindow <$> obj .: "window" <*> obj .: "voidBytes" <*> obj .: "voidExUnits")
      ]

data ControllerConfig = ControllerConfig
  { laneControllers :: PerLane (Maybe Eip1559Controller)
  -- ^ a lane without a controller never re-prices
  , multiplierFloor :: Maybe Double
  , absoluteCoeffFloor :: Double
  , headroomLegacyFloor :: Bool
  -- ^ When True (the historical policy), the worst-case next-price bound used
  -- by admission and producer headroom is @max(1\/D, (1-target)\/(target*D))@,
  -- so a lane's headroom never falls below 1\/D even when its target above 0.5
  -- caps the true upward step lower. When False, the bound is the pure
  -- worst-case upward step @(1-target)\/(target*D)@. The two coincide for
  -- targets at or below 0.5. Controller updates are identical either way.
  }
  deriving stock (Eq, Show)

instance FromJSON ControllerConfig where
  parseJSON =
    withObject "ControllerConfig" \obj -> do
      standard <- obj .:? "standardController"
      priority <- obj .:? "priorityController"
      multiplierFloor <- obj .:? "multiplierFloor"
      absoluteCoeffFloor <- obj .: "absoluteCoeffFloor"
      headroomLegacyFloor <- obj .:? "headroomLegacyFloor" .!= True
      pure
        ControllerConfig
          { laneControllers = PerLane{perStandard = standard, perPriority = priority}
          , multiplierFloor
          , absoluteCoeffFloor
          , headroomLegacyFloor
          }

defaultControllerConfig :: ControllerConfig
defaultControllerConfig =
  ControllerConfig
    { laneControllers =
        PerLane
          { perStandard =
              Just
                Eip1559Controller
                  { controllerTargetUtilisation = 0.50
                  , controllerMaxChangeDenominator = 8
                  , controllerInitialCoefficient = 1.0
                  , controllerSignal = CapacityWeightedWindow 20
                  }
          , perPriority =
              Just
                Eip1559Controller
                  { controllerTargetUtilisation = 0.50
                  , controllerMaxChangeDenominator = 8
                  , controllerInitialCoefficient = 16.0
                  , controllerSignal = PriorityReservationUtil
                  }
          }
    , multiplierFloor = Nothing -- Just 16.0
    , absoluteCoeffFloor = 1.0
    , headroomLegacyFloor = True
    }
