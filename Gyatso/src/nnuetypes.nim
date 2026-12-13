import coretypes, bitboard, threatinputs

const
  ALIGNMENT* = 64
  InputBuckets* = 16
  FtPerBucket* = 768
  FT_IN*     = FtPerBucket * InputBuckets
  HL*        = 384
  L2_SIZE*   = 16
  L3_SIZE*   = 32
  PAIR_COUNT* = HL div 2
  QA*        = 255   
  QB*        = 64    
  EVAL_SCALE* = 400
  EvalCacheSize* = 131072

  KingBucketLayout*: array[32, uint8] = [
    0'u8, 1, 2, 3,
    4, 5, 6, 7,
    8, 9, 10, 11,
    8, 9, 10, 11,
    12, 12, 13, 13,
    12, 12, 13, 13,
    14, 14, 15, 15,
    14, 14, 15, 15]

const IsaName* =
  when defined(avx512vnni): "avx512+vnni"
  elif defined(avx512): "avx512"
  elif defined(avxvnni): "avx2+vnni"
  elif defined(avx2): "avx2"
  elif defined(neon) or defined(arm64) or defined(aarch64): "neon"
  else: "scalar"

const
  AccComputed* = 1'u8
  AccNeedsRefresh* = 2'u8

type
  Accumulator* = object
    data* {.align(ALIGNMENT).}: array[HL, int16]

  FinnyEntry* = object
    acc*: Accumulator
    pieces*: array[12, Bitboard]

  NNUENetwork* = object
    ftWeight* {.align(ALIGNMENT).}: array[FT_IN, array[HL, int16]]
    threatWeight* {.align(ALIGNMENT).}: array[ThreatInputs, array[HL, int8]]
    ftBias*   {.align(ALIGNMENT).}: array[HL, int16]
    l1Weight* {.align(ALIGNMENT).}: array[HL div 4, array[L2_SIZE, array[4, int8]]]
    l1Bias* {.align(ALIGNMENT).}: array[L2_SIZE, int32]
    l2Weight* {.align(ALIGNMENT).}: array[L2_SIZE, array[L3_SIZE, int32]]
    l2Bias* {.align(ALIGNMENT).}: array[L3_SIZE, int32]
    l3Weight* {.align(ALIGNMENT).}: array[L3_SIZE, int32]
    l3Bias*: int32
    l2Int32Safe*: bool
    l2Int16Safe*: bool
    l2WeightPacked* {.align(ALIGNMENT).}: array[L2_SIZE div 2, array[L3_SIZE, array[2, int16]]]

  EvalCacheEntry* = uint64  ## upper 48 hash bits | uint16(eval)

  AccumulatorDelta* = object
    ## Feature changes a move applies to one perspective's accumulator.
    ## addCount == subCount == 0 means the accumulator is copied unchanged
    ## (null move).
    adds*: array[2, uint16]
    subs*: array[2, uint16]
    addCount*: uint8
    subCount*: uint8

  NNUEState* = object
    current*: int
    acc*: array[Color, array[MaxPly + 1, Accumulator]]
    ## Accumulator at [persp][ply] holds valid values. Updates are applied
    ## lazily: a push only records the delta, and evaluation walks back to
    ## the nearest computed ancestor and replays the pending deltas.
    ## packed: bit0 = computed, bit1 = needsRefresh (a pending king-mirror
    ## refresh; resolved no later than the next push from that ply).
    accFlags*: array[Color, array[MaxPly + 1, uint8]]
    delta*: array[Color, array[MaxPly + 1, AccumulatorDelta]]
    threatAcc*: array[Color, array[MaxPly + 1, Accumulator]]
    threatFlags*: array[Color, array[MaxPly + 1, uint8]]
    threatPosition*: array[MaxPly + 1, ThreatPosition]
    finny*: array[Color, array[InputBuckets, array[2, FinnyEntry]]]
    ## Per-thread cache of final evaluations keyed by full Zobrist hash.
    ## NNUE output depends only on piece placement and side to move, both
    ## covered by the hash, so a key match reproduces the exact same score.
    evalCache*: array[EvalCacheSize, EvalCacheEntry]
