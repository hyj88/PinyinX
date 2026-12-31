# PinyinX

一个用纯 Swift 从零写的 macOS 拼音输入法：**全拼 + 简拼 + 前缀预测 + 词级 bigram 整句解码**，词库可重建、默认离线运行、零遥测（只有手动点「检查更新…」时才访问 GitHub）。当前发布形态是菜单栏辅助 App「PinyinX」（内部名 `PinyinXHelper`），安装包在 [Releases](../../releases)。

- 词库 50.7 万条（多源词频融合 + 人工领域词 + 字音证据加权），内置 19.4 万词对 bigram 语言模型
- 词典 mmap 加载 **~2–3 ms**，整句解码平均 **3.8 ms/键**（p95 9.4 ms），峰值内存 ~46 MB
- 1000 条自建评测集（11 类）：**top1 命中 94.0%，top5 98.3%**（原 225 条基线仍为 99.1% / 100%）
- 0.6.0 新增：输入字母即联想预测、`v` 符号模式（の ★ ℃ ✓ …）、搜狗用户词库导入、`\` 输出顿号「、」
- 0.6.1 新增：菜单栏「检查更新…」——从 GitHub Releases 检查最新版，可一键下载安装包并打开安装器（API 被限流时自动退回 releases.atom）

---

## 目录

- [为什么要做这个项目](#为什么要做这个项目)
- [它是什么、不是什么](#它是什么不是什么)
- [功能特性](#功能特性)
- [安装](#安装)
- [使用说明](#使用说明)
- [权限说明（重要）](#权限说明重要)
- [不放心的话：用 LuLu 禁止它联网](#不放心的话用-lulu-禁止它联网)
- [用户数据与换机迁移](#用户数据与换机迁移)
- [词库与语言模型是怎么做的](#词库与语言模型是怎么做的)
- [从源码构建](#从源码构建)
- [仓库结构](#仓库结构)
- [已知限制与路线图](#已知限制与路线图)
- [卸载](#卸载)
- [致谢与许可](#致谢与许可)

---

## 为什么要做这个项目

用系统自带拼音输入法时，日常会遇到几个很具体、反复出现的问题：

1. **选词不跟手**：想打的词经常排不到前面或第一位；短剧/网文、电商、A 股、办公黑话这类新词、领域词要翻好几页，甚至词库里根本没有（微短剧、霸总、填权、带货、飞书、客服、发货……）。
2. **词库是黑盒**：不能看每个词的权重、不能自己加词调权重、更不能把用习惯的个人词库带到新电脑上。
3. **长句靠猜**：整句输入时缺少上下文，`mingtianqugongyuanwan` 会出「明天去公园万」、「帮我差一下」而不是「查一下」——因为只按单字/单词频排序，没有词与词之间的搭配模型。
4. **隐私顾虑**：云输入、云联想、统计上报默认开启，输入内容会离开本机；想要一个**默认完全不联网**（只有手动检查更新才访问 GitHub）、代码能自己读一遍的输入法。
5. **想验证一件事**：在 macOS 上，纯本地、纯 Swift、用开源语料 + n-gram 统计模型，能不能做到「日常可用的中文整句输入」。

PinyinX 就是为这五点做的：

- 词库不是拍脑袋来的，而是 **wordfreq + SUBTLEX-CH（3355 万字影视字幕）+ jieba 词典三源融合**，再按词频累计「字-读音」证据修正多音字；短剧/电商/A 股/办公领域词用 `data/raw/curated_words.tsv` 人工补权重（266 条）。
- 加了一层 **词级 bigram 语言模型**（OpenSubtitles 中文字幕等口语语料统计，CSR 存储，插值平滑），配合 beam search 做整句解码，长句靠前后文选词。
- 词库、bigram、二进制打包、评测全部脚本化、可重建、可复现（见 [词库与语言模型是怎么做的](#词库与语言模型是怎么做的)）。
- 代码和发布包不含任何网络请求；用户词库存在本机，支持导出/导入做迁移。

## 它是什么、不是什么

**是**：一个能日常打字、可自己折腾词库、源码可审计的开源拼音输入法（macOS 14+，在 macOS 27.3 / arm64 上开发与实测）。

**还不是**：

- **不是 IMK 原生输入法**。它是菜单栏辅助 App（状态栏显示「中 / 英」），通过全局按键监听 + 模拟键盘输入工作。原因：macOS 26/27 只允许 **Apple Developer ID 签名** 的第三方 IMK 输入法注册进系统输入源列表；本项目没有付费开发者证书，ad-hoc 签名的 IMK 插件系统不认。原生 IMK 版本的源码已在 `Sources/PinyinX/`，有证书后可直接切换，届时不再需要全局按键权限。
- 不是商业级成熟输入法：没有云输入、没有皮肤商店、没有双拼/五笔/模糊音（暂时），长句里仍有少数同音歧义（见 [已知限制](#已知限制与路线图)）。

## 功能特性

- **全拼**：`nihao` → 你好
- **简拼**：`zg` → 中国，`xx` → 谢谢，`ys` → 宇叔（自学习词也能用声母打）
- **输入即预测**：还没打完就出候选——敲 `n` 出现 年/你/能/你好/你们…，`nih` → 你好，`ni` 前 3 个全拼候选后紧跟 你好/你们（以 `ni` 为首音节的常用词）
- **特殊符号**：按 `v` 进入符号模式，`v` 列出常用符号（の ★ ☆ ♥ ✓ ℃ → …），`v` + 别名过滤：`vno` → の、`vxing` → ★、`vdui` → ✓、`vdu` → ℃；共 267 个符号（假名、希腊字母、数学/货币/序号/箭头/扑克等）
- **搜狗用户词库导入**：菜单栏「导入搜狗词库…」支持搜狗 SGPU 备份二进制（sgpybin）与导出的文本词库（`词,拼音`、`词 拼音 词频`、纯词表自动注音、自定义短语 `nihao,1=你好`），声调、ü、连写拼音自动规范化；上万条也 O(1) 查找
- **整句解码**：词级 bigram + beam search，`qingniyongyouxiangfabiaowenzhang` → 请你用邮箱发表文章
- **自绘候选窗**：跟随光标，单行/多行网格（`↓` 展开），数字键选词、`←→` 移高亮
- **自学习用户词**：选过的词自动记住，下次同音排第一；用户词默认权重随词典尺度自动兜底
- **用户数据迁移**：菜单栏「导出用户数据 / 导入用户数据」，合并或替换，跨机器可用
- **检查更新**：菜单栏「检查更新…（当前 x.y.z）」→ 读 GitHub Releases 最新正式版（REST API 优先，被匿名限流或不可达时自动退回 `releases.atom`）→ 有新版本展示改动说明，可「下载并安装」（下载 `PinyinX-x.y.z.pkg` 到 `~/Library/Caches/PinyinX/Updates/` 并直接打开系统安装器，带进度条与取消；边收边写临时文件，断线自动按 HTTP Range 续传，已下字节不丢）或「打开发布页」；不做后台静默检查、不自动安装
- **中英切换**：`⌥Space` 或双击 Shift；英文模式下所有按键直通系统（不能用 `Ctrl+Space`：它被系统「选择上一个输入源」占用）
- **大写字母直通**：Shift+字母 / Caps Lock 直接输出 `A`，不吞键；组合中按大写键会先上屏当前候选
- **中文标点**：空闲时直接输出全角标点，不依赖系统当前输入源；`\` 输出顿号「、」；**数字后的 `.` `,` `:` `;` 保持半角**（`0.5`、`1,000`、`10:30`）
- **默认离线**：无统计、不后台检查、不发送任何输入内容或设备标识；只有手动点「检查更新…」时才请求 GitHub 的 Releases 接口/页面并下载安装包；词典与 bigram 都打进 App 包

## 安装

1. 到 [Releases](../../releases) 下载 `PinyinX-0.6.1.pkg`（约 23 MB，内含 55 MB 词典、bigram 模型、前缀预测索引与符号表；安装后 App 名为「PinyinX.app」）。已装 0.6.0 的用户也可以直接在菜单栏点「检查更新…」升级。
2. 双击安装包，按向导安装（安装到 `/Applications/PinyinX.app`）。
   - 安装包是 **ad-hoc 签名、未公证** 的，首次可能被 Gatekeeper 拦住：右键点 `.pkg` → 选「打开」；或到「系统设置 → 隐私与安全性」点「仍要打开」。
3. 安装完成后会弹出授权提示，按 [权限说明](#权限说明重要) 决定是否允许。
4. 菜单栏出现「中」图标后，在任意 App 里直接输入拼音即可。

> 卸载：见 [卸载](#卸载)。

## 使用说明

输入拼音后：

| 按键 | 作用 |
| --- | --- |
| 字母 `a-z` | 输入拼音（全拼；≥2 字的词可用声母简拼，如 `zg`）；未打完时直接显示前缀预测（`n` → 你好/你/年…） |
| `v` / `v`+别名 | 符号模式：`v` 列出 267 个常用符号，`vno` → の、`vxing` → ★、`vdui` → ✓ |
| 数字 `1-9` | 选择当前页对应候选（多行网格时对应网格槽位） |
| `空格` | 上屏高亮候选 |
| `回车` | 上屏原始拼音（字母本身） |
| `←` / `→` | 移动高亮候选 |
| `↓` | 展开多行候选网格；已展开时下移一行 |
| `↑` | 网格内上移一行；已在第一行时收起网格 |
| `-` / `=` | 上一页 / 下一页 |
| `Backspace` | 删一个拼音字母（网格展开时先收起） |
| `Esc` | 先收起网格，再按取消本次输入 |
| `Shift + 字母` / Caps Lock | 直接输出大写字母，不进入拼音缓冲 |
| `⌥Space` / 双击 `Shift` | 切换中文 / 英文模式（⌥Space 在两种模式下都能按） |
| `'` | 音节分隔符（如 `yu'shu`，输入时吞掉不显示） |
| 标点（`, . ? !` 等） | 空闲时直接输出全角；`\` → 顿号「、」；数字后的 `.` `,` `:` `;` 保持半角（`0.5` 不会变成 `0。5`）；组合中先上屏当前候选再输出标点 |

菜单栏「中 / 英」图标菜单：

- 状态行：词典条数、用户词数量
- 中文输入 / 英文输入（直接放行）
- **导出用户数据… / 导入用户数据… / 导入搜狗词库…**（换机迁移与搜狗迁移，见下文）
- **用户词库（N）**：列出学到的用户词，点子项即可删除（误选的词不用手改 tsv；词太多时菜单只列前 200 条）
- **检查更新…（当前 x.y.z）**：与 GitHub Releases 最新正式版比对；有新版本可下载安装包并打开安装器，没有则提示已是最新（失败时可直接打开发布页）
- 重启助手 / 退出

## 权限说明（重要）

第一次运行会在「系统设置 → 隐私与安全性」里申请权限；macOS 27.3 还会弹一个看起来非常吓人的对话框：

> 「Mac 将无法保护你的数据不被“PinyinX.app”访问」

下面把**为什么需要**、**它实际上能做什么**、**不授权的后果**说清楚。

### 1. 辅助功能（Accessibility）

**用途**（三处，都是完成输入所必需）：

- `CGEventTap` 全局监听按键：在任意 App 里拦截拼音字母、数字、方向键、空格等（`Sources/PinyinXHelper/EventTapController.swift`）
- 辅助功能 API 读取当前光标位置：让候选窗贴着插入点显示（`AccessibilityCaret.swift`）
- `CGEvent` 模拟键盘事件注入文本：把选中的汉字「打」进当前 App（`TextInjector.swift`）

**为什么绕不开**：第三方程序想在任意 App 里接管键盘、并替用户输入文字，macOS 只开放这条辅助功能通道。原生 IMK 输入法由系统输入法宿主进程托管，所以不需要——但原生 IMK 需要 Developer ID 证书（见上文）。

**不授权会怎样**：菜单栏图标显示橙色「中」，不拦截任何按键，候选窗不会出现；系统自带输入法不受影响。

### 2. 「系统与 App 保护覆盖」（绕过系统保护）

**为什么弹**：这个项目没有 Apple Developer ID 证书，App 只是 **ad-hoc 签名**（`codesign -dv` 显示 `Signature=adhoc`、`TeamIdentifier=not set`）；同时上面的全局事件监听 + 注入 API 被 macOS 27 归类到「系统与 App 保护覆盖」权限。未受信任签名的 App 申请这类权限，系统会弹出最重的警告并要求管理员密码。

**这个权限名义上允许什么**：读取/修改/删除任意数据、查看所有窗口、捕获所有按键、控制其他 App（Apple 支持文档 149699 的描述）。**这是系统对权限类别的声明，不是本 App 实际做的事。**

**本 App 实际访问的数据**（全部可在源码里核对）：

- 只读 App 包内的 `Contents/Resources/lexicon.bin`（词库 + bigram 模型）
- 只读写 `~/Library/Application Support/PinyinX/`：`user_lexicon.tsv`（用户词库）、`helper.log`（运行日志）
- 你通过「导出/导入用户数据」主动选择的文件
- **不**读取文档、照片、浏览器数据、剪贴板、屏幕内容；**不**在后台联网（只有你点「检查更新…」时才请求 GitHub Releases，不携带任何输入内容或设备标识）；**不**开机自启；**不**静默下载或自动安装更新

**不授权可以吗**：可以。点「取消」即可，系统不受影响，只是本 App 不工作；不放心就直接卸载。也可以先在「系统设置 → 隐私与安全性 → 系统与 App 保护覆盖」里随时撤销。

**为什么别的输入法没有这个弹窗**：它们用付费的 Developer ID 证书签名并通过 Apple 公证，或者走系统 IMK。本项目的 IMK 原生实现已在仓库里，只差一张证书。

**自己验证**：

```bash
# 1) 签名与权限声明：ad-hoc 签名，且没有申请任何 entitlements
codesign -dv --entitlements - "/Applications/PinyinX.app"

# 2) 源码里没有任何网络 API
grep -rnE "URLSession|CFNetwork|Network\.|socket\(|NWConnection|http" Sources/ || echo "no network code"

# 3) 运行期没有网络连接（应无输出）
sudo lsof -i -p "$(pgrep PinyinXHelper)"
```

### 3. 不需要的权限

完全磁盘访问、屏幕录制、麦克风、摄像头、通讯录、日历、定位、剪贴板——**统统不需要，也不会申请**。

## 不放心的话：用 LuLu 禁止它联网

本 App 默认不联网，唯一的联网动作是你手动点「检查更新…」时访问 GitHub（`api.github.com` / `github.com`）。如果你仍然想加一道系统层面的保险，推荐用 **[LuLu](https://objective-see.org/products/lulu.html)**（Objective-See 出品的免费开源 macOS 防火墙）：

1. 安装并启动 LuLu，首次运行按提示允许其安装系统扩展/网络过滤器。
2. 第一次看到「PinyinX」发起网络连接时（只有你点「检查更新…」才会出现），在 LuLu 弹窗里点 **Block（阻止）**，或在 LuLu 规则列表里把「PinyinX / PinyinXHelper」设为永久阻止。
3. 被阻止后输入法的所有本地功能完全不受影响，只有「检查更新…」会提示无法连接 GitHub（仍可打开发布页手动下载）。

也可以用 Little Snitch、Radio Silence、AirBuddy 等任意防火墙，效果相同。这一步纯粹是给「看不见代码也不想只看承诺」的用户多一层可验证的保护。

## 用户数据与换机迁移

用户数据只有一处：`~/Library/Application Support/PinyinX/`

| 文件 | 内容 |
| --- | --- |
| `user_lexicon.tsv` | 自学习/添加的用户词，`词<TAB>拼音<TAB>权重` |
| `helper.log` | 运行日志（排障用，可删） |

**菜单栏 → 导出用户数据…**：保存为 `PinyinX-用户词库-YYYYMMDD.tsv`，带 `#` 注释头的纯文本：

```
# PinyinX 用户词库导出 v1
# 导出时间：2026-12-29 18:14:00
# 词条数：12
# 每行格式：词<TAB>拼音<TAB>权重；以 # 开头为注释，导入时忽略
宇叔	yu'shu	1099065
百度网盘	bai'du'wang'pan	1099065
```

**菜单栏 → 导入用户数据…**：

- 当前没有用户词时直接导入；已有用户词时可选择 **合并导入**（保留现有词，同名以文件为准）或 **替换现有**（先清空再导入）。
- 导入前会完整解析校验，文件为空/全是无效行/编码不对会报错且**不动**现有词库。
- 容错：UTF-8（带不带 BOM）/ UTF-16 / GB18030；忽略 `#` 注释；每行可以用 Tab，也接受手写的 `词 拼音 [权重]`（空格/逗号分隔）；权重可省略，导入时自动抬到当前词典尺度的默认用户词权重。
- 导入后立即生效，无需重启；用户词同时进入全拼和简拼索引。

**换机步骤**：旧 Mac 导出 `.tsv` → 拷到新 Mac → 新 Mac 安装同版本 App → 菜单栏「导入用户数据…」→ 选合并。

**从搜狗输入法迁移**：菜单栏 →「导入搜狗词库…」，支持：

| 来源 | 格式 | 说明 |
| --- | --- | --- |
| 搜狗用户词库备份 | SGPU 二进制（sgpybin，文件头 `SGPU`） | 搜狗「词库管理 → 备份用户词库」导出；自带音节索引，直接解析词与拼音 |
| 搜狗导出文本词库 | `词,拼音` / `词 拼音 词频` / 纯词表 | 分隔符支持 Tab、逗号、中文逗号、分号、空格；UTF-8 / UTF-16 / GB18030 |
| 搜狗自定义短语 | `nihao,1=你好` 或 `nihao=1,你好` | 逐条转为用户词 |
| 纯词表（只有词没有拼音） | 每行一个词 | 按词典单字默认读音自动注音（如「测词丙」→ `ce'ci'bing`） |

- 拼音自动规范化：去声调符号/声调数字、`ü`/`u:` → `v`、`lue/nue` → `lve/nve`；连写拼音按词长切回音节（`nihaoma` → `ni'hao'ma`）。
- 合并或替换、导入前校验不破坏现有词库、导入后立即可用并与全拼/简拼索引同步，行为与「导入用户数据…」一致。
- 搜狗细胞词库（`.scel`）是私有二进制格式，暂不支持；请在搜狗里把词库导出成文本再导入。

## 词库与语言模型是怎么做的

### 词库（`Tools/build_lexicon.py` → `data/lexicon.tsv` → `Tools/pack_lexicon.py` → `data/lexicon.bin`）

- **多源词频融合**：`wordfreq`（zh，现代网络/新闻/字幕综合词频）、`SUBTLEX-CH`（Cai & Brysbaert 2010，33,546,516 词的影视字幕语料）、`jieba` 词典（旧新闻语料），按 per-billion 速率对齐尺度后加权（0.50 / 0.25 / 0.25）。wordfreq 大词表里的分词碎片（如「快地」「没时」）做了降权剔除。
- **读音**：单字来自 `pinyin-data`，词组来自 `phrase-pinyin-data` / CC-CEDICT / SUBTLEX；多音字按「该字在所有词里的实际读音」统计证据分配权重，剔除 2091 个无证据冷僻又音，次常用又音按占比平方/立方压低；单字排序用真实字频（wordfreq 字频 + 词内字频混合，人名用字离线加权）。
- **领域词**：`data/raw/curated_words.tsv` 共 266 条，覆盖短剧/网文、电商、A 股、办公互联网（微短剧、霸总、填权、带货、飞书、甲方……），带显式拼音与权重。
- **规模**：506,706 条、336,568 个拼音桶、410 个音节；另有 57,614 个前缀预测桶（1–5 字母前缀，每桶 top 24，词频×口语加权）、267 个符号（`data/raw/curated_symbols.tsv`）、20,923 个单字默认读音。

### bigram 语言模型

- **语料**：OPUS OpenSubtitles v2018 中文字幕（主）、Tatoeba 中文例句、TED 中文演讲。
- **统计**：`Tools/corpus_bigram.swift` 用词典对语料做最大匹配分词，统计词对计数与行总计；`data/raw/curated_bigrams.tsv` 人工补少量领域搭配。剪枝后词表 133,043 词、词对 1,937,425（只保留出现 ≥3 次的搭配）。
- **解码**：beam search 每个候选携带 `lastBigramId`，打分用计数平滑插值
  `λ_eff = λ·c/(c+κ)`，`P(w|prev) = λ_eff·(c/t) + (1-λ_eff)·P_uni`（λ=0.9、κ=2，搭配越少见越信一元概率；没见过的搭配不额外惩罚；句首/词表外前词直接退回一元）。
- **二进制格式**（`data/lexicon.bin` v3，54.7 MB）：单文件 mmap；条目表 + 字符串 blob + 全拼桶哈希 + 独立简拼哈希 + CSR bigram（行偏移 / 词 id / 计数 / 行总计）+ 前缀预测桶哈希 + 符号表 + 单字默认拼音表。header 自 208 字节向后兼容扩展到 304 字节，加载 2–3 ms；运行期不解析文本。

### 评测

`Tools/eval_cases.tsv` 1000 条、11 个分类；`Tools/build_eval_cases.py` 可复现生成（幂等，原有 225 条原样保留）；`Tools/eval_lexicon.py` 跑分：

| 评测集 | 通过 | top1 命中 | top5 命中 |
| --- | --- | --- | --- |
| 0.2.x（旧词库，一元模型，225 条） | 176/225 | 78.1% | 92.0% |
| 0.3.0–0.6.1（新词库 + bigram，225 条基线） | 225/225 | 99.1% | 100% |
| **0.6.1 引擎 × 1000 条评测集** | **961/1000** | **94.0%（939/999）** | **98.3%（982/999）** |

分类明细（1000 条）：

| 分类 | 条数 | 通过 | top1 | top5 |
| --- | --- | --- | --- | --- |
| 基础·单字 | 30 | 30/30 | 29/29 | 29/29 |
| 基础·常用词 | 80 | 80/80 | 78/80 (97.5%) | 80/80 |
| 领域·短剧网文 | 33 | 33/33 | 33/33 | 33/33 |
| 领域·电商办公 | 62 | 62/62 | 62/62 | 62/62 |
| 常用词汇·二字 | 300 | 300/300 | 299/300 (99.7%) | 300/300 |
| 常用词汇·三字 | 100 | 100/100 | 100/100 | 100/100 |
| 常用词汇·四字 | 100 | 100/100 | 100/100 | 100/100 |
| 多音字词 | 50 | 50/50 | 44/50 (88.0%) | 50/50 |
| 领域词汇 | 80 | 80/80 | 69/80 (86.2%) | 80/80 |
| 地名品牌 | 45 | 44/45 | 43/45 (95.6%) | 44/45 (97.8%) |
| 长句·整句 | 120 | 82/120 (68.3%) | 82/120 (68.3%) | 104/120 (86.7%) |

口径说明：

- 常用词选词来自 wordfreq；整句来自 Tatoeba `cmn_sentences`（CC BY 2.0 FR）筛选的 6–14 字简体中性日常句；多音字、领域词汇、地名品牌为人工词表。
- 拼音真值由 pypinyin（无调、ü→v）生成，并校验为 `lexicon.tsv` 中该词的合法读音（独立于词典排序）。
- 目标词是该拼音桶词频第一时用 `top1`；存在更高频同音词时用 `top5`（允许在同音候选里选择）；`any` 仅保留原 `yu` 用例。
- 失败分析（39 条，均为 top1 未完全命中）：
  - 38 条是整句 top1，主要输在同音代词/虚词（他/她/它、的/得、在/再、做/作、是/时、吧/把、那/哪、嘛/吗、就/久）；其中 22 条在 top5 内命中。
  - 整句 top5 也未命中的 16 条，根因是：代词组合与单字同音（「是/时」「唱/长/场」「背/被」「既/即」「即/机/急」等）；OOV/低频多字词靠单字拼出（`洋子`、`打理`、`玻璃花瓶` 等）；以及 bigram 语料未过滤繁体字，出现 `勤奮` 压过 `勤奋`、`嗎` 压过 `吗` 的现象。
  - 1 条地名：`xian` 中「西安」排第 16（在「先/县/现」等单字之后），top5 未命中。
- 复现：`Tools/.venv/bin/python Tools/build_eval_cases.py && Tools/.venv/bin/python Tools/eval_lexicon.py`。脚本支持 `--cat 分类关键词`、`--failures N`、`--verbose`；全部通过时退出码 0，有失败时退出码 1。

## 从源码构建

环境：macOS 14+、Xcode Command Line Tools（Swift 6 工具链即可，本机为 Swift 6.4.4 / macOS 27.3 arm64）。SwiftPM 在受限环境需加 `--disable-sandbox`。

```bash
# 1) 编译 + 打包 .pkg（需要 data/lexicon.bin，见下）
swift build -c release --disable-sandbox
./scripts/build_installer.sh          # 产物 dist/PinyinX-<版本>.pkg

# 2) 没有 lexicon.bin 时：从 Releases 下载 lexicon.bin 放到 data/，或从零重建
#    （从零重建需要自行准备 data/raw/ 下的原始语料，见 Tools/build_lexicon.py 顶部注释）
python3 -m venv Tools/.venv && Tools/.venv/bin/pip install wordfreq jieba pypinyin opencc-python-reimplemented
Tools/.venv/bin/python Tools/build_lexicon.py         # -> data/lexicon.tsv
swiftc -O Tools/corpus_bigram.swift -o .build/corpus_bigram
.build/corpus_bigram --lexicon data/lexicon.tsv --penalty 2.0 \
    --corpus data/raw/new/corpus/opensubtitles_zh_cn.txt \
    --out data/bigram_counts.bin --min-count 2
Tools/.venv/bin/python Tools/pack_lexicon.py          # -> data/lexicon.bin
Tools/.venv/bin/python Tools/build_eval_cases.py       # 生成/补全 1000 条评测集（需 pypinyin、opencc）
Tools/.venv/bin/python Tools/eval_lexicon.py          # 跑评测集（--cat 地名品牌 / --verbose 等）
```

其它入口：

- `./scripts/build_helper.sh`：只构建辅助 App bundle（`PinyinXHelper.app`）
- `./scripts/build_demo.sh`：构建独立演示 App（输入框 + 候选窗，不起事件监听）
- `./scripts/install.sh`：构建 IMK 原生版本并装入 `~/Library/Input Methods`（需 Developer ID 证书才能被系统登记）
- `.build/release/PinyinXCheck <拼音...>` 或 `--all` / `--bench`：命令行查候选、跑基准
- `.build/release/PinyinXHelper --self-test`：自检（词库加载、大小写、用户数据导入导出等）

## 仓库结构

```
Sources/
  PinyinEngine/    词典（mmap 二进制 / TSV）、bigram 模型、整句解码器、输入会话、搜狗词库解析（SogouDictionary.swift）
  PinyinUI/        按键→会话的 InputComposer、自绘候选窗（单行/多行网格）
  PinyinXHelper/   菜单栏辅助 App：事件拦截、光标定位、文本注入、菜单、用户数据迁移、检查更新
  PinyinX/         IMK 原生输入法（需 Developer ID 证书）
  PinyinXDemo/     独立演示 App
  PinyinXCheck/    命令行校验 / 基准 / 评测驱动 / 搜狗词库解析（--sogou <文件>）
Resources/         Info.plist、图标、安装向导页面（welcome/conclusion.html）
Tools/
  build_lexicon.py   词库构建（三源融合 + 字音证据 + 领域词）
  corpus_bigram.swift 语料分词与 bigram 统计
  pack_lexicon.py    打包 lexicon.bin（v3：+前缀预测/符号表/单字拼音）
  eval_cases.tsv     1000 条评测集（11 类，4 列：拼音/期望/判定/分类）
  build_eval_cases.py 评测集生成脚本（wordfreq 选词 + Tatoeba 整句 + pypinyin 注音，可复现）
  eval_lexicon.py    评测脚本（分类汇总 / 失败明细 / 批量调用 PinyinXCheck）
data/raw/
  curated_words.tsv    人工领域词（266 条）
  curated_bigrams.tsv  人工搭配
  curated_symbols.tsv  符号表（v 模式，267 个）
scripts/           构建 / 打包 / 安装脚本
```

## 已知限制与路线图

- 形态：目前只有辅助 App 形态，需要辅助功能 + 系统与 App 保护覆盖权限；拿到 Developer ID 证书后计划切换到 `Sources/PinyinX` 的原生 IMK 输入法（届时只需在「输入法」里添加，无全局权限弹窗）。
- 语言模型：bigram 语料以影视字幕为主，长句仍偶有同音/搭配歧义；计划扩语料到新闻/百科类文本、把 bigram 计数做得更精细。
- 自学习：目前只记住整词，尚未根据用户选择在线更新 bigram。
- 未做（有意不做）：云输入、联想广告、统计上报、模糊音。
- 兼容性：主要在 macOS 27.3 / arm64 上验证；macOS 14/15 与 Intel 未充分实测。

## 卸载

1. 点菜单栏「中」→「退出 PinyinX 助手」，或 `osascript -e 'quit app "PinyinX"'`。
2. 删除 App：`rm -rf "/Applications/PinyinX.app"`（或在「应用程序」里移到废纸篓）。
3. 如需连用户词库/日志一起删：`rm -rf ~/Library/Application\ Support/PinyinX`（**先导出备份**）。
4. 系统设置 → 隐私与安全性 → 辅助功能 / 系统与 App 保护覆盖 里移除「PinyinX」条目。

## 致谢与许可

本项目代码以 **MIT License** 发布（见 [LICENSE](LICENSE)）。

词库与模型构建用到的外部数据各有自己的许可条款，请发布/商用前自行核对：

- [wordfreq](https://github.com/rspeer/wordfreq)（Apache-2.0；内置数据来自多语料，含各自的 CC 许可）
- SUBTLEX-CH（Cai & Brysbaert, 2010，研究用途）
- [jieba](https://github.com/fxsjy/jieba) 词典（MIT）
- [CC-CEDICT](https://cc-cedict.org/)（CC BY-SA 4.0）
- [pinyin-data](https://github.com/mozillazg/pinyin-data) / [phrase-pinyin-data](https://github.com/mozillazg/phrase-pinyin-data)（MIT）
- OPUS [OpenSubtitles](https://opus.nlpl.eu/OpenSubtitles/) v2018 中文单语、[Tatoeba](https://tatoeba.org/) 中文例句、TED 中文演讲

本仓库**不包含**上述原始语料文件；`data/lexicon.bin` 是融合后的衍生数据，随 Release 附件提供。
