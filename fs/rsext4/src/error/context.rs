//! Structured context carried alongside an ext4 domain error.

use core::fmt;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ErrorContext {
    BlockRange {
        block_id: u32,
        max_blocks: u64,
    },
    BlockSize {
        size: usize,
        expected: usize,
    },
    BufferSize {
        provided: usize,
        required: usize,
    },
    Alignment {
        offset: u64,
        alignment: u32,
    },
    Operation {
        op: &'static str,
    },
    Feature {
        set: FeatureSet,
        bits: u32,
    },
    Capability {
        name: &'static str,
    },
    /// A completed transaction boundary requires lock-external progress.
    JournalProgress,
    /// Cached raw inode diverged from the serialization length invariant
    /// (`len == inode_size && inode_size >= 128`); fix7 rider corruption canary
    /// placed in front of `to_disk_bytes`.
    InodeCacheGuard {
        counter: u64,
        inode_size: usize,
        vec_ptr: usize,
        vec_cap: usize,
        vec_len: usize,
        head: RawHead,
    },
    /// A fixed-offset disk-format write hit an output buffer shorter than the
    /// field requires. `site` names the field or serialization region.
    BadSlice {
        site: &'static str,
        need: usize,
        got: usize,
    },
    /// A computed byte range fell outside the available buffer.
    BadRange {
        site: &'static str,
        start: usize,
        end: usize,
        len: usize,
    },
}

/// Leading bytes of a cached raw inode, kept hex-formatted for corruption
/// triage. `head[0] == 0x01` marks the `{0x1, 0x21}` poison family.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct RawHead {
    bytes: [u8; 16],
    len: u8,
}

impl RawHead {
    /// Captures up to the first 16 bytes of `src`.
    pub fn capture(src: &[u8]) -> Self {
        let len = core::cmp::min(16, src.len());
        let mut bytes = [0u8; 16];
        bytes[..len].copy_from_slice(&src[..len]);
        Self {
            bytes,
            len: len as u8,
        }
    }
}

impl fmt::Debug for RawHead {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "\"")?;
        for b in &self.bytes[..self.len as usize] {
            write!(f, "{b:02x}")?;
        }
        write!(f, "\"")
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FeatureSet {
    Incompatible,
    ReadOnlyCompatible,
}

impl fmt::Display for ErrorContext {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ErrorContext::BlockRange {
                block_id,
                max_blocks,
            } => write!(f, "block_id={block_id}, max_blocks={max_blocks}"),
            ErrorContext::BlockSize { size, expected } => {
                write!(f, "size={size}, expected={expected}")
            }
            ErrorContext::BufferSize { provided, required } => {
                write!(f, "provided={provided}, required={required}")
            }
            ErrorContext::Alignment { offset, alignment } => {
                write!(f, "offset={offset}, alignment={alignment}")
            }
            ErrorContext::Operation { op } => write!(f, "op={op}"),
            ErrorContext::Feature { set, bits } => write!(f, "set={set:?}, bits={bits:#x}"),
            ErrorContext::Capability { name } => write!(f, "capability={name}"),
            ErrorContext::JournalProgress => write!(f, "journal requires lock-external progress"),
            ErrorContext::InodeCacheGuard {
                counter,
                inode_size,
                vec_ptr,
                vec_cap,
                vec_len,
                head,
            } => write!(
                f,
                "inode_cache_guard counter={counter} inode_size={inode_size} \
                 vec(ptr={vec_ptr:#x}, cap={vec_cap}, len={vec_len}) head={head:?}"
            ),
            ErrorContext::BadSlice { site, need, got } => {
                write!(f, "bad_slice site={site} need={need} got={got}")
            }
            ErrorContext::BadRange {
                site,
                start,
                end,
                len,
            } => write!(
                f,
                "bad_range site={site} range={start}..{end} len={len}"
            ),
        }
    }
}
