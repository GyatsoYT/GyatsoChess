import coretypes, bitboard, board, nnuetypes, threatinputs
import std/[streams, strutils]
import simd
when defined(nnueStats):
    import std/atomics

const RefreshTileRegs = if HL mod (12 * CHUNK_SIZE) == 0: 12 else: 8
static: doAssert HL mod (RefreshTileRegs * CHUNK_SIZE) == 0

func kingBucket*(perspective: Color, kingSq: Square): int {.inline.} =
    var rel = kingSq.int
    if perspective == Black: rel = rel xor 56
    if (kingSq.int mod 8) > 3: rel = rel xor 7
    result = system.int(KingBucketLayout[(rel shr 3) * 4 + (rel and 7)])

func featureIndex*(perspective, pieceColor: Color, pt: PieceType, sq: Square, perspectiveKingSq: Square): int {.inline.} =
    let colorIdx = if perspective == pieceColor: 0 else: 1
    let ptIdx = pt.ord  # Pawn=0..King=5
    var sqIdx = if perspective == White: sq.int else: (sq.int xor 56)
    # Horizontal mirror: flip file when perspective king is on files e-h
    if (perspectiveKingSq.int mod 8) > 3:
        sqIdx = sqIdx xor 7
    result = kingBucket(perspective, perspectiveKingSq) * FtPerBucket +
             (colorIdx * 6 + ptIdx) * 64 + sqIdx

const
    NNUE_EMBEDDED* = staticRead("../Net/GyatsoNet512TI_16IBx16x32.bin")
    NNUE_PAIRWISE_PERMUTATION = staticRead("../Net/GyatsoNet512TI_16IBx16x32.perm")
    NNUE_RAW_BYTES* = FT_IN * HL * 2 + ThreatInputs * HL + HL * 2 + HL * L2_SIZE +
                     L2_SIZE * 4 + L2_SIZE * L3_SIZE * 4 +
                     L3_SIZE * 4 + L3_SIZE * 4 + 4
    NNUE_PADDING_BYTES* = (64 - NNUE_RAW_BYTES mod 64) mod 64
    NNUE_FILE_BYTES* = NNUE_RAW_BYTES + NNUE_PADDING_BYTES
    NNUE_NNZ_INDEX_LUT: array[256, array[8, uint16]] = block:
        var table: array[256, array[8, uint16]]
        for mask in 0..255:
            var count = 0
            for bit in 0..7:
                if (mask and (1 shl bit)) != 0:
                    table[mask][count] = uint16(bit)
                    inc count
        table
    NNUE_NNZ_COUNT_LUT: array[256, uint8] = block:
        var table: array[256, uint8]
        for mask in 0..255:
            var count = 0
            for bit in 0..7:
                if (mask and (1 shl bit)) != 0:
                    inc count
            table[mask] = uint8(count)
        table

static:
    doAssert ThreatInputs == 60144
    doAssert InputBuckets == 16
    doAssert FT_IN == 12288
    doAssert NNUE_RAW_BYTES == 43388228
    doAssert NNUE_FILE_BYTES == 43388288

proc readPairwisePermutation(): array[PAIR_COUNT, int] =
    let values = NNUE_PAIRWISE_PERMUTATION.splitWhitespace()
    if values.len != PAIR_COUNT:
        raise newException(IOError, "NNUE permutation must contain exactly " & $PAIR_COUNT & " indices")

    var seen: array[PAIR_COUNT, bool]
    for newIndex, token in values:
        var oldIndex: int
        try:
            oldIndex = parseInt(token)
        except ValueError:
            raise newException(IOError, "Invalid integer in NNUE permutation: " & token)
        if oldIndex < 0 or oldIndex >= PAIR_COUNT or seen[oldIndex]:
            raise newException(IOError, "NNUE permutation indices must be unique values in 0.." & $(PAIR_COUNT - 1))
        result[newIndex] = oldIndex
        seen[oldIndex] = true

when defined(nnueStats):
    const NNUE_STATS_SAMPLE_MASK = 4095'u64
    var nnueStatsEvalCounter {.global.}: Atomic[system.uint64]
    var nnueStatsSampleCounter {.global.}: Atomic[system.uint64]
    var nnueStatsNonzeroBlocks {.global.}: Atomic[system.uint64]
    var nnueStatsActivationCounts {.global.}: array[PAIR_COUNT, Atomic[system.uint64]]

    proc recordPairwiseStats(inputs: ptr uint8) {.inline.} =
        let ticket = nnueStatsEvalCounter.fetchAdd(1'u64, moRelaxed)
        if (ticket and NNUE_STATS_SAMPLE_MASK) == 0:
            let values = cast[ptr UncheckedArray[uint8]](inputs)
            var activeBlocks = 0'u64
            for pairIndex in 0..<PAIR_COUNT:
                if values[pairIndex] != 0:
                    discard nnueStatsActivationCounts[pairIndex].fetchAdd(1'u64, moRelaxed)
                if values[PAIR_COUNT + pairIndex] != 0:
                    discard nnueStatsActivationCounts[pairIndex].fetchAdd(1'u64, moRelaxed)
            for blockIdx in 0..<(HL div 4):
                if values[blockIdx * 4] != 0 or values[blockIdx * 4 + 1] != 0 or
                   values[blockIdx * 4 + 2] != 0 or values[blockIdx * 4 + 3] != 0:
                    inc activeBlocks
            discard nnueStatsNonzeroBlocks.fetchAdd(activeBlocks, moRelaxed)
            discard nnueStatsSampleCounter.fetchAdd(1'u64, moRelaxed)

    proc writeNNUEActivationStats*(path: string) =
        let samples = nnueStatsSampleCounter.load(moRelaxed)
        let blocks = nnueStatsNonzeroBlocks.load(moRelaxed)
        var output = newFileStream(path, fmWrite)
        if output == nil:
            raise newException(IOError, "Cannot write NNUE activation stats: " & path)
        defer: output.close()
        output.writeLine("# samples " & $samples)
        output.writeLine("# nonzero_blocks " & $blocks)
        for i in 0..<PAIR_COUNT:
            output.writeLine($i & " " & $nnueStatsActivationCounts[i].load(moRelaxed))

proc readU8(data: string, offset: var int): uint8 {.inline.} =
    result = uint8(ord(data[offset]))
    inc offset

proc readI8(data: string, offset: var int): int8 {.inline.} =
    result = cast[int8](data.readU8(offset))

proc readI16(data: string, offset: var int): int16 {.inline.} =
    let lo = uint16(data.readU8(offset))
    let hi = uint16(data.readU8(offset))
    result = cast[int16](lo or (hi shl 8))

proc readI32(data: string, offset: var int): int32 {.inline.} =
    let b0 = uint32(data.readU8(offset))
    let b1 = uint32(data.readU8(offset))
    let b2 = uint32(data.readU8(offset))
    let b3 = uint32(data.readU8(offset))
    result = cast[int32](b0 or (b1 shl 8) or (b2 shl 16) or (b3 shl 24))

proc loadNetworkFromBytes*(net: ptr NNUENetwork, data: string) =
    if data.len != NNUE_FILE_BYTES:
        raise newException(IOError,
            "Invalid multilayer NNUE length: got " & $data.len &
            " bytes; expected " & $NNUE_FILE_BYTES & " (raw tensors plus Bullet padding)")

    const PaddingMarker = "bullet"
    for i in 0..<NNUE_PADDING_BYTES:
        if data[NNUE_RAW_BYTES + i] != PaddingMarker[i mod PaddingMarker.len]:
            raise newException(IOError, "Invalid multilayer NNUE padding marker")

    var offset = 0
    let permutation = readPairwisePermutation()
    var newIndexByOld: array[PAIR_COUNT, int]
    for newIndex, oldIndex in permutation:
        newIndexByOld[oldIndex] = newIndex

    for hidden in 0..<HL:
        let side = hidden div PAIR_COUNT
        let pair = hidden mod PAIR_COUNT
        let permutedHidden = side * PAIR_COUNT + newIndexByOld[pair]
        for feature in 0..<FT_IN:
            net.ftWeight[feature][permutedHidden] = data.readI16(offset)

    for hidden in 0..<HL:
        let side = hidden div PAIR_COUNT
        let pair = hidden mod PAIR_COUNT
        let permutedHidden = side * PAIR_COUNT + newIndexByOld[pair]
        for feature in 0..<ThreatInputs:
            net.threatWeight[feature][permutedHidden] = data.readI8(offset)

    for hidden in 0..<HL:
        let side = hidden div PAIR_COUNT
        let pair = hidden mod PAIR_COUNT
        let permutedHidden = side * PAIR_COUNT + newIndexByOld[pair]
        net.ftBias[permutedHidden] = data.readI16(offset)

    for output in 0..<L2_SIZE:
        for oldInput in 0..<HL:
            let side = oldInput div PAIR_COUNT
            let pair = oldInput mod PAIR_COUNT
            let input = side * PAIR_COUNT + newIndexByOld[pair]
            net.l1Weight[input div 4][output][input mod 4] = data.readI8(offset)

    for output in 0..<L2_SIZE:
        net.l1Bias[output] = data.readI32(offset)

    for output in 0..<L3_SIZE:
        for input in 0..<L2_SIZE:
            net.l2Weight[input][output] = data.readI32(offset)

    for output in 0..<L3_SIZE:
        net.l2Bias[output] = data.readI32(offset)

    for input in 0..<L3_SIZE:
        net.l3Weight[input] = data.readI32(offset)
    net.l3Bias = data.readI32(offset)

    doAssert offset == NNUE_RAW_BYTES

    net.l2Int32Safe = true
    for output in 0..<L3_SIZE:
        var bound = int64(net.l2Bias[output])
        if bound < 0: bound = -bound
        for input in 0..<L2_SIZE:
            var weight = int64(net.l2Weight[input][output])
            if weight < 0: weight = -weight
            bound += int64(QB * QB) * weight
        if bound > int64(high(int32)):
            net.l2Int32Safe = false

    net.l2Int16Safe = net.l2Int32Safe
    for output in 0..<L3_SIZE:
        for input in 0..<L2_SIZE:
            let w = net.l2Weight[input][output]
            if w < int32(low(int16)) or w > int32(high(int16)):
                net.l2Int16Safe = false
    if net.l2Int16Safe:
        for pair in 0..<(L2_SIZE div 2):
            for output in 0..<L3_SIZE:
                net.l2WeightPacked[pair][output][0] = int16(net.l2Weight[pair * 2][output])
                net.l2WeightPacked[pair][output][1] = int16(net.l2Weight[pair * 2 + 1][output])

proc loadNetworkFromStream*(net: ptr NNUENetwork, s: Stream) =
    net.loadNetworkFromBytes(s.readAll())

proc loadNetwork*(net: ptr NNUENetwork, path: string) =
    let s = newFileStream(path, fmRead)
    if s == nil:
        raise newException(IOError, "Cannot open NNUE network file: " & path)
    defer: s.close()
    net.loadNetworkFromStream(s)

proc loadNetworkFromEmbedded*(net: ptr NNUENetwork) =
    let s = newStringStream(NNUE_EMBEDDED)
    net.loadNetworkFromStream(s)

proc addSub*(net: ptr NNUENetwork, addIdx, subIdx: int,
             prev: var Accumulator, curr: var Accumulator) {.inline.} =
    when not defined(simd):
        for i in 0..<HL:
            curr.data[i] = prev.data[i] + net.ftWeight[addIdx][i] - net.ftWeight[subIdx][i]
    else:
        var i = 0
        while i < HL:
            let a0 = vecLoad(addr net.ftWeight[addIdx][i])
            let b0 = vecLoad(addr net.ftWeight[subIdx][i])
            let p0 = vecLoad(addr prev.data[i])
            let a1 = vecLoad(addr net.ftWeight[addIdx][i + CHUNK_SIZE])
            let b1 = vecLoad(addr net.ftWeight[subIdx][i + CHUNK_SIZE])
            let p1 = vecLoad(addr prev.data[i + CHUNK_SIZE])
            vecStore(addr curr.data[i], vecSub16(vecAdd16(p0, a0), b0))
            vecStore(addr curr.data[i + CHUNK_SIZE], vecSub16(vecAdd16(p1, a1), b1))
            i += CHUNK_SIZE * 2

proc addSubSub*(net: ptr NNUENetwork, addIdx, subIdx1, subIdx2: int,
                prev: var Accumulator, curr: var Accumulator) {.inline.} =
    when not defined(simd):
        for i in 0..<HL:
            curr.data[i] = prev.data[i] + net.ftWeight[addIdx][i] - net.ftWeight[subIdx1][i] - net.ftWeight[subIdx2][i]
    else:
        var i = 0
        while i < HL:
            let a0 = vecLoad(addr net.ftWeight[addIdx][i])
            let b0 = vecLoad(addr net.ftWeight[subIdx1][i])
            let c0 = vecLoad(addr net.ftWeight[subIdx2][i])
            let p0 = vecLoad(addr prev.data[i])
            let a1 = vecLoad(addr net.ftWeight[addIdx][i + CHUNK_SIZE])
            let b1 = vecLoad(addr net.ftWeight[subIdx1][i + CHUNK_SIZE])
            let c1 = vecLoad(addr net.ftWeight[subIdx2][i + CHUNK_SIZE])
            let p1 = vecLoad(addr prev.data[i + CHUNK_SIZE])
            vecStore(addr curr.data[i], vecSub16(vecSub16(vecAdd16(p0, a0), b0), c0))
            vecStore(addr curr.data[i + CHUNK_SIZE], vecSub16(vecSub16(vecAdd16(p1, a1), b1), c1))
            i += CHUNK_SIZE * 2

proc addSubAddSub*(net: ptr NNUENetwork, addIdx1, subIdx1, addIdx2, subIdx2: int,
                   prev: var Accumulator, curr: var Accumulator) {.inline.} =
    when not defined(simd):
        for i in 0..<HL:
            curr.data[i] = prev.data[i] + net.ftWeight[addIdx1][i] - net.ftWeight[subIdx1][i] +
                           net.ftWeight[addIdx2][i] - net.ftWeight[subIdx2][i]
    else:
        var i = 0
        while i < HL:
            let d0_a = vecSub16(vecLoad(addr net.ftWeight[addIdx1][i]),
                                vecLoad(addr net.ftWeight[subIdx1][i]))
            let d0_b = vecSub16(vecLoad(addr net.ftWeight[addIdx2][i]),
                                vecLoad(addr net.ftWeight[subIdx2][i]))
            let d1_a = vecSub16(vecLoad(addr net.ftWeight[addIdx1][i + CHUNK_SIZE]),
                                vecLoad(addr net.ftWeight[subIdx1][i + CHUNK_SIZE]))
            let d1_b = vecSub16(vecLoad(addr net.ftWeight[addIdx2][i + CHUNK_SIZE]),
                                vecLoad(addr net.ftWeight[subIdx2][i + CHUNK_SIZE]))
            vecStore(addr curr.data[i],
                     vecAdd16(vecLoad(addr prev.data[i]), vecAdd16(d0_a, d0_b)))
            vecStore(addr curr.data[i + CHUNK_SIZE],
                     vecAdd16(vecLoad(addr prev.data[i + CHUNK_SIZE]), vecAdd16(d1_a, d1_b)))
            i += CHUNK_SIZE * 2

proc applyDelta(net: ptr NNUENetwork, d: AccumulatorDelta,
                prev, curr: var Accumulator) {.inline.} =
    template f(x: uint16): system.int = system.int(x)
    if d.addCount == 1:
        if d.subCount == 1:
            net.addSub(f(d.adds[0]), f(d.subs[0]), prev, curr)
        else:
            net.addSubSub(f(d.adds[0]), f(d.subs[0]), f(d.subs[1]), prev, curr)
    elif d.addCount == 2:
        net.addSubAddSub(f(d.adds[0]), f(d.subs[0]), f(d.adds[1]), f(d.subs[1]), prev, curr)
    else:
        curr = prev

proc refreshAccumulatorScratch*(net: ptr NNUENetwork, board: Board, acc: var Accumulator, perspective: Color) =
    ## Full recompute of accumulator from board state. Features are summed
    ## tile by tile in registers so the accumulator is written once.
    let perspKingSq = board.kingSquare(perspective)
    var features {.noinit.}: array[32, uint16]
    var count = 0
    var occ = board.occupied
    while occ != Bitboard(0):
        let sq = poplsb(occ)
        let piece = board.mailbox[sq.int]
        features[count] = uint16(featureIndex(perspective, piece.color, piece.pieceType, sq, perspKingSq))
        inc count
    when not defined(simd):
        acc.data = net.ftBias
        for i in 0..<count:
            let f = system.int(features[i])
            for o in 0..<HL:
                acc.data[o] += net.ftWeight[f][o]
    else:
        const TileRegs = RefreshTileRegs
        const TileSize = TileRegs * CHUNK_SIZE
        var base = 0
        while base < HL:
            var regs {.noinit.}: array[TileRegs, VEPI16]
            for r in 0..<TileRegs:
                regs[r] = vecLoad(addr net.ftBias[base + r * CHUNK_SIZE])
            for i in 0..<count:
                let f = system.int(features[i])
                for r in 0..<TileRegs:
                    regs[r] = vecAdd16(regs[r], vecLoad(addr net.ftWeight[f][base + r * CHUNK_SIZE]))
            for r in 0..<TileRegs:
                vecStore(addr acc.data[base + r * CHUNK_SIZE], regs[r])
            base += TileSize

proc resetFinny*(net: ptr NNUENetwork, state: var NNUEState) =
    for p in [White, Black]:
        for bucket in 0..<InputBuckets:
            for mirror in 0..<2:
                state.finny[p][bucket][mirror].acc.data = net.ftBias
                for i in 0..<12:
                    state.finny[p][bucket][mirror].pieces[i] = Bitboard(0)

proc refreshAccumulatorCached*(net: ptr NNUENetwork, board: Board,
                               state: var NNUEState, perspective: Color,
                               ply: int) =
    let kingSq = board.kingSquare(perspective)
    let bucket = kingBucket(perspective, kingSq)
    let mirror = ord((kingSq.int and 4) != 0)
    let entry = addr state.finny[perspective][bucket][mirror]
    let dest = addr state.acc[perspective][ply]

    var adds {.noinit.}: array[32, uint16]
    var subs {.noinit.}: array[32, uint16]
    var addCount = 0
    var subCount = 0
    for pieceOrd in 0..<12:
        let piece = Piece(pieceOrd)
        let current = board.byPiece[pieceOrd]
        let cached = entry.pieces[pieceOrd]
        var added = current and not cached
        while added != Bitboard(0):
            let sq = poplsb(added)
            adds[addCount] = uint16(featureIndex(perspective, piece.color,
                piece.pieceType, sq, kingSq))
            inc addCount
        var removed = cached and not current
        while removed != Bitboard(0):
            let sq = poplsb(removed)
            subs[subCount] = uint16(featureIndex(perspective, piece.color,
                piece.pieceType, sq, kingSq))
            inc subCount
        entry.pieces[pieceOrd] = current

    when not defined(simd):
        for i in 0..<addCount:
            let f = system.int(adds[i])
            for o in 0..<HL:
                entry.acc.data[o] += net.ftWeight[f][o]
        for i in 0..<subCount:
            let f = system.int(subs[i])
            for o in 0..<HL:
                entry.acc.data[o] -= net.ftWeight[f][o]
        dest.data = entry.acc.data
    else:
        const TileRegs = RefreshTileRegs
        const TileSize = TileRegs * CHUNK_SIZE
        var base = 0
        while base < HL:
            var regs {.noinit.}: array[TileRegs, VEPI16]
            for r in 0..<TileRegs:
                regs[r] = vecLoad(addr entry.acc.data[base + r * CHUNK_SIZE])
            for i in 0..<addCount:
                let f = system.int(adds[i])
                for r in 0..<TileRegs:
                    regs[r] = vecAdd16(regs[r],
                        vecLoad(addr net.ftWeight[f][base + r * CHUNK_SIZE]))
            for i in 0..<subCount:
                let f = system.int(subs[i])
                for r in 0..<TileRegs:
                    regs[r] = vecSub16(regs[r],
                        vecLoad(addr net.ftWeight[f][base + r * CHUNK_SIZE]))
            for r in 0..<TileRegs:
                vecStore(addr entry.acc.data[base + r * CHUNK_SIZE], regs[r])
                vecStore(addr dest.data[base + r * CHUNK_SIZE], regs[r])
            base += TileSize

proc applyThreatRows(net: ptr NNUENetwork, rawAdds, rawSubs: ptr uint32,
                     addCount, subCount: int, prev, curr: var Accumulator) {.inline.} =
    if addCount == 0 and subCount == 0:
        copyMem(addr curr, addr prev, sizeof(Accumulator))
        return
    let adds = cast[ptr UncheckedArray[uint32]](rawAdds)
    let subs = cast[ptr UncheckedArray[uint32]](rawSubs)
    let weights = cast[ptr UncheckedArray[int8]](addr net.threatWeight[0][0])
    const TileRegs =
        when defined(avx512): HL div CHUNK_SIZE
        elif defined(avx2): RefreshTileRegs
        elif defined(neon): 16
        else: 4
    const TileSize = TileRegs * CHUNK_SIZE
    static: doAssert HL mod TileSize == 0
    when not defined(simd):
        var offset = 0
        while offset < HL:
            var values {.noinit.}: array[TileRegs, int16]
            for r in 0..<TileRegs:
                values[r] = prev.data[offset + r]
            for i in 0..<addCount:
                let rowOffset = system.int(adds[i]) * HL + offset
                for r in 0..<TileRegs:
                    values[r] = values[r] +% int16(weights[rowOffset + r])
            for i in 0..<subCount:
                let rowOffset = system.int(subs[i]) * HL + offset
                for r in 0..<TileRegs:
                    values[r] = values[r] -% int16(weights[rowOffset + r])
            for r in 0..<TileRegs:
                curr.data[offset + r] = values[r]
            offset += TileSize
    else:
        static: doAssert TileRegs mod 2 == 0
        var base = 0
        while base < HL:
            var regs {.noinit.}: array[TileRegs, VEPI16]
            for r in 0..<TileRegs:
                regs[r] = vecLoad(addr prev.data[base + r * CHUNK_SIZE])
            for i in 0..<addCount:
                let rowOffset = system.int(adds[i]) * HL
                for r in countup(0, TileRegs - 2, 2):
                    when defined(neon) and (defined(arm64) or defined(aarch64)):
                        let w = neonLoadS8x16(
                            addr weights[rowOffset + base + r * CHUNK_SIZE])
                        regs[r] = neonAddW16(regs[r], neonGetLowS8(w))
                        regs[r + 1] = neonAddWHigh16(regs[r + 1], w)
                    else:
                        let (w0, w1) = vecLoadI8AsI16x2(
                            addr weights[rowOffset + base + r * CHUNK_SIZE])
                        regs[r] = vecAdd16(regs[r], w0)
                        regs[r + 1] = vecAdd16(regs[r + 1], w1)
            for i in 0..<subCount:
                let rowOffset = system.int(subs[i]) * HL
                for r in countup(0, TileRegs - 2, 2):
                    when defined(neon) and (defined(arm64) or defined(aarch64)):
                        let w = neonLoadS8x16(
                            addr weights[rowOffset + base + r * CHUNK_SIZE])
                        regs[r] = neonSubW16(regs[r], neonGetLowS8(w))
                        regs[r + 1] = neonSubWHigh16(regs[r + 1], w)
                    else:
                        let (w0, w1) = vecLoadI8AsI16x2(
                            addr weights[rowOffset + base + r * CHUNK_SIZE])
                        regs[r] = vecSub16(regs[r], w0)
                        regs[r + 1] = vecSub16(regs[r + 1], w1)
            for r in 0..<TileRegs:
                vecStore(addr curr.data[base + r * CHUNK_SIZE], regs[r])
            base += TileSize

proc refreshThreatAccumulator*(net: ptr NNUENetwork, position: ThreatPosition,
                               acc: var Accumulator, perspective: Color) =
    var features {.noinit.}: array[ThreatBufferSize, uint32]
    let count = collectRefreshThreats(position, perspective, features)
    var zero: Accumulator
    zero.data = default(array[HL, int16])
    net.applyThreatRows(addr features[0], addr features[0], count, 0, zero, acc)

proc applyThreatDiff(net: ptr NNUENetwork, diff: ThreatDiff,
                     prev, curr: var Accumulator, perspective: Color) {.inline, gcsafe.} =
    net.applyThreatRows(addr diff.adds.indices[perspective][0],
        addr diff.subs.indices[perspective][0],
        diff.adds.count[perspective], diff.subs.count[perspective], prev, curr)

proc refreshState*(net: ptr NNUENetwork, board: Board, state: var NNUEState) =
    state.current = 0
    state.threatPosition[0] = snapshotThreatPosition(board)
    net.resetFinny(state)
    for p in [White, Black]:
        net.refreshAccumulatorCached(board, state, p, 0)
        state.accFlags[p][0] = AccComputed
        net.refreshThreatAccumulator(state.threatPosition[0], state.threatAcc[p][0], p)
        state.threatFlags[p][0] = AccComputed

proc forward*(net: ptr NNUENetwork, stmAcc, nstmAcc,
              stmThreat, nstmThreat: var Accumulator): int {.inline.} =
    var pairwise {.noinit.}: array[HL, uint8]
    var l1Sums {.noinit.}: array[L2_SIZE, int32]
    when defined(avx512) or defined(avx2) or defined(neon) or defined(arm64) or defined(aarch64):
        var blocks {.noinit.}: array[HL div 4 + 8, uint16]
        let nnzCount = simd.gyatsoPairwiseNnz(addr stmAcc.data[0], addr nstmAcc.data[0],
            addr stmThreat.data[0], addr nstmThreat.data[0], addr pairwise[0], addr blocks[0],
            addr NNUE_NNZ_INDEX_LUT[0][0], addr NNUE_NNZ_COUNT_LUT[0])
        simd.gyatsoMultilayerL1Blocks(addr pairwise[0], addr net.l1Weight[0][0][0],
            addr l1Sums[0], addr blocks[0], nnzCount)
    else:
        simd.gyatsoPairwise(addr stmAcc.data[0], addr nstmAcc.data[0],
            addr stmThreat.data[0], addr nstmThreat.data[0], addr pairwise[0])
        simd.gyatsoMultilayerL1(addr pairwise[0], addr net.l1Weight[0][0][0],
            addr l1Sums[0], addr NNUE_NNZ_INDEX_LUT[0][0], addr NNUE_NNZ_COUNT_LUT[0])
    when defined(nnueStats):
        recordPairwiseStats(addr pairwise[0])

    var l1Out {.noinit.}: array[L2_SIZE, int32]
    for i in 0..<L2_SIZE:
        let scaled = (l1Sums[i] + net.l1Bias[i]) shr 8
        let clipped = clamp(scaled, 0, QB.int32)
        l1Out[i] = clipped * clipped

    var l2Out {.noinit.}: array[L3_SIZE, int32]
    when defined(avx512) or defined(avx2):
        if net.l2Int16Safe:
            simd.gyatsoMultilayerL2Madd(addr l1Out[0], addr net.l2WeightPacked[0][0][0],
                addr net.l2Bias[0], addr l2Out[0], int32(QB * QB * QB))
        else:
            simd.gyatsoMultilayerL2(addr l1Out[0], addr net.l2Weight[0][0],
                addr net.l2Bias[0], addr l2Out[0], int32(QB * QB * QB),
                int32(ord(net.l2Int32Safe)))
    else:
        simd.gyatsoMultilayerL2(addr l1Out[0], addr net.l2Weight[0][0],
            addr net.l2Bias[0], addr l2Out[0], int32(QB * QB * QB),
            int32(ord(net.l2Int32Safe)))

    let output = simd.gyatsoMultilayerOutput(addr l2Out[0],
        addr net.l3Weight[0], net.l3Bias)

    return system.int(output * int64(EVAL_SCALE) div int64(QB * QB * QB * QB))

proc updateAccumulator(net: ptr NNUENetwork, board: Board, state: var NNUEState,
                       p: Color) {.inline.} =
    ## Bring acc[p][current] up to date. Plies below `current` never have an
    ## unresolved refresh behind an uncomputed entry (pushes resolve it), and
    ## the root is always computed, so the backward walk terminates on a
    ## valid accumulator.
    let n = state.current
    if (state.accFlags[p][n] and AccComputed) != 0:
        return
    if (state.accFlags[p][n] and AccNeedsRefresh) != 0:
        net.refreshAccumulatorCached(board, state, p, n)
        state.accFlags[p][n] = AccComputed
        return
    var j = n - 1
    while (state.accFlags[p][j] and AccComputed) == 0:
        dec j
    while j < n:
        net.applyDelta(state.delta[p][j + 1], state.acc[p][j], state.acc[p][j + 1])
        inc j
        state.accFlags[p][j] = AccComputed

proc updateThreatAccumulators(net: ptr NNUENetwork,
                              state: var NNUEState) {.inline, gcsafe.} =
    let n = state.current
    var start: array[Color, int]
    for p in [White, Black]:
        if (state.threatFlags[p][n] and AccComputed) != 0:
            start[p] = n
        elif (state.threatFlags[p][n] and AccNeedsRefresh) != 0:
            net.refreshThreatAccumulator(state.threatPosition[n], state.threatAcc[p][n], p)
            state.threatFlags[p][n] = AccComputed
            start[p] = n
        else:
            var j = n - 1
            while (state.threatFlags[p][j] and AccComputed) == 0:
                dec j
            start[p] = j

    let first = if start[White] < start[Black]: start[White] else: start[Black]
    for ply in first..<n:
        let next = ply + 1
        let updateWhite = ply >= start[White]
        let updateBlack = ply >= start[Black]
        let refreshWhite = updateWhite and
            (state.threatFlags[White][next] and AccNeedsRefresh) != 0
        let refreshBlack = updateBlack and
            (state.threatFlags[Black][next] and AccNeedsRefresh) != 0

        if refreshWhite:
            net.refreshThreatAccumulator(state.threatPosition[next],
                state.threatAcc[White][next], White)
        if refreshBlack:
            net.refreshThreatAccumulator(state.threatPosition[next],
                state.threatAcc[Black][next], Black)

        if (updateWhite and not refreshWhite) or (updateBlack and not refreshBlack):
            var diff {.noinit.}: ThreatDiff
            collectThreatDiff(state.threatPosition[ply],
                state.threatPosition[next], diff)
            if updateWhite and not refreshWhite:
                net.applyThreatDiff(diff, state.threatAcc[White][ply],
                    state.threatAcc[White][next], White)
            if updateBlack and not refreshBlack:
                net.applyThreatDiff(diff, state.threatAcc[Black][ply],
                    state.threatAcc[Black][next], Black)

        if updateWhite:
            state.threatFlags[White][next] = AccComputed
        if updateBlack:
            state.threatFlags[Black][next] = AccComputed

proc nnueEvaluate*(net: ptr NNUENetwork, board: Board, state: var NNUEState): int {.inline, gcsafe.} =
    let ply = state.current
    let us = board.stm
    let them = us.opposite()
    net.updateAccumulator(board, state, us)
    net.updateAccumulator(board, state, them)
    net.updateThreatAccumulators(state)
    result = forward(net, state.acc[us][ply], state.acc[them][ply],
        state.threatAcc[us][ply], state.threatAcc[them][ply])

    # Clamp to safe range
    const MaxEval = MateValue - MaxPly - 100
    if result > MaxEval: result = MaxEval
    elif result < -MaxEval: result = -MaxEval

proc computeDeltaBoth(board: Board, m: Move,
                      deltas: var array[Color, AccumulatorDelta]) {.inline.} =
    ## Computes both perspectives' deltas in one pass: the move is decoded
    ## once, and each feature event fans out to White and Black indices.
    let us = board.stm
    let them = us.opposite()
    let fromSq = m.fromSq
    let toSq = m.toSq
    let movingPiece = board.mailbox[fromSq.int]
    let movingPt = movingPiece.pieceType
    let movingColor = movingPiece.color

    template addSub2(p: Color, pcA, ptA, pcS, ptS: untyped, sqA, sqS: Square) =
        let k = if p == White: board.kingSquare(White)
                else: board.kingSquare(Black)
        deltas[p].adds[deltas[p].addCount] =
          uint16(featureIndex(p, pcA, ptA, sqA, k))
        inc deltas[p].addCount
        deltas[p].subs[deltas[p].subCount] =
          uint16(featureIndex(p, pcS, ptS, sqS, k))
        inc deltas[p].subCount

    for p in [White, Black]:
        if m.isCastling:
            let kingFrom = fromSq
            let rookFrom = toSq
            let kingTo   = if fromSq.file < rookFrom.file: fromSq.withFile(6) else: fromSq.withFile(2)
            let rookTo   = if fromSq.file < rookFrom.file: fromSq.withFile(5) else: fromSq.withFile(3)
            addSub2(p, us, King, us, King, kingTo, kingFrom)
            addSub2(p, us, Rook, us, Rook, rookTo, rookFrom)

        elif m.isEnPassant:
            let capSq = if us == White: (toSq.int - 8).Square
                        else: (toSq.int + 8).Square
            let k = if p == White: board.kingSquare(White)
                    else: board.kingSquare(Black)
            deltas[p].adds[deltas[p].addCount] =
              uint16(featureIndex(p, us, Pawn, toSq, k))
            inc deltas[p].addCount
            deltas[p].subs[deltas[p].subCount] =
              uint16(featureIndex(p, us, Pawn, fromSq, k))
            inc deltas[p].subCount
            deltas[p].subs[deltas[p].subCount] =
              uint16(featureIndex(p, them, Pawn, capSq, k))
            inc deltas[p].subCount


        elif m.isPromotion:
            let promoPt = case m.promoType
                of PromoKnight: Knight
                of PromoBishop: Bishop
                of PromoRook:   Rook
                of PromoQueen:  Queen
            let capturedPiece = board.mailbox[toSq.int]
            if capturedPiece != NoPiece:
                let capturedPt    = capturedPiece.pieceType
                let capturedColor = capturedPiece.color
                # add: promoPt at toSq; sub: pawn at fromSq; sub: captured at toSq
                let k = if p == White: board.kingSquare(White)
                        else: board.kingSquare(Black)
                deltas[p].adds[deltas[p].addCount] =
                  uint16(featureIndex(p, us, promoPt, toSq, k))
                inc deltas[p].addCount
                deltas[p].subs[deltas[p].subCount] =
                  uint16(featureIndex(p, us, Pawn, fromSq, k))
                inc deltas[p].subCount
                deltas[p].subs[deltas[p].subCount] =
                  uint16(featureIndex(p, capturedColor, capturedPt, toSq, k))
                inc deltas[p].subCount
            else:
                addSub2(p, us, promoPt, us, Pawn, toSq, fromSq)

        else:
            let capturedPiece = board.mailbox[toSq.int]
            if capturedPiece != NoPiece:
                let capturedPt    = capturedPiece.pieceType
                let capturedColor = capturedPiece.color
                # add: mover at toSq; sub: mover at fromSq; sub: captured at toSq
                let k = if p == White: board.kingSquare(White)
                        else: board.kingSquare(Black)
                deltas[p].adds[deltas[p].addCount] =
                  uint16(featureIndex(p, movingColor, movingPt, toSq, k))
                inc deltas[p].addCount
                deltas[p].subs[deltas[p].subCount] =
                  uint16(featureIndex(p, movingColor, movingPt, fromSq, k))
                inc deltas[p].subCount
                deltas[p].subs[deltas[p].subCount] =
                  uint16(featureIndex(p, capturedColor, capturedPt, toSq, k))
                inc deltas[p].subCount
            else:
                addSub2(p, movingColor, movingPt, movingColor, movingPt,
                        toSq, fromSq)

proc pushAccumulator*(net: ptr NNUENetwork, board: Board, m: Move,
                      state: var NNUEState) =
    ## Record the move's feature delta; it is applied only if a descendant
    ## position is evaluated.
    let ply = state.current
    let us = board.stm
    let movingPt = board.mailbox[m.fromSq.int].pieceType

    # Compute both perspectives' deltas in one pass (the move is decoded
    # once); each is stored only if the child ply doesn't need a refresh.
    var deltas {.noinit.}: array[Color, AccumulatorDelta]
    for p in [White, Black]:
        deltas[p].addCount = 0
        deltas[p].subCount = 0
    computeDeltaBoth(board, m, deltas)
    state.threatPosition[ply + 1] = applyThreatMove(state.threatPosition[ply], board, m)

    let kingTo =
        if m.isCastling:
            (if m.fromSq.file < m.toSq.file: m.fromSq.withFile(6) else: m.fromSq.withFile(2))
        else:
            m.toSq
    let kingMoved = movingPt == King
    let mirrorFlips = kingMoved and ((m.fromSq.int and 4) != (kingTo.int and 4))
    let bucketChanges = kingMoved and kingBucket(us, m.fromSq) != kingBucket(us, kingTo)

    for perspective in [White, Black]:
        # The board is at this ply only now, so a pending refresh must be
        # resolved before the next ply can depend on it.
        if (state.accFlags[perspective][ply] and AccNeedsRefresh) != 0:
            net.refreshAccumulatorCached(board, state, perspective, ply)
            state.accFlags[perspective][ply] = AccComputed

        state.accFlags[perspective][ply + 1] = 0
        if perspective == us and (mirrorFlips or bucketChanges):
            state.accFlags[perspective][ply + 1] = AccNeedsRefresh
        else:
            state.delta[perspective][ply + 1] = deltas[perspective]
        if perspective == us and mirrorFlips:
            state.threatFlags[perspective][ply + 1] = AccNeedsRefresh
        else:
            state.threatFlags[perspective][ply + 1] = 0

    inc state.current

proc popAccumulator*(state: var NNUEState) {.inline.} =
    dec state.current

proc pushNullMove*(state: var NNUEState) =
    ## Pieces are unchanged: the child reuses the parent through an empty
    ## delta, or inherits a pending refresh (the board has the same pieces).
    let ply = state.current
    for p in [White, Black]:
        state.accFlags[p][ply + 1] = state.accFlags[p][ply] and AccNeedsRefresh
        state.threatFlags[p][ply + 1] = state.threatFlags[p][ply] and AccNeedsRefresh
        state.delta[p][ply + 1] = AccumulatorDelta()
    state.threatPosition[ply + 1] = state.threatPosition[ply]
    inc state.current

proc popNullMove*(state: var NNUEState) {.inline.} =
    dec state.current

proc verifyNNUE*(net: ptr NNUENetwork, board: Board, state: var NNUEState) =
    let ply = state.current
    net.updateThreatAccumulators(state)
    for p in [White, Black]:
        net.updateAccumulator(board, state, p)
        var reference: Accumulator
        net.refreshAccumulatorScratch(board, reference, p)
        for i in 0..<HL:
            doAssert state.acc[p][ply].data[i] == reference.data[i],
                $p & " accumulator mismatch at index " & $i &
                ": incremental=" & $state.acc[p][ply].data[i] &
                " expected=" & $reference.data[i]
        var threatReference: Accumulator
        net.refreshThreatAccumulator(snapshotThreatPosition(board), threatReference, p)
        for i in 0..<HL:
            doAssert state.threatAcc[p][ply].data[i] == threatReference.data[i],
                $p & " threat accumulator mismatch at index " & $i &
                ": incremental=" & $state.threatAcc[p][ply].data[i] &
                " expected=" & $threatReference.data[i]
