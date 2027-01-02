import std/[os, strutils]
import attacks
import board
import evaluate
import uci
import tt
import searchparams
import history
import bench
import perft
import threads
import genfens

when isMainModule:
  initAttacks()
  initTT(16)
  initTables()
  initNNUE()
  initHistoryModule()
  initThreadPool(1)

  let args = commandLineParams()
  if args.len >= 1:
    let firstArg = args[0].strip().toLowerAscii()
    if firstArg == "bench":
      var depth = DefaultBenchDepth
      if args.len >= 2:
        try: depth = parseInt(args[1])
        except ValueError: discard
      runBench(depth)
      quit(0)
    elif firstArg == "perft":
      if args.len < 2:
        echo "Usage: perft <depth>"
        quit(1)
      var depth = 0
      try: depth = parseInt(args[1])
      except ValueError:
        echo "Invalid depth: " & args[1]
        quit(1)
      if depth <= 0:
        echo "Depth must be >= 1"
        quit(1)
      var b = parseFen(StartPos)
      perftBenchmark(b, depth)
      quit(0)
    elif firstArg.startsWith("genfens"):
      let fullCmd = args.join(" ")
      runGenfens(fullCmd)
      quit(0)

  runUciLoop()
