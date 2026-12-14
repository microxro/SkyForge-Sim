// SKYFORGE — Apache-2.0
#if canImport(Metal) && canImport(MetalKit)
import Testing
import simd
@testable import SFRender

/// `SkyUniforms` must match the MSL `SkyUniforms` in SkyShaders.source byte for byte. MSL float3 is 12 bytes
/// and packs the next scalar into the same 16-byte slot, so the Swift side must be 48 bytes with scalars at
/// offsets 12, 28 and 44. A SIMD3<Float> field (16 bytes) would shift every field after it.
@Suite struct SkyUniformLayoutTests {
    @Test func skyUniformsMatchMSLPacking() {
        #expect(MemoryLayout<SkyUniforms>.stride == 48)
        #expect(MemoryLayout<SkyUniforms>.offset(of: \SkyUniforms.time) == 12)
        #expect(MemoryLayout<SkyUniforms>.offset(of: \SkyUniforms.zenithR) == 16)
        #expect(MemoryLayout<SkyUniforms>.offset(of: \SkyUniforms.exposure) == 28)
        #expect(MemoryLayout<SkyUniforms>.offset(of: \SkyUniforms.horizonR) == 32)
        #expect(MemoryLayout<SkyUniforms>.offset(of: \SkyUniforms.aspect) == 44)
    }

    @Test func skyUniformsKeepComponentOrder() {
        let u = SkyUniforms(sunDirection: SIMD3(0.1, 0.2, 0.3), time: 4, zenithColor: SIMD3(5, 6, 7),
                            exposure: 8, horizonColor: SIMD3(9, 10, 11), aspect: 12)
        #expect([u.sunDirX, u.sunDirY, u.sunDirZ, u.time] == [0.1, 0.2, 0.3, 4])
        #expect([u.zenithR, u.zenithG, u.zenithB, u.exposure] == [5, 6, 7, 8])
        #expect([u.horizonR, u.horizonG, u.horizonB, u.aspect] == [9, 10, 11, 12])
    }
}
#endif
