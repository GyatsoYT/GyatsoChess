import coretypes
import attacks
import board
import bitboard
import history
import see
import movegen

var killerMoves* {.threadvar.}: array[MaxPly + 1, array[2, Move]]

proc storeKiller*(ply: int, m: Move) {.inline.} =
  if killerMoves[ply][0] != m:
    killerMoves[ply][1] = killerMoves[ply][0]
    killerMoves[ply][0] = m

func isCapture*(b: Board, m: Move): bool {.inline.} =
  if m.isEnPassant: return true
  if m.isCastling: return false  # toSq is own rook, not a capture
  b.mailbox[m.toSq.int] != NoPiece

const
  TtMoveScore*     = 2_000_000
  GoodCaptureBase* = 1_000_000
  KillerBase*      = 900_000
  BadCaptureBase*  = -1_000_000

const mvvlvaVictimBonus: array[PieceType, int] = [
  1, 4, 4, 6, 12, 0, 0,
]

const mvvlvaAttackerPenalty: array[PieceType, int] = [
  0, 1, 1, 2, 4, 5, 0,
]
const
  CaptMvvScale* = 32

func mvvlvaScore(attackerPt, victimPt: PieceType): int {.inline.} =
  mvvlvaVictimBonus[victimPt] * 8 - mvvlvaAttackerPenalty[attackerPt]

# Finds the first index in `cur ..< count` holding the maximum score and swaps
# it into position `cur`. The search must keep the FIRST max (the scalar loop
# only replaces `best` on a strictly greater score), so the SIMD scan uses
# strictly-greater lane masks and earliest-lane wins.
when defined(avx2):
  import std/bitops
  import nimsimd/avx2
  import nimsimd/avx
  import nimsimd/sse2

proc pickBest(moves: var array[256, Move],
              scores: var array[256, int32],
              cur, count: int): Move {.inline.} =
  var bestIdx    = cur
  var bestScore = scores[cur]
  var i = cur + 1
  when defined(avx2):
    # SIMD pays off only when enough tail remains to amortize the setup.
    if count - i >= 64:
      while i + 8 <= count:
        let chunk = mm256_loadu_si256(cast[ptr M256i](addr scores[i]))
        let thr   = mm256_cmpgt_epi32(chunk, mm256_set1_epi32(bestScore))
        var mask  = uint32(bitand(mm256_movemask_ps(mm256_castsi256_ps(thr)), 0xFF))
        # Only lanes beating the pre-chunk best are candidates; each accepted
        # lane raises bestScore, so later lanes must re-validate — this keeps
        # strict first-maximum semantics identical to the scalar loop.
        while mask != 0:
          let j = countTrailingZeroBits(mask)
          mask = mask and (mask - 1)
          if scores[i + j] > bestScore:
            bestScore = scores[i + j]
            bestIdx   = i + j
        i += 8
  while i < count:
    if scores[i] > bestScore:
      bestScore = scores[i]
      bestIdx   = i
    inc i
  if bestIdx != cur:
    let tmpMove     = moves[cur]
    let tmpScore    = scores[cur]
    moves[cur]      = moves[bestIdx]
    scores[cur]     = scores[bestIdx]
    moves[bestIdx]  = tmpMove
    scores[bestIdx] = tmpScore
  result = moves[cur]

type MovePickerStage* = enum
  StageTTMove
  StageGenNoisies
  StageGoodNoisies
  StageGenQuiets
  StageQuiets
  StageBadNoisies
  StageDone

type MovePicker* = object
  board*:          ptr Board
  ttMove*:         Move
  ply*:            int
  prevPiece*:      int
  prevToSq*:       int
  prev2Piece*:     int
  prev2ToSq*:      int
  stage*:          MovePickerStage
  noisyMoves:      MoveList
  noisyScores:     array[256, int32]
  noisyCur:        int
  badMoves:        array[256, Move]
  badScores:       array[256, int32]
  badCount:        int
  badCur:          int
  quietMoves:      MoveList
  quietScores:     array[256, int32]
  quietCur:        int
  skipQuietsMark*: bool
  isQSearch*:      bool
  inCheck*:        bool
  seeThreshold*:   int

proc isTTMoveLegal*(b: var Board, m: Move): bool {.inline.} =
  if m == NullMove: return false
  let fromSq = m.fromSq
  let toSq = m.toSq
  let moving = b.mailbox[fromSq.int]
  if moving == NoPiece: return false
  let us = b.stm
  if moving.color != us: return false
  let them = us.opposite()
  let pt = moving.pieceType

  if m.isCastling:
    if pt != King or not b.checkers.isEmpty(): return false
    let isValidRook =
      if us == White: toSq == b.castlingRooks.wk or toSq == b.castlingRooks.wq
      else:           toSq == b.castlingRooks.bk or toSq == b.castlingRooks.bq
    if not isValidRook or toSq == NoSquare: return false
    if b.mailbox[toSq.int] != makePiece(us, Rook): return false
    let kingDst = fromSq.withFile(if fromSq.file < toSq.file: 6 else: 2)
    let rookDst = fromSq.withFile(if fromSq.file < toSq.file: 5 else: 3)
    let toKingDst = rayBetween(fromSq, kingDst)
    let toRook = rayBetween(fromSq, toSq)
    let clearOcc = b.occupied and not fromSq.bit and not toSq.bit
    let clearMask = toKingDst or toRook or kingDst.bit or rookDst.bit
    if not (clearOcc and clearMask).isEmpty(): return false
    b.ensureAttackState()
    if not (b.threats and (toKingDst or kingDst.bit)).isEmpty(): return false
    return not b.pinHV.hasSq(toSq)

  let dest = b.mailbox[toSq.int]
  if dest != NoPiece and dest.color == us: return false
  let kingSq = b.kingSquare(us)

  if m.isEnPassant:
    if pt != Pawn or toSq != b.epSquare or dest != NoPiece: return false
    if not getPawnAttacks(fromSq, us).hasSq(toSq): return false
    let capSq = toSq + (if us == White: -8 else: 8)
    if b.mailbox[capSq.int] != makePiece(them, Pawn): return false
    let occAfter = (b.occupied and not fromSq.bit and not capSq.bit) or toSq.bit
    return (b.attackersTo(kingSq, occAfter, them) and not capSq.bit).isEmpty()

  let promoRank = if us == White: 7 else: 0
  if m.isPromotion:
    if pt != Pawn or toSq.rank != promoRank: return false
  elif pt == Pawn and toSq.rank == promoRank:
    return false

  case pt
  of Pawn:
    let dir = if us == White: 8 else: -8
    let startRank = if us == White: 1 else: 6
    if toSq.int == fromSq.int + dir:
      if dest != NoPiece: return false
    elif toSq.int == fromSq.int + 2 * dir:
      if fromSq.rank != startRank or dest != NoPiece or b.mailbox[fromSq.int + dir] != NoPiece:
        return false
    elif getPawnAttacks(fromSq, us).hasSq(toSq):
      if dest == NoPiece: return false
    else:
      return false
  of Knight:
    if not getKnightAttacks(fromSq).hasSq(toSq): return false
  of Bishop:
    if not getBishopAttacks(fromSq, b.occupied).hasSq(toSq): return false
  of Rook:
    if not getRookAttacks(fromSq, b.occupied).hasSq(toSq): return false
  of Queen:
    if not getQueenAttacks(fromSq, b.occupied).hasSq(toSq): return false
  of King:
    if not getKingAttacks(fromSq).hasSq(toSq): return false
    b.ensureAttackState()
    return not b.threats.hasSq(toSq)
  of NoPieceType:
    return false

  if b.checkers.moreThanOne(): return false
  if not b.checkers.isEmpty():
    let checker = b.checkers.lsb()
    if not (b.checkers or rayBetween(kingSq, checker)).hasSq(toSq): return false

  b.ensureAttackState()
  if (b.pinHV or b.pinD12).hasSq(fromSq):
    if not (rayBetween(kingSq, fromSq) or rayPast(kingSq, fromSq)).hasSq(toSq):
      return false
  true

proc scoreNoisy(b: Board, m: Move): int32 {.inline.} =
  let mt      = m.moveType
  let isPromo = mt == Promotion
  let isEP    = mt == EnPassant
  let isCap   = isEP or (b.mailbox[m.toSq.int] != NoPiece)

  let attackerPt: PieceType =
    if isPromo:
      case m.promoType
      of PromoQueen:  Queen
      of PromoKnight: Knight
      of PromoBishop: Bishop
      of PromoRook:   Rook
    else:
      b.mailbox[m.fromSq.int].pieceType

  let victimPt: PieceType =
    if isEP:    Pawn
    elif isCap: b.mailbox[m.toSq.int].pieceType
    else:       NoPieceType

  let mvvlva     = if victimPt != NoPieceType: mvvlvaScore(attackerPt, victimPt) else: 0
  let promoBonus =
    if not isPromo: 0
    elif attackerPt == Queen or attackerPt == Knight: 500
    else: 200

  let captHist =
    if victimPt != NoPieceType:
      system.int(gHistData.captureHistory[ord(b.mailbox[m.fromSq.int])][
          m.toSq.int][victimPt.ord])
    else: 0

  int32(GoodCaptureBase + promoBonus + mvvlva * CaptMvvScale + captHist)

proc scoreQuiets(b: Board, ml: var MoveList, scores: var array[256, int32],
                 ply, prevPiece, prevToSq, prev2Piece, prev2ToSq: int) {.inline.} =
  ## Thread-local tables and continuation rows are resolved once per batch
  ## instead of once per move.
  let killer0 = killerMoves[ply][0]
  let killer1 = killerMoves[ply][1]
  let hist = gHistData
  let stm = b.stm.ord
  let threats = b.threats
  let cont1 = if prevPiece >= 0: addr hist.continuationHistory[prevPiece][prevToSq] else: nil
  let cont2 = if prev2Piece >= 0: addr hist.continuationHistory2[prev2Piece][prev2ToSq] else: nil
  let pawnRow = addr hist.pawnHistory[pawnHistIdx(b)]
  for i in 0 ..< ml.len:
    let m = ml.moves[i]
    if m == killer0:
      scores[i] = int32(KillerBase + 2 * 1_000)
      continue
    if m == killer1:
      scores[i] = int32(KillerBase + 1 * 1_000)
      continue
    let fromSq   = m.fromSq.int
    let toSq     = m.histToSq.int
    let fromThrt = if threats.hasSq(m.fromSq): 1 else: 0
    let toThrt   = if threats.hasSq(m.histToSq): 1 else: 0
    var score = system.int(hist.historyTable[stm][fromSq][toSq][fromThrt][toThrt])
    let curPiece = ord(b.mailbox[fromSq])
    if cont1 != nil:
      score += 2 * system.int(cont1[][curPiece][toSq])
    if cont2 != nil:
      score += system.int(cont2[][curPiece][toSq])
    score += system.int(pawnRow[][curPiece][toSq])
    scores[i] = int32(score)

proc initMovePicker*(picker: var MovePicker, b: ptr Board,
                     ttMove: Move,
                     ply, prevPiece, prevToSq,
                     prev2Piece, prev2ToSq: int,
                     inCheck, isQSearch: bool,
                     seeThreshold: int = 0) {.inline.} =
  # Search reads threats/pins for every move it gets from the picker.
  b[].ensureAttackState()
  picker.board          = b
  picker.ttMove         = ttMove
  picker.ply            = ply
  picker.prevPiece      = prevPiece
  picker.prevToSq       = prevToSq
  picker.prev2Piece     = prev2Piece
  picker.prev2ToSq      = prev2ToSq
  picker.stage          = StageTTMove
  picker.noisyMoves.len = 0
  picker.noisyCur       = 0
  picker.badCount       = 0
  picker.badCur         = 0
  picker.quietMoves.len = 0
  picker.quietCur       = 0
  picker.skipQuietsMark = isQSearch and not inCheck
  picker.isQSearch      = isQSearch
  picker.inCheck        = inCheck
  picker.seeThreshold   = seeThreshold

proc skipQuiets*(picker: var MovePicker) {.inline.} =
  picker.skipQuietsMark = true
  if picker.stage == StageQuiets:
    picker.stage = if picker.isQSearch: StageDone else: StageBadNoisies

proc next*(picker: var MovePicker): Move {.inline.} =
  let b = picker.board

  while true:
    case picker.stage

    of StageTTMove:
      picker.stage = StageGenNoisies
      if isTTMoveLegal(b[], picker.ttMove):
        return picker.ttMove

    of StageGenNoisies:
      generateCaptures(b[], picker.noisyMoves)
      for i in 0 ..< picker.noisyMoves.len:
        picker.noisyScores[i] = scoreNoisy(b[], picker.noisyMoves.moves[i])
      picker.noisyCur = 0
      picker.stage    = StageGoodNoisies

    of StageGoodNoisies:
      while picker.noisyCur < picker.noisyMoves.len:
        let m = pickBest(picker.noisyMoves.moves, picker.noisyScores,
                         picker.noisyCur, picker.noisyMoves.len)
        inc picker.noisyCur
        if m == picker.ttMove: continue
        if see(b[], m, picker.seeThreshold):
          return m
        else:
          if picker.badCount < picker.badMoves.len:
            picker.badMoves[picker.badCount]  = m
            picker.badScores[picker.badCount] = picker.noisyScores[picker.noisyCur - 1]
            inc picker.badCount

      if picker.isQSearch and picker.skipQuietsMark:
        picker.stage = StageDone
      else:
        picker.stage = StageGenQuiets

    of StageGenQuiets:
      if picker.skipQuietsMark:
        picker.stage = if picker.isQSearch: StageDone else: StageBadNoisies
      else:
        generateQuiets(b[], picker.quietMoves)
        scoreQuiets(b[], picker.quietMoves, picker.quietScores, picker.ply,
                    picker.prevPiece, picker.prevToSq,
                    picker.prev2Piece, picker.prev2ToSq)
        picker.quietCur = 0
        picker.stage    = StageQuiets

    of StageQuiets:
      if picker.skipQuietsMark:
        picker.stage = if picker.isQSearch: StageDone else: StageBadNoisies
        continue

      while picker.quietCur < picker.quietMoves.len:
        let m = pickBest(picker.quietMoves.moves, picker.quietScores,
                         picker.quietCur, picker.quietMoves.len)
        inc picker.quietCur
        if m == picker.ttMove: continue
        return m

      picker.stage = StageBadNoisies

    of StageBadNoisies:
      if picker.isQSearch and picker.skipQuietsMark:
        picker.stage = StageDone
        continue

      while picker.badCur < picker.badCount:
        let m = picker.badMoves[picker.badCur]
        inc picker.badCur
        if m == picker.ttMove: continue
        return m

      picker.stage = StageDone

    of StageDone:
      return NullMove
