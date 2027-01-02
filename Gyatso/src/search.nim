import std/[atomics, locks, monotimes, times]

import coretypes
import bitboard
import board
import movegen
import evaluate
import nnuetypes
import perft
import tt
import moveorderer
import history
import searchparams
import see
import timeman

var nnueState* {.threadvar.}: NNUEState

var gStdoutLock: Lock
initLock(gStdoutLock)

proc writeStdoutLine*(s: string) {.inline, gcsafe.} =
  withLock(gStdoutLock):
    stdout.writeLine(s)
    stdout.flushFile()

var gNodeAggregator*: proc(): uint64 {.nimcall, gcsafe.} = nil

const Unknown* = high(int)
type
  SearchStackEntry* = object
    move*: Move
    piece*: uint8
    staticEval*: int
    rawEval*: int
    reduction*: int

  SearchStack* = array[MaxPly + 2, SearchStackEntry]

type SearchInfo* = object
  id*: int
  startTime*: MonoTime
  softLimitMs*: int64
  hardLimitMs*: int64
  depthLimit*: int
  nodeLimit*: uint64
  softNodeLimit*: uint64
  nodes*: uint64
  selDepth*: int
  stopFlag*: ptr Atomic[bool]
  pvTable*: array[MaxPly + 1, array[MaxPly + 1, Move]]
  pvLen*: array[MaxPly + 1, int]
  silent*: bool
  depthCompleted*: int
  score*: int
  completedMove*: Move
  completedPVLen*: int
  completedPV*: array[MaxPly + 1, Move]
  rootMoves*: array[MaxMoves, Move]
  rootMovesCount*: int
  rootMoveNodes*: array[MaxMoves, uint64]
  timeManager*: TimeManager
  hasTimeManager*: bool

proc shouldStop(info: var SearchInfo): bool {.inline.} =
  if info.stopFlag != nil and info.stopFlag[].load(moAcquire):
    return true
  if info.id == 0:
    if info.nodeLimit > 0 and info.nodes >= info.nodeLimit:
      if info.stopFlag != nil: info.stopFlag[].store(true, moRelease)
      return true
    let elapsed = (getMonoTime() - info.startTime).inMilliseconds
    let hardExceeded = if info.hasTimeManager:
      info.timeManager.stopHard(elapsed)
    else:
      elapsed >= info.hardLimitMs
    if hardExceeded:
      if info.stopFlag != nil: info.stopFlag[].store(true, moRelease)
      return true
  return false

const StopCheckFreq = 2047'u64

proc checkStop(info: var SearchInfo): bool {.inline.} =
  if (info.nodes and StopCheckFreq) == 0:
    return shouldStop(info)
  return false

func hasNonPawnKingPiece(b: Board): bool {.inline.} =
  let us = b.stm
  let offset = us.ord * 6
  let nonPawnKing =
    b.byPiece[offset + Knight.ord] or
    b.byPiece[offset + Bishop.ord] or
    b.byPiece[offset + Rook.ord] or
    b.byPiece[offset + Queen.ord]
  not nonPawnKing.isEmpty

func isValuableVictim(pt: PieceType): bool {.inline.} =
  pt >= Knight and pt <= Queen

proc qSearch*(b: var Board, alpha, beta, ply: int,
              info: var SearchInfo,
              stack: var SearchStack): int =
  let nnue = addr nnueState
  if ply >= MaxPly:
    return evaluate(b, nnue[])

  inc info.nodes

  if checkStop(info):
    return 0

  if ply > info.selDepth:
    info.selDepth = ply

  # Draw detection in qsearch
  if b.isRepetition() or b.isFiftyMove():
    return system.int((info.nodes mod 5)) - 2

  let inCheckQ = not b.checkers.isEmpty
  let hashVal = cast[system.uint64](b.hash)
  var bestScore = -MateValue + ply
  var bestMove = NullMove
  var curAlpha = alpha
  var rawEval = NoEval
  var futility = -Infinity
  if not inCheckQ:
    let rawQEval = evaluate(b, nnue[])
    rawEval = int16(rawQEval)
    let standPat = clamp(rawQEval + getCorrection(b), -MateThreshold + 1,
                         MateThreshold - 1)
    bestScore = standPat
    if standPat >= beta:
      return standPat
    curAlpha = max(alpha, standPat)
    futility = min(standPat + QsFpMargin, MateThreshold - 1)

  # TT probe
  var ttMove = NullMove
  var ttScore = 0
  var ttDepth = 0
  var ttBound = 0'u8
  var ttEval = NoEval
  var ttPv = false
  if probeTT(hashVal, ply, ttMove, ttScore, ttDepth, ttBound, ttEval, ttPv):
    if ttBound == BoundExact or
       (ttBound == BoundBeta and ttScore >= beta) or
       (ttBound == BoundAlpha and ttScore <= curAlpha):
      return ttScore

  let prevPiece = if ply > 0 and stack[ply - 1].move != NullMove:
                    system.int(stack[ply - 1].piece)
                  else: -1
  let prevToSq  = if ply > 0 and stack[ply - 1].move != NullMove:
                    stack[ply - 1].move.histToSq.int
                  else: -1

  var picker {.noinit.}: MovePicker
  initMovePicker(picker,
    addr b, NullMove, ply, prevPiece, prevToSq,
    -1, -1,
    inCheck = inCheckQ, isQSearch = true)

  var movesSearched = 0

  while true:
    let m = picker.next()
    if m == NullMove: break

    # Promotions from StageGoodNoisies already passed see(m, 0); from
    # StageBadNoisies they already failed it. (qsearch passes NullMove
    # as ttMove, so no other stage yields promotions.)
    if not inCheckQ and m.isPromotion() and picker.stage == StageBadNoisies:
      continue

    # Qsearch futility pruning
    if not inCheckQ and
       futility <= curAlpha and
       not see(b, m, 1):
      if bestScore < futility:
        bestScore = futility
      continue

    inc movesSearched
    stack[ply].move = m
    stack[ply].piece = uint8(ord(b.mailbox[m.fromSq.int]))

    prefetchTT(b.keyAfter(m))
    nnuePush(b, m, nnue[])
    b.makeMove(m)
    prefetchEvalCache(nnue[], cast[system.uint64](b.hash))
    prefetchCorrection(b)
    let score = -qSearch(b, -beta, -curAlpha, ply + 1, info, stack)
    b.unmakeMove(m)
    nnuePop(nnue[])

    if info.stopFlag != nil and info.stopFlag[].load(moAcquire):
      return 0

    if inCheckQ and score >= -MateThreshold:
      picker.skipQuiets()

    if score > bestScore:
      bestScore = score
      bestMove = m
      if score >= beta:
        break
      if score > curAlpha:
        curAlpha = score

  if inCheckQ and movesSearched == 0:
    return -MateValue + ply

  let bound = if bestScore >= beta: BoundBeta else: BoundAlpha
  storeTT(hashVal, bestMove, bestScore.int16, 0'i8, bound, ply, rawEval, ttPv)
  return bestScore

proc negamax*[pvNode: static bool](b: var Board, depth, alpha, beta, ply: int,
              info: var SearchInfo,
              stack: var SearchStack,
              cutnode: bool = false,
              skipNullMove: bool = false,
              excludedMove: Move = NullMove): int {.gcsafe.} =
  let nnue = addr nnueState
  if ply >= MaxPly:
    return evaluate(b, nnue[])

  inc info.nodes

  if checkStop(info):
    return 0
  # `info.stopFlag` is set once before the search and never reassigned; keep a
  # local so the per-move checks don't re-load it through the var parameter.
  let stopFlag = info.stopFlag

  # Clear PV length for this ply — will be populated if we find a best move.
  info.pvLen[ply] = 0

  let isSingularSearch = excludedMove != NullMove

  if ply > 0:
    if b.isRepetition() or b.isFiftyMove():

      return system.int((info.nodes mod 5)) - 2

  # Mate Distance Pruning
  var alpha = alpha
  var beta = beta
  alpha = max(alpha, -MateValue + ply)
  beta = min(beta, MateValue - ply - 1)
  if alpha >= beta:
    return alpha

  # Probe TT
  var ttMove = NullMove
  var ttScore = 0
  var ttDepth = 0
  var ttBound = 0'u8
  var ttEval = NoEval
  let hashVal = cast[system.uint64](b.hash)
  var ttPv = false
  let hasTT = probeTT(hashVal, ply, ttMove, ttScore, ttDepth, ttBound, ttEval, ttPv)
  let wasPV = pvNode or (hasTT and ttPv)

  if hasTT and ttDepth >= depth and ply > 0 and not isSingularSearch and not pvNode:
    if ttBound == BoundExact:
      return ttScore
    elif ttBound == BoundAlpha and ttScore <= alpha:
      return ttScore
    elif ttBound == BoundBeta and ttScore >= beta:
      # TT-Hit History Reward
      if isTTMoveLegal(b, ttMove) and isQuietMove(b, ttMove):
        let ttBonus = getBonus(depth) div 2
        b.ensureAttackState()  # history is indexed by threatened squares
        updateHistory(b, ttMove, ttBonus)
      return ttScore

  let inCheck = not b.checkers.isEmpty

  # Internal Iterative Reduction (IIR)
  var depth = depth
  if depth >= IirMinDepth and (ttMove == NullMove or ttDepth == 0) and not inCheck and
      not isSingularSearch:
    dec depth

  if depth >= IirShallowTtMinDepth and not inCheck and not isSingularSearch and
      hasTT and ttDepth > 0 and ttDepth < depth - IirShallowTtMargin:
    depth -= IirShallowTtReductionNum

  if depth <= 0:
    return qSearch(b, alpha, beta, ply, info, stack)

  if inCheck:
    stack[ply].staticEval = Unknown
    stack[ply].rawEval = Unknown
  elif stack[ply].staticEval == Unknown:
    let raw = if ttEval != NoEval: system.int(ttEval)
              else: evaluate(b, nnue[])
    stack[ply].rawEval = raw
    let corr = getCorrection(b)
    stack[ply].staticEval = clamp(raw + corr, -MateThreshold + 1,
        MateThreshold - 1)
  let staticEval = stack[ply].staticEval

  # Improving flag and delta (improvement) calculation
  var improving = false
  var improvement = 0
  if not inCheck and staticEval != Unknown:
    if ply >= 2 and stack[ply - 2].staticEval != Unknown:
      improvement = staticEval - stack[ply - 2].staticEval
      improving = improvement > 0
    elif ply >= 4 and stack[ply - 4].staticEval != Unknown:
      improvement = staticEval - stack[ply - 4].staticEval
      improving = improvement > 0
    else:
      improving = true # no prior data — assume improving

  # LMR hindsight
  if ply >= 1 and
     stack[ply - 1].reduction >= LmrHindsightMinReduction and
     staticEval != Unknown and
     stack[ply - 1].staticEval != Unknown and
     staticEval + stack[ply - 1].staticEval < LmrHindsightEvalMargin:
    inc depth

  if not inCheck and
     depth >= HindsightReduceMinDepth and
     ply >= 1 and
     stack[ply - 1].reduction >= HindsightReduceMinReduction and
     stack[ply - 1].staticEval != Unknown and
     staticEval + stack[ply - 1].staticEval > HindsightReduceEvalMargin:
    dec depth

  # Reverse Futility Pruning (RFP)
  if not pvNode and
     not inCheck and
     ply > 0 and
     depth <= RfpDepth and
     not isSingularSearch and
     abs(beta) < MateThreshold:
    let rfpMargin = RfpLinearMargin * depth + RfpQuadraticMargin * depth * depth -
                    clamp(improvement div 2, -RfpImprovementClamp, RfpImprovementClamp) +
                    (if wasPV: TtPvRfpMargin else: 0)
    if staticEval - rfpMargin >= beta:
      return staticEval - rfpMargin

  let ttWinningCapture = hasTT and
                         ttDepth > 0 and
                         ttBound == BoundBeta and
                         ttMove != NullMove and
                         isCapture(b, ttMove) and
                         isValuableVictim(b.mailbox[ttMove.toSq.int].pieceType)

  # Null Move Pruning (NMP)
  if depth >= NmpMinDepth and
     ply >= NmpMinPly and
     staticEval != Unknown and
     staticEval >= beta and
     (ply == 0 or stack[ply - 1].move != NullMove) and
     not inCheck and
     hasNonPawnKingPiece(b) and
     not skipNullMove and
     not isSingularSearch and
     not ttWinningCapture:
    let evalMargin = (staticEval - beta) div NMPEvalMargin
    let R = NmpBaseR + depth div NmpDepthDiv + min(3, evalMargin) # 2 + depth/4 + min(3, evalMargin)

    stack[ply].move = NullMove
    stack[ply + 1].staticEval = Unknown
    stack[ply + 1].rawEval = Unknown
    prefetchTT(b.keyAfterNull())
    nnuePushNull(nnue[])
    b.makeNullMove()

    let nullScore = -negamax[false](b, depth - R - 1, -beta, -beta + 1,
                             ply + 1, info, stack, cutnode = true,
                             skipNullMove = true)

    b.unmakeNullMove()
    nnuePopNull(nnue[])

    if stopFlag != nil and stopFlag[].load(moAcquire):
      return 0

    if nullScore >= beta:
      if depth > NmpVerificationDepth:
        stack[ply + 1].staticEval = Unknown
        stack[ply + 1].rawEval = Unknown
        let verScore = negamax[false](b, depth - R - 1, beta - 1, beta,
                               ply + 1, info, stack, cutnode = false,
                               skipNullMove = true)
        if verScore >= beta:
          return beta
      else:
        return beta

  # ProbCut
  let probCutBeta = beta + PcBetaMargin - PcImprovingMargin * ord(improving)
  if not pvNode and
     not inCheck and
     depth >= PcMinDepth and
     abs(beta) < MateThreshold and
     abs(probCutBeta) < MateThreshold and
     not (hasTT and ttDepth >= depth - PcTtDepthOffset and
          ttScore < probCutBeta):
    var pcPicker {.noinit.}: MovePicker
    initMovePicker(pcPicker, addr b, NullMove, ply, -1, -1, -1, -1,
                   inCheck = false, isQSearch = true,
                   seeThreshold = probCutBeta - staticEval)

    while true:
      let m = pcPicker.next()
      if m == NullMove: break
      if m == excludedMove: continue

      stack[ply].move = m
      stack[ply].piece = uint8(ord(b.mailbox[m.fromSq.int]))
      stack[ply + 1].staticEval = Unknown
      stack[ply + 1].rawEval = Unknown

      prefetchTT(b.keyAfter(m))
      nnuePush(b, m, nnue[])
      b.makeMove(m)
      prefetchEvalCache(nnue[], cast[system.uint64](b.hash))
      prefetchCorrection(b)

      var pcScore = -qSearch(b, -probCutBeta, -probCutBeta + 1, ply + 1,
                             info, stack)
      if pcScore >= probCutBeta:
        pcScore = -negamax[false](b, depth - PcSearchDepthSub,
                                  -probCutBeta, -probCutBeta + 1,
                                  ply + 1, info, stack,
                                  cutnode = not cutnode)

      b.unmakeMove(m)
      nnuePop(nnue[])

      if stopFlag != nil and stopFlag[].load(moAcquire):
        return 0

      if pcScore >= probCutBeta:
        if not isSingularSearch:
          let pcEval = if stack[ply].rawEval == Unknown: NoEval
                       else: int16(stack[ply].rawEval)
          storeTT(hashVal, m, pcScore.int16, (depth - PcStoreDepthSub).int8,
                  BoundBeta, ply, pcEval, wasPV)
        return pcScore

  let prevPiece = if ply > 0: system.int(stack[ply - 1].piece) else: -1
  let prevToSq = if ply > 0: stack[ply - 1].move.histToSq.int else: -1
  let prev2Piece = if ply >= 2 and stack[ply - 2].move != NullMove: system.int(stack[ply -
      2].piece) else: -1
  let prev2ToSq = if ply >= 2 and stack[ply - 2].move != NullMove: stack[ply -
      2].move.histToSq.int else: -1

  var picker {.noinit.}: MovePicker
  initMovePicker(picker,
    addr b, ttMove, ply, prevPiece, prevToSq,
    prev2Piece, prev2ToSq,
    inCheck = inCheck, isQSearch = false)

  var bestScore = -Infinity
  var curAlpha = alpha
  var bestMove = NullMove

  var triedQuiets {.noinit.}: array[128, Move]
  var triedQuietsLen = 0
  var triedCaptures {.noinit.}: array[32, Move]
  var triedCapturesLen = 0
  var movesSearched = 0

  while true:
    let m = picker.next()
    if m == NullMove: break

    # Skip excluded move during singular extension search
    if m == excludedMove:
      continue

    let isQuiet = isQuietMove(b, m)
    let isCap   = not isQuiet and isCapture(b, m)
    let histToSqInt = m.histToSq.int
    let fromAttacked = if b.threats.hasSq(m.fromSq): 1 else: 0
    let toAttacked   = if b.threats.hasSq(m.histToSq): 1 else: 0

    # Futility Pruning
    if movesSearched > 0 and
       depth <= FpDepth and
       not inCheck and
       isQuiet and
       m != ttMove and
       m != killerMoves[ply][0] and
       m != killerMoves[ply][1] and
       curAlpha < MateThreshold:
      let fpMargin = FpMarginConst + FpMarginScale * depth
      if staticEval + fpMargin <= curAlpha:
        picker.skipQuiets()
        continue

    # Late Move Pruning (LMP)
    if movesSearched > 0 and
       depth <= 7 and
       not inCheck and
       not pvNode and
       isQuiet and
       curAlpha < MateThreshold and
       movesSearched >= LmpTable[depth]:
      picker.skipQuiets()
      continue

    # Quiet SEE Pruning
    let seePruneDepth = min(depth, MaxPly - 1)
    if movesSearched > 0 and
       not inCheck and
       isQuiet and
       abs(curAlpha) < MateThreshold and
       not see(b, m, StaticPruning[seePruneDepth]):
      continue

    # Noisy SEE Pruning.
    # Moves yielded during StageGoodNoisies already passed see(m, 0) inside
    # picker.next(); SEEPruning[depth] <= 0 for all d, and see() is monotone
    # in its threshold, so the check is guaranteed to pass there. TT moves
    # and StageBadNoisies moves still need the real test.
    if movesSearched > 0 and
       not inCheck and
       not isQuiet and
       not m.isPromotion() and
       picker.stage != StageGoodNoisies and
       abs(curAlpha) < MateThreshold and
       not see(b, m, SEEPruning[seePruneDepth]):
      continue

    # Singular Extension
    var singularExtension = 0
    if movesSearched == 0 and
       not isSingularSearch and
       ply > 0 and
       hasTT and
       ttMove != NullMove and
       m == ttMove:

      if depth >= SeMinDepth and
         ttDepth >= depth - SeDepthOffset and
         ttBound != BoundAlpha and
         abs(ttScore) < MateThreshold:
        let sBeta = ttScore - SeMarginConst - SeMarginScale * depth
        let sAlpha = sBeta - 1
        let sDepth = (depth - SeDepthSub) div SeDepthDiv

        let singularScore = negamax[false](b, sDepth, sAlpha, sBeta, ply, info, stack,
                                           cutnode = cutnode, skipNullMove = true,
                                           excludedMove = ttMove)
        info.pvLen[ply] = 0

        if stopFlag != nil and stopFlag[].load(moAcquire):
          return 0

        if singularScore < sBeta:
          if not pvNode and singularScore < sBeta - SeDoubleMargin:
            singularExtension = SeDoubleExt
          else:
            singularExtension = SePositiveExt
        elif singularScore >= beta:
          return intLerp[100](singularScore, beta, SeMultiCutLerp)
        elif ttScore >= beta:
          singularExtension = -SeNegativeExtTtBeta

        # Recapture extension
        if singularExtension > 0 and prevToSq >= 0 and
            histToSqInt == prevToSq:
          singularExtension = min(singularExtension + SeRecaptureExt, SeRecaptureCap)
      elif depth <= LdseMaxDepth and
           ttDepth > 0 and
           not inCheck and
           staticEval <= alpha - LdseMargin and
           ttBound == BoundBeta:
        singularExtension =
          if not pvNode and
             isQuiet and
             ttDepth >= depth - LdseDoubleDepthOffset and
             staticEval <= alpha - LdseDoubleMargin:
            SeDoubleExt
          else:
            SePositiveExt

    stack[ply].move = m
    stack[ply].piece = uint8(ord(b.mailbox[m.fromSq.int]))
    stack[ply + 1].staticEval = Unknown
    stack[ply + 1].rawEval = Unknown

    # historyTable lookup is only needed for quiet moves; defer it into the
    # isQuiet branch of the LMR block so noisy moves skip the memory read.
    let lmrStm = b.stm.ord


    let prevNodes = if ply == 0: info.nodes else: 0'u64
    prefetchTT(b.keyAfter(m))    
    nnuePush(b, m, nnue[])
    b.makeMove(m)
    prefetchEvalCache(nnue[], cast[system.uint64](b.hash))
    prefetchCorrection(b)

    # Check Extension and Singular Extension
    let givesCheck = not b.checkers.isEmpty
    let checkExtension = if givesCheck and depth >= 1 and ply < MaxPly - 1: 1 else: 0
    let extension = checkExtension + singularExtension
    let newDepth = depth - 1 + extension

    var score = -Infinity

    if movesSearched == 0:
      # First move — full window
      score = -negamax[pvNode](b, newDepth, -beta, -curAlpha, ply + 1, info,
          stack, cutnode = false)
    else:
      # Late Move Reductions
      var reduction = 0
      if depth >= 3:
        let tableDepth = min(depth, MaxPly - 1)
        let tableIndex = min(movesSearched, 63)
        reduction = LMR[tableDepth][tableIndex]

        # Tactical move reduction
        if not isQuiet:
          reduction = reduction div 2

        # Non-improving reduction
        if isQuiet and not improving:
          inc reduction

        # TT-move reduction
        if hasTT and ttDepth > 0 and ttMove != NullMove and ttBound != BoundAlpha:
          inc reduction

        # History-based LMR adjustment
        if isQuiet:
          let curPiece = system.int(stack[ply].piece)
          let curToSq = histToSqInt
          var histAdj = system.int(historyTable[lmrStm][m.fromSq.int][
              histToSqInt][fromAttacked][toAttacked])
          # 1-ply continuation history
          if prevPiece >= 0:
            histAdj += 2 * getContHistScore(prevPiece, prevToSq, curPiece, curToSq)
          reduction -= histAdj div 8192

        # TT-PV reduction
        if wasPV:
          reduction -= TtPvLmrReduction

        # Cut-node reduction
        if cutnode and isQuiet:
          inc reduction

        # Clamp reduction to valid range
        if gSmpThreadCount > 1:
          let phase = system.int((info.nodes + system.uint64(info.id) * 23) mod 100)
          let jitter =
            if phase < 3: -2
            elif phase < 8: -1
            elif phase < 92: 0
            elif phase < 97: 1
            else: 2
          reduction += jitter

        reduction = max(0, min(reduction, depth - 1))

      let reducedDepth = if reduction > 0: max(1, newDepth - reduction)
                         else: newDepth

      stack[ply].reduction = newDepth - reducedDepth
      score = -negamax[false](b, reducedDepth, -curAlpha - 1, -curAlpha, ply +
          1, info, stack, cutnode = not cutnode)
      stack[ply].reduction = 0

      # Re-search at full depth if LMR raised alpha
      if reduction > 0 and score > curAlpha:
        score = -negamax[false](b, newDepth, -curAlpha - 1, -curAlpha, ply + 1,
            info, stack, cutnode = not cutnode)

      # PVS re-search with full window
      if score > curAlpha and score < beta:
        score = -negamax[true](b, newDepth, -beta, -curAlpha, ply + 1, info,
            stack, cutnode = false)

    b.unmakeMove(m)
    nnuePop(nnue[])

    if ply == 0:
      let deltaNodes = info.nodes - prevNodes
      for rIdx in 0 ..< info.rootMovesCount:
        if info.rootMoves[rIdx] == m:
          info.rootMoveNodes[rIdx] += deltaNodes
          break

    if stopFlag != nil and stopFlag[].load(moAcquire):
      return 0

    inc movesSearched

    if score > bestScore:
      bestScore = score
      if score > curAlpha:
        curAlpha = score
        bestMove = m
        info.pvTable[ply][0] = m
        let childLen = info.pvLen[ply + 1]
        for k in 0 ..< childLen:
          info.pvTable[ply][k + 1] = info.pvTable[ply + 1][k]
        info.pvLen[ply] = childLen + 1
        if curAlpha >= beta:
          if not isSingularSearch:
            if isQuiet:
              storeKiller(ply, m)
              let historyDepth = depth + (if not inCheck and staticEval <= alpha: 1 else: 0)
              let bonus = getBonus(historyDepth)
              let malus = -bonus
              updateHistory(b, m, bonus)
              if prevPiece >= 0:
                let curPiece = system.int(stack[ply].piece)
                let curToSq = histToSqInt
                updateContHist(prevPiece, prevToSq, curPiece, curToSq, bonus)
                if prev2Piece >= 0:
                  updateContHist2(prev2Piece, prev2ToSq, curPiece, curToSq, bonus)
                for i in 0 ..< triedQuietsLen:
                  if triedQuiets[i] != m:
                    updateHistory(b, triedQuiets[i], malus)
                    let tPiece = ord(b.mailbox[triedQuiets[i].fromSq.int])
                    updateContHist(prevPiece, prevToSq, tPiece, triedQuiets[
                        i].histToSq.int, malus)
                    if prev2Piece >= 0:
                      updateContHist2(prev2Piece, prev2ToSq, tPiece,
                          triedQuiets[i].histToSq.int, malus)
              else:
                for i in 0 ..< triedQuietsLen:
                  if triedQuiets[i] != m:
                    updateHistory(b, triedQuiets[i], malus)
            let captBonus = getCaptureBonus(depth)
            if isCap:
              updateCaptureHistory(b, m, captBonus)
            for i in 0 ..< triedCapturesLen:
              updateCaptureHistory(b, triedCaptures[i], -captBonus)
            let evalToStore = if stack[ply].rawEval ==
                Unknown: NoEval else: int16(stack[ply].rawEval)
            storeTT(hashVal, bestMove, bestScore.int16, depth.int8, BoundBeta,
                ply, evalToStore, wasPV)

            # Update correction history on beta cutoff
            if not inCheck and isQuiet and abs(score) <
                MateThreshold and score > staticEval:
              updateCorrection(b, depth, score - staticEval)
          return bestScore

    # Record tried quiet/capture moves that did not cause a cutoff
    if isQuiet:
      if triedQuietsLen < triedQuiets.len:
        triedQuiets[triedQuietsLen] = m
        inc triedQuietsLen
    elif isCap:
      if triedCapturesLen < triedCaptures.len:
        triedCaptures[triedCapturesLen] = m
        inc triedCapturesLen

  if movesSearched == 0:
    if isSingularSearch:
      return alpha
    return if inCheck: -MateValue + ply
           else: 0

  let bound = if bestScore > alpha: BoundExact else: BoundAlpha
  if not isSingularSearch:
    let evalToStore2 = if stack[ply].rawEval == Unknown: NoEval else: int16(
        stack[ply].rawEval)
    storeTT(hashVal, bestMove, bestScore.int16, depth.int8, bound, ply, evalToStore2, wasPV)

    # Update correction history on fail-low or exact bound
    if not inCheck and
       abs(bestScore) < MateThreshold and
       (bestMove == NullMove or isQuietMove(b, bestMove)) and
       not (bound == BoundAlpha and bestScore >= staticEval):
      updateCorrection(b, depth, bestScore - staticEval)
  return bestScore

proc elapsedMs(info: SearchInfo): int64 {.inline.} =
  (getMonoTime() - info.startTime).inMilliseconds

proc printInfo*(depth, selDepth, score: int, nodes: uint64,
                elapsed: int64, info: SearchInfo) =
  if info.silent: return
  let nps = if elapsed > 0: nodes * 1000 div cast[uint64](elapsed) else: nodes
  var line = "info depth " & $depth &
             " seldepth " & $selDepth &
             " score "
  if score >= MateThreshold:
    let mateIn = (MateValue - score + 1) div 2
    line &= "mate " & $mateIn
  elif score <= -MateThreshold:
    let mateIn = -(MateValue + score + 1) div 2
    line &= "mate " & $mateIn
  else:
    line &= "cp " & $score
  line &= " nodes " & $nodes &
          " nps " & $nps &
          " time " & $elapsed &
          " pv"
  for i in 0 ..< info.pvLen[0]:
    line &= " " & moveToAlgebraic(info.pvTable[0][i])
  writeStdoutLine(line)

proc iterativeDeepening*(b: var Board, info: var SearchInfo): (Move, int) =
  if info.id == 0:
    newTTGeneration()
    ageHistory()

  # Clear killer table for fresh search
  for i in 0 .. MaxPly:
    killerMoves[i][0] = NullMove
    killerMoves[i][1] = NullMove

  refreshNNUE(b, nnueState)

  let maxDepth = if info.depthLimit > 0: min(info.depthLimit, MaxPly - 1)
                 else: MaxPly - 1

  var bestMove = NullMove
  var bestScore = -Infinity

  var completedBestMove = NullMove
  var completedBestScore = -Infinity

  var stack: SearchStack
  for i in 0 .. MaxPly + 1:
    stack[i].move = NullMove
    stack[i].piece = 0'u8
    stack[i].staticEval = Unknown
    stack[i].rawEval = Unknown
    stack[i].reduction = 0

  # aspirationScore seeds the windows for depth >= AspMinDepth
  var aspirationScore = bestScore

  var rootMl: MoveList
  generateMoves(b, rootMl)
  info.rootMovesCount = rootMl.len
  for i in 0 ..< rootMl.len:
    info.rootMoves[i] = rootMl.moves[i]
  for i in 0 ..< MaxMoves:
    info.rootMoveNodes[i] = 0

  for depth in 1 .. maxDepth:
    info.selDepth = depth

    for k in 0 .. MaxPly:
      info.pvLen[k] = 0

    stack[0].staticEval = Unknown
    stack[0].rawEval = Unknown

    var alphaWindow = AspInitAlpha
    var betaWindow = AspInitBeta
    var aspRetries = 0
    var failHighCount = 0
    var searchDepth = depth

    var score = -Infinity
    var converged = false

    while true:
      var alpha = -Infinity
      var beta = Infinity

      if depth >= AspMinDepth:
        alpha = max(-Infinity, aspirationScore - alphaWindow)
        beta = min(Infinity, aspirationScore + betaWindow)

      for k in 0 .. MaxPly:
        info.pvLen[k] = 0
      stack[0].staticEval = Unknown
      stack[0].rawEval = Unknown

      score = negamax[true](b, searchDepth, alpha, beta, 0, info, stack,
          cutnode = false)

      if info.stopFlag != nil and info.stopFlag[].load(moAcquire):
        break

      if depth < AspMinDepth or aspRetries >= AspMaxRetries:
        converged = true
        break

      if score <= alpha:
        alphaWindow = (alphaWindow * AspWideNum) div AspWideDen
        aspirationScore = score
        inc aspRetries
        failHighCount = 0
        searchDepth = depth
        continue

      elif score >= beta:
        betaWindow = (betaWindow * AspWideNum) div AspWideDen
        aspirationScore = score
        inc aspRetries
        inc failHighCount
        if failHighCount <= AspFailHighMaxReduction:
          searchDepth = depth - failHighCount
        else:
          searchDepth = depth
        continue

      converged = true
      break

    let stopped = (info.stopFlag != nil and info.stopFlag[].load(moAcquire)) or
                  shouldStop(info)

    let pvValid = info.pvLen[0] > 0 and info.pvTable[0][0] != NullMove

    if not stopped or depth == 1:
      if pvValid:
        bestScore = score
        bestMove = info.pvTable[0][0]
        if converged:
          completedBestMove = bestMove
          completedBestScore = bestScore
          info.depthCompleted = depth
          info.score = bestScore
          info.completedMove = bestMove
          info.completedPVLen = info.pvLen[0]
          for i in 0 ..< info.pvLen[0]:
            info.completedPV[i] = info.pvTable[0][i]
      elif converged and not stopped:
        discard

    aspirationScore = if pvValid: score else: aspirationScore

    let elapsed = elapsedMs(info)
    if info.id == 0 and pvValid and not stopped:
      let displayNodes = if gNodeAggregator != nil: gNodeAggregator() else: info.nodes
      printInfo(depth, info.selDepth, bestScore, displayNodes, elapsed, info)

      if info.hasTimeManager:
        var bmIdx = -1
        for i in 0 ..< info.rootMovesCount:
          if info.rootMoves[i] == bestMove:
            bmIdx = i
            break
        let bmNodes = if bmIdx >= 0: info.rootMoveNodes[bmIdx] else: 0'u64
        info.timeManager.update(depth, info.nodes, bestMove, bmNodes, bestScore)

        if info.timeManager.stopSoft(elapsed):
          if info.stopFlag != nil: info.stopFlag[].store(true, moRelease)
          break

        if info.timeManager.stopHard(elapsed):
          if info.stopFlag != nil: info.stopFlag[].store(true, moRelease)
          break
      else:
        if elapsed >= info.softLimitMs:
          if info.stopFlag != nil: info.stopFlag[].store(true, moRelease)
          break

      if info.softNodeLimit > 0 and info.nodes >= info.softNodeLimit:
        if info.stopFlag != nil: info.stopFlag[].store(true, moRelease)
        break

    if stopped:
      break

  if bestMove == NullMove:
    if completedBestMove != NullMove:
      bestMove = completedBestMove
      bestScore = completedBestScore
    elif info.pvLen[0] > 0 and info.pvTable[0][0] != NullMove:
      bestMove = info.pvTable[0][0]
    else:
      # Absolute last resort — generate moves and take the first
      var ml: MoveList
      generateMoves(b, ml)
      if ml.len > 0:
        bestMove = ml.moves[0]

  return (bestMove, bestScore)