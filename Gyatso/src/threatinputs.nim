import coretypes, bitboard, attacks, board

const
  ThreatInputs* = 60144
  ThreatBufferSize* = 384
  ThreatDeltaCapacity* = 128
  InvalidThreat* = high(uint16)

  ThreatTargetCount: array[5, int] = [3, 5, 4, 4, 5]
  ThreatTargetMap: array[5, array[6, int]] = [
    [0, 1, -1, 2, -1, -1],
    [0, 1, 2, 3, 4, -1],
    [0, 1, 2, 3, -1, -1],
    [0, 1, 2, 3, -1, -1],
    [0, 1, 2, 3, 4, -1]
  ]

type
  ThreatPosition* = object
    byPiece*: array[12, Bitboard]
    mailbox*: array[64, Piece]
    occupied*: Bitboard

  ThreatList* = object
    count*: array[Color, int]
    indices*: array[Color, array[ThreatDeltaCapacity, uint32]]

  ThreatDiff* = object
    adds*: ThreatList
    subs*: ThreatList

var
  threatTablesReady = false
  threatAttackIndex: array[2, array[6, array[2, array[6, array[2, uint16]]]]]
  threatSquareOffset: array[2, array[5, array[64, int]]]
  threatRank: array[2, array[5, array[64, array[64, uint8]]]]

proc pieceAttacks(pt: PieceType, color: Color, sq: Square,
                  occupancy: Bitboard): Bitboard {.inline.} =
  case pt
  of Pawn: getPawnAttacks(sq, color)
  of Knight: getKnightAttacks(sq)
  of Bishop: getBishopAttacks(sq, occupancy)
  of Rook: getRookAttacks(sq, occupancy)
  of Queen: getQueenAttacks(sq, occupancy)
  else: Bitboard(0)

proc threatAttackersTo(sq: Square, occupancy: Bitboard,
                       whitePawns, blackPawns, knights, bishops,
                       rooks: Bitboard): Bitboard {.inline, gcsafe.}

proc initThreatIndex*() =
  if threatTablesReady: return
  for attackerSide in 0..<2:
    for attackerOrd in 0..<6:
      for victimSide in 0..<2:
        for victimOrd in 0..<6:
          for fromBelowTo in 0..<2:
            threatAttackIndex[attackerSide][attackerOrd][victimSide][victimOrd][fromBelowTo] =
              InvalidThreat

  var globalOffset = 0
  for relativeColor in 0..1:
    let color = Color(relativeColor)
    for ptOrd in 0..<5:
      let pt = PieceType(ptOrd)
      var pieceOffset = 0
      for fromIdx in 0..<64:
        threatSquareOffset[relativeColor][ptOrd][fromIdx] = pieceOffset
        let fromSq = Square(fromIdx)
        let emptyAttacks = pieceAttacks(pt, color, fromSq, Bitboard(0))
        for toIdx in 0..<64:
          var belowCount = 0
          var targets = emptyAttacks
          while targets != Bitboard(0):
            let target = poplsb(targets)
            if target.int < toIdx: inc belowCount
          threatRank[relativeColor][ptOrd][fromIdx][toIdx] = uint8(belowCount)
        if not (pt == Pawn and fromSq.rank in [0, 7]):
          pieceOffset += emptyAttacks.popcount()

      for victimSide in 0..<2:
        for victimOrd in 0..<6:
          let victimMap = ThreatTargetMap[ptOrd][victimOrd]
          if victimMap < 0: continue
          let baseIndex = globalOffset +
            (victimSide * ThreatTargetCount[ptOrd] + victimMap) * pieceOffset
          for fromBelowTo in 0..<2:
            let duplicateDirection = victimOrd == ptOrd and
              (relativeColor != victimSide or ptOrd != Pawn.ord)
            if duplicateDirection and fromBelowTo != 0: continue
            threatAttackIndex[relativeColor][ptOrd][victimSide][victimOrd][fromBelowTo] =
              uint16(baseIndex)

      globalOffset += 2 * ThreatTargetCount[ptOrd] * pieceOffset
  doAssert globalOffset == ThreatInputs,
    "Threat index layout must cover exactly 60,144 inputs"
  threatTablesReady = true

proc threatIndex*(perspective: Color, kingSq: Square,
                  attackerColor: Color, attackerType: PieceType,
                  fromSq: Square, victimColor: Color,
                  victimType: PieceType, targetSq: Square): uint16 {.inline.} =
  if attackerType == King: return InvalidThreat
  let attackerOrd = attackerType.ord
  let victimOrd = victimType.ord
  let squareMask = (if perspective == Black: 56 else: 0) xor
                   (if kingSq.file >= 4: 7 else: 0)
  let fromIdx = fromSq.int xor squareMask
  let toIdx = targetSq.int xor squareMask
  let attackerSide = if attackerColor == perspective: 0 else: 1
  let victimSide = if victimColor == perspective: 0 else: 1

  let baseIndex = threatAttackIndex[attackerSide][attackerOrd][victimSide][victimOrd][ord(fromIdx < toIdx)]
  if baseIndex == InvalidThreat: return InvalidThreat

  let index = system.int(baseIndex) +
    threatSquareOffset[attackerSide][attackerOrd][fromIdx] +
    system.int(threatRank[attackerSide][attackerOrd][fromIdx][toIdx])
  assert index >= 0 and index < ThreatInputs
  uint16(index)

proc snapshotThreatPosition*(b: Board): ThreatPosition =
  result.byPiece = b.byPiece
  result.mailbox = b.mailbox
  result.occupied = b.occupied

proc removeSnapshotPiece(position: var ThreatPosition, sq: Square) {.inline.} =
  let piece = position.mailbox[sq.int]
  if piece == NoPiece: return
  let sqBit = bit(sq)
  position.byPiece[piece.ord] = position.byPiece[piece.ord] and not sqBit
  position.occupied = position.occupied and not sqBit
  position.mailbox[sq.int] = NoPiece

proc putSnapshotPiece(position: var ThreatPosition, piece: Piece,
                      sq: Square) {.inline.} =
  let sqBit = bit(sq)
  position.byPiece[piece.ord] = position.byPiece[piece.ord] or sqBit
  position.occupied = position.occupied or sqBit
  position.mailbox[sq.int] = piece

proc applyThreatMove*(before: ThreatPosition, b: Board,
                      m: Move): ThreatPosition =
  result = before
  let fromSq = m.fromSq
  let toSq = m.toSq
  let moving = b.mailbox[fromSq.int]
  if m.isCastling:
    let kingTo = if fromSq.file < toSq.file: fromSq.withFile(6)
                 else: fromSq.withFile(2)
    let rookTo = if fromSq.file < toSq.file: fromSq.withFile(5)
                 else: fromSq.withFile(3)
    result.removeSnapshotPiece(fromSq)
    result.removeSnapshotPiece(toSq)
    result.putSnapshotPiece(moving, kingTo)
    result.putSnapshotPiece(makePiece(b.stm, Rook), rookTo)
  elif m.isEnPassant:
    let capturedSq = toSq + (if b.stm == White: -8 else: 8)
    result.removeSnapshotPiece(capturedSq)
    result.removeSnapshotPiece(fromSq)
    result.putSnapshotPiece(moving, toSq)
  elif m.isPromotion:
    result.removeSnapshotPiece(fromSq)
    result.removeSnapshotPiece(toSq)
    let promotedType = case m.promoType
      of PromoKnight: Knight
      of PromoBishop: Bishop
      of PromoRook: Rook
      of PromoQueen: Queen
    result.putSnapshotPiece(makePiece(b.stm, promotedType), toSq)
  else:
    result.removeSnapshotPiece(toSq)
    result.removeSnapshotPiece(fromSq)
    result.putSnapshotPiece(moving, toSq)

proc collectRefreshThreats*(position: ThreatPosition, perspective: Color,
                           output: var array[ThreatBufferSize, uint32]): int =
  doAssert threatTablesReady, "Call initThreatIndex before collecting threats"
  let kingSq = position.byPiece[makePiece(perspective, King).ord].lsb()
  for attackerOrd in 0..<12:
    let attacker = Piece(attackerOrd)
    let attackerType = attacker.pieceType
    if attackerType == King or attacker == NoPiece: continue
    var attackers = position.byPiece[attackerOrd]
    while attackers != Bitboard(0):
      let fromSq = poplsb(attackers)
      var victims = pieceAttacks(attackerType, attacker.color, fromSq,
                                  position.occupied) and position.occupied
      while victims != Bitboard(0):
        let targetSq = poplsb(victims)
        let victim = position.mailbox[targetSq.int]
        if victim == NoPiece or victim.pieceType == King: continue
        let index = threatIndex(perspective, kingSq, attacker.color,
          attackerType, fromSq, victim.color, victim.pieceType, targetSq)
        if index != InvalidThreat:
          doAssert result < output.len,
            "Threat feature count exceeds the 384-entry per-perspective buffer"
          output[result] = uint32(index) * uint32(ThreatBufferSize)
          inc result

proc appendThreat(list: var ThreatList,
                  kings: array[Color, Square], attacker: Piece,
                  fromSq: Square, victim: Piece, targetSq: Square) {.inline, gcsafe.} =
  for perspective in [White, Black]:
    let index = threatIndex(perspective, kings[perspective], attacker.color,
      attacker.pieceType, fromSq, victim.color, victim.pieceType, targetSq)
    if index != InvalidThreat:
      assert list.count[perspective] < ThreatDeltaCapacity,
        "Threat move delta exceeds the 128-entry per-perspective buffer"
      list.indices[perspective][list.count[perspective]] =
        uint32(index) * uint32(ThreatBufferSize)
      inc list.count[perspective]

proc processChangedThreatSquares(position: ThreatPosition,
                                 changedSquares: Bitboard,
                                 kings: array[Color, Square],
                                 list: var ThreatList) {.gcsafe.} =
  let kingMask = position.byPiece[WhiteKing.ord] or position.byPiece[BlackKing.ord]
  let nonKings = position.occupied and not kingMask
  var changedAttackers = changedSquares and nonKings
  while changedAttackers != Bitboard(0):
    let fromSq = poplsb(changedAttackers)
    let attacker = position.mailbox[fromSq.int]
    var victims = pieceAttacks(attacker.pieceType, attacker.color, fromSq,
      position.occupied) and nonKings
    while victims != Bitboard(0):
      let targetSq = poplsb(victims)
      list.appendThreat(kings, attacker, fromSq,
        position.mailbox[targetSq.int], targetSq)

  let whitePawns = position.byPiece[WhitePawn.ord]
  let blackPawns = position.byPiece[BlackPawn.ord]
  let knights = position.byPiece[WhiteKnight.ord] or position.byPiece[BlackKnight.ord]
  let bishops = position.byPiece[WhiteBishop.ord] or position.byPiece[BlackBishop.ord] or
                position.byPiece[WhiteQueen.ord] or position.byPiece[BlackQueen.ord]
  let rooks = position.byPiece[WhiteRook.ord] or position.byPiece[BlackRook.ord] or
              position.byPiece[WhiteQueen.ord] or position.byPiece[BlackQueen.ord]
  var changedVictims = changedSquares and nonKings
  while changedVictims != Bitboard(0):
    let targetSq = poplsb(changedVictims)
    let victim = position.mailbox[targetSq.int]
    var attackers = threatAttackersTo(targetSq, position.occupied,
      whitePawns, blackPawns, knights, bishops, rooks) and
                    nonKings and not changedSquares
    while attackers != Bitboard(0):
      let fromSq = poplsb(attackers)
      list.appendThreat(kings, position.mailbox[fromSq.int], fromSq,
        victim, targetSq)

proc threatAttackersTo(sq: Square, occupancy: Bitboard,
                       whitePawns, blackPawns, knights, bishops,
                       rooks: Bitboard): Bitboard {.inline, gcsafe.} =
  (getPawnAttacks(sq, Black) and whitePawns) or
  (getPawnAttacks(sq, White) and blackPawns) or
  (getKnightAttacks(sq) and knights) or
  (getBishopAttacks(sq, occupancy) and bishops) or
  (getRookAttacks(sq, occupancy) and rooks)

proc collectThreatDiff*(before, after: ThreatPosition,
                        diff: var ThreatDiff) {.gcsafe.} =
  for perspective in [White, Black]:
    diff.adds.count[perspective] = 0
    diff.subs.count[perspective] = 0
  var changedSquares = Bitboard(0)
  for piece in 0..<12:
    changedSquares = changedSquares or (before.byPiece[piece] xor after.byPiece[piece])

  let occupancyBefore = before.occupied
  let occupancyAfter = after.occupied
  let rookSlidersBefore = before.byPiece[WhiteQueen.ord] or before.byPiece[BlackQueen.ord] or
                          before.byPiece[WhiteRook.ord] or before.byPiece[BlackRook.ord]
  let bishopSlidersBefore = before.byPiece[WhiteQueen.ord] or before.byPiece[BlackQueen.ord] or
                            before.byPiece[WhiteBishop.ord] or before.byPiece[BlackBishop.ord]
  let rookSlidersAfter = after.byPiece[WhiteQueen.ord] or after.byPiece[BlackQueen.ord] or
                         after.byPiece[WhiteRook.ord] or after.byPiece[BlackRook.ord]
  let bishopSlidersAfter = after.byPiece[WhiteQueen.ord] or after.byPiece[BlackQueen.ord] or
                           after.byPiece[WhiteBishop.ord] or after.byPiece[BlackBishop.ord]
  let kings = [after.byPiece[WhiteKing.ord].lsb(), after.byPiece[BlackKing.ord].lsb()]

  var slidersBefore = Bitboard(0)
  var slidersAfter = Bitboard(0)
  var changed = changedSquares
  while changed != Bitboard(0):
    let sq = poplsb(changed)
    slidersBefore = slidersBefore or
      (getBishopAttacks(sq, occupancyBefore) and bishopSlidersBefore) or
      (getRookAttacks(sq, occupancyBefore) and rookSlidersBefore)
    slidersAfter = slidersAfter or
      (getBishopAttacks(sq, occupancyAfter) and bishopSlidersAfter) or
      (getRookAttacks(sq, occupancyAfter) and rookSlidersAfter)

  let affectedSliders = (slidersBefore or slidersAfter) and not changedSquares
  before.processChangedThreatSquares(changedSquares, kings, diff.subs)
  after.processChangedThreatSquares(changedSquares, kings, diff.adds)

  let kingsAfter = after.byPiece[WhiteKing.ord] or after.byPiece[BlackKing.ord]
  let nonKingsBefore = before.occupied and
    not (before.byPiece[WhiteKing.ord] or before.byPiece[BlackKing.ord])
  let nonKingsAfter = after.occupied and not kingsAfter
  var sliders = affectedSliders and nonKingsAfter
  while sliders != Bitboard(0):
    let fromSq = poplsb(sliders)
    let piece = after.mailbox[fromSq.int]
    let oldAttacks = pieceAttacks(piece.pieceType, piece.color, fromSq,
      occupancyBefore) and nonKingsBefore and not changedSquares
    let newAttacks = pieceAttacks(piece.pieceType, piece.color, fromSq,
      occupancyAfter) and nonKingsAfter and not changedSquares
    var dropped = oldAttacks and not newAttacks
    while dropped != Bitboard(0):
      let targetSq = poplsb(dropped)
      diff.subs.appendThreat(kings, piece, fromSq,
        before.mailbox[targetSq.int], targetSq)
    var gained = newAttacks and not oldAttacks
    while gained != Bitboard(0):
      let targetSq = poplsb(gained)
      diff.adds.appendThreat(kings, piece, fromSq,
        after.mailbox[targetSq.int], targetSq)
