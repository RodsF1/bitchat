import BitSecp256k1
import CryptoKit
import Foundation
import Testing

// Research sketch, not product code.
//
// In the bonded offline-payment idea, the payer commits in advance to the
// BIP-340 nonce point R_n for each slot n of their spend log. A receiver
// accepts "payment #n" only if its signature uses R_n. So the only way to
// overspend is to sign two different payments for the same slot, and two
// Schnorr signatures sharing a nonce reveal the signing key:
//
//   s1 = k + e1·d,  s2 = k + e2·d   =>   d = (s1 − s2) / (e1 − e2)  (mod n)
//
// Anyone who sees both signatures can compute d and burn the payer's bond.
//
// libsecp256k1's signer derives a fresh nonce from the message (BIP-340 §
// default signing), so it cannot sign with a committed nonce. These tests
// build signatures with a chosen nonce from BitSecp256k1's own scalar and
// point primitives, then check them with libsecp256k1's real verifier, so
// they are byte-for-byte valid BIP-340 signatures.

struct NonceReuseKeyExtractionTests {
    /// The payer forks slot #5: same previous entry, same committed nonce,
    /// two different recipients. Each receiver's offline checks pass, and
    /// anyone holding both signatures recovers a key that signs for the bond.
    /// Fresh random keys per trial cover both even- and odd-y keys and nonces.
    @Test(arguments: 0..<32)
    func forkedSpendLogSignaturesRevealTheBondKey(trial _: Int) throws {
        let payer = try BitSecp256k1.SchnorrPrivateKey()
        let committedNonce = try Self.randomScalar()
        let committedR = try Self.evenYPoint(of: committedNonce).x

        let previous = Self.sha256(Array("payment #4".utf8))
        let toAlice = Self.statement(bond: payer.xonlyPublicKey, slot: 5, previous: previous, to: "alice", sats: 2_000)
        let toBob = Self.statement(bond: payer.xonlyPublicKey, slot: 5, previous: previous, to: "bob", sats: 2_000)
        let signatureForAlice = try Self.sign(toAlice, with: payer, nonce: committedNonce)
        let signatureForBob = try Self.sign(toBob, with: payer, nonce: committedNonce)

        // What each receiver checks offline: a valid BIP-340 signature by the
        // bond key, made with the nonce committed for this slot.
        for (signature, message) in [(signatureForAlice, toAlice), (signatureForBob, toBob)] {
            #expect(BitSecp256k1.verifySchnorr(signature: signature, message: message, xonlyPublicKey: payer.xonlyPublicKey))
            #expect(Array(signature.prefix(32)) == committedR)
        }

        // What anyone holding both signatures can compute from public data.
        let recovered = try Self.extractKey(
            from: (signatureForAlice, toAlice),
            and: (signatureForBob, toBob),
            xonlyPublicKey: payer.xonlyPublicKey
        )
        let recoveredKey = try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: Data(recovered))
        #expect(recoveredKey.xonlyPublicKey == payer.xonlyPublicKey)
        // BIP-340 signs with whichever of d and −d gives an even-y public key.
        let secret = [UInt8](payer.dataRepresentation)
        let negatedSecret = try Self.negate(secret)
        #expect(recovered == secret || recovered == negatedSecret)

        // The recovered key signs with the library's normal signer, so it can
        // spend the bond's key path: here, a burn of the bond output.
        let burn = Self.sha256(Array("burn bond".utf8))
        let burnSignature = try recoveredKey.sign(message: burn, auxiliaryRand: try Self.randomScalar())
        #expect(BitSecp256k1.verifySchnorr(signature: burnSignature, message: burn, xonlyPublicKey: payer.xonlyPublicKey))
    }

    /// An honest payer uses each slot's own committed nonce. The same
    /// extraction on two consecutive payments yields garbage, not the key.
    @Test
    func honestPaymentsInDifferentSlotsRevealNothing() throws {
        let payer = try BitSecp256k1.SchnorrPrivateKey()
        let first = Self.statement(bond: payer.xonlyPublicKey, slot: 5, previous: Self.sha256(Array("payment #4".utf8)), to: "alice", sats: 2_000)
        let second = Self.statement(bond: payer.xonlyPublicKey, slot: 6, previous: Self.sha256(first), to: "bob", sats: 2_000)
        let firstSignature = try Self.sign(first, with: payer, nonce: try Self.randomScalar())
        let secondSignature = try Self.sign(second, with: payer, nonce: try Self.randomScalar())

        #expect(BitSecp256k1.verifySchnorr(signature: firstSignature, message: first, xonlyPublicKey: payer.xonlyPublicKey))
        #expect(BitSecp256k1.verifySchnorr(signature: secondSignature, message: second, xonlyPublicKey: payer.xonlyPublicKey))

        let candidate = try Self.extractKey(
            from: (firstSignature, first),
            and: (secondSignature, second),
            xonlyPublicKey: payer.xonlyPublicKey
        )
        let candidateKey = try BitSecp256k1.SchnorrPrivateKey(dataRepresentation: Data(candidate))
        #expect(candidateKey.xonlyPublicKey != payer.xonlyPublicKey)
    }

    /// The library's signer can't be used for the scheme as it stands: it
    /// derives the nonce from the message, so even identical auxiliary
    /// randomness gives each message a different R. A payer can't honour a
    /// nonce commitment with it, and can't leak their key by accident either.
    @Test
    func librarySignerNeverReusesANonceAcrossMessages() throws {
        let payer = try BitSecp256k1.SchnorrPrivateKey()
        let aux = try Self.randomScalar()
        let first = try payer.sign(message: Self.sha256(Array("to alice".utf8)), auxiliaryRand: aux)
        let second = try payer.sign(message: Self.sha256(Array("to bob".utf8)), auxiliaryRand: aux)

        #expect(first.prefix(32) != second.prefix(32))
    }

    /// Rules out bugs in the hand-built signer. Fed the nonce BIP-340's
    /// default signing would derive, it must reproduce libsecp256k1's own
    /// signature byte for byte, across random keys, auxiliary randomness,
    /// and message lengths (BIP-340 allows any length).
    @Test(arguments: [0, 1, 32, 33, 100])
    func chosenNonceSignerMatchesLibsecp256k1ByteForByte(messageLength: Int) throws {
        for _ in 0..<16 {
            let key = try BitSecp256k1.SchnorrPrivateKey()
            let aux = try Self.randomScalar()
            let message = (0..<messageLength).map { _ in UInt8.random(in: .min ... .max) }

            let expected = try key.sign(message: message, auxiliaryRand: aux)
            let nonce = try Self.bip340DefaultNonce(key: key, auxiliaryRand: aux, message: message)
            let actual = try Self.sign(message, with: key, nonce: nonce)

            #expect(actual == expected)
        }
    }

    /// BIP-340's default nonce: t = d ⊕ H_aux(a), k = H_nonce(t ‖ P.x ‖ m) mod n,
    /// with d the secret negated if needed so that P has an even y.
    private static func bip340DefaultNonce(key: BitSecp256k1.SchnorrPrivateKey, auxiliaryRand: [UInt8], message: [UInt8]) throws -> [UInt8] {
        let d = try evenYPoint(of: [UInt8](key.dataRepresentation)).scalar
        let masked = zip(d, taggedHash("BIP0340/aux", auxiliaryRand)).map { $0 ^ $1 }
        return reduceModOrder(taggedHash("BIP0340/nonce", masked + [UInt8](key.xonlyPublicKey) + message))
    }

    // MARK: - BIP-340 with a chosen nonce

    /// A signed spend-log entry. Hashing it to 32 bytes keeps the message the
    /// size BIP-340 implementations most commonly accept.
    private static func statement(bond: Data, slot: Int, previous: [UInt8], to recipient: String, sats: Int) -> [UInt8] {
        let text = "bond=\(hex(Array(bond)))|slot=\(slot)|prev=\(hex(previous))|to=\(recipient)|sats=\(sats)"
        return sha256(Array(text.utf8))
    }

    /// BIP-340 signing with the nonce scalar supplied by the caller:
    /// R = k·G and P = d·G, each negated if needed to get an even y;
    /// e = H_challenge(R.x ‖ P.x ‖ m); s = k + e·d.
    private static func sign(_ message: [UInt8], with key: BitSecp256k1.SchnorrPrivateKey, nonce: [UInt8]) throws -> Data {
        let secret = [UInt8](key.dataRepresentation)
        let publicKey = try evenYPoint(of: secret)
        let noncePoint = try evenYPoint(of: nonce)
        let e = challenge(r: noncePoint.x, publicKeyX: publicKey.x, message: message)
        let s = try add(noncePoint.scalar, multiply(publicKey.scalar, e))
        return Data(noncePoint.x + s)
    }

    /// d = (s1 − s2) / (e1 − e2) mod n, from two signatures and their
    /// messages. Every input is public.
    private static func extractKey(
        from first: (signature: Data, message: [UInt8]),
        and second: (signature: Data, message: [UInt8]),
        xonlyPublicKey: Data
    ) throws -> [UInt8] {
        let publicKeyX = [UInt8](xonlyPublicKey)
        let r1 = Array(first.signature.prefix(32))
        let r2 = Array(second.signature.prefix(32))
        let s1 = Array(first.signature.suffix(32))
        let s2 = Array(second.signature.suffix(32))
        let e1 = challenge(r: r1, publicKeyX: publicKeyX, message: first.message)
        let e2 = challenge(r: r2, publicKeyX: publicKeyX, message: second.message)
        return try multiply(subtract(s1, s2), inverse(subtract(e1, e2)))
    }

    private static func challenge(r: [UInt8], publicKeyX: [UInt8], message: [UInt8]) -> [UInt8] {
        reduceModOrder(taggedHash("BIP0340/challenge", r + publicKeyX + message))
    }

    /// The scalar to sign with and the x-coordinate of its point, negating
    /// the scalar when its point has an odd y (BIP-340 x-only convention).
    private static func evenYPoint(of scalar: [UInt8]) throws -> (scalar: [UInt8], x: [UInt8]) {
        let point = [UInt8](try BitSecp256k1.publicKeyFromPrivateKey(Data(scalar)))
        let x = Array(point.dropFirst())
        return point[0] == 0x02 ? (scalar, x) : (try negate(scalar), x)
    }

    // MARK: - Scalar arithmetic mod n, on BitSecp256k1's tweak primitives

    /// The secp256k1 group order.
    private static let order = bytes("FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141")
    private static let minusOne = bytes("FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364140")
    private static let one = [UInt8](repeating: 0, count: 31) + [1]

    private static func add(_ a: [UInt8], _ b: [UInt8]) throws -> [UInt8] {
        [UInt8](try BitSecp256k1.privateKeyTweakAdd(Data(a), tweak: Data(b)))
    }

    private static func multiply(_ a: [UInt8], _ b: [UInt8]) throws -> [UInt8] {
        [UInt8](try BitSecp256k1.privateKeyTweakMul(Data(a), tweak: Data(b)))
    }

    private static func negate(_ a: [UInt8]) throws -> [UInt8] {
        try multiply(a, minusOne)
    }

    private static func subtract(_ a: [UInt8], _ b: [UInt8]) throws -> [UInt8] {
        try add(a, negate(b))
    }

    /// a^(n−2) mod n, which is a⁻¹ by Fermat's little theorem (n is prime).
    private static func inverse(_ a: [UInt8]) throws -> [UInt8] {
        var exponent = order
        exponent[31] -= 2
        var result = one
        for byte in exponent {
            for bit in (0..<8).reversed() {
                result = try multiply(result, result)
                if (byte >> bit) & 1 == 1 {
                    result = try multiply(result, a)
                }
            }
        }
        return result
    }

    /// A 256-bit hash is below 2n, so one conditional subtraction reduces it.
    private static func reduceModOrder(_ value: [UInt8]) -> [UInt8] {
        guard value.lexicographicallyPrecedes(order) == false else { return value }
        var result = value
        var borrow = 0
        for index in (0..<32).reversed() {
            let difference = Int(value[index]) - Int(order[index]) - borrow
            result[index] = UInt8((difference + 256) % 256)
            borrow = difference < 0 ? 1 : 0
        }
        return result
    }

    private static func randomScalar() throws -> [UInt8] {
        while true {
            let candidate = (0..<32).map { _ in UInt8.random(in: .min ... .max) }
            if BitSecp256k1.isValidPrivateKey(Data(candidate)) {
                return candidate
            }
        }
    }

    // MARK: - Hashing and hex

    private static func sha256(_ data: [UInt8]) -> [UInt8] {
        Array(SHA256.hash(data: data))
    }

    private static func taggedHash(_ tag: String, _ data: [UInt8]) -> [UInt8] {
        let tagHash = sha256(Array(tag.utf8))
        return sha256(tagHash + tagHash + data)
    }

    private static func bytes(_ hex: String) -> [UInt8] {
        stride(from: 0, to: hex.count, by: 2).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16) ?? 0
        }
    }

    private static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
