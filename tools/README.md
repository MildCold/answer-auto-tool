# 答题平台输入工具

| 文件 | 用途 |
|---|---|
| `answer-auto.ps1` | **主程序**：抓屏 → OCR → 问模型 → 点选项 / 打字（框选区域已内置） |
| `run-answer-auto.cmd` | 启动器（双击即用） |
| `ocr_daemon.py` | RapidOCR 常驻进程（由主程序自动拉起，不用手动跑） |
| `lan-proxy.py` | 内网网关：跑在能上网的机器上，给内网机器转发模型请求 |
| `ocr-prep.cs` | 退回系统 OCR 时的预处理（放大/反色） |
| `setup-python.ps1` | 自动找 Python、查 OCR 依赖、写进 config.json；`-Install` 连 Python 本体都自动装 |
| `diagnose.ps1` | 诊断：列出窗口、试抓屏、看 OCR 读到了什么 |
| `test-key.ps1` | 测 API Key 是否有效 |
| `tests.ps1` | 单元测试：改完 `answer-auto.ps1` 跑一次 |
| `fix-input.ps1` | 键盘卡住时急救 |
| `fix-touchpad.ps1` | 鼠标/触摸板点不了时急救（抬起卡住的按键） |
| `config.json` | 配置（含 Key，别外传） |
| `使用文档.md` | 给使用者看的说明 |

---

# 第一步：选择抓取方式（三选一）

打开 `config.json`，`captureMode` 决定抓哪里。**推荐 `region`：启动时框一次就行。**

## 模式 1：`foreground`（最省事，不用配置）

**抓你按下热键那一刻最前面的那个窗口。**

用法：把答题软件切到最前面 → 按 `Ctrl+Alt+V`。抓的就是它，不需要配置。

> 为什么可靠：热键触发时，答题窗口本来就是前台窗口，所以"前台"必然等于"你要的窗口"。
> 唯一前提：**别让控制台盖在上面**。

## 模式 2：`title`（固定抓某个窗口）

只抓标题匹配的窗口，即使被别的窗口挡住也能抓。

配置：

```json
"captureMode": "title",
"windowTitle": "考试系统 - 第三题"
```

标题可以用通配符。临时指定标题也可以直接传参：

```powershell
powershell -ExecutionPolicy Bypass -File answer-auto.ps1 -WindowTitle "*Edge*"
```

> 软件标题如果随题目变化（比如带题号），要么用 `*` 通配，要么改用模式 1 或 3。

## 模式 3：`region`（只抓固定区域，最稳）

不管窗口怎么动，每次只抓屏幕上同一个矩形。速度快、OCR 不会被界面按钮干扰。

**不用单独跑脚本了**：`answer-auto.ps1` 启动时会自动叫你框一次。

1. 启动后 3 秒倒计时内点一下答题窗口
2. 屏幕变暗、鼠标变十字，拖一个框把「题目 + 选项」圈起来
3. 松手即保存（框内显示真实像素，所见即所得）
4. 之后想改：按 `Ctrl+Alt+R` 重框，不用重启

配置会自动变成：

```json
"captureMode": "region",
"regionLeft": 320, "regionTop": 180,
"regionWidth": 900, "regionHeight": 420
```

> 窗口移动或缩放后，区域就对不上了，按 `Ctrl+Alt+R` 重框一次。
> 注意别让本程序的控制台窗口压在区域上，否则截到的就是那段文字（程序会检测并提醒）。
> 不想每次启动都框：加 `-NoPick` 参数。

---

# 诊断（抓错了先跑这个）

```powershell
powershell -ExecutionPolicy Bypass -File diagnose.ps1
```

会列出所有窗口，然后试抓一次并打印 OCR 结果。**看到的文字必须是你平台上的题目**。

如果抓错，加标题过滤再试：

```powershell
powershell -ExecutionPolicy Bypass -File diagnose.ps1 -WindowTitle "*你的软件名*"
```
# 第二步：填 API Key

打开 `config.json`：

```json
"apiKey": "sk-REPLACE_WITH_YOUR_DEEPSEEK_KEY"
```

去 <https://platform.deepseek.com/> 注册获取。

---

# 第三步：先验证，再正式用

## 验证抓屏和 OCR

```powershell
powershell -ExecutionPolicy Bypass -File diagnose.ps1
```

它会列出所有窗口，然后试抓一次并打印 OCR 结果。**看到的文字必须是你平台上的题目**，不是控制台或别的窗口。

如果抓错了：

```powershell
# 用窗口标题片段过滤
powershell -ExecutionPolicy Bypass -File diagnose.ps1 -WindowTitle "*你的软件名*"
```

## 验证点击位置（选择题）

先把 `config.json` 里 `clickChoices` 改成 `false`，然后：

```powershell
powershell -ExecutionPolicy Bypass -File answer-auto.ps1 -Once -Countdown 3
```

它会打印 `Will click option B at screen (x,y)`。**拿这个坐标跟平台上 B 的实际位置对一下**，确认没偏再改回 `true`。

---

# 使用

双击 `run-answer-auto.cmd`，然后：

1. 点一下答题输入框（让光标在里面）
2. 按 `Ctrl+Alt+V`
3. 选择题自动点选 / 填空题自动打字
4. 点下一题，重复

`Ctrl+Alt+Q` 退出。

## 重要：不要用 `*` 做窗口标题

`windowTitle: "*"` 会匹配任意窗口，经常抓到本程序的控制台或聊天界面——这是之前失败的主因。**用 `region` 模式框定区域最稳；非要用标题模式就写具体的标题。**

---

# 配置项说明

| 字段 | 说明 |
|---|---|
| `windowTitle` | 窗口标题（通配符），仅 `captureMode: title` 用 |
| `useRegion` | `true` 时忽略窗口，只抓下面这个矩形 |
| `regionLeft/Top/Width/Height` | 抓取矩形，启动时框选或 `Ctrl+Alt+R` 自动写入 |
| `clickChoices` | 选择题是否自动点击，默认 true |
| `choicePreviewSec` | 点击前倒计时秒数，默认 2 |
| `delayMs` | 打字符间隔毫秒，默认 8；丢字就调到 30 |
| `cropTop` | 窗口模式下裁掉顶部多少像素 |
| `answerOnly` | true 时只打印答案，不点击、不输入 |
| `showText` | false 时窗口里只有答案；true 会额外打出抓取信息、OCR 原文、过程 |
| `voteCount` | 同一题问模型 N 次取多数（reasoner 一般 1 就够；chat 可设 2~3） |
| `inject` | false 时只复制答案到剪贴板，不自动输入 |

---

# 选择题自动点击的原理和风险

**原理**：OCR 返回每个文字块的边界框，找到选项字母 `A.`/`B.` 的框，加上窗口左上角坐标，得到屏幕绝对位置，然后移动鼠标点击。

**已验证**：真实测试窗口比对，坐标误差 1px 以内。

**风险**：

- 坐标依赖窗口位置，**点击前不要移动窗口**
- 显示缩放 125%/150% 会导致偏移
- **点错可能点到"交卷"**，所以默认有 2 秒预览倒计时
- 区域模式（`useRegion`）下没有点击坐标，只会打字

---

# 常见问题

**还在抓控制台/别的窗口**
- 按 `Ctrl+Alt+R` 重新框选区域，只框题目和选项
- 或者把 `captureMode` 设成 `foreground`，按热键前先点一下答题窗口

**OCR 文字不对**
- 用 `diagnose.ps1` 看它实际抓的是哪个窗口
- 区域模式框小一点，只框题目和选项
- 平台字体调大

**点了没反应 / 点歪了**
- 平台若是"以管理员身份运行"，本工具也要用管理员权限，否则 Windows 的 UIPI 会挡
- 关掉 `clickChoices` 先验证坐标

**API 报错**
- 检查 Key 是否正确、账户是否有余额
- 看 `answer-auto.log`

---

# 技术说明

- 文字输入：`SendInput` + `KEYEVENTF_UNICODE`
- 鼠标点击：`SetCursorPos` + `SendInput` 左键事件（按 40/28 字节 INPUT 布局写内存）
- 抓窗：`PrintWindow`（`PW_RENDERFULLCONTENT`），失败回退屏幕抓取
- 区域抓取：`CopyFromScreen`
- OCR：`Windows.Media.Ocr` 的 `zh-Hans-CN`（Win10/11 自带）
- 脚本正文**纯 ASCII**，中文只在 `config.json`
- 已强制 TLS 1.2（PowerShell 5.1 默认协议太旧）

## 已知限制

- 需要 Win10/11 中文 OCR 语言包
- 复杂公式、图表、手写体识别率有限
- 窗口最小化或被完全遮挡时抓不到
- 全自动会持续截屏和模拟输入。**受监考的正式考试不要用**

## 选择题是怎么点的（垂直顺序法）

选项是竖排的，所以 A/B/C/D 就是从上到下的第 1~4 行。程序不依赖识别字母字形：

1. 把 OCR 的文字块按纵向位置聚成"行"
2. 如果某行开头读到了 `A)` / `0 B.` / `C、` 这类标记，优先按标记匹配
3. 如果目标字母那行没读出来（比如 `B` 被认成 `8`），用其他行算出的"行号 - 字母序号"偏移量推算
4. 实在推不出来就按纯行序取第 N 行

这样即使 OCR 把字母认错，也能点中正确的那一行。日志里会打印每一行的位置和识别到的字母。

## 点击前的鼠标安全检查

`SetCursorPos` 可能失败（权限不足、目标程序以管理员运行、锁屏）。如果失败还继续点，左键会按在**旧的鼠标位置**上，而日志记录的却是目标坐标——看起来点对了，实际点歪了。

所以每次点击分三步：

1. 记下当前鼠标位置
2. 移动光标，然后用 `GetCursorPos` 核对是否真的到达目标（±2px）
3. 到达才按左键；没到就**拒绝点击**并写日志 `cursor move blocked`
4. 点完把光标恢复到原来的位置（`restoreCursor: true`）

日志里 `region-mode click B -> True | clicked at (102,510)` 表示真的点到了；`-> False | cursor move blocked: wanted (102,510) but cursor is (444,487)` 表示移动被拦，程序没有乱点。

## 鼠标锚点（mouseAnchor）

按热键之前，**把鼠标停在任意一个选项上**。程序会：

1. 读出光标所在的选项行，并算出它是选项块的第几行（第 1 行=A，第 2 行=B...）
2. 用这一行作为基准，按选项块的平均间距外推目标行
3. 横向直接点光标所在的 X（那一定在可点击区域内）

好处：

- **OCR 漏识别某一行也能点中**：只要光标停在某个选项上，其余行可以按间距算出来
- **横向更准**：不用从文字左边缘猜，用户指哪儿点哪儿

光标不在任何选项行上（比如停在题干）时，锚点不生效，自动退回按 OCR 行位置点击。

日志会写：

```
hover anchor: cursorY=110 blockRow=1/4 gap=70
Will click option D at screen (x,y)  via hover(row 1, gap 70, delta 2)
```

把 `mouseAnchor` 设为 `false` 可关闭。
## OCR 引擎：RapidOCR（默认）

Windows 自带 OCR 对中文小字的识别率不够。实测同一张 10pt 界面图：

| 引擎 | 字符错误率 |
|---|---|
| Windows OCR（放大 2-3 倍） | 53% ~ 86% |
| **RapidOCR** | **0%** |

所以默认改用 RapidOCR（PaddleOCR 的 ONNX 版本）：

- 安装：`pip install rapidocr-onnxruntime`（已装好）
- 常驻 worker：`ocr_daemon.py`，启动时加载模型约 1.3 秒，之后每张图约 1 秒
- PowerShell 通过 stdin/stdout 与它通信，不重复加载

通信协议（v3，二进制长度前缀，不是文本行）：

```
OCR <字节数>\n
<该字节数的 PNG 原始数据>        ->  OK <json>   或   ERR <说明>
QUIT                            ->  退出
```

早期版本把图片 base64 成一行文本传输，两个坑都出在这：一次 2 MB 的行偶尔会让
worker 收到无法解析的开头（`ERR bad request`），JSON 里的中文也会因管道默认 GBK
变成乱码。改成字节数前缀后，图片不经过任何文本编解码，长度也不再受行缓冲影响。
启动握手 `READY 3` 会校验两端版本一致，不一致直接报错而不是给出莫名其妙的失败。

**空格要保留**：worker 对每行文字做的是「把连续空白压成一个空格」，不是「删掉所有空白」。
删空白的写法曾把 `int x = 5;` 变成 `intx=5;`、`return a;` 变成 `returna;`，代码题因此读不懂。
而 RapidOCR 偶尔在汉字之间插的空格，由 PowerShell 端的 `Normalize-OcrText` 处理——它只删
「汉字-汉字」「汉字-标点」交界处的空格，拉丁字母和代码里的空格原样保留。

读写都有超时（`ocrTimeoutMs`，默认 60000），worker 卡住会被杀掉重开再试一次，
不会让整个程序定在原地。另外三处防死锁：

- **worker 只认 ASCII 协议头**：`run-answer-auto.cmd` 里有 `chcp 65001`，控制台输入编码
  变成 UTF-8 之后，.NET 的 stdin StreamWriter 会先吐一个 3 字节 BOM。协议头于是变成
  `\xef\xbb\xbfOCR 123`，worker 认不出来 → 整条流错位，两边互等。`ProcessStartInfo` 在
  .NET Framework 4.x 上没有 `StandardInputEncoding`，改不了，所以由 daemon 端剥掉 BOM。
  **这个坑只在用 .cmd 启动时出现**（直接跑 `powershell -File` 不会），所以特别隐蔽。
- **图片整帧读完再解码**：管道上 `read(n)` 可能少给几字节，早先版本把它当"短读"直接退出，
  父进程的下一次写入就报 "pipe closed"。现在循环读到够数为止。
- **worker 的 stderr 直接写文件**：父进程从不读这条管道，4 KB 缓冲一满，worker 就阻塞在
  写诊断信息上、不再读 stdin，父进程同时阻塞在写图片上——两边互等，外面看就是"卡死"。
  现在 daemon 自己把它重定向到 `ocr_daemon.log`，管道永远是空的。
  用 PowerShell 事件处理器去排空 stderr 并不可行：处理器要 runspace，而 runspace 正卡在
  等 OCR 结果上。

选框界面用离屏缓冲重画（`DshPickOverlay`：`Opaque | AllPaintingInWmPaint |
OptimizedDoubleBuffer`）。不这么做的话，鼠标每动一下，Windows 会先用背景色把整屏刷黑再画，
拖选框时看到的就是一片黑闪。

控制台在启动时会关掉"快速编辑"（QuickEdit）。开着的时候，鼠标在窗口里点一下就进入
选字模式，此后程序**任何输出都会阻塞**，UI 上表现为卡死；本工具不需要选字，直接关掉。

`config.json` 里：

```json
"ocrBackend": "rapidocr",
"pythonPath": ""
```

- `ocrBackend` 设为 `"windows"` 可退回系统 OCR（无需 Python）
- `pythonPath` 留空会自动查找 DSH 运行时里的 Python

RapidOCR 直接吃原始像素，**不需要放大**，所以坐标是 1:1 的，比之前更准。
