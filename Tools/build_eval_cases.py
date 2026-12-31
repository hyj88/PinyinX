#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""生成 PinyinX 的 1000 条评测集 Tools/eval_cases.tsv。

设计目标：
  - 保留原有 225 条基础用例（单字、常用词、短剧/网文、电商/办公、长句）；
  - 扩充到 1000 条，覆盖：常用二字/三字/四字词、多音字词、领域词汇、地名品牌、整句长句；
  - 目标词的拼音真值来自 pypinyin（独立实现，不读 lexicon 的排序结果），
    并且要求该拼音在 lexicon.tsv 中确实是该词的合法读音；
  - 判定方式：若目标词是该拼音桶里词频第一的词，用 top1；存在更高频同音词时用 top5
    （输入法允许从候选里选第二个同音词，避免因同音歧义重复扣分）；整句用 top1；
  - 结果可复现：固定随机种子；重复运行脚本不会重复追加（已达标分类直接跳过）。

数据来源：
  - 常用词选词：wordfreq（现代中文字频）
  - 整句：data/raw/new/corpus/cmn_sentences.tsv.bz2（Tatoeba 中文句子，CC BY 2.0 FR）筛选
  - 多音字/领域/地名品牌：人工整理的词表
  - 拼音真值：pypinyin（Style.NORMAL，ü 写作 v），并用 lexicon.tsv 校验读音合法性

用法：
  Tools/.venv/bin/python Tools/build_eval_cases.py
  Tools/.venv/bin/python Tools/eval_lexicon.py
"""
import bz2
import random
import re
import sys
from collections import defaultdict
from pathlib import Path

import opencc
from pypinyin import Style, lazy_pinyin
from wordfreq import top_n_list

ROOT = Path(__file__).resolve().parent.parent
CASES_PATH = ROOT / "Tools" / "eval_cases.tsv"
LEXICON_TSV = ROOT / "data" / "lexicon.tsv"
CMN_SENTENCES = ROOT / "data" / "raw" / "new" / "corpus" / "cmn_sentences.tsv.bz2"
SUBTLEX_CHR = ROOT / "data" / "raw" / "new" / "SUBTLEX-CH-CHR"

SEED = 20270101
CJK_RE = re.compile(r"^[\u4e00-\u9fff]+$")
RAW_RE = re.compile(r"^[a-z]{2,60}$")
ASCII_RE = re.compile(r"[A-Za-z0-9]")

# 分类及目标条数（含原有基础用例）
CATEGORY_ORDER = [
    "基础·单字",
    "基础·常用词",
    "领域·短剧网文",
    "领域·电商办公",
    "常用词汇·二字",
    "常用词汇·三字",
    "常用词汇·四字",
    "多音字词",
    "领域词汇",
    "地名品牌",
    "长句·整句",
]
QUOTAS = {
    "基础·单字": 30,
    "基础·常用词": 80,
    "领域·短剧网文": 33,
    "领域·电商办公": 62,
    "常用词汇·二字": 300,
    "常用词汇·三字": 100,
    "常用词汇·四字": 100,
    "多音字词": 50,
    "领域词汇": 80,
    "地名品牌": 45,
    "长句·整句": 120,
}
TOTAL_QUOTA = sum(QUOTAS.values())  # 1000

# 公共词排除：政治、色情、暴力、犯罪、宗教、死亡等不适合放进公开评测集的词
BLOCK_RE = re.compile(
    r"共产党|国民党|政府|国务院|中央|人大|政协|主席|总统|总理|首相|台湾|香港|澳门|西藏|新疆|"
    r"习近平|毛泽东|邓小平|江泽民|胡锦涛|温家宝|李克强|文革|革命|民主|人权|民族|宗教|伊斯兰|"
    r"基督|天主|共产|主义|一国两制|台独|藏独|疆独|六四|法轮|"
    r"色情|裸|性爱|做爱|妓|嫖|赌|毒品|吸毒|自杀|强奸|爆炸|恐怖|袭击|杀|尸体|死亡|枪|毒|"
    r"腐败|贪污|犯罪|监狱|死刑|战争|军队|导弹|核|皇帝|皇后|妃|太监|性交|阴茎|阴道|"
    r"操|屌|傻逼|牛逼|白痴|他妈|妈的|混蛋|王八|滚蛋|贱|婊|尿|屎|屁|"
    r"出轨|情人|接吻|吻|怀孕|结婚|离婚|恋爱|男朋友|女朋友|老婆|老公|妻子|丈夫|抽烟|喝酒|"
    r"啤酒|红酒|婚礼|约会|分手|拥抱|亲爱|约炮|一夜情|"
    r"上帝|耶稣|佛|菩萨|鬼|庙|教堂|和尚|道士"
)

# 多音字词：每个词都含至少一个多音字，拼音由 pypinyin 按词境给出
POLYPHONE_WORDS = """
银行 行业 行长 行列 外行 内行 长城 长度 成长 校长 家长 部长 市长 生长 长辈 长相 长处 特长 长短
音乐 快乐 乐队 乐器 音乐会 乐观 乐趣 可乐 娱乐 声乐 乐曲
睡觉 感觉 觉悟 午觉 自觉 视觉 听觉 味觉 触觉
归还 还钱 还有 还好 偿还 还款 还书
朝代 朝着 朝气 朝阳 唐朝 清朝 王朝 汉代 唐代
传说 传记 自传 传奇 宣传 水浒传
调整 调查 空调 调节 声调 调动 调研 调剂 调解 协调 空调机
角色 角度 主角 牛角 角落 三角形 配角 独角戏 口角
便宜 方便 便利 便当 顺便 便签 便利店
重要 重复 重新 重量 严重 重叠 重逢 重心 稳重 慎重
背包 背诵 后背 背心 背景 背单词 违背 背包客
处理 到处 处方 相处 办事处 教务处 处置 处罚
种子 种类 种植 耕种 各种 物种 播种 火种
着急 穿着 看着 着手 着陆 沉着 着迷 衣着 听着
数量 数学 数钱 数不清 数据 数字 次数 多数 少数 分数 指数
会计 会议 机会 学会 会员 商会 聚会 误会 体会 工会
爱好 好奇 好像 好吃 友好 好学 好客 好玩 只好 正好
首都 都市 都是 成都 古都 都城 京都
血液 血压 血型 血糖 流血 输血 贫血 心血 血管
薄弱 单薄 薄饼 薄膜 刻薄 薄荷
模样 模仿 模型 模糊 模具 模拟 模范 规模
答应 反应 应用 应届 响应 供应 应聘 应对 应急 适应
兴奋 高兴 兴趣 复兴 兴建 兴起 时兴 兴隆
参加 人参 海参 参考 参观 参与 参考书
出差 差别 差距 差劲 差不多 差异 温差 时差 反差
困难 难题 难民 灾难 遇难 难点 难受 难关
卡片 卡车 关卡 卡住 卡壳 贺卡 卡通 信用卡
收藏 躲藏 隐藏 宝藏 藏品 藏书
"""

# 领域词汇：10 个领域 × 8 条
DOMAIN_WORDS = {
    "医疗健康": "门诊 急诊 挂号 体检 血压 血糖 处方 输液 疫苗 手术 病房 医保 中医 针灸 康复 感冒 发烧 咳嗽 过敏 药房 药店 牙科 眼科 骨科 儿科 妇科 住院 出院 复诊 化验 心电图 核磁共振 体检报告 心理咨询",
    "法律政务": "起诉 律师 法院 判决 仲裁 赔偿 违约 公证 商标 专利 著作权 身份证 户口 护照 签证 营业执照 税务 社保 公积金 上诉 立案 庭审 调解 协议 法制 条例 审批 备案 登记 证明",
    "教育校园": "老师 学生 教室 作业 考试 成绩 毕业 录取 宿舍 食堂 课程 论文 答辩 奖学金 辅导员 幼儿园 小学 中学 大学 研究生 图书馆 操场 黑板 课表 学分 军训 社团 班长 同桌 家长会 选修课 期末考试",
    "体育运动": "足球 篮球 排球 乒乓球 羽毛球 游泳 跑步 健身 瑜伽 滑雪 马拉松 冠军 亚军 季军 决赛 半决赛 裁判 教练 运动员 比分 进球 三分球 罚球 加时赛 奥运会 世界杯 体育馆 健身房 球拍 跳绳 热身 拉伸",
    "娱乐影视": "电视剧 综艺 演唱会 话剧 演员 歌手 明星 票房 收视率 剧透 彩蛋 预告片 首映 红毯 偶像 出道 选秀 经纪公司 片场 剧组 综艺节目 音乐节 电影院 追星 粉丝团 杀青 试镜 定档 上映 番外篇 主题曲",
    "饮食烹饪": "火锅 烧烤 麻辣烫 饺子 包子 豆浆 油条 米饭 面条 炒饭 奶茶 拿铁 蛋糕 面包 冰淇淋 西瓜 草莓 榴莲 香菜 点餐 菜单 小费 打包 堂食 口味 微辣 清汤 蘸料 甜品 凉菜 热菜 米饭套餐",
    "科技数码": "芯片 算法 模型 服务器 云计算 人工智能 区块链 元宇宙 摄像头 蓝牙 充电器 路由器 显卡 内存 硬盘 键盘 鼠标 显示屏 操作系统 软件 硬件 程序 代码 程序员 数据库 网络 信号 电池 屏幕 耳机 传感器 二维码 浏览器",
    "汽车出行": "导航 堵车 红灯 绿灯 斑马线 地铁 公交 高铁 动车 航班 机票 驾照 加油 充电桩 停车位 违章 年检 租车 共享单车 方向盘 刹车 油门 后视镜 后备箱 安全带 收费站 服务区 路线 里程 油耗 安全带 超车 倒车",
    "居家生活": "房租 物业 水电费 装修 家具 沙发 冰箱 空调 洗衣机 微波炉 拖鞋 窗帘 垃圾分类 打扫 洗衣 做饭 搬家 邻居 阳台 卧室 客厅 厨房 卫生间 灯泡 插座 水管 钥匙 门锁 垃圾桶 收纳 拖把 抹布 晾衣架",
    "金融财经": "存款 贷款 利率 汇率 理财 债券 期货 保险 通胀 降息 加息 证券 信用卡 花呗 分期 首付 房贷 车贷 账户 转账 提现 手续费 年化收益 风险 投资 收益 亏损 净值 市盈率 市值 定投 净值 赎回 申购",
}

# 地名与品牌（按顺序取合法且不重复拼音的 45 条）
PLACE_WORDS = """
广州 深圳 杭州 成都 武汉 西安 南京 天津 苏州 长沙 郑州 青岛 大连 厦门 福州 昆明 贵阳 南宁
哈尔滨 长春 沈阳 石家庄 太原 济南 合肥 南昌 兰州 银川 西宁 乌鲁木齐 呼和浩特 拉萨 海口 三亚
珠海 佛山 东莞 无锡 宁波 温州 常州 徐州 烟台 洛阳 桂林 丽江 大理 敦煌 秦皇岛
"""

BRAND_WORDS = """
华为 小米 腾讯 阿里 百度 美团 字节跳动 比亚迪 特斯拉 星巴克 麦当劳 肯德基 可口可乐 耐克
阿迪达斯 优衣库 海底捞 瑞幸咖啡 蜜雪冰城 农夫山泉 伊利 蒙牛 招商银行 工商银行 建设银行
中国银行 农业银行 交通银行 顺丰 携程 滴滴 高德地图 哔哩哔哩
"""

# 整句筛选词：保留日常生活、天气、学习、工作、出行等中性句子
SENTENCE_BLOCK_RE = re.compile(
    BLOCK_RE.pattern
    + r"|死|血|尸|枪|毒|妓|赌|裸|操|屌|滚|贱|婊|尿|屎|屁|病|癌|医院|警察|律师|犯罪|监狱|"
    r"醉|烟|鬼|神|佛|庙|教堂|首相|总统|总理|主席|政府|政治|宗教|"
    r"男朋友|女朋友|老婆|老公|妻子|丈夫|恋爱|约会|分手|婚礼|接吻|吻|怀孕|亲爱|"
    r"傻|蠢|笨蛋|白痴|混蛋|王八|讨厌鬼|"
    r"命案|吐|调情|说爱|爱情|爱河|上天|保佑|改革|入侵|保卫"
)


def pinyin_of(word: str) -> str:
    """pypinyin 按词境转无调拼音（ü→v），拼接成纯字母串。"""
    return "".join(lazy_pinyin(word, style=Style.NORMAL))


def load_lexicon():
    """读取 lexicon.tsv：词→合法拼音集合、拼音桶→按频降序的 (freq, word)。"""
    word_pinyins = defaultdict(set)
    buckets = defaultdict(list)
    with open(LEXICON_TSV, encoding="utf-8") as f:
        for line in f:
            parts = line.rstrip("\n").split("\t")
            if len(parts) < 3:
                continue
            w, py, fr = parts[0], parts[1].replace("'", ""), float(parts[2])
            word_pinyins[w].add(py)
            buckets[py].append((fr, w))
    for py in buckets:
        buckets[py].sort(key=lambda x: (-x[0], x[1]))
    return word_pinyins, buckets


def parse_existing(word_pinyins, buckets):
    """读取现有评测集（保留原有 225 条，并给旧 3 列格式补分类）。"""
    if not CASES_PATH.exists():
        return []
    cases = []
    section = ""
    for raw_line in CASES_PATH.read_text(encoding="utf-8-sig").splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if line.startswith("#"):
            if line.startswith("# ---"):
                section = line.strip("# -").strip()
            continue
        parts = line.split("\t")
        if len(parts) < 3:
            continue
        raw, expected, mode = parts[0], parts[1].split("|"), parts[2]
        if len(parts) >= 4 and parts[3]:
            cat = parts[3]
        elif "单音节" in section:
            cat = "基础·单字"
        elif "高频词" in section:
            cat = "基础·常用词"
        elif "短剧" in section:
            cat = "领域·短剧网文"
        elif "电商" in section:
            cat = "领域·电商办公"
        elif "长句" in section:
            cat = "长句·整句"
        else:
            cat = section or "未分类"
        cases.append({"raw": raw, "expected": expected, "mode": mode, "cat": cat})
    return cases


def format_case(c):
    return f"{c['raw']}\t{'|'.join(c['expected'])}\t{c['mode']}\t{c['cat']}"


def main():
    print("加载 lexicon.tsv …")
    word_pinyins, buckets = load_lexicon()
    cases = parse_existing(word_pinyins, buckets)
    print(f"现有用例 {len(cases)} 条")

    used_raw = {c["raw"] for c in cases}
    used_words = {w for c in cases for w in c["expected"]}
    by_cat = defaultdict(list)
    for c in cases:
        by_cat[c["cat"]].append(c)

    def add_case(raw, expected, mode, cat):
        if raw in used_raw:
            return False
        if expected in used_words:
            return False
        c = {"raw": raw, "expected": [expected], "mode": mode, "cat": cat}
        cases.append(c)
        by_cat[cat].append(c)
        used_raw.add(raw)
        used_words.add(expected)
        return True

    def validate_word(word):
        """返回 (raw, mode)；pypinyin 拼音必须在该词的合法读音表里。"""
        if not CJK_RE.match(word):
            return None
        raw = pinyin_of(word)
        if not RAW_RE.match(raw):
            return None
        if raw not in word_pinyins.get(word, set()):
            return None
        entries = buckets.get(raw, [])
        if not entries:
            return None
        top_word = entries[0][1]
        mode = "top1" if top_word == word else "top5"
        return raw, mode

    def need(cat):
        return max(0, QUOTAS[cat] - len(by_cat[cat]))

    # ---------- 1. 常用词汇：二字 / 三字 / 四字（wordfreq） ----------
    print("加载 wordfreq 词表 …")
    wf_words = [w for w in top_n_list("zh", 30000) if CJK_RE.match(w)]

    def build_wordfreq_pool(length):
        pool = []
        seen_raw = set()
        for w in wf_words:
            if len(w) != length:
                continue
            if BLOCK_RE.search(w):
                continue
            if w in used_words:
                continue
            info = validate_word(w)
            if not info:
                continue
            raw, mode = info
            if raw in used_raw or raw in seen_raw:
                continue
            seen_raw.add(raw)
            pool.append((w, raw, mode))
            if len(pool) >= 6000:
                break
        return pool

    def pick_mix(pool, n, top_n, span):
        """前 top_n 个取高频，其余在随后 span 个词里均匀取样。"""
        if n <= 0 or not pool:
            return []
        chosen = pool[: min(top_n, n)]
        rest_n = n - len(chosen)
        if rest_n > 0:
            rest = pool[len(chosen): len(chosen) + span]
            if rest:
                if len(rest) <= rest_n:
                    chosen += rest
                else:
                    step = len(rest) / rest_n
                    chosen += [rest[int(i * step)] for i in range(rest_n)]
        return chosen

    for cat, length, top_n, span in [
        ("常用词汇·二字", 2, 120, 3000),
        ("常用词汇·三字", 3, 40, 1500),
        ("常用词汇·四字", 4, 35, 850),
    ]:
        n = need(cat)
        if n <= 0:
            continue
        pool = build_wordfreq_pool(length)
        picked = pick_mix(pool, n, top_n, span)
        for w, raw, mode in picked:
            add_case(raw, w, mode, cat)
        print(f"  {cat}: 候选池 {len(pool)}，需要 {n}，写入 {len(by_cat[cat])}")

    # ---------- 2. 多音字词 ----------
    cat = "多音字词"
    n = need(cat)
    if n > 0:
        for w in POLYPHONE_WORDS.split():
            if len(by_cat[cat]) >= QUOTAS[cat]:
                break
            if w in used_words:
                continue
            info = validate_word(w)
            if not info:
                continue
            raw, mode = info
            add_case(raw, w, mode, cat)
        print(f"  {cat}: 需要 {n}，写入 {len(by_cat[cat])}")

    # ---------- 3. 领域词汇（每领域 8 条） ----------
    cat = "领域词汇"
    per_domain = 8
    for domain, raw_words in DOMAIN_WORDS.items():
        added = 0
        for w in raw_words.split():
            if added >= per_domain or len(by_cat[cat]) >= QUOTAS[cat]:
                break
            if w in used_words:
                continue
            info = validate_word(w)
            if not info:
                continue
            raw, mode = info
            if add_case(raw, w, mode, cat):
                added += 1
        if added < per_domain:
            print(f"    [提示] 领域 {domain} 只补到 {added}/{per_domain} 条")
    print(f"  {cat}: 需要 {need(cat)}，写入 {len(by_cat[cat])}")

    # ---------- 4. 地名品牌（30 个地名 + 15 个品牌） ----------
    cat = "地名品牌"
    if need(cat) > 0:
        for source, want in ((PLACE_WORDS, 30), (BRAND_WORDS, 15)):
            added = 0
            for w in source.split():
                if added >= want:
                    break
                if w in used_words:
                    continue
                info = validate_word(w)
                if not info:
                    continue
                raw, mode = info
                if add_case(raw, w, mode, cat):
                    added += 1
            print(f"    {cat} 来源{'地名' if source is PLACE_WORDS else '品牌'}: 写入 {added}/{want}")
        print(f"  {cat}: 写入 {len(by_cat[cat])}")

    # ---------- 5. 整句（Tatoeba 中文句子） ----------
    cat = "长句·整句"
    n = need(cat)
    if n > 0:
        print("筛选中性整句 …")
        # 常用 2500 字（SUBTLEX-CH-CHR 是 GB18030 编码）
        chr_text = SUBTLEX_CHR.read_bytes().decode("gb18030", errors="ignore")
        rows = []
        for line in chr_text.splitlines():
            p = line.split("\t")
            if len(p) >= 2 and len(p[0]) == 1 and p[1].replace(".", "").isdigit():
                rows.append((float(p[1]), p[0]))
        rows.sort(reverse=True)
        top_chars = {ch for _, ch in rows[:2500]}

        cc = opencc.OpenCC("t2s")
        punct_re = re.compile(r"[\s，。！？、；：,.!?;:「」『』“”\"'‘’（）()…—\-~·《》]+")

        # 延迟导入 jieba，避免影响词表加载速度
        import jieba.posseg as pseg

        def clean_sentence(s):
            if ASCII_RE.search(s):
                return None
            if cc.convert(s) != s:          # 跳过繁体/异体，保证真值是简体
                return None
            t = punct_re.sub("", s)
            if not (6 <= len(t) <= 14):
                return None
            if not CJK_RE.match(t):
                return None
            if any(ch not in top_chars for ch in t):
                return None
            if SENTENCE_BLOCK_RE.search(t):
                return None
            # 含中文人名（nr）的句子容易引入 OOV 专名，跳过
            if any(flag.startswith("nr") for _, flag in pseg.cut(t)):
                return None
            return t

        rng = random.Random(SEED)
        buckets_by_len = {6: [], 7: [], 8: [], 9: [], 10: [], 11: [], 12: [], 13: [], 14: []}
        seen_sent = set()
        seen_sent_raw = set()
        with bz2.open(CMN_SENTENCES, "rt", encoding="utf-8", errors="ignore") as f:
            for line in f:
                parts = line.rstrip("\n").split("\t")
                if len(parts) < 3:
                    continue
                s = parts[2].strip()
                t = clean_sentence(s)
                if not t or t in seen_sent or t in used_words:
                    continue
                raw = pinyin_of(t)
                if not re.match(r"^[a-z]{2,60}$", raw):
                    continue
                if raw in used_raw or raw in seen_sent_raw:
                    continue
                seen_sent.add(t)
                seen_sent_raw.add(raw)
                buckets_by_len[len(t)].append((t, raw))
        # 每个长度桶内打乱；按“短 / 中 / 长”各取 30 / 35 / 35 条
        for k in buckets_by_len:
            rng.shuffle(buckets_by_len[k])
        plan = [
            ((6, 7, 8), 30),
            ((9, 10, 11), 35),
            ((12, 13, 14), 35),
        ]
        for lengths, count in plan:
            pool = []
            for L in lengths:
                pool.extend(buckets_by_len[L])
            rng.shuffle(pool)
            taken = 0
            for t, raw in pool:
                if taken >= count or len(by_cat[cat]) >= QUOTAS[cat]:
                    break
                if add_case(raw, t, "top1", cat):
                    taken += 1
            print(f"    整句长度 {lengths}: 候选 {len(pool)}，写入 {taken}/{count}")
        print(f"  {cat}: 需要 {n}，写入 {len(by_cat[cat])}")

    # ---------- 6. 校验与输出 ----------
    # 去重校验
    raws = [c["raw"] for c in cases]
    if len(raws) != len(set(raws)):
        dup = [r for r in set(raws) if raws.count(r) > 1]
        raise SystemExit(f"拼音键重复: {dup[:10]}")
    for c in cases:
        assert RAW_RE.match(c["raw"]) or c["mode"] == "any", f"非法拼音 {c}"
        assert c["mode"] in ("top1", "top5", "any"), f"非法判定方式 {c}"
        assert all(CJK_RE.match(e) for e in c["expected"]), f"期望含非汉字 {c}"

    # 按分类顺序输出
    out_lines = [
        "# PinyinX 评测集（1000 条）：pinyin<TAB>期望<TAB>判定方式<TAB>分类",
        "#   期望可用 | 分隔多个可接受答案（同音异形都算对）",
        "#   top1：第一个候选是期望之一；top5：期望之一出现在前 5 个候选；any：任意候选中出现",
        "#   分类：基础·单字 / 基础·常用词 / 领域·短剧网文 / 领域·电商办公 /",
        "#         常用词汇·二字 / 常用词汇·三字 / 常用词汇·四字 / 多音字词 / 领域词汇 / 地名品牌 / 长句·整句",
        "#   生成脚本：Tools/build_eval_cases.py（常用词选词来自 wordfreq，整句来自 Tatoeba cmn_sentences，CC BY 2.0 FR）",
        "#   拼音真值来自 pypinyin（无调、ü→v），并校验为 lexicon.tsv 中该词的合法读音。",
        "#   以 # 开头的行为注释。",
        "",
    ]
    for cat_name in CATEGORY_ORDER:
        out_lines.append(f"# --- {cat_name}（{len(by_cat[cat_name])} 条） ---")
        for c in by_cat[cat_name]:
            out_lines.append(format_case(c))
        out_lines.append("")
    # 任何未知分类（理论上没有）
    for cat_name, cs in by_cat.items():
        if cat_name not in CATEGORY_ORDER and cs:
            out_lines.append(f"# --- {cat_name}（{len(cs)} 条） ---")
            out_lines.extend(format_case(c) for c in cs)
            out_lines.append("")
    CASES_PATH.write_text("\n".join(out_lines), encoding="utf-8")

    print("\n分类统计：")
    for cat_name in CATEGORY_ORDER:
        cnt = len(by_cat[cat_name])
        target = QUOTAS[cat_name]
        mark = "OK" if cnt == target else f"差 {target - cnt}"
        print(f"  {cat_name:<14} {cnt:>4}/{target:<4} {mark}")
    print(f"总计 {len(cases)} 条 → {CASES_PATH}")
    if len(cases) != TOTAL_QUOTA:
        print(f"警告：目标 {TOTAL_QUOTA} 条，实际 {len(cases)} 条", file=sys.stderr)


if __name__ == "__main__":
    main()
