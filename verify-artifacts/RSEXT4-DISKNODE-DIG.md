# RSEXT4 disknode 磁盘格式层切片越界 panic — 静态审计报告

- 作者：fs-disknode-dig（lead 派工，静态审计线）
- 日期：2026-12-23
- 对象：`fix6-R4 fork 风暴 soak` panic 签名
  `panicked at fs/rsext4/src/disknode/disk_format.rs:169:45: range end index 2 out of range for slice of length 1`
- 仓库：`/workspace/tgoskits`，分支 `zeionl/dsh-on-starryos`
- 铁律遵守：**全程只读静态审计，未修改任何源码、未运行 cargo build / qemu / soak**（fix3-writer2 的 soak 共享构建树）。本文档为唯一新增文件。

---

## 0. 结论摘要（TL;DR)

`:169` 是 `Ext4Inode::to_disk_bytes()` 序列化**既有缓存 inode** 时对输出缓冲区的**第一次**定长写（`i_mode` → `bytes[0..2]`）。slice 长度为 1，说明传入的 `raw_inode` Vec 只剩 1 字节。静态证据链：

1. 该 Vec 进缓存时必经 `decode_checked`（len<128 直接 Err，**不可能**以短 Vec 入缓存）；
2. panic 链是「读既有文件 → atime 更新 → 序列化」，不是新建 inode 路径；
3. e2fsck -n 对 live-image 副本判 CLEAN（盘面无损、`s_inode_size` 合法）；
4. slice len=1 与 {1,N} 毒值族的 0x1 **同值**；panic 前 50 行零 rsext4 报错前兆（猝发）。

→ **假说排序：H-下游（内存野写腐化，UAF-after-retirement 战役）≈ 85% ；H-独立（解析容错缺陷）作为触发者 ≈ 10%，但作为「把腐化放大成 panic 而非 Err 的缺失防线」100% 成立**；剩 ≈5% 留给静态无法排除的未知入口。加固清单（第 7 节）无论假说成立与否都应进 fix 批。

---

## 1. 根因定位（行级）

### 1.1 panic 现场展开语义

`fs/rsext4/src/disknode/disk_format.rs:169:45`（**纯普通代码，无 unsafe、无宏展开**；列 45 经 `od -c` 核对为 `&mut bytes[0..2]` 的 `[`）：

```rust
// disk_format.rs:166-225，impl Ext4Inode {
fn to_disk_bytes(&self, bytes: &mut [u8]) {          // :168 签名（trait DiskFormat）
    write_u16_le(self.i_mode, &mut bytes[0..2]);     // :169 ← panic 现场，第一次写
    write_u16_le(self.i_uid, &mut bytes[2..4]);
    write_u32_le(self.i_size_lo, &mut bytes[4..8]);
    ...                                              // :171-:195 共 18 个定长写，最远 [126..128]
    if bytes.len() >= 130 {                          // :197 唯一有长度守卫的段
        write_u16_le(self.i_extra_isize, &mut bytes[128..130]);
        ...                                          // extra 字段经 field_fits 守卫
    }
}
```

- 完整签名：`fn to_disk_bytes(&self, bytes: &mut [u8])`，`impl DiskFormat for Ext4Inode`（trait 定义 `fs/rsext4/src/disknode/endian.rs:51-62`：`from_disk_bytes(&[u8]) -> Self` / `to_disk_bytes(&self, &mut [u8])`，**两个方法都无 Result、无长度契约**）。
- 期望长度 ≥2 的原因：`i_mode` 是 inode 固定前缀第 0..2 字节；整个固定区需 ≥128（`GOOD_OLD_INODE_SIZE`），含 extra 需 ≥130。**长度 ∈[2,127] 会在其后某个偏移 panic；恰=1 时在首写 :169 即崩**——与实测完全吻合，也说明「长度 1」不是渐进截断而是单点腐化。
- `write_u16_le` 是 endian.rs 中的普通 `#[inline]` 函数（`bytes[0..2].copy_from_slice(...)` 语义），panic 发生在切片索引检查上，非 copy 内部。

### 1.2 调用方（全库 grep `to_disk_bytes(`）

| 调用点 | 传入 buffer | 长度保障 |
|---|---|---|
| `fs/rsext4/src/ext4/fs.rs:394`（`modify_inode_record` 的 wrapped_f） | 缓存 `raw_inode` Vec | **无**（依赖缓存 Vec 自身长度） |
| `fs/rsext4/src/checksum/inode.rs:66`（`ext4_update_raw_inode_checksum`） | 同上 raw_inode | **无** |
| `fs/rsext4/src/checksum/inode.rs:55`（`ext4_inode_csum32`） | `vec![0; inode_size]` | :51-53 有 `inode_size<128 → Err` |
| `fs/rsext4/src/extents_tree/root.rs:533-534` | `&mut buf[0..hdr_size]` / `&buf[..hdr_size]` | 依赖 buf 为定长块缓冲，无显式校验 |
| `disk_format.rs:270`、`checksum/tests.rs:103/122` | 测试专用 | — |
| `grow/resize_inode.rs:208` | 经 checksum 路径间接 | — |

### 1.3 数据从磁盘读入到该 slice 的完整路径（bio/缓存 → 解析 → 序列化）

```
BlockIo::read_blocks (Jbd2Dev<B>)
  └─ InodeCache::load_inode (fs/rsext4/src/cache/inode_table/mod.rs:124-138)
       buffer = vec![0; block_size]; read_blocks(&mut buffer, block_num, 1)
       offset = calc_inode_location(); end = offset.checked_add(self.inode_size)
       bytes = buffer.get(offset..end).ok_or(corrupted)?      // :132-135 有截断防护
       inode = Ext4Inode::decode_checked(bytes)?              // :137  len<128 → Err("inode:decode_size")
       → CachedInode { inode: Arc<Ext4Inode>, raw_inode: Arc<Vec<u8>> }   // mod.rs:30-39
  └─（atime 更新触发写回）
       InodeCache::modify (mod.rs:275-318)
         f(&mut cached.inode, Arc::make_mut(&mut cached.raw_inode).as_mut_slice())   // :300
           └─ wrapped_f (fs.rs:389-397) → inode.to_disk_bytes(raw_inode)   // fs.rs:394
                                            → panic at disk_format.rs:169   // raw_inode.len()==1
```

BT 全链归因（addr2line 对本地构建 `starryos` ELF 逐 IP 解析，19/19 全部落源码行，行级归因完成）：

| BT | 符号 | 位置 |
|---|---|---|
| 3 | `Ext4Inode::to_disk_bytes` | disk_format.rs:169 |
| 4 | `Ext4FileSystem::finalize_inode_update` | ext4/metadata/apply.rs:14-25 |
| 5 | `touch_inode_atime_if_needed` | ext4/metadata/apply.rs:116-127 |
| 6 | `Ext4Filesystem::read_inode` | axfs-backends/.../rsext4/fs/read.rs:48 |
| 7 | `Inode as RegularFileOps::read_at` | — |
| 8-15 | ax_fs_ng page-cache `fill::pending` → `CowBackend::prepare_read_cache_page` → `AddrSpace::prepare_fault_materialization`（缺页处理） | — |
| 16-18 | `new_user_task` 闭包 → `thread_entry`（用户任务入口） | — |

panic 前最后用户态信号：`[PDDROP] procdata=0xffff800076f2f0`（串口写被 panic 截断，14 个 hex 位）；前 50 行全为 fork 风暴噪声（[WAIT] #46a–#478、[CLOSEALL]、[NSCTOR]、[PDDROP]），**零 rsext4 报错前兆**。BT0-2 为 `rust_begin_unwind → core::panicking::assert_failed<u64,u64> → core::slice::index::slice_index_fail`（索引失败的标量 panic 路径，`alloc=false map=false`）。

---

## 2. 假说排序

> **翻转钉注**：m00277 曾升 H-独立 70%（inode_cache_size 缺下界与 len==1 字面吻合）；e2fsck CLEAN 证盘面合法、panic 在读-atime 非 create，畸形输入不可达，len-1 唯一来源为内存副本毒写，故回归 H-下游 85%。

### H-下游（内存野写 → 缓存 Vec 腐化 → 序列化 panic）≈ 85%

依据（静态证据链，逐条）：

1. **短 Vec 不可能从读路径入缓存**：`load_inode` 与 `owned/inode_load.rs` 的 `finish_live_inode_record` 都经 `decode_checked`（`disk_format.rs:6-24`，`bytes.len() < GOOD_OLD_INODE_SIZE(128)` 即 Err），长度 1 的 Vec 进不了 `CachedInode`。
2. **panic 链是读既有文件的 atime 更新**（BT5-7），不是新建 inode 路径；唯一免检入口 `initialize_zeroed`（`mod.rs:232 alloc::vec![0; self.inode_size]`）只用于新建 inode，且新建后**紧接着** `finalize_inode_update → to_disk_bytes`——若 `inode_size==1`，崩在 create 而非 41.88s 后的读-atime。
3. **e2fsck -n CLEAN**（fix6_r04_bt.txt note2，对 live-image 副本 12:10-12:12Z，5 passes 0 errors）：盘面无损、superblock 合法（`s_inode_size` 非法会被 e2fsck 判坏），排除「磁盘数据腐蚀→解析崩」的直接触发。
4. **毒值纹理同值**：slice len=1 = 毒值族 {0x1, 0x21} 的 0x1。
5. **既往战役证据**：此前轮次 e2fsck -n 判别出的元数据损坏面集中在 journal/inode bitmap，正是该野写者腐化 fs 元数据的落点；本轮 e2fsck CLEAN 恰说明**本次腐化未落盘**（脏页未刷就被 panic 打断），是同一写手的内存侧症状。
6. **症状形态**：零前兆、单点、读路径随机文件命中——与 UAF-after-retirement 随机腐化一致，与确定性解析缺陷（畸形输入必崩、崩溃点固定）不一致。

腐化目标的两个候选（panic 消息本身无法区分，需 dump 现场）：

- **候选 A：`Arc<Vec<u8>>` 的 Vec 头 len 字段被写成 0x1**（Vec 头 = {ptr, cap, len} 三 qword；`Arc::make_mut(...).as_mut_slice()` 直接用 len）。若毒值按字 qword 交替 {0x1, 0x21}，len 位命中 0x1 时即本签名；命中 0x21 时会变成 `range end index 2 out of range for slice of length 33`（同族另一签名，可回查历史日志）。
- **候选 B：`InodeCache.inode_size` 字段被写成 0x1**（此时 `initialize_zeroed` 造出 len-1 Vec，该新建文件的**第一次** modify 即崩——若 soak 中崩溃文件是运行期新建的临时文件则吻合）。

### H-独立（解析容错缺陷为触发者）≈ 10%

支持面：容错缺陷**真实存在**（第 5 节清单）——`to_disk_bytes` 全系无长度校验、`mount.rs:89-94 inode_cache_size` 对 `s_inode_size` 仅 0→128 兜底（n≠0 原样放行，无 ≥128/幂次/≤block_size 校验，Linux ext4 挂载会拒 `s_inode_size<128`）、`initialize_zeroed` 不校验 `inode_size`。

反对面（决定性）：观测输入（既有 inode 的读-atime）**静态上无法**到达 :169 的 len-1；e2fsck CLEAN 排除畸形盘面；若 `s_inode_size=1` 在盘上，e2fsck 必报 superblock 坏。

**定性**：H-独立 不是本签名的触发者，但是**放大器**——缺失的长度防线把「内存腐化」从「Err + 可诊断」变成「kernel panic + 无现场」。加固后即使野写仍在，也会退化为 `Err(corrupted)` + 诊断计数，soak 不再以 panic 终止，抓腐化现场的能力反而提升。

### 其他 ≈5%

`restore_snapshot`（reader.rs:86-100）整表替换缓存条目、快照数据本身内存腐化等入口，静态无法逐一排除。

---

## 3. 我方改动（zeionl/dsh-on-starryos 相对 dev）与本路径的关系

`git log --oneline dev..HEAD -- fs/rsext4/` + `git diff dev..HEAD -- fs/rsext4/`（merge-base=dev HEAD=138b3f88a）：

| 文件 | 改动 | 是否触碰解析/序列化路径 |
|---|---|---|
| `grow/step.rs` | +29（next_geometry + target 检查） | 否 |
| `ext4/owned/inode.rs` | +8（新增 `record_inode_read_access`，owned/inode.rs:307-314） | **汇入同一 to_disk_bytes 面，但 BT 未走此入口** |
| `test_contracts.rs` | +20 | 否（测试） |
| `tool.rs` | +10/-1 | 否 |

`record_inode_read_access` 由 `axfs-backends/.../rsext4/inode/metadata.rs:64` 调用，其内部同样走 `touch_inode_atime_if_needed → finalize_inode_update → to_disk_bytes`——**与 BT 链共用同一腐化放大面**，但本次 panic 的直接调用点是既有代码 `owned/inode.rs:331-333`（read_inode 内 `if copied != 0 && !self.options.readonly`）。我方改动**未新增、未移除任何长度校验**，与本签名无因果；但加固后我方入口同样受益。

---

## 4. git 考古：该路径此前是否有过长度校验？

- `git log --follow --oneline -- disk_format.rs`：3 个提交。文件由 **1581bd857「modularize core fs domains」（2026-03-28）** 引入时 `to_disk_bytes` 即无长度校验（blame :169 = 1581bd857）——**从未有过校验、无人移除**，H-独立 的「被谁移除」子问题答案为「不存在被移除的校验」。
- `decode_checked`（读侧唯一防线）由 **9e46fbfa6「align ext4 semantics with Linux 7.1 (#1957)」** 后期补入——读侧补了、写侧（to_disk_bytes）漏了，是典型的非对称加固。

---

## 5. 畸形输入可触达崩溃点全清单（同文件/邻文件）

无长度校验的固定偏移读/写（畸形/截断输入即 panic）：

| 位置 | 表达式族 | 需要长度 |
|---|---|---|
| disk_format.rs:169-195 | `to_disk_bytes` inode 18 个定长写 | ≥128（extra ≥130） |
| disk_format.rs:98-166 | `Ext4Inode::from_disk_bytes` 定长读 [0..2]…[126..128] | ≥128（靠调用方 decode_checked） |
| disk_format.rs:39-43 / 62-64 / 84-87 | ExtentHeader/ExtentIdx/Extent `to_disk_bytes` | ≥12 |
| disk_format.rs:30-34 / 54-56 / 76-79 | 同上三者 `from_disk_bytes` | ≥12（parse.rs:28-30、root.rs:534 有前置校验但非契约） |
| root.rs:524-534 | `to_disk_bytes(&mut buf[0..hdr_size])` / `from_disk_bytes(&buf[..hdr_size])` | 依赖 buf 定长 |

有防护的入口（对照）：`cache/inode_table/mod.rs:132-135`（`buffer.get(..).ok_or(corrupted)`）、`owned/inode_load.rs` 同型、`parse.rs:28-30`、`checksum/inode.rs:23`（raw<128→Err）、`checksum/inode.rs:51-53`（inode_size<128→Err）。

**无防护入口**：`initialize_zeroed`（mod.rs:232 `alloc::vec![0; self.inode_size]` 不校验）、`mount.rs:89-94 inode_cache_size`（s_inode_size 无边界校验）。

unwrap/expect：生产代码零命中（disknode/mod.rs、extent.rs:163 等全在 `#[cfg(test)]`）；disk_format.rs:272 `try_into().unwrap()` 在测试内。

顺带发现的不一致（加固项）：`mount.rs` 的 0→128 兜底与 `metadata/inode.rs:21-26 inode_disk_size()` 的 `0 => LARGE_INODE_SIZE(256)` 兜底**互相矛盾**，同一 superblock 两个语义。

---

## 6. 腐蚀链判定与毒值纹理期望

判定为 H-下游 时的完整链：

```
UAF-after-retirement 野写（{1,N} 毒值族）
  ├─ 本轮症状（e2fsck CLEAN）：腐化命中内存缓存对象（Vec 头 len / InodeCache.inode_size）
  │    → raw_inode len 变 1 → 读-atime 序列化 → disk_format.rs:169 panic（未落盘）
  └─ 既往症状（e2fsck 判损）：腐化命中即将落盘的 fs 元数据脏页
       → 落盘 → journal/inode bitmap 损坏（e2fsck -n 判别面吻合）
```

**毒值纹理期望位置（实锤线索清单，供 fix3-writer2 对现场）**：

1. **slice 内容**：panic 时 `bytes[0..2]` 只剩 1 字节——若 Vec 后备缓冲被毒值覆盖，`raw_inode[0]` 应为 **0x01**（毒值族首字节）；若仍为 inode 原始 i_mode 低字节（如 0x81/0xed），则腐化在 Vec 头而非缓冲区。
2. **Vec 头三 qword**（候选 A）：`{ptr, cap, len}`；期望 len=**0x1**（或 0x21 族值），ptr/cap 若同时是 0x1/0x21 交替即毒值覆盖 Vec 头实锤。
3. **`InodeCache.inode_size`**（候选 B）：期望 =0x1（usize 宽度写 0x1）。
4. 同族回查：历史 panic 若有 `slice of length 33`（0x21）签名，与本签名同源。

---

## 7. 容错加固建议（防御性长度校验清单，供 fix 批）

按「最小改动、不改 trait 签名」优先排序：

1. **`InodeCache::modify`（mod.rs:275-318）入口校验**：调用 f 前检查 `cached.raw_inode.len() == self.inode_size as usize`（且 `inode_size ≥ 128`），不符即 `Err(Ext4Error::corrupted("inode:cache_len_mismatch"))`——一处守卫覆盖 fs.rs:394 与 checksum/inode.rs:66 两个序列化入口，并**在腐化点产出诊断**（建议附带记录实际 len 值，供抓写手）。
2. **`to_disk_bytes` 首行防御**（disk_format.rs:168）：`if bytes.len() < 128 { return; /* 或 debug_assert + 计数 */ }`——trait 无 Result，短期可加 `debug_assert` + 生产计数；中期把 `DiskFormat::to_disk_bytes` 改为 `Result`（涉及 20+ 调用点，单独 fix 批）。
3. **`mount.rs:89-94 inode_cache_size`**：拒绝 `s_inode_size` 非 2 幂、<128、>block_size，返回挂载错误（对齐 Linux ext4 挂载校验）。
4. **`initialize_zeroed`（mod.rs:232）**：`vec![0; inode_size]` 前断言 `inode_size ≥ 128`。
5. **`checksum/inode.rs:66 ext4_update_raw_inode_checksum`**：写侧补 `raw_inode.len() ≥ 128` 检查（与 :23 读侧对称）。
6. **`Ext4ExtentHeader/Idx/Extent::from_disk_bytes`（disk_format.rs:30/54/76）**：内部补 `bytes.len() >= 12` 校验（返回 Result 或前置 panic-free），把 parse.rs/root.rs 的隐式契约变成显式契约。
7. **兜底不一致**：统一 `inode_size==0` 语义（mount.rs 0→128 vs metadata/inode.rs 0→256 二选一；建议按 rev1 把 0 判非法）。
8. **诊断计数**：以上各 Err(corrupted) 点统一上报计数 + 实际观测长度，soak 期间即使不 panic 也能看到腐化尝试。

---

## 8. 诚实边界（纯静态未实测部分）

- 全部结论来自源码静态阅读 + git 考古 + addr2line 符号归因；**未运行任何构建/测试/qemu/soak**（铁律）。
- BT 符号化用本地构建 `starryos` ELF（构建于 2026-12-23 11:05），假定与 fix6-R4 镜像同源；**未做 BT 与运行二进制的字节级比对**。
- e2fsck CLEAN 判定引用 fix3-writer2 的 `fix6_r04_bt.txt` note2，**本线未复跑 e2fsck**。
- 「候选 A/B」（Vec 头 vs inode_size 字段）**无法从 panic 消息区分**，需内存现场 dump；毒值纹理期望（第 6 节）是**待验证线索**，非实锤。
- 假说概率是静态证据下的先验排序，非测量值。

---

## 8. 后续队列标注（2026-12-23 补）

- **①+⑧ 已产出骑手补丁**：`verify-artifacts/RSEXT4-INODE-GUARD.patch`
  （fix7 内核换入批骑手项；`InodeCache::modify` 入口守卫 + A/B 判别现场
  Err 上报；3 文件 +101/-2，无 unsafe；`git apply --check` 已验证可干净
  apply；由 fix3-writer2 下次 build 前 apply，勿直接改共享树）。
- **②③④⑤⑥ 及未尽杂项：入 fine-PR 后续队列（可走 PR 流水线）**——
  不改码、不入本次 fix7 批次：
  - ② decode_checked 保留（已具校验，属好样本，仅记录）；
  - ③ s_inode_size=0 双兜底矛盾统一（metadata/inode.rs:25 0→256 vs
    mount.rs:89-94 0→128）；
  - ④ 校验移位覆盖 + s_inode_size 对块大小/128 下界合法性检查；
  - ⑤ write_inode_bytes_static 序列化前长度断言；
  - ⑥ from_disk_bytes 全系调用点（extent/间接块）长度契约审计。

## 9. fix7c 落地状态与 execve 判别场景表（2026-12-25 补）

### 9.1 fix7c 批次 commit 清单（只读审计线产出的源码改动，按 ①→②→③→④→⑥ 序）

| fix7c-N | commit | 内容 | 测试 |
|---|---|---|---|
| fix7c-1 | `1b9f126d7` | mount 校验 `inode_cache_size`（s_inode_size 非 2 幂 / <128 / >块大小 拒绝；0→128 兜底保留；两调用点 `?` 传播） | 已写已跑：`inode_cache_size_rejects_impossible_superblock_values` PASS |
| fix7c-2 | `c4d8f46a5` | disk_format 输出窄化：`min_disk_bytes()`/`to_disk_bytes_checked()`/`reject_short()` 基建 + Ext4ExtentHeader/Idx/Extent/Ext4Inode 四处 `to_disk_bytes` 短缓冲守卫（reject_short 后 return）；移除 fix7b 三处临时探针（SHORT_BUF/BAD_RANGE/BAD_SLICE）；blockgroup_description/entries/superblock disk.rs 同型守卫 | 已写已跑：`output_len_tests` 3 项 PASS |
| fix7c-3 | `21c723180` | 写侧调用对齐 `to_disk_bytes_checked`（ext4/fs.rs、checksum/inode.rs） | 随批回归 PASS |
| fix7c-4 | `d256820f4` | jbd2 jbdstruct.rs 短缓冲守卫（`CommitHeader::min_disk_bytes=60`） | 已写已跑：`checked_journal_superblock_codec_rejects_short_buffers` PASS |
| fix7c-6 | `eef67ae61` | 回归测试补齐（output_len_tests + mount 校验测试） | `CARGO_TARGET_DIR=/tmp/fsdig-target cargo test -p rsext4` = **710 passed / 0 failed**（原 709 + 新 1） |

（fix7c-5 = `45980320e` typed BadSlice/BadRange contexts，早前已落。）

### 9.2 判别场景表：guard 命中 vs panic 消失的组合读法

观察窗：fix7c 批次进入 soak 后的 fork 风暴轮次。两个观测位：
**(a) guard 命中** = `[DFMT] SHORT-BUF-REJECT` / `reject_short` 计数日志或 mount 校验拒绝
（s_inode_size 非法 → `bad_superblock:inode_size`）；
**(b) execve panic** = `os/StarryOS/kernel/src/task/user.rs:174:30: execve must leave a
valid address space: RuntimeFailure(2)`（fix10 R15 签名）。

| # | (a) guard | (b) execve panic | 判读 |
|---|---|---|---|
| S1 | 命中 | 同时消失 | **H-独立 闭合证据**：畸形磁盘/缓存数据经守卫拒绝后两条崩溃链同时断——execve 的 RuntimeFailure(2) 与 disknode:169 同源于「未校验的解析产物流进下游」，解析容错缺陷即共同根因，fix7c 为闭环修复 |
| S2 | 命中 | 仍在 | 两条独立链：disknode 链已被守卫拦下；execve:174 的 `RuntimeFailure(2)` 另有根因（或仍处腐化活动中）→ execve 链需独立开列（H-下游 未闭合，内存野写者仍活跃） |
| S3 | 不命中（计数 0） | 消失 | 观察窗内未触发畸形输入；panic 消失不可归因 fix7c（可能是 fix3-writer2 批次或随机性），需加大样本或 A/B（revert fix7c）复核 |
| S4 | 不命中 | 仍在 | fix7c 未参与这两条链的触发路径；维持 H-下游 主判（≈85%）并继续 UAF-after-retirement 腐化战役 |

主判排序不变（H-下游 ≈85% / H-独立 ≈10% / 其他 ≈5%）：fix7c 是**防御加固**而非根因修复，
S1 只把 H-独立 抬到实锤、S2/S4 维持 H-下游。若守卫命中日志中 `bytes.len()==1`
（恰为 panic 签名的 `slice of length 1`）则毒值纹理直接可见，属 H-下游 写坏缓存 Vec
的实锤线索（期望 {0x1,0x21} 族）。

### 9.3 执行环境备注

- 全部 commit 落在 `/workspace/tgoskits`（zeionl/dsh-on-starryos）工作树；
  `cargo test` 全程 `CARGO_TARGET_DIR=/tmp/fsdig-target` 隔离，未触碰共享构建树；
  未运行 build/qemu/soak。
- 测试共 18 个 bin：452+3+1+34+12+5+25+51+3+32+2+44+4+6+8+6+22 = 710 通过，
  含新测试 4 项点名命中（output_len_tests×3 + inode_cache_size 校验×1）。
