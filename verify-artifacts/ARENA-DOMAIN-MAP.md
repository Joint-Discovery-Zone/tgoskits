# ARENA-DOMAIN-MAP（dom= 分配域标签表）——fix6 换入批 ④

> 用途：`[COWANCHOR]`/`[REAPWATCH]`/`[IRQCELL]` 探针行的 `dom=`（分配域）与
> `site=`（写点名）是「动态定罪域名」的候选证据——BAD 命中时按「谁的分配域」
> 聚合。措辞纪律：「模板匹配候选」，非定罪；双说（计数系/标志系）诚实保留。
> 静态写者全库枚举见 WRITER-CANDIDATES.md（fix-tlb2）。

## site= 六字面量（fix6 换入批 ①，独立格式串防合并）

| site | 含义 | 落点 |
|---|---|---|
| new | 分配构造/注册复用（IRQCELL NEW / COWANCHOR NEW） | cell.rs:283 / objects.rs 构造器 |
| begin | IrqWaitCell 等待开始（begin_notification 读点） | cell.rs begin_notification |
| finish | IrqWaitCell 等待收尾（finish_notification 读点） | cell.rs finish_notification |
| clone | COW clone 路径（Arc<FrameAllocation> clone 检查） | objects.rs CLONE 调用点 |
| retire | 退役链 drop/清理 | objects.rs RETIRE 调用点 |
| detach | 野指针读点/毒对检出（BAD 触发面） | objects.rs BAD 调用点 |
| mark_exited | P-REAPWATCH 写点①：退出置位（exited=false→true） | handle/mod.rs mark_exited | reap-signal/exited |
| release | P-REAPWATCH 写点②：外部租约释放（external_leases--） | handle/mod.rs release_external_lease | reap-signal/external_leases |
| handle-drop | P-REAPWATCH 写点③：句柄释放读点（ptr::read 痕迹面） | handle/mod.rs Drop | reap-signal/slot |
| sync_cas | P-IRQCELL-RP 读点①：sync 决议 CAS 前态 | cell.rs sync_cas | irqcell-node |
| try_wait | P-IRQCELL-RP 读点②：try_wait 等待读点 | cell.rs try_wait | irqcell-node |
| revoke | P-IRQCELL-RP 读点③：revoke 后态 | cell.rs revoke_after | irqcell-node |

## dom= 分配域（fix6 换入批 ④）

| dom | 含义 | 落点 | 写者域候选指向 |
|---|---|---|---|
| framealloc-ctor | FrameAllocation 构造器（pending/published 共享内部构造） | objects.rs:291 泛型 kind 调用 | 分配域=mm/aspace/backend/cow.rs pending()/published()（COW 发布链） |
| retire-drop | 退役链 Node/entry drop 清理 | objects.rs RETIRE/BAD 调用点 | 退役链 unlink→drain（建议3 窗口） |
| clone-cow | COW clone 检查（Arc clone 路径） | objects.rs CLONE/BAD 调用点 | fork/mmap clone 路径 |
| nsp-* | NsProxy 6 槽面（probe_arc_slot host=nsp） | namespace/mod.rs 调用点 | C3/C4 写者域 |
| ms-page / ms-map | MappingSlot 槽面（probe_arc_slot） | objects.rs:1275 / mod.rs:3020,3356 | C2b 写者域 |
| reap-signal | ThreadReapSignal{exited,external_leases}（C0 头号） | handle/mod.rs 四写点 REAPWATCH | C0=ThreadReapSignal 域（E 系毒对） |
| irqcell-node | IrqWaitNode gen/state（C1） | cell.rs 读点+stomp | C1=IrqWaitCell 域 |

## 判读增益（fix6 聚焦策略）

- E 系毒对 {0x1,N} 的 dom 判别：若 REAPWATCH site=release/acquire 命中且
  base 块几何与受害槽 ±16B 邻词吻合 → C0「点名成立」候选（措辞：模板匹配候选）。
- C0 判别器：次字 N 与 external_lease_count() 同读数一致（per WRITER-CANDIDATES §6）。
- 暴露时刻表按 dom 聚合（boot~828s 跨度）。

（fix3-writer2，fix6 换入批④；与 WRITER-CANDIDATES.md §6 探针点位互为表里）
