//! Relocation-free contiguous data slab and integer-indexed function table
//! builder for `rustc_codegen_srk`.

use crate::wire::{LinkFixup, LinkFixupSource, LinkFixupTarget};

#[derive(Debug, Default)]
pub struct DataSlabBuilder {
    bytes: Vec<u8>,
    max_align: u32,
    link_fixups: Vec<LinkFixup>,
}

impl DataSlabBuilder {
    pub fn new() -> Self {
        Self {
            bytes: Vec::new(),
            max_align: 8,
            link_fixups: Vec::new(),
        }
    }

    pub fn alloc_bytes(&mut self, data: &[u8], align: u32) -> u32 {
        assert!(align > 0 && align.is_power_of_two());
        if align > self.max_align {
            self.max_align = align;
        }
        let align_usize = align as usize;
        let rem = self.bytes.len() % align_usize;
        if rem != 0 {
            let pad = align_usize - rem;
            self.bytes.resize(self.bytes.len() + pad, 0);
        }
        let offset = u32::try_from(self.bytes.len()).expect("data slab exceeds u32");
        self.bytes.extend_from_slice(data);
        offset
    }

    pub fn alloc_static_str(&mut self, s: &str) -> u32 {
        let data_off = self.alloc_bytes(s.as_bytes(), 1);
        let len = u32::try_from(s.len()).expect("static str exceeds u32");
        let mut entry = [0u8; 8];
        entry[4..8].copy_from_slice(&len.to_le_bytes());
        let entry_off = self.alloc_bytes(&entry, 4);
        self.link_fixups.push(LinkFixup {
            source: LinkFixupSource::DataSlab,
            width: 4,
            target: LinkFixupTarget::SlabOffset,
            source_func_id: 0,
            source_idx: entry_off,
            target_idx: data_off,
            addend: 0,
        });
        entry_off
    }

    pub fn alloc_vtable(
        &mut self,
        drop_fn_slot: u32,
        size: u32,
        align: u32,
        method_fn_slots: &[u32],
    ) -> u32 {
        let mut raw = Vec::with_capacity((3 + method_fn_slots.len()) * 4);
        raw.extend_from_slice(&0u32.to_le_bytes());
        raw.extend_from_slice(&size.to_le_bytes());
        raw.extend_from_slice(&align.to_le_bytes());
        for _ in method_fn_slots {
            raw.extend_from_slice(&0u32.to_le_bytes());
        }
        let offset = self.alloc_bytes(&raw, 4);
        self.link_fixups.push(LinkFixup {
            source: LinkFixupSource::DataSlab,
            width: 4,
            target: LinkFixupTarget::FuncTableSlot,
            source_func_id: 0,
            source_idx: offset,
            target_idx: drop_fn_slot,
            addend: 0,
        });
        for (index, &slot) in method_fn_slots.iter().enumerate() {
            let relative = index
                .checked_mul(4)
                .and_then(|bytes| u32::try_from(bytes).ok())
                .expect("vtable too large");
            let source_idx = offset
                .checked_add(12)
                .and_then(|base| base.checked_add(relative))
                .expect("vtable too large");
            self.link_fixups.push(LinkFixup {
                source: LinkFixupSource::DataSlab,
                width: 4,
                target: LinkFixupTarget::FuncTableSlot,
                source_func_id: 0,
                source_idx,
                target_idx: slot,
                addend: 0,
            });
        }
        offset
    }

    pub fn max_align(&self) -> u32 {
        self.max_align
    }

    pub fn finish(self) -> (Vec<u8>, u32, Vec<LinkFixup>) {
        (self.bytes, self.max_align, self.link_fixups)
    }
}

#[derive(Debug, Default)]
pub struct FuncTableBuilder {
    entries: Vec<u32>,
}

impl FuncTableBuilder {
    pub fn new() -> Self {
        Self {
            entries: Vec::new(),
        }
    }

    pub fn intern(&mut self, fn_idx: u32) -> u32 {
        if let Some(pos) = self.entries.iter().position(|&id| id == fn_idx) {
            return u32::try_from(pos).expect("func table exceeds u32");
        }
        let slot = u32::try_from(self.entries.len()).expect("func table exceeds u32");
        self.entries.push(fn_idx);
        slot
    }

    pub fn finish(self) -> Vec<u32> {
        self.entries
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn packs_static_str_and_vtable_without_relocations() {
        let mut slab = DataSlabBuilder::new();
        let mut ftab = FuncTableBuilder::new();

        let drop_slot = ftab.intern(10);
        let m0_slot = ftab.intern(20);
        assert_eq!(ftab.intern(20), m0_slot);

        slab.alloc_bytes(b"x", 1);
        let str_fat_off = slab.alloc_static_str("hi") as usize;
        let vt_off = slab.alloc_vtable(drop_slot, 16, 8, &[m0_slot]) as usize;

        let (bytes, max_align, fixups) = slab.finish();
        assert_eq!(max_align, 8);

        let data_off = u32::from_le_bytes(bytes[str_fat_off..str_fat_off + 4].try_into().unwrap());
        let data_len =
            u32::from_le_bytes(bytes[str_fat_off + 4..str_fat_off + 8].try_into().unwrap());
        assert_eq!(data_off, 0);
        assert_eq!(data_len, 2);
        assert_eq!(
            &bytes[1..3],
            b"hi",
            "the pointer cell stays zero until link fixups are applied"
        );

        let vt_drop = u32::from_le_bytes(bytes[vt_off..vt_off + 4].try_into().unwrap());
        let vt_size = u32::from_le_bytes(bytes[vt_off + 4..vt_off + 8].try_into().unwrap());
        let vt_align = u32::from_le_bytes(bytes[vt_off + 8..vt_off + 12].try_into().unwrap());
        let vt_m0 = u32::from_le_bytes(bytes[vt_off + 12..vt_off + 16].try_into().unwrap());
        assert_eq!((vt_drop, vt_size, vt_align, vt_m0), (0, 16, 8, 0));
        assert_eq!(fixups.len(), 3);
        assert_eq!(fixups[0].source_idx, str_fat_off as u32);
        assert_eq!(fixups[0].width, 4);
        assert_eq!(fixups[0].target_idx, 1);
        assert_eq!(fixups[1].source_idx, vt_off as u32);
        assert_eq!(fixups[1].target_idx, drop_slot);
        assert_eq!(fixups[2].source_idx, vt_off as u32 + 12);
        assert_eq!(fixups[2].target_idx, m0_slot);
    }
}
