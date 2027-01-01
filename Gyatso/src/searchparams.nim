import std/math
import coretypes

const
  NmpMinDepth* = 3
  NmpMinPly* = 1
  NmpBaseR* = 2
  NmpDepthDiv* = 4 # so R = 2 + depth div 4
  NmpVerificationDepth* = 14
  NMPEvalMargin* = 200
  RfpDepth* = 12
  RfpLinearMargin* = 75
  RfpQuadraticMargin* = 15
  RfpImprovementClamp* = 80
  # TT-PV adjustments
  TtPvRfpMargin* = 25
  TtPvLmrReduction* = 1
  # LMR hindsight
  LmrHindsightMinReduction* = 3
  LmrHindsightEvalMargin* = 0
  HindsightReduceMinReduction* = 1
  HindsightReduceMinDepth* = 2
  HindsightReduceEvalMargin* = 96
  FpDepth* = 8
  FpMarginConst* = 75
  FpMarginScale* = 75
  QsFpMargin* = 150
  # ProbCut
  PcMinDepth* = 5
  PcBetaMargin* = 256
  PcImprovingMargin* = 64
  PcTtDepthOffset* = 3
  PcSearchDepthSub* = 4
  PcStoreDepthSub* = 3
  # Internal Iterative Reduction
  IirMinDepth* = 4
  IirShallowTtMinDepth* = 8
  IirShallowTtMargin* = 3
  IirShallowTtReductionNum* = 1
  # Singular Extension
  SeMinDepth* = 8
  SeDepthOffset* = 3
  SeMarginConst* = 0
  SeMarginScale* = 2
  SeDepthSub* = 1
  SeDepthDiv* = 2
  SePositiveExt* = 1
  SeDoubleExt* = 2
  SeDoubleMargin* = 20
  SeMultiCutLerp* = 40
  # Low-depth singular extension
  LdseMaxDepth* = 7
  LdseMargin* = 30
  LdseDoubleMargin* = 45
  LdseDoubleDepthOffset* = 3
  # Negative Extension
  SeNegativeExtTtBeta* = 2
  SeRecaptureExt* = 1
  SeRecaptureCap* = 2
  SeePruneCutoff* = 50
  SeePruningA* = 12
  SeePruningB* = 41
  # Aspiration Windows
  AspMinDepth* = 3
  AspInitAlpha* = 20
  AspInitBeta* = 20
  AspWideNum* = 3
  AspWideDen* = 2
  AspMaxRetries* = 6
  AspFailHighMaxReduction* = 2
  # Time Management
  TmDefaultMovesToGo* = 20
  TmIncrementScale*   = 0.90
  TmSoftTimeScale*    = 0.68
  TmHardTimeScale*    = 0.58
  MoveOverheadMs*     = 10
  TmNodeBase*         = 2.55
  TmNodeScale*        = 1.55
  TmNodeScaleMin*     = 0.20
  TmBmStabMin*        = 0.78
  TmBmStabMax*        = 2.36
  TmBmStabScale*      = 8.59
  TmBmStabOffset*     = 0.9
  TmBmStabPower*      = -2.57
  TmScaleMin*         = 0.20
  # Score-drop time scaling: scale = min(TmScoreDropMax,
  # 1 + (avgScore - score) * TmScoreDropScale) when score falls.
  TmScoreDropScale*   = 0.008
  TmScoreDropMax*     = 1.50

var
  gMoveOverhead*: int = MoveOverheadMs
  LMR*: array[MaxPly, array[64, int]]

const
  StaticPruning*: array[MaxPly, int] = block:
    var t: array[MaxPly, int]
    for depth in 0 ..< MaxPly:
      t[depth] = -SeePruneCutoff * depth * depth
    t

  SEEPruning*: array[MaxPly, int] = block:
    var t: array[MaxPly, int]
    for depth in 0 ..< MaxPly:
      t[depth] = -(SeePruningA * depth * depth + SeePruningB * depth)
    t

  LmpTable*: array[MaxPly, int] = block:
    var t: array[MaxPly, int]
    for depth in 0 ..< MaxPly:
      t[depth] = 3 + depth * depth
    t

proc initTables*() =
  for depth in 1 ..< MaxPly:
    for moves in 1 ..< 64:
      LMR[depth][moves] = int(0.8 + ln(depth.float) * ln(1.2 * moves.float) / 1.8)
