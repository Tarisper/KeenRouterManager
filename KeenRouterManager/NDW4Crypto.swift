import Foundation

enum NDW4CryptoError: Error {
    case invalidParameter
}

/**
 * Cryptographic primitives required by KeeneticOS NDW4 authentication:
 * SHA3-512, HMAC-SHA3-512 and Argon2id (RFC 9106, version 0x13).
 *
 * Implemented in pure Swift because CryptoKit and CommonCrypto on macOS
 * do not provide SHA-3 or Argon2.
 */
enum NDW4Crypto {
    private static let keccakRoundConstants: [UInt64] = [
        0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000,
        0x000000000000808B, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
        0x000000000000008A, 0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
        0x000000008000808B, 0x800000000000008B, 0x8000000000008089, 0x8000000000008003,
        0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
        0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
    ]

    private static let keccakRotationOffsets: [UInt64] = [
        0, 1, 62, 28, 27,
        36, 44, 6, 55, 20,
        3, 10, 43, 25, 39,
        41, 45, 15, 21, 8,
        18, 2, 61, 56, 14,
    ]

    static func sha3_512(_ data: Data) -> Data {
        let rate = 72
        var state = [UInt64](repeating: 0, count: 25)
        let bytes = [UInt8](data)
        var offset = 0

        while offset + rate <= bytes.count {
            for i in 0..<9 {
                state[i] ^= load64LE(bytes, at: offset + i * 8)
            }
            keccakF1600(&state)
            offset += rate
        }

        var lastBlock = [UInt8](repeating: 0, count: rate)
        let remaining = bytes.count - offset
        if remaining > 0 {
            lastBlock[0..<remaining] = bytes[offset..<bytes.count]
        }
        lastBlock[remaining] ^= 0x06
        lastBlock[rate - 1] ^= 0x80

        for i in 0..<9 {
            state[i] ^= load64LE(lastBlock, at: i * 8)
        }
        keccakF1600(&state)

        var output = [UInt8]()
        output.reserveCapacity(64)
        for i in 0..<8 {
            append64LE(state[i], to: &output)
        }
        return Data(output)
    }

    static func hmacSHA3_512(key: Data, message: Data) -> Data {
        let blockSize = 72
        var keyBytes = [UInt8](key)
        if keyBytes.count > blockSize {
            keyBytes = [UInt8](sha3_512(Data(keyBytes)))
        }

        var innerPad = [UInt8](repeating: 0x36, count: blockSize)
        var outerPad = [UInt8](repeating: 0x5C, count: blockSize)
        for i in 0..<keyBytes.count {
            innerPad[i] ^= keyBytes[i]
            outerPad[i] ^= keyBytes[i]
        }

        var inner = Data(innerPad)
        inner.append(message)
        let innerHash = sha3_512(inner)

        var outer = Data(outerPad)
        outer.append(innerHash)
        return sha3_512(outer)
    }

    static func argon2id(
        password: Data,
        salt: Data,
        iterations: Int,
        memoryKiB: Int,
        parallelism: Int = 1,
        tagLength: Int = 64
    ) throws -> Data {
        guard parallelism >= 1, iterations >= 1, tagLength >= 4,
              memoryKiB >= 8 * parallelism
        else {
            throw NDW4CryptoError.invalidParameter
        }

        let segmentLength = memoryKiB / (parallelism * 4)
        let memoryBlocks = segmentLength * parallelism * 4
        let laneLength = segmentLength * 4

        var h0Input = Data()
        append32LE(UInt32(parallelism), to: &h0Input)
        append32LE(UInt32(tagLength), to: &h0Input)
        append32LE(UInt32(memoryKiB), to: &h0Input)
        append32LE(UInt32(iterations), to: &h0Input)
        append32LE(0x13, to: &h0Input)
        append32LE(2, to: &h0Input)
        append32LE(UInt32(password.count), to: &h0Input)
        h0Input.append(password)
        append32LE(UInt32(salt.count), to: &h0Input)
        h0Input.append(salt)
        append32LE(0, to: &h0Input)
        append32LE(0, to: &h0Input)

        let h0 = blake2b(h0Input, outputLength: 64)

        var memory = [UInt64](repeating: 0, count: memoryBlocks * 128)
        let zeroBlock = [UInt64](repeating: 0, count: 128)

        for lane in 0..<parallelism {
            for blockIndex in 0..<2 {
                var input = h0
                append32LE(UInt32(blockIndex), to: &input)
                append32LE(UInt32(lane), to: &input)
                let seedBlock = argon2LongHash(input, outputLength: 1024)
                writeBlock(&memory, lane: lane * laneLength + blockIndex, bytes: seedBlock)
            }
        }

        for pass in 0..<iterations {
            for slice in 0..<4 {
                for lane in 0..<parallelism {
                    fillSegment(
                        memory: &memory,
                        pass: pass,
                        lane: lane,
                        slice: slice,
                        lanes: parallelism,
                        passes: iterations,
                        type: 2,
                        segmentLength: segmentLength,
                        laneLength: laneLength,
                        memoryBlocks: memoryBlocks,
                        zeroBlock: zeroBlock
                    )
                }
            }
        }

        var finalBlock = readBlock(memory, lane: laneLength - 1)
        for lane in 1..<parallelism {
            let other = readBlock(memory, lane: lane * laneLength + laneLength - 1)
            for i in 0..<128 {
                finalBlock[i] ^= other[i]
            }
        }

        var finalBytes = [UInt8]()
        finalBytes.reserveCapacity(1024)
        for word in finalBlock {
            append64LE(word, to: &finalBytes)
        }
        return argon2LongHash(Data(finalBytes), outputLength: tagLength)
    }

    private static func fillSegment(
        memory: inout [UInt64],
        pass: Int,
        lane: Int,
        slice: Int,
        lanes: Int,
        passes: Int,
        type: UInt64,
        segmentLength: Int,
        laneLength: Int,
        memoryBlocks: Int,
        zeroBlock: [UInt64]
    ) {
        let dataIndependent = (type == 2 && pass == 0 && slice < 2)
        var inputBlock = [UInt64](repeating: 0, count: 128)
        var addressBlock = [UInt64](repeating: 0, count: 128)

        if dataIndependent {
            inputBlock[0] = UInt64(pass)
            inputBlock[1] = UInt64(lane)
            inputBlock[2] = UInt64(slice)
            inputBlock[3] = UInt64(memoryBlocks)
            inputBlock[4] = UInt64(passes)
            inputBlock[5] = type
        }

        let startingIndex = (pass == 0 && slice == 0) ? 2 : 0
        if startingIndex == 2 && dataIndependent {
            nextAddresses(&addressBlock, input: &inputBlock, zero: zeroBlock)
        }

        var currentOffset = lane * laneLength + slice * segmentLength + startingIndex
        var prevOffset = (currentOffset % laneLength == 0) ? (currentOffset + laneLength - 1) : (currentOffset - 1)

        for index in startingIndex..<segmentLength {
            if currentOffset % laneLength == 1 {
                prevOffset = currentOffset - 1
            }

            let pseudoRand: UInt64
            if dataIndependent {
                if index % 128 == 0 {
                    nextAddresses(&addressBlock, input: &inputBlock, zero: zeroBlock)
                }
                pseudoRand = addressBlock[index % 128]
            } else {
                pseudoRand = memory[prevOffset * 128]
            }

            var refLane = Int((pseudoRand >> 32) % UInt64(lanes))
            if pass == 0 && slice == 0 {
                refLane = lane
            }

            let refIndex = referenceIndex(
                pass: pass,
                slice: slice,
                index: index,
                pseudoRandLow32: UInt32(pseudoRand & 0xFFFFFFFF),
                sameLane: refLane == lane,
                segmentLength: segmentLength,
                laneLength: laneLength
            )

            let refOffset = refLane * laneLength + refIndex
            let refBlock = readBlock(memory, lane: refOffset)
            let prevBlock = readBlock(memory, lane: prevOffset)
            let newBlock = compressArgon2Block(prev: prevBlock, ref: refBlock, old: pass == 0 ? nil : readBlock(memory, lane: currentOffset))

            writeBlockWords(&memory, at: currentOffset, block: newBlock)
            currentOffset += 1
            prevOffset += 1
        }
    }

    private static func referenceIndex(
        pass: Int,
        slice: Int,
        index: Int,
        pseudoRandLow32: UInt32,
        sameLane: Bool,
        segmentLength: Int,
        laneLength: Int
    ) -> Int {
        let referenceAreaSize: Int
        if pass == 0 {
            if slice == 0 {
                referenceAreaSize = index - 1
            } else if sameLane {
                referenceAreaSize = slice * segmentLength + index - 1
            } else {
                referenceAreaSize = slice * segmentLength + (index == 0 ? -1 : 0)
            }
        } else if sameLane {
            referenceAreaSize = laneLength - segmentLength + index - 1
        } else {
            referenceAreaSize = laneLength - segmentLength + (index == 0 ? -1 : 0)
        }

        var relative = UInt64(pseudoRandLow32)
        relative = (relative * relative) >> 32
        relative = UInt64(referenceAreaSize - 1) - ((UInt64(referenceAreaSize) * relative) >> 32)

        let startPosition = (pass == 0) ? 0 : ((slice == 3) ? 0 : (slice + 1) * segmentLength)
        return (startPosition + Int(relative)) % laneLength
    }

    private static func nextAddresses(_ address: inout [UInt64], input: inout [UInt64], zero: [UInt64]) {
        input[6] &+= 1
        let first = compressArgon2Block(prev: zero, ref: input, old: nil)
        let second = compressArgon2Block(prev: zero, ref: first, old: nil)
        address = second
    }

    private static func compressArgon2Block(prev: [UInt64], ref: [UInt64], old: [UInt64]?) -> [UInt64] {
        var blockR = [UInt64](repeating: 0, count: 128)
        var blockTmp = [UInt64](repeating: 0, count: 128)
        for i in 0..<128 {
            let r = ref[i] ^ prev[i]
            blockR[i] = r
            blockTmp[i] = old.map { $0[i] ^ r } ?? r
        }

        for i in 0..<8 {
            let base = 16 * i
            applyBlaMkaRound(&blockR, indices: [
                base, base + 1, base + 2, base + 3, base + 4, base + 5, base + 6, base + 7,
                base + 8, base + 9, base + 10, base + 11, base + 12, base + 13, base + 14, base + 15,
            ])
        }

        for i in 0..<8 {
            var indices = [Int]()
            indices.reserveCapacity(16)
            for j in 0..<8 {
                indices.append(16 * j + 2 * i)
                indices.append(16 * j + 2 * i + 1)
            }
            applyBlaMkaRound(&blockR, indices: indices)
        }

        for i in 0..<128 {
            blockTmp[i] ^= blockR[i]
        }
        return blockTmp
    }

    private static func applyBlaMkaRound(_ v: inout [UInt64], indices idx: [Int]) {
        blamkaG(&v, idx[0], idx[4], idx[8], idx[12])
        blamkaG(&v, idx[1], idx[5], idx[9], idx[13])
        blamkaG(&v, idx[2], idx[6], idx[10], idx[14])
        blamkaG(&v, idx[3], idx[7], idx[11], idx[15])
        blamkaG(&v, idx[0], idx[5], idx[10], idx[15])
        blamkaG(&v, idx[1], idx[6], idx[11], idx[12])
        blamkaG(&v, idx[2], idx[7], idx[8], idx[13])
        blamkaG(&v, idx[3], idx[4], idx[9], idx[14])
    }

    private static func blamkaG(_ v: inout [UInt64], _ ai: Int, _ bi: Int, _ ci: Int, _ di: Int) {
        let m: UInt64 = 0xFFFFFFFF
        var a = v[ai], b = v[bi], c = v[ci], d = v[di]
        a = a &+ b &+ (2 &* ((a & m) &* (b & m)))
        d = rotateRight(d ^ a, 32)
        c = c &+ d &+ (2 &* ((c & m) &* (d & m)))
        b = rotateRight(b ^ c, 24)
        a = a &+ b &+ (2 &* ((a & m) &* (b & m)))
        d = rotateRight(d ^ a, 16)
        c = c &+ d &+ (2 &* ((c & m) &* (d & m)))
        b = rotateRight(b ^ c, 63)
        v[ai] = a; v[bi] = b; v[ci] = c; v[di] = d
    }

    private static let blake2bIV: [UInt64] = [
        0x6A09E667F3BCC908, 0xBB67AE8584CAA73B, 0x3C6EF372FE94F82B, 0xA54FF53A5F1D36F1,
        0x510E527FADE682D1, 0x9B05688C2B3E6C1F, 0x1F83D9ABFB41BD6B, 0x5BE0CD19137E2179,
    ]

    private static let blake2bSigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0],
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
    ]

    private static func blake2b(_ data: Data, outputLength: Int) -> Data {
        precondition(outputLength >= 1 && outputLength <= 64)
        var h = blake2bIV
        h[0] ^= 0x01010000 ^ UInt64(outputLength)

        let bytes = [UInt8](data)
        let fullBlocks = (bytes.isEmpty) ? 0 : (bytes.count - 1) / 128
        for i in 0..<fullBlocks {
            let offset = i * 128
            blake2bCompress(&h, block: Array(bytes[offset..<(offset + 128)]), count: UInt64(offset + 128), last: false)
        }

        var lastBlock = [UInt8](repeating: 0, count: 128)
        let tailStart = fullBlocks * 128
        let tailCount = bytes.count - tailStart
        if tailCount > 0 {
            lastBlock[0..<tailCount] = bytes[tailStart..<bytes.count]
        }
        let counter = UInt64(fullBlocks * 128 + tailCount)
        blake2bCompress(&h, block: lastBlock, count: counter, last: true)

        var output = [UInt8]()
        for word in h {
            append64LE(word, to: &output)
        }
        return Data(output.prefix(outputLength))
    }

    private static func blake2bCompress(_ h: inout [UInt64], block: [UInt8], count: UInt64, last: Bool) {
        let bytes = block.count == 128 ? block : block + [UInt8](repeating: 0, count: 128 - block.count)
        var m = [UInt64](repeating: 0, count: 16)
        for i in 0..<16 {
            m[i] = load64LE(bytes, at: i * 8)
        }

        var v = [UInt64](repeating: 0, count: 16)
        for i in 0..<8 {
            v[i] = h[i]
            v[i + 8] = blake2bIV[i]
        }
        v[12] ^= count
        if last {
            v[14] = ~v[14]
        }

        for round in 0..<12 {
            let s = blake2bSigma[round]
            blake2bMix(&v, 0, 4, 8, 12, m[s[0]], m[s[1]])
            blake2bMix(&v, 1, 5, 9, 13, m[s[2]], m[s[3]])
            blake2bMix(&v, 2, 6, 10, 14, m[s[4]], m[s[5]])
            blake2bMix(&v, 3, 7, 11, 15, m[s[6]], m[s[7]])
            blake2bMix(&v, 0, 5, 10, 15, m[s[8]], m[s[9]])
            blake2bMix(&v, 1, 6, 11, 12, m[s[10]], m[s[11]])
            blake2bMix(&v, 2, 7, 8, 13, m[s[12]], m[s[13]])
            blake2bMix(&v, 3, 4, 9, 14, m[s[14]], m[s[15]])
        }

        for i in 0..<8 {
            h[i] ^= v[i] ^ v[i + 8]
        }
    }

    private static func blake2bMix(_ v: inout [UInt64], _ ai: Int, _ bi: Int, _ ci: Int, _ di: Int, _ x: UInt64, _ y: UInt64) {
        v[ai] = v[ai] &+ v[bi] &+ x
        v[di] = rotateRight(v[di] ^ v[ai], 32)
        v[ci] = v[ci] &+ v[di]
        v[bi] = rotateRight(v[bi] ^ v[ci], 24)
        v[ai] = v[ai] &+ v[bi] &+ y
        v[di] = rotateRight(v[di] ^ v[ai], 16)
        v[ci] = v[ci] &+ v[di]
        v[bi] = rotateRight(v[bi] ^ v[ci], 63)
    }

    private static func argon2LongHash(_ input: Data, outputLength: Int) -> Data {
        var prefixed = Data()
        append32LE(UInt32(outputLength), to: &prefixed)
        prefixed.append(input)

        if outputLength <= 64 {
            return blake2b(prefixed, outputLength: outputLength)
        }

        var out = Data()
        var buffer = blake2b(prefixed, outputLength: 64)
        out.append(buffer.prefix(32))
        var toProduce = outputLength - 32

        while toProduce > 64 {
            buffer = blake2b(buffer, outputLength: 64)
            out.append(buffer.prefix(32))
            toProduce -= 32
        }

        out.append(blake2b(buffer, outputLength: toProduce))
        return out
    }

    private static func keccakF1600(_ state: inout [UInt64]) {
        for round in 0..<24 {
            var c = [UInt64](repeating: 0, count: 5)
            for x in 0..<5 {
                c[x] = state[x] ^ state[x + 5] ^ state[x + 10] ^ state[x + 15] ^ state[x + 20]
            }
            for x in 0..<5 {
                let d = c[(x + 4) % 5] ^ rotateLeft(c[(x + 1) % 5], 1)
                for y in 0..<5 {
                    state[x + 5 * y] ^= d
                }
            }

            var b = [UInt64](repeating: 0, count: 25)
            for x in 0..<5 {
                for y in 0..<5 {
                    b[y + 5 * ((2 * x + 3 * y) % 5)] = rotateLeft(state[x + 5 * y], Int(keccakRotationOffsets[x + 5 * y]))
                }
            }

            for x in 0..<5 {
                for y in 0..<5 {
                    state[x + 5 * y] = b[x + 5 * y] ^ ((~b[(x + 1) % 5 + 5 * y]) & b[(x + 2) % 5 + 5 * y])
                }
            }

            state[0] ^= keccakRoundConstants[round]
        }
    }

    private static func rotateLeft(_ value: UInt64, _ amount: Int) -> UInt64 {
        amount == 0 ? value : ((value << amount) | (value >> (64 - amount)))
    }

    private static func rotateRight(_ value: UInt64, _ amount: Int) -> UInt64 {
        amount == 0 ? value : ((value >> amount) | (value << (64 - amount)))
    }

    private static func load64LE(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value |= UInt64(bytes[offset + i]) << (8 * i)
        }
        return value
    }

    private static func append64LE(_ value: UInt64, to data: inout [UInt8]) {
        for i in 0..<8 {
            data.append(UInt8((value >> (8 * i)) & 0xFF))
        }
    }

    private static func append32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readBlock(_ memory: [UInt64], lane: Int) -> [UInt64] {
        Array(memory[(lane * 128)..<((lane + 1) * 128)])
    }

    private static func writeBlock(_ memory: inout [UInt64], lane: Int, bytes: Data) {
        let arr = [UInt8](bytes)
        for i in 0..<128 {
            memory[lane * 128 + i] = load64LE(arr, at: i * 8)
        }
    }

    private static func writeBlockWords(_ memory: inout [UInt64], at blockIndex: Int, block: [UInt64]) {
        let base = blockIndex * 128
        for i in 0..<128 {
            memory[base + i] = block[i]
        }
    }
}
