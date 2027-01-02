import std/[strutils, atomics, monotimes, times, locks, deques]
import coretypes
import board
import movegen
import perft
import timeman
import search
import tt
import history
import bench
import threads
import searchparams
import genfens
import threatinputs

const moSeqCst = moSequentiallyConsistent

type
  QueuedCmd = object
    cmd: string
    goSeq: int64

proc reply(s: string) {.inline.} =
  writeStdoutLine(s)

var
  gCmdQueue: Deque[QueuedCmd]
  gCmdLock:  Lock
  gCmdCond:  Cond
  gSubmittedGoSeq: Atomic[int64]
  gStoppedUpToSeq: Atomic[int64]
  gPendingGoCount: Atomic[int]
  gReaderThread:   Thread[void]

proc pushCommand(cmd: string, goSeq: int64 = 0) =
  acquire(gCmdLock)
  gCmdQueue.addLast(QueuedCmd(cmd: cmd, goSeq: goSeq))
  signal(gCmdCond)
  release(gCmdLock)

proc popCommand(): QueuedCmd =
  acquire(gCmdLock)
  while gCmdQueue.len == 0:
    wait(gCmdCond, gCmdLock)
  result = gCmdQueue.popFirst()
  release(gCmdLock)

proc inputReader() {.thread.} =
  {.cast(gcsafe).}:
    var line: string
    while true:
      var cmd: string
      var eof = false
      if stdin.readLine(line):
        cmd = line.strip()
      else:
        cmd = "quit"
        eof = true
      if cmd.len == 0: continue

      if cmd == "stop":
        gStoppedUpToSeq.store(gSubmittedGoSeq.load(moSeqCst), moSeqCst)
        gThreadPool.stopFlag.store(true, moRelease)
        continue
      elif cmd == "isready" and gPendingGoCount.load(moSeqCst) > 0:
        reply "readyok"
        continue
      elif cmd == "quit":
        if not eof:
          gStoppedUpToSeq.store(gSubmittedGoSeq.load(moSeqCst), moSeqCst)
          gThreadPool.stopFlag.store(true, moRelease)
        pushCommand(cmd)
        break
      elif cmd == "go" or cmd.startsWith("go "):
        let goSeq = gSubmittedGoSeq.fetchAdd(1'i64, moSeqCst) + 1'i64
        discard gPendingGoCount.fetchAdd(1, moSeqCst)
        pushCommand(cmd, goSeq)
        continue

      pushCommand(cmd)

proc handlePosition(line: string, b: var Board) =
  let tokens = line.splitWhitespace()
  if tokens.len == 0: return
  var idx = 0
  if tokens[0] == "position":
    inc idx
  if idx >= tokens.len:
    b = parseFen(StartPos)
    return

  case tokens[idx]
  of "startpos":
    b = parseFen(StartPos)
    inc idx
  of "frc":
    inc idx
    if idx < tokens.len:
      try:
        let posIdx = parseInt(tokens[idx])
        if posIdx >= 0 and posIdx < 960:
          b = fromFrcIndex(uint32(posIdx))
        else:
          b = parseFen(StartPos)
      except ValueError:
        b = parseFen(StartPos)
      inc idx
    else:
      b = parseFen(StartPos)
  of "dfrc":
    inc idx
    if idx < tokens.len:
      try:
        let posIdx = parseInt(tokens[idx])
        if posIdx >= 0 and posIdx < 960 * 960:
          b = fromDfrcIndex(uint32(posIdx))
        else:
          b = parseFen(StartPos)
      except ValueError:
        b = parseFen(StartPos)
      inc idx
    else:
      b = parseFen(StartPos)
  of "fen":
    inc idx
    var fenParts: seq[string] = @[]
    while idx < tokens.len and tokens[idx] != "moves":
      fenParts.add(tokens[idx])
      inc idx
    b = if fenParts.len > 0: parseFen(fenParts.join(" "))
        else: parseFen(StartPos)
  else:
    b = parseFen(StartPos)

  if idx < tokens.len and tokens[idx] == "moves":
    inc idx
    while idx < tokens.len:
      let tok = tokens[idx]
      inc idx
      if tok.len < 4: continue
      let fromSq = parseSquare(tok[0..1].toLowerAscii())
      let toSq   = parseSquare(tok[2..3].toLowerAscii())
      if fromSq == NoSquare or toSq == NoSquare: continue
      var ml: MoveList
      generateMoves(b, ml)

      var castlingRookSq = NoSquare
      if not gChess960:
        let srcPiece = b.mailbox[fromSq.int]
        if srcPiece.pieceType == King and abs(fromSq.file - toSq.file) == 2:
          let kingside = toSq.file > fromSq.file
          castlingRookSq = b.castlingRooks.rook(b.stm, kingside)

      for i in 0 ..< ml.len:
        let m = ml.moves[i]
        let matchTo = if castlingRookSq != NoSquare and m.isCastling(): castlingRookSq else: toSq
        if m.fromSq == fromSq and m.toSq == matchTo:
          if m.isPromotion() and tok.len >= 5:
            let promoCh = tok[4].toLowerAscii()
            let pt = m.promoType
            let matches = (case promoCh:
              of 'q': pt == PromoQueen
              of 'r': pt == PromoRook
              of 'b': pt == PromoBishop
              of 'n': pt == PromoKnight
              else: false)
            if not matches: continue
          b.makeMove(m)
          break

proc parseIntSafe(s: string, fallback: int = 0): int {.inline.} =
  try: parseInt(s)
  except ValueError: fallback

proc handleGo(line: string, b: Board, goSeq: int64) =
  let tokens = line.splitWhitespace()
  var
    depth = 0
    movetime = 0
    hasMovetime = false
    wtime = 0
    btime = 0
    hasWtime = false
    hasBtime = false
    winc = 0
    binc = 0
    movestogo = 0
    infinite = false
    nodes: uint64 = 0
    sn: uint64 = 0
    hn: uint64 = 0

  var i = 1
  while i < tokens.len:
    case tokens[i]:
    of "depth":
      inc i
      if i < tokens.len: depth = parseIntSafe(tokens[i])
    of "movetime":
      inc i
      if i < tokens.len:
        movetime = parseIntSafe(tokens[i])
        hasMovetime = true
    of "wtime":
      inc i
      if i < tokens.len:
        wtime = parseIntSafe(tokens[i])
        hasWtime = true
    of "btime":
      inc i
      if i < tokens.len:
        btime = parseIntSafe(tokens[i])
        hasBtime = true
    of "winc":
      inc i
      if i < tokens.len: winc = parseIntSafe(tokens[i])
    of "binc":
      inc i
      if i < tokens.len: binc = parseIntSafe(tokens[i])
    of "movestogo":
      inc i
      if i < tokens.len: movestogo = parseIntSafe(tokens[i])
    of "infinite":
      infinite = true
    of "nodes":
      inc i
      if i < tokens.len:
        try: nodes = parseBiggestUInt(tokens[i])
        except ValueError: discard
    of "sn":
      inc i
      if i < tokens.len:
        try: sn = parseBiggestUInt(tokens[i])
        except ValueError: discard
    of "hn":
      inc i
      if i < tokens.len:
        try: hn = parseBiggestUInt(tokens[i])
        except ValueError: discard
    else:
      discard
    inc i

  if depth < 0: depth = 0

  if nodes > 0 and sn == 0:
    sn = nodes
  if sn > 0 and hn == 0:
    hn = if sn > high(uint64) div 8: high(uint64) else: sn * 8
  if sn > 0 and hn <= sn:
    hn = if sn == high(uint64): high(uint64) else: sn + 1

  var softMs: int64
  var hardMs: int64
  var hasTm = false
  var tm: TimeManager
  if infinite or ((depth > 0 or sn > 0 or hn > 0) and not hasMovetime and not hasWtime and not hasBtime):
    softMs = int64(high(int32))
    hardMs = int64(high(int32))
  elif hasMovetime:
    softMs = int64(high(int32))
    hardMs = int64(max(1, movetime))
  else:
    let hasMyTime = if b.stm == White: hasWtime else: hasBtime
    let myTime = if b.stm == White: wtime else: btime
    let myInc  = if b.stm == White: winc  else: binc
    if hasMyTime:
      tm = initTimeManager(max(0, myTime), max(0, myInc), max(0, movestogo), gMoveOverhead)
      hasTm = true
      softMs = tm.optTime
      hardMs = tm.maxTime
    else:
      softMs = int64(high(int32))
      hardMs = int64(high(int32))

  let startTime = getMonoTime()

  dispatchHelpers(b, startTime, softMs, hardMs, depth, hn, sn)

  if gStoppedUpToSeq.load(moSeqCst) >= goSeq:
    gThreadPool.stopFlag.store(true, moRelease)

  var t0 = gThreadPool.threads[0]
  t0.board          = b
  t0.info.id        = 0
  t0.info.startTime = startTime
  t0.info.softLimitMs  = softMs
  t0.info.hardLimitMs  = hardMs
  t0.info.timeManager  = tm
  t0.info.hasTimeManager = hasTm
  t0.info.depthLimit   = depth
  t0.info.nodeLimit    = hn
  t0.info.softNodeLimit = sn
  t0.info.nodes        = 0
  t0.info.selDepth     = 0
  t0.info.silent       = false
  t0.info.stopFlag     = addr gThreadPool.stopFlag
  t0.info.depthCompleted = 0
  t0.info.score        = 0
  t0.info.completedMove = NullMove
  t0.info.completedPVLen = 0
  zeroMem(addr t0.stack, sizeof(SearchStack))

  let (fallbackMove, fallbackScore) = iterativeDeepening(t0.board, t0.info)

  # Block until all helpers stop.
  waitHelpers()

  let winner  = selectBestThread()
  let winTd   = gThreadPool.threads[winner]
  var bestMove = winTd.info.completedMove
  var printDepth = winTd.info.depthCompleted
  var printScore = winTd.info.score
  var printPvLen = winTd.info.completedPVLen
  if printDepth == 0 or bestMove == NullMove:
    bestMove = fallbackMove
    printScore = fallbackScore
    printDepth = 0
    printPvLen = 0
  let mv = if bestMove == NullMove: "0000" else: moveToAlgebraic(bestMove)

  # Print a final info line from the winner when a valid completed PV exists.
  if printDepth > 0 and printPvLen > 0:
    let elapsed  = (getMonoTime() - startTime).inMilliseconds
    let allNodes = totalNodes()
    var finalInfo = winTd.info
    finalInfo.silent = false
    finalInfo.pvLen[0] = printPvLen
    for i in 0 ..< printPvLen:
      finalInfo.pvTable[0][i] = winTd.info.completedPV[i]
    printInfo(printDepth, winTd.info.selDepth,
              printScore, allNodes, elapsed, finalInfo)

  reply "bestmove " & mv

proc handlePerft(args: string, b: var Board) =
  let depthStr = args.strip()
  if depthStr.len == 0:
    reply "Usage: perft <depth>"
    return
  var depth = 0
  try: depth = parseInt(depthStr)
  except ValueError:
    reply "Invalid depth: " & depthStr
    return
  if depth <= 0:
    reply "Depth must be >= 1"
    return
  perftBenchmark(b, depth)

proc handleDumpThreats(fen: string) =
  let text = fen.strip()
  if text.len == 0:
    reply "Usage: dumpthreats <fen>"
    return
  let board = parseFen(text)
  let position = snapshotThreatPosition(board)
  for perspective in [White, Black]:
    var features {.noinit.}: array[ThreatBufferSize, uint32]
    let count = collectRefreshThreats(position, perspective, features)
    for i in 1..<count:
      let value = features[i]
      var j = i
      while j > 0 and features[j - 1] > value:
        features[j] = features[j - 1]
        dec j
      features[j] = value
    var line = "info string threats " & (if perspective == White: "white" else: "black")
    for i in 0..<count:
      line.add(" " & $(features[i] div uint32(ThreatBufferSize)))
    reply line

proc stopSearch() =
  gThreadPool.stopFlag.store(true, moRelease)

proc runUciLoop*() =
  var currentBoard = parseFen(StartPos)

  gCmdQueue = initDeque[QueuedCmd]()
  initLock(gCmdLock)
  initCond(gCmdCond)
  gSubmittedGoSeq.store(0'i64, moSeqCst)
  gStoppedUpToSeq.store(0'i64, moSeqCst)
  gPendingGoCount.store(0, moSeqCst)
  createThread(gReaderThread, inputReader)

  while true:
    let item = popCommand()
    let line = item.cmd

    case line:
    of "quit":
      stopSearch()
      destroyThreadPool(deinitSync = true)
      freeSharedHistory()
      freeTT()
      break

    of "uci":
      reply "id name Gyatso v1.6.5"
      reply "id author Gyatso Neesham"
      reply "option name UCI_Chess960 type check default false"
      reply "option name Hash type spin default 16 min 1 max 65536"
      reply "option name Threads type spin default 1 min 1 max 512"
      reply "option name Move Overhead type spin default 10 min 0 max 5000"
      reply "uciok"

    of "isready":
      reply "readyok"

    of "ucinewgame":
      stopSearch()
      waitHelpers()
      clearTT()
      clearAllHistory()
      currentBoard = parseFen(StartPos)

    of "d":
      reply currentBoard.toFen()

    else:
      if line.startsWith("setoption "):
        let parts = line.splitWhitespace()
        var nameIdx  = -1
        var valueIdx = -1
        for idx in 0 ..< parts.len:
          let low = parts[idx].toLowerAscii()
          if low == "name"  and nameIdx < 0  and idx + 1 < parts.len: nameIdx  = idx + 1
          if low == "value" and nameIdx >= 0 and idx + 1 < parts.len: valueIdx = idx + 1
        if nameIdx >= 0 and valueIdx > nameIdx:
          let optName = parts[nameIdx ..< (valueIdx - 1)].join(" ").toLowerAscii()
          case optName:
          of "hash":
            try:
              let mb = clamp(parseInt(parts[valueIdx]), 1, 65536)
              stopSearch()
              waitHelpers()
              initTT(mb)
              reply "info string Hash set to " & $mb & " MB (huge pages: " & (if hugePagesActive: "active" else: "inactive") & ")"
            except ValueError: discard
          of "threads":
            try:
              let n = clamp(parseInt(parts[valueIdx]), 1, MaxSearchThreads)
              stopSearch()
              waitHelpers()
              initThreadPool(n)
            except ValueError: discard
          of "uci_chess960":
            gChess960 = parts[valueIdx].toLowerAscii() == "true"
          of "move overhead", "moveoverhead":
            try: gMoveOverhead = clamp(parseInt(parts[valueIdx]), 0, 5000)
            except ValueError: discard
          else: discard

      elif line.startsWith("position"):
        handlePosition(line, currentBoard)

      elif line == "go" or line.startsWith("go "):
        try:
          handleGo(line, currentBoard, item.goSeq)
        finally:
          discard gPendingGoCount.fetchSub(1, moSeqCst)

      elif line.startsWith("perft "):
        handlePerft(line[6..^1], currentBoard)

      elif line == "perft":
        reply "Usage: perft <depth>"

      elif line.startsWith("dumpthreats "):
        handleDumpThreats(line["dumpthreats ".len..^1])

      elif line == "dumpthreats":
        reply "Usage: dumpthreats <fen>"

      elif line == "bench":
        stopSearch()
        runBench(DefaultBenchDepth)

      elif line.startsWith("bench "):
        stopSearch()
        let depthStr = line[6..^1].strip()
        var d = DefaultBenchDepth
        try: d = parseInt(depthStr)
        except ValueError:
          reply "Invalid depth: " & depthStr
        if d > 0:
          runBench(d)
        else:
          reply "Depth must be >= 1"

      elif line.startsWith("genfens"):
        stopSearch()
        runGenfens(line)

  joinThread(gReaderThread)
  deinitCond(gCmdCond)
  deinitLock(gCmdLock)
