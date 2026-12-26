pub use alloc::collections::*;
pub use hashbrown::{HashMap, HashSet};

/// Hash map module (re-exports `hashbrown::hash_map` plus `RandomState`).
pub mod hash_map {
    pub use hashbrown::hash_map::*;

    /// Default `BuildHasher` matching `std::collections::hash_map::RandomState`.
    #[derive(Clone, Debug)]
    pub struct RandomState(ahash::RandomState);

    impl RandomState {
        /// Constructs a new `RandomState` seeded from host entropy.
        #[must_use]
        pub fn new() -> Self {
            #[cfg(target_family = "wasm")]
            let seeds = {
                let mut bytes = [0u8; 32];
                // SAFETY: `bytes` is a valid writable 32-byte buffer.
                unsafe {
                    crate::abi::imports::get_random(bytes.as_mut_ptr(), 32);
                }
                [
                    u64::from_le_bytes([
                        bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6],
                        bytes[7],
                    ]),
                    u64::from_le_bytes([
                        bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14],
                        bytes[15],
                    ]),
                    u64::from_le_bytes([
                        bytes[16], bytes[17], bytes[18], bytes[19], bytes[20], bytes[21],
                        bytes[22], bytes[23],
                    ]),
                    u64::from_le_bytes([
                        bytes[24], bytes[25], bytes[26], bytes[27], bytes[28], bytes[29],
                        bytes[30], bytes[31],
                    ]),
                ]
            };
            #[cfg(not(target_family = "wasm"))]
            let seeds = {
                let t = crate::time::now_ns();
                [
                    t ^ 0x9e37_79b9_7f4a_7c15,
                    t.wrapping_mul(0xbf58_476d_1ce4_e5b9),
                    t.wrapping_mul(0x94d0_49bb_1331_11eb),
                    t ^ 0xd6e8_feb8_6659_fd93,
                ]
            };
            Self(ahash::RandomState::with_seeds(
                seeds[0], seeds[1], seeds[2], seeds[3],
            ))
        }
    }

    impl Default for RandomState {
        fn default() -> Self {
            Self::new()
        }
    }

    impl core::hash::BuildHasher for RandomState {
        type Hasher = ahash::AHasher;

        fn build_hasher(&self) -> Self::Hasher {
            self.0.build_hasher()
        }
    }
}
