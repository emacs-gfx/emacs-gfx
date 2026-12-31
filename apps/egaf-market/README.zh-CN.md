# egaf-market

<p>
  <a href="README.md">English</a> · <strong>简体中文</strong> · <a href="https://emacs-gfx.github.io/zh-cn/egaf/">参考手册</a> · <a href="https://emacs-gfx.github.io/packages/">egfx 归档源</a> · <a href="https://github.com/emacs-gfx/emacs-gfx">主仓 Monorepo</a>
</p>

> **只读投影仓。** 本仓库自动镜像自 **[Emacs GFX Monorepo](https://github.com/emacs-gfx/emacs-gfx)** 的 `apps/egaf-market/` 目录。欢迎直接在本仓提交 Issue，Pull Request 请统一提交到 **[emacs-gfx/emacs-gfx](https://github.com/emacs-gfx/emacs-gfx)**。

**`egaf-market`** 是基于 [`egaf`](https://github.com/emacs-gfx/egaf) 与 [`egfx`](https://github.com/emacs-gfx/egfx) 声明式构建的原生 120 FPS GPU 全市场行情与期权投研台（`M-x egaf-market`）、无模态角落盯盘小浮窗（`M-x egaf-market-float`）、停靠自选侧边栏（`M-x egaf-market-sidebar`）与 `egaf-db` 行级永久增量数据引擎，面向原版 **GNU Emacs 29.1+**。

## 一、七大工作区与核心能力

1. **全市场 F5 专业看盘终端（`1` / `<f5>` 分时↔日K 切换）**：
   - 覆盖沪深京 A 股、港股、美股、核心 ETF 与全球指数期货，内置 **`egaf-db` 双运行时（Elisp C `sqlite-*` + Node `node:sqlite`）SQLite WAL 行级永久增量行情仓**（`ohlcv_bars WITHOUT ROWID` + `_egaf_watermarks` 水位线游标）：已收盘历史 K 线一次入库后永久本地保存、Elisp 主线程 `< 1 ms` 零网络直读，跨交易日只拉缺口增量，盘中实时推送封口即落盘；
   - 支持 10 档周期（`分时`、`5日`、`5m`、`15m`、`30m`、`60m`、`日K`、`周K`、`月K`、`季K`）、三种复权、`MA` / `BOLL` / `EMA` / `VWAP` 主图叠加、`VOL` / `MACD` / `KDJ` / `RSI` 副图指标、右侧 **CYQ 筹码分布峰与获利盘比例**（`y`）、相对收益率 `%` 叠加对比、多图同屏（单图 / 双图 / 四图 / 三周期联动）与触摸板像素级无级缩放横滑；
   - 内置 **全天逐笔成交明细（`<f1>`）与分价成交分布表（`<f2>`）** 虚拟化 GPU 弹窗、**东方财富 `.dat/.ebk` 与通达信 `.blk/.sel` 自选零登录导入导出**（`I`）、**顶/底部/隐藏可配置全球指数与两市量能广度条**、K 线画线工具箱（`d`）、两根 K 线区间测距尺（`r`）、居中 GPU **盘面随手记弹窗**（`n`）与右侧 `F5` 五合一盘口栏（`五档`、`简况`、`资金`、`异动` 与 **`AI` 投研风控副驾**，支持本地 5 策略真实回测胜率注入、扣费净赔率 R:R 与风控整手试算、一键转条件计划单、反方挑刺压力测试、缓存破位失效提醒与 SQLite 亚毫秒直读）。
2. **多因子、AI 定量+技术形态选股与可转债双低中心（`2`）**：
   - 内置 **两阶段 AI 自然语言选股栏**（服务端预排 500 股候选池 + 本地 SQLite 日线 `回踩20日线 / 均线多头 / MACD金叉 / 突破新高` 技术形态二次精筛 + 候选股流式点评），配合主力净流入、强势领涨榜、高成交活跃、低估高 ROE、科创板、创业板、**可转债双低排行**（双低值 / 转股溢价率 / 到期税前收益）、港股核心、美股中概与核心 ETF 共 10 套预设榜单。
3. **F9 深度基本面与多股同屏 PK（`3` / `<f9>`）**：
   - **单股 F9 深度资料**：8 项核心财务卡片、营收与归母净利同比趋势图、近 3 年 PE/PB 历史估值分位带、同行业核心可比公司估值表、8 期财报历史明细、主营构成、十大流通股东、机构研报评级、居中 GPU 公告正文阅读器（含一键 **AI 解读公告全文**）与 **AI 财报诊股**；
   - **多股同屏 PK**：支持任选 2 至 4 只股票在 `近3月 / 近6月 / 近1年 / 近2年` 窗口同屏对比归一化累计收益率 GPU 曲线，并排展示 13 项估值、盈利增速与最大回撤指标矩阵（自动高亮同组最优项），支持一键 **AI 横向裁决**。
4. **行业与概念板块热力矩阵（`4`）**：
   - 基于东方财富行业板块与概念题材的 Squarified GPU 面积热力图与主力净额排行，点击任意板块色块直接穿透至选股中心查看全部成分股。
5. **全市场期权与衍生品工作台（`5` / `O`）**：
   - 覆盖 24+ 个国内 ETF/股指期权（50ETF、300ETF、500ETF、科创50、创业板、沪深300、中证1000 等）与美股热门期权（`SPY`、`QQQ`、`NVDA`、`AAPL`、`TSLA` 等）全到期月与全行权价 T 型报价矩阵；
   - 支持 **标准盘口 / 全 Greeks（`Δ/Γ/Θ/Vega/IV`）/ 价值与有效杠杆** 三视图切换，底部集成 **IV 波动率微笑曲线**、**持仓量墙与最大痛点（Max Pain）**、**8 预设多腿组合到期损益图（Payoff）** 与 **单合约历史 K 线**，顶栏内置 **AI 期权隐波溢价（IV vs HV20）与策略顾问**。
6. **七合一复盘与全球宏观汇率中心（`6`）**：
   - 集成 `7x24` 财联社电报快讯、涨停复盘与连板天梯、龙虎榜机构席位、两市融资融券余额趋势、大宗交易与高管增减持、业绩预告日历与 **宏观·汇率专页**（中美国债 `2Y/10Y/30Y` 收益率与中美 `10Y` 利差 `bp` 双曲线、沪深港通南北向资金、离岸人民币、美元指数、黄金、原油与 VIX 恐慌指数）。
7. **独立实盘持仓记账与模拟练手台（`7`）**：
   - **实盘持仓记账**（独立落盘 `real_holdings.json`，绝不与模拟练手单混算）：按实时港美汇率自动折算人民币总市值、今日盈亏与累计浮盈归因，支持居中 GPU 弹窗增改持仓与 `C-x C-q` 原位批量文本编辑；
   - **模拟撮合与条件计划单**（`ledger.json`）：独立 100 万模拟资金、止损风险与盈亏比试算、条件突破计划单与可选长桥 LongPort OpenAPI 通道（`0600` 权限 `broker.json`）。

## 二、安装方式

### 方式一：egfx 归档源一键安装（推荐）

支持自动探测 Windows / macOS / Linux 本机已安装的 **Node.js 18+**；若本机未安装，可直接在应用内点击「一键安装内置 Node」（或运行 `M-x egaf-nodejs-install`）自动下载共享便携运行时，无需手动配置 `PATH` 或重启 Emacs（`M-x egaf-market-check-env` 可一键诊断 GPU 后端与多源行情延迟）：

```elisp
(require 'package)
(add-to-list 'package-archives
             '("egfx" . "https://emacs-gfx.github.io/packages/") t)
(package-initialize)
;; M-x package-refresh-contents RET
;; M-x package-install RET egaf-market RET      ;; 自动安装 egfx / egaf / egaf-market
;; M-x egfx-install-all-native RET              ;; 一键下载预编译 egfx GPU 引擎
```

### 方式二：从源码运行

```sh
git clone https://github.com/emacs-gfx/emacs-gfx.git
cd emacs-gfx
make native
make autoloads
```

```elisp
(load "~/.cache/emacs-gfx/dev-autoloads.el")
;; M-x egaf-market
```

## 三、常用入口与交互键位

- `M-x egaf-market` / `M-x egaf-market-float` / `M-x egaf-market-sidebar`：启动七大工作区全市场投研台 / 无模态角落盯盘小浮窗（写代码零抢焦点）/ 停靠紧凑自选火花线侧栏
- `M-x egaf-market-open-ticks`（窗口内 `<f1>` / `<f2>`）：居中 GPU 全天逐笔成交明细（`F1`，支持 `≥50万` / `≥100万` 大单过滤）与分价成交分布表（`F2`）
- `M-x egaf-market-import-watchlist`（窗口内 `I`）：零登录导入东方财富 `.dat/.ebk`、通达信 `.blk/.sel`、CSV 或剪贴板自选代码并支持多格式备份导出
- `M-x egaf-market-search`（窗口内 `/`）：居中 GPU 全市场代码、中文名与拼音首字母极速搜股框
- `M-x egaf-market-select`：输入名称、拼音或代码直达对应标的实时 K 线
- `M-x egaf-market-dispatch`（窗口内 `?`）：居中 GPU 快捷键与命令总览面板
- `M-x egaf-market-open-alerts`（窗口内 `a`）：居中 GPU 实时到价与涨跌幅突破预警中心
- `M-x egaf-market-open-note`（窗口内 `n`）：居中 GPU 盘面随手记与 K 线时间轴锚点弹窗
- `M-x egaf-market-ai`（窗口内 `A`） / `M-x egaf-market-configure-ai`：伴随式 AI 投研副驾（单股诊股、多股 PK 横向裁决、自然语言选股、盘后主线复盘、实盘持仓诊断与多轮追问）与模型配置（内置 `DeepSeek`、`OpenRouter`、本地 `DGX/Ollama/vLLM`、`OpenAI`、`Claude`、`Gemini` 预设，密钥以 `0600` 权限存 `ai.json`）
- `M-x egaf-market-check-env`（窗口内 `D`）：居中 GPU 运行环境与新浪/东财/腾讯/美股多源延迟诊断
- `M-x egaf-market-copy-elisp-config`：设置页所有可视化偏好与 `egaf-market-*` Elisp `defcustom` 同源双向实时同步，支持一键导出 `use-package :custom` 或 `setq` 配置片段；小浮窗支持 `egaf-market-float-layout` 横竖自由叠放与 `egaf-market-register-float-module` 自定义模块扩展，另提供 `egaf-market-hover-select-symbol`（鼠标悬停自动切换股票盘面，默认关闭）、`egaf-market-hover-open-overflow`（`+N` 悬停展开红绿涨跌弹层，默认关闭）与 `egaf-market-scroll-wrap`（表格首尾循环滚动，默认关闭）
- `M-x egaf-market-mode-line-mode`：在 `mode-line` 实时展示当前活跃标的现价与盈亏
- 窗口内高频单键：`1` 至 `7` 切工作区、`<f1>` 成交明细、`<f2>` 分价表、`<f3>` 上证指数、`<f4>` 深证成指、`<f5>` 分时↔日K 切换、`<f9>`/`<f10>` F9 深度资料、`O` 期权台、`S` 偏好设置、`M` 角落浮窗、`A` AI 投研副驾、`I` 自选导入导出、`[`/`]` 切周期、`m`/`i` 切主副图指标、`y` 筹码峰、`d` 趋势画线、`r` 区间测距尺、`v` 多图同屏、`,`/`.` 横滑历史、`-`/`=`/`0` 缩放与回最新、`c` 红绿涨跌配色、`F` 金融字体预设、`t` 切换主题、`C-x C-q` 原位文本编排自选与实盘持仓
