# MCSM 纹理读取与上传采集

样本：`ui_boot_skydomeDayBlue.d3dtx`；游戏 build `c030115577de4703e8bdcf85eccf440f`。各次运行使用存档副本，序号和地址只在各自运行内有效。

## 字节对应

- `MCSM_nx_Boot_txmesh.ttarch2` 位于 RomFS 偏移 110687，长度 1366362 字节。`ZCTT` 容器使用 64 KiB raw-deflate 块，内部为 `4ATT` 索引。
- 资源长 1048889 字节；BC3 数据从资源偏移 313 开始，共 1048576 字节，对应解压后归档偏移 2947802，覆盖块 44–60。16 次记录的读取与镜像内容哈希一致并覆盖这 17 块。
- 第一次采集：NVN serial 25，RGBA_DXT5 (0x44)，1024×1024，池偏移 0x836000。GPU 回读为 Metal BC3_RGBA (134)。归档离线解压数据、对 NVN 池内容执行反平铺所得数据、GPU 回读有效数据三者逐字节一致，1048576 字节，差异 0，SHA-256 `0755b6b44bbd5ff07ae92dd914582b644623f55b8d0132a1aa3c8a249eb05545`。这证明纹理数据到达 GPU 纹理，不证明特定画面调用使用了它。
- 运行 `python3 verify.py` 可验证字节、读取哈希和块覆盖。

## 运行时证据

- 第二次采集：块 44 和 60 的文件读取缓冲地址和长度分别与随后 `tinfl_decompress` 入口的输入指针和长度相符。栈中出现 `DecompressJob::PerformOperation`、`JobScheduler::_ThreadFunc`。这是另一次运行；没有在解码入口再次捕获输入字节，也没有逐块关联全部 17 次解码。
- 定向写入采集（`write-host.log`）：相同格式、大小、池偏移 0x836000 且存储非零字节计数 644234 的 serial 25 在同一运行中经过一次完整区域 `write_texels`（1024×1024×1，row=0）。初始化时对应池内容为 1 MiB 零。匹配依据是格式、尺寸、偏移和内容统计；该次未对源缓冲或最终纹理做完整哈希，故与第一次采集的资源身份是强关联而非该次完整字节证明。
- 代码中该内部函数由 `nvnTextureWriteTexels` 或 `nvnTextureWriteTexelsStrided` 调用；零 stride 不足以区分两个公开入口。函数会尝试 `mtl_tex_write_subregion`、`write_region_bl` 等路径；本次未记录实际命中哪条分支，也未将解码输出指针直接连到写入源指针。
- 之前的页写监视未记录写事件，不能据此断言没有写入；详见 `watch-host.log`。

结论：归档与 GPU 纹理字节关系已经验证；运行时观察到了相关资源读取、部分解压调用和高度匹配纹理的 NVN 写入口。解压输出到写入输入的直接指针或字节关系、精确写入分支及绘制引用仍未验证。

## 同次运行的解压与写入关联（补充采集）

`followup-host.log` 是启用 `main+0x8dc474` 解压入口探针、在宿主 NVN 写入入口计算 SHA-256 的同一次存档副本运行：

- `nvnTextureWriteTexels` 写入 serial 25，源地址 `0x7d791490b0`，大小 1048576 字节，SHA-256 为 `0755b6b44bbd5ff07ae92dd914582b644623f55b8d0132a1aa3c8a249eb05545`，与离线解压的目标 BC3 数据及先前 GPU 回读一致。该运行的池目标地址为 `0x7d28d12000`，池偏移 0x836000。
- 15 次 `tinfl_decompress` 入口的 x3 输出指针落在上述源缓冲范围内，偏移分别为 0x526、0x10526、0x20526、0x30526、0x40526、0x50526、0x60526、0x70526、0x80526、0x90526、0xa0526、0xb0526、0xc0526、0xd0526 和 0xe0526；这些入口均发生在该 NVN 写入日志之前。指针记录的是入口参数，不是逐次解压完成时的输出验证；也不能据此证明余下边界数据的具体写入方式。
- 本次写入走 `write_region_bl` block-linear 分支，将线性压缩纹理按布局写入 NVN 池内。此前的 GPU 回读来自另一运行；本次未重新捕获 GPU 输出。
- 源缓冲完整哈希与归档离线解压、先前 GPU 回读相同，结合上述同次指针和写入分支，建立了该纹理从归档数据到 NVN 池再到 GPU 纹理的对应关系。未验证具体画面绘制引用或每个解压块的完整运行时返回结果。

## 已接入首次 BC3 直接上传

`DM_NVN_BC3_FIRST_UPLOAD` 首次完整 1024×1024 BC3 写入路径在 MCSM 默认启用。游戏调用 WriteTexels 时仍按 NVN 规则更新池，同时保存线性快照和相应 block-linear 内容；首次 GPU 上传之前等待相关 GPU 写入、重新核对池内容，吻合时以线性快照进入现有 Metal 上传批次。池内容或描述变化则回退原有路径。快照上限 16 份，每份各 1 MiB 线性及 block-linear 数据。该路径仍需 CPU 解压和池写入，并非 Metal I/O 对压缩归档的直接 GPU 解压。

`default-host.log` 记录默认开启情况下目标纹理 serial 14 命中新路径；`default-gpu.raw` 的 1048576 字节 BC3 数据与先前归档基准完全一致，SHA-256 `0755b6b44bbd5ff07ae92dd914582b644623f55b8d0132a1aa3c8a249eb05545`。NVN 回归测试 728 项通过，包括池数据和描述变化时拒绝快照的检查。未完成性能对比和完整游戏流程验证。

## Telltale 工具与运行时调用核查

本机 Telltale-Editor 的 `DataStreamContainer::_SerialisePage` 采用压缩块读取、解压到缓存页、再拷贝页片段的模式；其 `DataStream.hpp` 说明 ZCTT 通常使用 65536 字节 raw-DEFLATE 分块及块偏移表。该工具是独立研究实现，并非游戏本体源码，不能代替对游戏函数 ABI 的验证。

`tinfl-abi-host.log` 中同时采集了 main+0x8dc474 的 tinfl 入口和 main+0x340040 的返回点。后一处是上层调用返回，不是 tinfl 直接返回：tinfl 入口的 LR 指向另一包装函数内的返回点。因此该上层 x0=1 不能解释为 tinfl 的状态码。游戏已确认使用 flags=4、64 KiB 输出，低层状态机及精确输入/输出计数仍需逐调用对照。

## 游戏内 GPU 页解压接管

仅对 main build `c030115577de4703e8bdcf85eccf440f` 的完整页包装函数 `main+0x8de1c0` 接管，并检查入口 8 条指令。目标纹理涉及的 17 块采用输入与解压结果双 SHA-256 校验：匹配的块由 GPU 解压成功后复制给游戏，未调用游戏 CPU 解压器；其他块与任何 GPU 失败均回退到原包装函数。所有其他 tinfl 流式调用保持原实现。GPU 和 guest 之间目前需要等待与复制，不是 GPU 到 GPU 的零拷贝路径。

存档副本实机记录 `gpu-default-host.log` 中 17 块走 GPU；`gpu-default.raw` 的 BC3 数据与归档基准 1048576 字节完全一致。故障注入记录 `gpu-known-fail-host.log` 确认 CPU 回退，其 `gpu-known-fail.raw` 同样完全一致。Metal I/O → GPU 解压单独测试为 141 项通过；未完成全游戏流程和性能对比。

## 底层 tinfl 入口转发实验

在已核对 build 和入口指令的测试构建中，`tinfl_decompress` 入口被宿主截获，参数和返回值转交原 guest 函数。`tinfl-full-host.log` 显示至少 256 次低层转发及目标 17 块 GPU 完整页；`tinfl-forward-host.log` 强制关闭 GPU 页快捷路径，显示目标资源也经过低层转发。两次 `tinfl-full.raw` 与 `tinfl-forward.raw` 均与原纹理的 1048576 字节完全一致。独立 stub 参考测试检查了 96 组标志和状态码的状态、长度、输出及结果转发。该转发不是独立 tinfl 实现，也不等于所有流式模式由 GPU 解压；它每次使用陷阱和栈切换，尚无性能评估。现仅在 `DM_MCSM_TINFL_TAKEOVER=1` 时启用，尚未安装到日常应用。

## 独立 tinfl 状态机接管

在已核对的 build 和入口指令下，`main+0x8dc474` 的低层调用转入宿主独立 miniz 1.15 状态机；已核验的 17 块仍由上一层 GPU 快捷路径处理。其他版本保留原实现。进程启动时先对照 guest 原函数做 96 个流式场景、14125 次调用的有界自检；成功后整次运行固定选择宿主状态机。自检失败在游戏调用之前选择 guest，运行中不会在两种协程状态之间切换。本机一次自检耗时 258 ms。

完整差分测试 `tinfl-diff11-host.log` 包含 216 个流式场景及 321225 次调用，所比较的完整状态、返回值、输入消耗、输出长度和输出一致；对持续产生输出的畸形流测试有迭代上限，不构成所有输入的穷尽证明。`tinfl-final-host.log` 为默认配置的存档副本实机，显示宿主 tinfl 和 17 个 GPU 页命中；`tinfl-final.raw` 与归档基准 1048576 字节完全一致。`tinfl-selftest-fail-host.log` 验证自检失败时 guest 回退，`tinfl-final-fail-host.log` 验证 GPU 故障回退到宿主 CPU，两个纹理回读均相同。全游戏流程和实际性能尚未验证。

## 游戏内 Metal I/O → GPU 解压 → GPU 纹理直通

在目标纹理首次上传时，直接从游戏正在使用的 RomFS Metal I/O 文件句柄读取 17 块到私有 GPU 缓冲；GPU 解压并拼接未对齐的 BC3 数据到 GPU 生成的 staging buffer。校验通过后，该相同缓冲由 Metal 4 上传批次纳入 residency 并直接 blit 到游戏的私有纹理，直到 GPU 完成才释放。CPU 读取该缓冲做 SHA-256 和内容校验，但不会将 CPU 内容复制进此 GPU staging 缓冲。游戏自身的内存与加载路径仍按原语义运行，当前此直通会额外读取并解压一遍，不能推断性能提升。

存档副本 `direct-pipeline-final-host.log` 记录自动启用 Metal I/O、17 块 GPU 解压、同一 GPU staging 直接上传到 serial 34；`direct-pipeline-final.raw` 与基准 1048576 字节完全一致。`direct-pipeline-fail-host.log` 使用故障注入使直接路径不可用，回退到原先 CPU staging；其 GPU 回读同样一致。覆盖范围为一个纹理和本机已验证的归档布局；未验证完整游戏流程及性能收益。

## 游戏与纹理共享一次 GPU 页解压

已移除纹理直通路径中额外的 17 次归档读取和第二次解压。游戏压缩页使用现有 RomFS 读取结果提交 GPU 解压，校验通过的同一个 Metal 页缓冲既供游戏获得 CPU 可见内容，也保留给纹理路径。纹理路径按已验证块序号和逐字节内容匹配 17 页，在 GPU 上拼接，并将结果作为 Metal 4 纹理上传的源；首尾页允许游戏先复制到临时缓冲。GPU 拼接完成后释放缓存中的选中页，上传 staging 则保留到 GPU 完成。未命中或 GPU 解压失败时回退原 CPU staging。

`shared-gpu-release-host.log` 的存档副本启动记录 17 页复用及实际纹理上传，`shared-gpu-release.raw` 与归档基准 1048576 字节完全一致。`shared-gpu-fail-host.log` 在注入 GPU 页解压失败后记录缺页和 CPU 回退，`shared-gpu-fail.raw` 同样一致。游戏读取机制本身仍可能进行预读或普通读取；该验证证明纹理路径不再额外读取或解压，不证明物理存储只发生一次 I/O。当前 GPU 输出仍需复制到游戏内存，尚未测量性能或验证完整游戏流程。

## 资源管理器索引与运行时关联

资源目录 `resource-catalog.sqlite` 不保存资源内容：84 个 NCTT/ZCTT 归档、184092 条资源和 88397 个压缩块，未跳过归档。目标天空纹理的归档和 17 个物理压缩块与先前验证一致。存档副本的 `resource-life-host.log` 使用 build/机器码校验和安全函数入口探针；`resource-life-opens.jsonl` 中 478 次 TTArchive2::OpenResource 符号均在目录中找到候选，其中 22 次有多个候选，不应将候选直接视为唯一归属。目标天空纹理为第 407 次打开。`resource-lifecycle.jsonl` 的 Activate 入口达到每探针 500 次上限、仅覆盖 4 个对象，Deactivate 采样为 0；这是有界采样，重复调用及未记录事件使其不能证明生命周期。该功能为索引和观测，不是资源管理器替换。

## 资源任务链追踪（继续研究）

`resource-jobs6-host.log` 在隔离存档启动中记录 468 次读取提交、435 次解压提交和 435 次解压执行入口。解压提交记录的前置句柄槽及其指向的任务地址，均可匹配读取提交候选；435 个提交也均有任务执行候选，但 126 项存在多个候选，地址复用和采样窗口不能排除误关联。调度器信号记录仅限已观察到的解压任务地址，信号入口不代表成功，且可能漏掉注册前的信号。

17 个已校验 GPU 页均可找到最近同线程工作任务、提交和后续信号候选；其中 3 页的提交候选、4 页的信号候选不唯一。候选结果保存在 `resource-jobs6.jsonl` 和 `resource-gpu-pages6.jsonl`。本次未观察到 ResourceBundle 异步读取完成回调、取消入口或销毁入口，不能据此证明它们不会执行。资源名到具体任务的生命周期、取消和完成结果仍未确定；尚未接管资源调度。

## 解压任务结果与析构入口

`resource-state-final-host.log` 将 17 个已验证 GPU 页与解压任务结果写入关联：17/17 的 x22 和 job+0x10 均为 0，且有后续调度器信号候选。15/17 在下一次已观察到的同地址任务执行之前进入删除析构，job+0x88 的 guest 输出地址与对应 GPU 页输出地址一致，job+0x80 分配器字段均为 0。按反汇编，该值保持为 0 时跳过分配器释放分支；这不是对输出缓冲整体生命周期的证明。块 44、60 在此次有界采集内未观察到析构。结构化结果见 `resource-job-results-final.jsonl`。

单独隔离的测试构建对块 44 注入一次解压失败：候选任务结果和信号入口均为 2，随后游戏出现 SIGTRAP 退出，具体触发原因尚未证实；真实存档和正常应用未使用该注入。`resource-job-failure.jsonl` 保存记录。正常构建没有编译该注入逻辑。正常最终构建的 GPU 纹理回读 `resource-state-final.raw` 与基准 1048576 字节一致。资源取消和场景切换时所有权仍未验证。

## 场景切换、缓存页复用与 GPU 独立持有

存档副本实测标题→菜单后，块 44 和 60 的候选任务依次进入析构，分别调用同一 `DataStreamContainerCache::InternalFree`，输出地址位于缓存池内，调用正常返回；后续 `InternalAllocate` 分别在约 3.8 ms 和 4.5 ms 后返回同一地址。精确地址、线程和事件记录在 `resource-owner-reuse.json`；该证据说明该次捕获中的缓存页地址确实被重新分配，而非证明其物理内存交还操作系统。

另一次 `heap-owner-host.log` 观察到目标纹理源指针在宿主快照后依次进入 `PlatformHeap::Free`、`Heap::Free` 并返回，随后宿主才提交对应纹理上传；`heap-owner.raw` 逐字节等于 1048576 字节基准。GPU 页由独立 Metal 缓冲持有，host 上传 staging 的 residency 一直保留到 GPU 完成。

GPU 生命周期回归测试覆盖：原始 CPU 页与源缓冲释放后继续使用独立 GPU 页、拼接线程取得强引用后并发清空页缓存、Metal 4 纹理上传与回读、缺页、内容变化及完成后回收；所有检查通过。该测试模拟缓存失效，并非实机取消任务。

`owner-scene-host.log` 为隔离存档标题→菜单→第五章→菜单采集，记录 37 次归档停用入口，未捕获跟踪范围匹配的 DataStreamMemory 析构或异步取消入口；多个探针达到 2000 上限，不能解释为没有发生，也不能证明全部资源生命周期或取消语义。源码无 GPU 性能收益测试，尚未全面替换游戏资源管理器。
